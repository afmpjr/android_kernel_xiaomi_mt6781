#!/usr/bin/env python3
"""Offline tests for the Claude engine shared by the Alfred bridges (ALF-42)."""

import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from unittest.mock import MagicMock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import alfred_claude_engine as engine_mod  # noqa: E402

FAKE_KEY = "sk-ant-test-0000000000000000"


class FakeProc:
    def __init__(self, events, returncode=0, stderr=""):
        self.stdin = io.StringIO()
        self.stdin.close = lambda: None
        self.stdout = io.StringIO("".join(json.dumps(e) + "\n" for e in events))
        self.returncode = returncode
        self._stderr = stderr

    def wait(self, timeout=None):
        return self.returncode

    def kill(self):
        pass


def result(text="Pois não, senhor.", cost=0.01, sid="sid-1", **extra):
    event = {"type": "result", "subtype": "success", "is_error": False,
             "result": text, "total_cost_usd": cost, "session_id": sid}
    event.update(extra)
    return event


class EngineTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        env_file = os.path.join(self.tmp.name, ".env")
        with open(env_file, "w") as f:
            f.write(f"ANTHROPIC_API_KEY={FAKE_KEY}\nGEMINI_API_KEY=other-secret\n")
        self.env = {
            "ALFRED_ENV_FILE": env_file,
            "ALFRED_CLAUDE_STATE_DIR": os.path.join(self.tmp.name, "state"),
            "ALFRED_CLAUDE_MAX_USD_PER_MESSAGE": "0.50",
            "ALFRED_CLAUDE_MAX_USD_PER_DAY": "1.00",
        }
        self.session = os.path.join(self.tmp.name, "s.id")
        self.calls = []
        self.queue = []

    def popen(self, cmd, **kwargs):
        proc = self.queue.pop(0)
        if "stderr" in kwargs and proc._stderr:
            kwargs["stderr"].write(proc._stderr)
        self.calls.append((cmd, kwargs, proc))
        return proc

    def engine(self, **env):
        return engine_mod.ClaudeEngine(environ={**self.env, **env}, popen=self.popen)

    def flag(self, cmd, name):
        return cmd[cmd.index(name) + 1]

    def test_key_only_travels_in_child_environment(self):
        self.queue = [FakeProc([result()])]
        self.engine().ask("olá", self.session)
        cmd, kwargs, proc = self.calls[0]
        self.assertNotIn(FAKE_KEY, " ".join(cmd))
        self.assertEqual(kwargs["env"]["ANTHROPIC_API_KEY"], FAKE_KEY)
        self.assertNotIn("GEMINI_API_KEY", kwargs["env"])
        self.assertNotIn("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", kwargs["env"])
        self.assertNotEqual(kwargs["env"]["CLAUDE_CONFIG_DIR"], "/root/.claude")
        self.assertEqual(proc.stdin.getvalue(), "olá")

    def test_restricted_invocation(self):
        self.queue = [FakeProc([result()])]
        self.engine().ask("olá", self.session)
        cmd = self.calls[0][0]
        self.assertIn("--bare", cmd)
        self.assertEqual(self.flag(cmd, "--permission-mode"), "dontAsk")
        self.assertEqual(self.flag(cmd, "--model"), "claude-sonnet-5-5")
        self.assertFalse([a for a in cmd if "dangerously" in a])
        allowed = self.flag(cmd, "--allowedTools")
        self.assertIn("Bash(kaneo get:*)", allowed)
        self.assertNotIn("Bash(kaneo:*)", allowed)
        self.assertNotIn("Edit", allowed)
        self.assertNotIn("Write", self.flag(cmd, "--tools"))
        self.assertIn("Read(//data/**)", self.flag(cmd, "--disallowedTools"))

    def test_model_is_configurable(self):
        self.queue = [FakeProc([result()])]
        self.engine(ALFRED_CLAUDE_MODEL="claude-haiku-5-5").ask("x", self.session)
        self.assertEqual(self.flag(self.calls[0][0], "--model"), "claude-haiku-5-5")

    def test_session_is_resumed(self):
        self.queue = [FakeProc([result(sid="abc")]), FakeProc([result(sid="abc")])]
        eng = self.engine()
        eng.ask("a", self.session)
        eng.ask("b", self.session)
        self.assertNotIn("--resume", self.calls[0][0])
        self.assertEqual(self.flag(self.calls[1][0], "--resume"), "abc")

    def test_stale_session_is_dropped_and_retried(self):
        with open(self.session, "w") as f:
            f.write("gone")
        self.queue = [FakeProc([], 1, "No conversation found with session ID: gone"),
                      FakeProc([result(sid="new")])]
        self.assertEqual(self.engine().ask("a", self.session), "Pois não, senhor.")
        self.assertNotIn("--resume", self.calls[1][0])
        self.assertEqual(engine_mod.read_session(self.session), "new")

    def test_cost_is_accumulated_and_daily_cap_blocks(self):
        self.queue = [FakeProc([result(cost=0.7)]), FakeProc([result(cost=0.3)])]
        eng = self.engine()
        eng.ask("a", self.session)
        reply = eng.ask("b", self.session)
        self.assertEqual(self.flag(self.calls[1][0], "--max-budget-usd"), "0.3000")
        self.assertIn("Teto diário", reply)  # warns on the message that hits it
        blocked = eng.ask("c", self.session)
        self.assertIn("Teto diário", blocked)
        self.assertEqual(len(self.calls), 2)
        self.assertAlmostEqual(eng.spent_today(), 1.0)

    def test_per_message_cap_reply(self):
        self.queue = [FakeProc([result(text=None, cost=0.5, is_error=True,
                                       subtype="error_max_budget_usd")], 1)]
        reply = self.engine().ask("a", self.session)
        self.assertIn("Teto por mensagem", reply)
        self.assertIn("/reset", reply)

    def test_unknown_cost_keeps_reservation(self):
        self.queue = [FakeProc([], 1, "boom")]
        eng = self.engine()
        eng.ask("a", self.session)
        self.assertAlmostEqual(eng.spent_today(), 0.5)

    def test_errors_are_short_and_never_leak(self):
        cases = {
            "API Error: 429 rate_limit_error": "Limite de requisições",
            "Your credit balance is too low": "Sem créditos",
            "401 authentication_error invalid x-api-key": "Chave da API recusada",
            f"weird {FAKE_KEY} " + "x" * 2000: "Não consegui responder",
        }
        for raw, expected in cases.items():
            self.queue = [FakeProc([result(text=raw, cost=0, is_error=True)], 1)]
            with self.assertLogs("AlfredClaude", "ERROR") as logs:
                reply = self.engine().ask("a", self.session)
            self.assertIn(expected, reply)
            self.assertLess(len(reply), 250)
            self.assertNotIn(FAKE_KEY, reply + "".join(logs.output))

    def test_reply_is_redacted(self):
        self.queue = [FakeProc([result(text=f"key={FAKE_KEY}")])]
        self.assertEqual(self.engine().ask("a", self.session), "key=[REDACTED]")

    def test_missing_key_does_not_call_claude(self):
        reply = self.engine(ALFRED_ENV_FILE="/nonexistent").ask("a", self.session)
        self.assertIn("ANTHROPIC_API_KEY", reply)
        self.assertEqual(self.calls, [])

    def test_tool_calls_are_reported_as_progress(self):
        tool = {"type": "assistant", "message": {"content": [
            {"type": "tool_use", "name": "Bash", "input": {"command": "kaneo get ALF-1"}}]}}
        self.queue = [FakeProc([tool, result()])]
        seen = []
        self.engine().ask("a", self.session, on_event=seen.append)
        self.assertEqual(len(seen), 1)
        self.assertIn("kaneo get ALF-1", seen[0])


def load_script(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class TelegramMarkdownTest(unittest.TestCase):
    def test_edit_is_resent_without_markdown(self):
        bridge = load_script("tg_bridge", "alfred-telegram-bridge.py")
        api = bridge.TelegramAPI("t")
        payloads = []

        def request(method, data=None, params=None):
            payloads.append((method, dict(data)))
            return None if "parse_mode" in data else {"message_id": 1}

        api.request = request
        api.edit_or_send(1, 5, "a_b *c")
        self.assertEqual([m for m, _ in payloads], ["editMessageText"] * 2)
        self.assertNotIn("parse_mode", payloads[1][1])

    def test_bridge_asks_claude_engine(self):
        bridge = load_script("tg_bridge2", "alfred-telegram-bridge.py")
        daemon = bridge.TelegramBridgeDaemon.__new__(bridge.TelegramBridgeDaemon)
        daemon.allowed_chat_id = 7
        daemon.session_file = "/tmp/x"
        daemon.tg = MagicMock()
        daemon.engine = MagicMock()
        daemon.engine.ask.return_value = "ok"
        daemon.process_message(7, "oi")
        daemon.engine.ask.assert_called_once()
        self.assertEqual(daemon.tg.edit_or_send.call_args[0][2], "ok")


class SlackRunnerTest(unittest.IsolatedAsyncioTestCase):
    async def test_runner_uses_engine_with_slack_format(self):
        try:
            slack = load_script("slack_bridge", "alfred-slack-bridge.py")
        except ImportError as exc:
            self.skipTest(str(exc))
        with tempfile.TemporaryDirectory() as tmp:
            fake = MagicMock()

            def ask(prompt, session_file, extra_system="", on_event=None):
                on_event("progresso")
                return "resposta"

            fake.ask.side_effect = ask
            runner = slack.ClaudeRunner(fake, sessions_dir=tmp, lock_file=os.path.join(tmp, "l"))
            events = []

            async def emit(msg):
                events.append(msg)

            self.assertEqual(await runner.run_prompt("slack-x", "oi", on_event=emit), "resposta")
            self.assertEqual(events, ["progresso"])
            self.assertTrue(fake.ask.call_args[0][1].endswith("slack-x.claude.id"))
            self.assertIn("mrkdwn", fake.ask.call_args[1]["extra_system"])


if __name__ == "__main__":
    unittest.main()
