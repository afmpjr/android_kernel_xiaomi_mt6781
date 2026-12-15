#!/usr/bin/env python3
"""Send one Telegram notice per boot of the fleur server (HC-361).

Runs inside the Debian root, detached by start-fleur-server.sh. It waits for the
services to settle, then reports their state through the Alfred bot. The token
and chat id are read from the bridge configuration and are never logged or put
on a command line.
"""

import fcntl
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from zoneinfo import ZoneInfo

env = os.environ.get
CONFIG_FILE = env("FLEUR_BOOT_NOTIFY_CONFIG", "/root/.config/alfred/telegram.env")
STATE_FILE = env("FLEUR_BOOT_NOTIFY_STATE", "/var/lib/fleur-boot-notify/boot_id")
LOCK_FILE = env("FLEUR_BOOT_NOTIFY_LOCK", "/run/fleur-boot-notify.lock")
SSHD_PID_FILE = "/run/sshd.pid"
SETTLE_SEC = int(env("FLEUR_BOOT_NOTIFY_SETTLE_SEC", "300"))
POLL_SEC = int(env("FLEUR_BOOT_NOTIFY_POLL_SEC", "10"))
SEND_DEADLINE_SEC = int(env("FLEUR_BOOT_NOTIFY_SEND_DEADLINE_SEC", "3600"))
MAX_LISTED = 15
# Zone of whoever reads the notice; the system clock stays as it is.
MESSAGE_TZ = env("FLEUR_BOOT_NOTIFY_TZ", "Europe/Dublin")


def log(text):
    print(time.strftime("%Y-%m-%dT%H:%M:%S%z"), "[fleur-boot-notify]", text, flush=True)


def read_file(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def sshd_alive():
    pid = read_file(SSHD_PID_FILE)
    return pid.isdigit() and "/usr/sbin/sshd" in read_file(f"/proc/{pid}/cmdline")


def docker(*args):
    return subprocess.run(
        ["docker", *args], capture_output=True, text=True, timeout=60, check=True
    ).stdout


def container_report(inspected):
    """Return (running, expected, problems) for containers meant to stay up."""
    running, expected, problems = 0, 0, []
    for item in inspected:
        # One-shot jobs (migrations, init) have no restart policy.
        if item["HostConfig"]["RestartPolicy"]["Name"] in ("", "no"):
            continue
        expected += 1
        name = item["Name"].lstrip("/")
        state = item["State"]
        health = (state.get("Health") or {}).get("Status")
        if state["Status"] != "running":
            problems.append(f"{name} ({state['Status']})")
            continue
        running += 1
        if health not in (None, "", "healthy"):
            problems.append(f"{name} ({health})")
    return running, expected, sorted(problems)


def containers():
    """Return the container report, or None when Docker does not answer."""
    try:
        ids = docker("ps", "-aq").split()
        return container_report(json.loads(docker("inspect", *ids)) if ids else [])
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def all_well(sshd, report):
    return bool(sshd and report and report[1] and not report[2])


def wait_for_services():
    deadline = time.monotonic() + SETTLE_SEC
    while True:
        sshd, report = sshd_alive(), containers()
        if all_well(sshd, report) or time.monotonic() >= deadline:
            return sshd, report
        time.sleep(POLL_SEC)


def build_message(sshd, report, boot_epoch, boot_rc):
    ok = all_well(sshd, report) and boot_rc == 0
    booted = datetime.fromtimestamp(boot_epoch, ZoneInfo(MESSAGE_TZ))
    lines = [
        "✅ Xiaomi fleur iniciado" if ok else "⚠️ Xiaomi fleur iniciado com problemas",
        f"Boot: {booted:%d/%m/%Y %H:%M (%Z)}",
        "sshd: " + ("ativo" if sshd else "FORA DO AR"),
    ]
    if report is None:
        lines.append("Containers: Docker não respondeu")
    else:
        running, expected, problems = report
        lines.append(f"Containers: {running}/{expected} rodando")
        if problems:
            lines.append("Não saudáveis:")
            lines += [f"• {problem}" for problem in problems[:MAX_LISTED]]
            if len(problems) > MAX_LISTED:
                lines.append(f"• e mais {len(problems) - MAX_LISTED}")
    if boot_rc:
        lines.append(f"Script de boot saiu com erro {boot_rc} (/data/adb/fleur-boot.log)")
    return "\n".join(lines)


def load_credentials():
    config = {}
    for line in read_file(CONFIG_FILE).splitlines():
        key, sep, value = line.strip().partition("=")
        if sep and not key.startswith("#"):
            config[key.strip()] = value.strip().strip('"').strip("'")
    return config.get("TELEGRAM_BOT_TOKEN"), config.get("ALLOWED_CHAT_ID")


def send_once(token, chat_id, text):
    request = urllib.request.Request(
        f"https://api.telegram.org/bot{token}/sendMessage",
        data=json.dumps({"chat_id": chat_id, "text": text}).encode(),
        headers={"Content-Type": "application/json"},
    )
    # Log only the error type: messages and URLs may carry the token.
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return bool(json.load(response).get("ok"))
    except urllib.error.HTTPError as error:
        log(f"send failed: HTTP {error.code}")
    except Exception as error:  # network, DNS, TLS, bad response
        log(f"send failed: {type(error).__name__}")
    return False


def send_with_retry(token, chat_id, text):
    deadline = time.monotonic() + SEND_DEADLINE_SEC
    delay = 10
    while not send_once(token, chat_id, text):
        if time.monotonic() + delay >= deadline:
            return False
        time.sleep(delay)
        delay = min(delay * 2, 300)
    return True


def main(argv):
    boot_id = env("FLEUR_BOOT_ID") or read_file("/proc/sys/kernel/random/boot_id")
    boot_epoch = int(env("FLEUR_BOOT_EPOCH") or time.time() - time.monotonic())
    boot_rc = int(env("FLEUR_BOOT_RC") or 0)

    if "--dry-run" in argv:
        print(build_message(sshd_alive(), containers(), boot_epoch, boot_rc))
        return 0
    if not boot_id:
        log("no boot_id, nothing sent")
        return 1

    with open(LOCK_FILE, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        if read_file(STATE_FILE) == boot_id:
            log("already notified for this boot")
            return 0
        token, chat_id = load_credentials()
        if not token or not chat_id:
            log(f"missing Telegram settings in {CONFIG_FILE}")
            return 1
        text = build_message(*wait_for_services(), boot_epoch, boot_rc)
        if not send_with_retry(token, chat_id, text):
            log("giving up, notice not delivered")
            return 1
        os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
        with open(STATE_FILE, "w", encoding="utf-8") as handle:
            handle.write(boot_id + "\n")
        log("notice delivered: " + " | ".join(text.splitlines()))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
