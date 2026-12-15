#!/usr/bin/env python3
"""Verify real interactive SSH login MOTD and Starship prompt on fleur-debian."""

import os
import pty
import re
import select
import signal
import time

ansi_re = re.compile(r"\x1b\[[0-9;]*[A-Za-z]|\x1b\][^\x07]*\x07")

master, slave = pty.openpty()
pid = os.fork()
if pid == 0:
    os.setsid()
    os.dup2(slave, 0)
    os.dup2(slave, 1)
    os.dup2(slave, 2)
    os.close(master)
    os.close(slave)
    env = dict(os.environ, TERM="xterm-256color")
    os.execvpe("ssh", ["ssh", "-tt", "fleur-debian"], env)

os.close(slave)
buf = b""
sent_exit = False
deadline = time.time() + 10.0

while time.time() < deadline:
    r, _, _ = select.select([master], [], [], 0.3)
    if r:
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        plain = ansi_re.sub("", buf.decode("utf-8", errors="replace"))
        if not sent_exit and "xiaomi in ~" in plain:
            os.write(master, b"exit\n")
            sent_exit = True
    elif sent_exit:
        break

if not sent_exit:
    os.kill(pid, signal.SIGTERM)

os.close(master)
os.waitpid(pid, 0)

text = buf.decode("utf-8", errors="replace")
print(text)

motd_count = text.count("XIAOMI SERVER (fleur)")
warranty_count = text.count("ABSOLUTELY NO WARRANTY")
last_login_ext = text.count("Last login:")
assert sent_exit, "Timed out waiting for xiaomi shell prompt"
assert motd_count == 1, f"Expected MOTD once, got {motd_count}"
assert warranty_count == 0, f"Unexpected Debian warranty text ({warranty_count}x)"
assert last_login_ext == 0, f"Unexpected external Last login line ({last_login_ext}x)"
assert "Login" in text, "Expected integrated Login row inside MOTD card"
assert "xiaomi" in text, "Expected 'xiaomi' in prompt"

box_widths = set()
for raw_line in text.splitlines():
    clean = ansi_re.sub("", raw_line).rstrip("\r")
    stripped = clean.lstrip(" ")
    if stripped and stripped[0] in ("╭", "│", "├", "╰"):
        box_widths.add(len(clean))
assert len(box_widths) == 1, f"Inconsistent box line widths: {sorted(box_widths)}"
print(f"VERIFY_XIAOMI_MOTD_OK width={next(iter(box_widths))}")
