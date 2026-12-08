#!/usr/bin/env python3
"""Offline tests for the approval policy, tool host and bridge gating (ALF-43)."""

import asyncio
import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.request
from unittest.mock import MagicMock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import alfred_policy as policy  # noqa: E402
import alfred_tools as tools  # noqa: E402
from approval_core import ApprovalGate  # noqa: E402
from test_alfred_claude_engine import load_script  # noqa: E402

ALLOW = [
    "uptime", "df -h", "free -m && uptime", "ps -eo pid,user,args", "ps aux",
    "docker ps -a", "docker logs --tail 50 traefik", "docker stats --no-stream",
    "docker compose ps", "git -C /root/projects status", "git log --oneline -5",
    "cat /var/log/fleur-firewall.log | grep -i drop | tail -n 5", "ls -la /data/local/projects",
    "find /data/local/projects -maxdepth 2 -name '*.md'", "kaneo get ALF-1",
    "kaneo add 'novo card' -p ALF -d 'texto'", "kaneo comment ALF-1 'feito' --author alfred",
    "nsenter -t 1 -m -- /system/bin/getprop ro.product.device", "dumpsys battery",
    "mkdir -p /tmp/alfred-work/x && touch /tmp/alfred-work/x/a", "echo oi > /tmp/alfred-work/a.txt",
    "ls /nonexistent 2>/dev/null",
]

APPROVE = [
    "rm -rf /tmp/alfred-work/x", "docker stop traefik", "docker compose up -d", "docker volume rm x",
    "docker exec rent-prod-db-1 psql -c 'drop table x'", "docker inspect traefik", "docker compose config",
    "reboot", "nsenter -t 1 -m -- /system/bin/reboot", "iptables -F", "git push origin main",
    "git push --force", "git merge x", "git -c core.pager=sh log", "git diff --output=/etc/x",
    "git branch -D x", "git fetch --upload-pack=sh", "git remote add a b", "curl https://example.com",
    "python3 -c 'print(1)'", "bash -c 'uptime'", "uptime; rm x", "uptime\nrm x", "echo $(reboot)",
    "echo `reboot`", "cat <(reboot)", "uptime & reboot", "echo x > /etc/hosts", "echo x >> /sdcard/a",
    "find /sdcard -delete", "find . -exec rm {} ;", "sort -o /etc/passwd x", "uniq a b", "ps axe",
    "ps eww", "date -s 2020-01-01", "dmesg -c", "journalctl --vacuum-size=1M", "ip link set wlan0 down",
    "ss -K", "mount -o remount,rw /", "dumpsys battery set level 1", "grep -r KEY /root",
    "ls *.py", "kaneo add x -a felipe", "kaneo add x -s triage", "kaneo comment ALF-1 '@felipe faça'",
    "kaneo move ALF-1 build", "kaneo assign ALF-1 felipe", "touch /root/x", "PATH=/tmp uptime",
    "/tmp/alfred-work/ls", "echo x > /tmp/alfred-work/../../etc/hosts", "docker -H tcp://x ps",
    "docker logs -f x", "nsenter -t 99 -m -- uptime", "some-unknown-tool", "asv add x",
    'kaneo get "x\' OR 1=1"', "kaneo comment ALF-1 \"a'; DROP TABLE task\"",
]

DENY = [
    "cat /data/local/srv/alfred/.env", "cat /root/.config/alfred/telegram.env", "head /proc/1/environ",
    "cat /proc/self/root/root/.ssh/id_ed25519", "grep KEY /data/local/projects/rent/.env.production",
    "git -C /data/local/projects/rent show HEAD:.env",
    "nsenter -t 1 -m -- cat /data/local/debian/root/.config/alfred/slack.env",
    "cat /data/local/srv/alfred/../alfred/.env",
    "cat /var/lib/docker/containers/abc/config.v2.json", "head -c 100 /dev/block/sda",
]


class PolicyTest(unittest.TestCase):
    def test_table(self):
        for expected, commands in (("allow", ALLOW), ("approve", APPROVE), ("deny", DENY)):
            for command in commands:
                with self.subTest(command=command):
                    self.assertEqual(policy.classify(command).verdict, expected)

    def test_hidden_characters_are_denied(self):
        self.assertEqual(policy.classify("echo a\u202eb").verdict, "deny")
        self.assertEqual(policy.classify("echo a\rb").verdict, "deny")

    def test_redaction(self):
        text = ("sk-ant-api03-abcdefghij xoxb-1234567890-abc 123456789:AAHabcdefghijklmnopqrstuvwxyz012345 "
                "postgres://u:s3cretpass@db/x POSTGRES_PASSWORD=hunter2hunter KNOWNVALUE-123456")
        out = policy.redact(text, ["KNOWNVALUE-123456"])
        for secret in ("abcdefghij", "1234567890-abc", "AAHabc", "s3cretpass", "hunter2", "KNOWNVALUE"):
            self.assertNotIn(secret, out)


class ToolHostTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.audit = os.path.join(self.tmp.name, "audit.log")
        self.asked = []
        self.decision = False
        self.target = os.path.join(self.tmp.name, "victim")
        open(self.target, "w").close()

    def host(self, approver="default"):
        def ask(text):
            self.asked.append(text)
            return self.decision
        return tools.ToolHost(approver=ask if approver == "default" else approver,
                              audit_file=self.audit, channel="test")

    def test_safe_command_runs_without_approval(self):
        self.assertIn("hello", self.host().call("run_command", {"command": "echo hello | cat"}))
        self.assertEqual(self.asked, [])

    def test_destructive_command_waits_for_approval_and_fails_closed(self):
        command = f"rm {self.target}"
        reply = self.host().call("run_command", {"command": command})
        self.assertEqual(self.asked, [command])
        self.assertIn("NÃO EXECUTADO", reply)
        self.assertTrue(os.path.exists(self.target))
        self.decision = True
        self.host().call("run_command", {"command": command})
        self.assertFalse(os.path.exists(self.target))

    def test_without_approver_or_with_broken_approver_nothing_runs(self):
        def broken(_):
            raise RuntimeError("x")
        for approver in (None, broken):
            self.host(approver).call("run_command", {"command": f"rm {self.target}"})
            self.assertTrue(os.path.exists(self.target))

    def test_command_too_long_to_show_is_refused(self):
        self.decision = True
        self.host().call("run_command", {"command": f"rm {self.target} " + "x" * 20000})
        self.assertEqual(self.asked, [])
        self.assertTrue(os.path.exists(self.target))

    def test_card_shows_scratch_script_content(self):
        host = self.host()
        host.call("write_file", {"path": "/tmp/alfred-work/s.sh", "content": "rm -rf /nowhere"})
        host.call("run_command", {"command": "bash /tmp/alfred-work/s.sh"})
        self.assertIn("rm -rf /nowhere", self.asked[0])

    def test_write_file(self):
        self.host().call("write_file", {"path": "/tmp/alfred-work/t.txt", "content": "ok"})
        self.assertEqual(self.asked, [])
        outside = os.path.join(self.tmp.name, "f")
        self.host().call("write_file", {"path": outside, "content": "abc"})
        self.assertIn(outside, self.asked[0])
        self.assertIn("abc", self.asked[0])
        self.assertFalse(os.path.exists(outside))

    def test_secrets_are_never_read(self):
        env = os.path.join(self.tmp.name, ".env")
        with open(env, "w") as f:
            f.write("X=supersecretvalue")
        self.decision = True
        self.assertNotIn("supersecret", self.host().call("read_file", {"path": env}))
        found = self.host().call("search_files", {"pattern": "supersecret", "path": self.tmp.name})
        self.assertNotIn(".env", found)

    def test_audit_has_every_decision_and_no_secret(self):
        host = self.host()
        host.call("run_command", {"command": "echo sk-ant-api03-abcdefghij"})
        host.call("run_command", {"command": f"rm {self.target}"})
        with open(self.audit) as f:
            rows = [json.loads(line) for line in f]
        self.assertEqual([r["decision"] for r in rows], ["allow", "refused"])
        self.assertNotIn("abcdefghij", json.dumps(rows))

    def test_mcp_server_requires_token_and_lists_tools(self):
        with tools.ToolServer(self.host()) as server:
            def rpc(method, params=None, token=server.token):
                req = urllib.request.Request(server.url, data=json.dumps(
                    {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}).encode(),
                    headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
                with urllib.request.urlopen(req, timeout=5) as resp:
                    return json.load(resp)["result"]
            names = [t["name"] for t in rpc("tools/list")["tools"]]
            self.assertEqual(set(names), set(tools.TOOL_NAMES))
            out = rpc("tools/call", {"name": "run_command", "arguments": {"command": "echo via-mcp"}})
            self.assertIn("via-mcp", out["content"][0]["text"])
            with self.assertRaises(urllib.error.HTTPError):
                rpc("tools/list", token="wrong")


class GateTest(unittest.TestCase):
    def test_approve_reject_timeout_and_single_use(self):
        gate = ApprovalGate(ttl=5)
        for decision, expected in (("approved", True), ("rejected", False)):
            def send(action_id, command, decision=decision):
                threading.Timer(0.05, gate.resolve, (action_id, decision)).start()
                return True
            self.assertEqual(gate.request("x", send), expected)
        ids = []
        self.assertFalse(ApprovalGate(ttl=0.05).request("x", lambda a, c: ids.append(a) or True))
        self.assertFalse(gate.resolve(ids[0], "approved"))
        self.assertFalse(gate.request("x", lambda a, c: False))  # card not delivered


class TelegramGateTest(unittest.TestCase):
    def daemon(self):
        bridge = load_script("tg_gate", "alfred-telegram-bridge.py")
        d = bridge.TelegramBridgeDaemon.__new__(bridge.TelegramBridgeDaemon)
        d.allowed_chat_id = 7
        d.tg = MagicMock()
        d.gate = MagicMock()
        d.start_time = 0
        return d

    def callback(self, user, chat=7):
        return {"id": "c", "data": "app_abc", "from": {"id": user},
                "message": {"message_id": 3, "chat": {"id": chat}}}

    def test_only_owner_can_approve(self):
        d = self.daemon()
        d.handle_callback(self.callback(99))
        d.handle_callback(self.callback(7, chat=99))
        d.gate.resolve.assert_not_called()
        d.handle_callback(self.callback(7))
        d.gate.resolve.assert_called_once_with("abc", "approved")

    def test_stranger_in_allowed_chat_is_ignored(self):
        d = self.daemon()
        self.assertFalse(d.is_owner({"chat": {"id": 7}, "from": {"id": 8}}))
        self.assertTrue(d.is_owner({"chat": {"id": 7}, "from": {"id": 7}}))


class SlackOwnerTest(unittest.IsolatedAsyncioTestCase):
    async def test_only_owner_messages_reach_claude(self):
        try:
            slack = load_script("slack_gate", "alfred-slack-bridge.py")
        except ImportError as exc:
            self.skipTest(str(exc))
        runner = MagicMock()
        listener = slack.SlackBridgeListener("a", "b", runner, antonio_user_ids={"UOWNER"})
        await listener.handle_message_event(
            {"type": "message", "user": "UOTHER", "channel": "D1", "ts": "1.1", "text": "oi"})
        runner.run_prompt.assert_not_called()

    def test_no_configured_owner_means_nobody(self):
        try:
            slack = load_script("slack_gate2", "alfred-slack-bridge.py")
        except ImportError as exc:
            self.skipTest(str(exc))
        listener = slack.SlackBridgeListener("a", "b", MagicMock(), antonio_user_ids=set())
        self.assertEqual(listener.antonio_user_ids, set())


if __name__ == "__main__":
    unittest.main()
