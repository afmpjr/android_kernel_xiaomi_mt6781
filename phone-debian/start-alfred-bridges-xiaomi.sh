#!/usr/bin/env bash
set -euo pipefail

export HOME="/root"
export PATH="/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PYTHONUNBUFFERED="1"

PID_DIR="/run/alfred-bridges"
mkdir -p "${PID_DIR}" /var/log

start_one() {
  local name="$1"
  local pybin="$2"
  local script="$3"
  local pidfile="${PID_DIR}/${name}.pid"
  local logfile="/var/log/${name}.log"

  if [ -f "${pidfile}" ]; then
    local old_pid
    old_pid="$(cat "${pidfile}" 2>/dev/null || true)"
    if [ -n "${old_pid}" ] && kill -0 "${old_pid}" 2>/dev/null; then
      echo "${name} already running (PID ${old_pid})"
      return 0
    fi
  fi

  cd /root
  setsid "${pybin}" "${script}" </dev/null >>"${logfile}" 2>&1 &
  local new_pid=$!
  echo "${new_pid}" > "${pidfile}"
  echo "${name} started (PID ${new_pid})"
}

start_one "alfred-telegram-bridge" "/usr/bin/python3" "/data/local/srv/alfred/scripts/alfred-telegram-bridge.py"
start_one "alfred-slack-bridge" "/data/local/srv/alfred/.venv/bin/python" "/data/local/srv/alfred/scripts/alfred-slack-bridge.py"
