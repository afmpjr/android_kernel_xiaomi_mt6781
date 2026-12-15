#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"

echo "=== 1. Syncing Telegram & Slack bridge credentials to Xiaomi ==="
rsync -a /home/afmpjr/.config/alfred/telegram.env /home/afmpjr/.config/alfred/slack.env "${SSH_HOST}:/root/.config/alfred/"
ssh "${SSH_HOST}" 'chown -R 0:0 /root/.config/alfred && chmod 700 /root/.config/alfred && chmod 600 /root/.config/alfred/telegram.env /root/.config/alfred/slack.env'

echo "=== 2. Installing bridge scripts and /usr/local/sbin/start-alfred-bridges.sh on Xiaomi ==="
BRIDGE_FILES=(alfred-telegram-bridge.py alfred-slack-bridge.py alfred_claude_engine.py approval_core.py alfred_policy.py alfred_tools.py)
for f in "${BRIDGE_FILES[@]}"; do
  scp -q "${DIR}/${f}" "${SSH_HOST}:/data/local/srv/alfred/scripts/${f}"
done
scp -q "${DIR}/start-alfred-bridges-xiaomi.sh" "${SSH_HOST}:/usr/local/sbin/start-alfred-bridges.sh"
ssh "${SSH_HOST}" 'cd /data/local/srv/alfred/scripts && chown 0:0 *.py /usr/local/sbin/start-alfred-bridges.sh && chmod 0755 *.py /usr/local/sbin/start-alfred-bridges.sh'

echo "=== 3. Stopping any older bridge instance and launching clean ==="
ssh "${SSH_HOST}" 'for f in /run/alfred-bridges/*.pid; do
  [ -f "$f" ] || continue
  p=$(cat "$f" 2>/dev/null || true)
  if [ -n "$p" ]; then kill "$p" 2>/dev/null || true; fi
done
rm -f /run/alfred-bridges/*.pid
/usr/local/sbin/start-alfred-bridges.sh
sleep 3
for f in /run/alfred-bridges/*.pid; do
  p=$(cat "$f")
  echo "$f -> PID=$p ($(tr "\\0" " " < /proc/$p/cmdline))"
done
tail -n 10 /var/log/alfred-telegram-bridge.log /var/log/alfred-slack-bridge.log'

echo "INSTALL_ALFRED_BRIDGES_XIAOMI_OK"
