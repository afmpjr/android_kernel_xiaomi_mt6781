#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"

scp -q "${DIR}/xiaomi-update-watch.sh" "${SSH_HOST}:/usr/local/sbin/xiaomi-update-watch.sh"
ssh "${SSH_HOST}" 'chown 0:0 /usr/local/sbin/xiaomi-update-watch.sh && chmod 0755 /usr/local/sbin/xiaomi-update-watch.sh'

ssh "${SSH_HOST}" 'if [ -f /run/xiaomi-update-watch.pid ]; then
  p=$(cat /run/xiaomi-update-watch.pid 2>/dev/null || true)
  [ -n "$p" ] && kill "$p" 2>/dev/null || true
fi
rm -f /run/xiaomi-update-watch.pid
setsid /usr/local/sbin/xiaomi-update-watch.sh --daemon </dev/null >/var/log/xiaomi-update-watch.log 2>&1 &
sleep 2
p=$(cat /run/xiaomi-update-watch.pid 2>/dev/null || true)
echo "UPDATE_WATCH_PID=${p}"
[ -n "$p" ] && kill -0 "$p"'

echo "=== Dry-run update check output ==="
ssh "${SSH_HOST}" '/usr/local/sbin/xiaomi-update-watch.sh --dry-run'
echo "INSTALL_XIAOMI_UPDATE_WATCH_OK"
