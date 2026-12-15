#!/usr/bin/env bash
set -euo pipefail

export HOME="/root"
export PATH="/root/.local/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PYTHONUNBUFFERED="1"

PID_DIR="/run/kaneo-dispatch"
mkdir -p "${PID_DIR}" /var/log /root/ai-memory/jobs

# Periodic FinOps quota collector + token-watch loop (every 15 min)
start_quota_loop() {
  local pidfile="${PID_DIR}/quota-token-loop.pid"
  if [ -f "${pidfile}" ]; then
    local old_pid
    old_pid="$(cat "${pidfile}" 2>/dev/null || true)"
    if [ -n "${old_pid}" ] && kill -0 "${old_pid}" 2>/dev/null; then
      echo "quota-token-loop already running (PID ${old_pid})"
      return 0
    fi
  fi

  setsid /bin/bash -c '
    export HOME=/root PATH=/root/.local/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin PYTHONUNBUFFERED=1
    while true; do
      /usr/bin/python3 /root/projects/scripts/finops_quota_collector.py >/var/log/finops-quota-collector.log 2>&1 || true
      /usr/bin/python3 /root/projects/scripts/token-watch >/var/log/token-watch.log 2>&1 || true
      sleep 900
    done
  ' </dev/null >>/var/log/quota-token-loop.log 2>&1 &
  local new_pid=$!
  echo "${new_pid}" > "${pidfile}"
  echo "quota-token-loop started (PID ${new_pid})"
}

start_dispatcher() {
  local pidfile="${PID_DIR}/kaneo-dispatch.pid"
  if [ -f "${pidfile}" ]; then
    local old_pid
    old_pid="$(cat "${pidfile}" 2>/dev/null || true)"
    if [ -n "${old_pid}" ] && kill -0 "${old_pid}" 2>/dev/null; then
      echo "kaneo-dispatch already running (PID ${old_pid})"
      return 0
    fi
  fi

  cd /root/projects/scripts
  setsid /usr/bin/python3 /root/projects/scripts/kaneo-dispatch --watch --interval 60 </dev/null >>/var/log/kaneo-dispatch.log 2>&1 &
  local new_pid=$!
  echo "${new_pid}" > "${pidfile}"
  echo "kaneo-dispatch started (PID ${new_pid})"
}

start_quota_loop
start_dispatcher
