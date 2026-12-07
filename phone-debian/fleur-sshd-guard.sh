#!/bin/bash
# Keeps the Debian sshd listener alive. Runs inside the Debian mount namespace
# and never touches dockerd/containerd.
#   --once    start sshd if it is down; exit non-zero if it cannot be started
#   --daemon  repeat the check every FLEUR_SSHD_GUARD_INTERVAL seconds
set -u
umask 022

INTERVAL="${FLEUR_SSHD_GUARD_INTERVAL:-30}"
SSHD_LOG=/var/log/sshd.log
SSHD_PID=/run/sshd.pid
GUARD_LOCK=/run/fleur-sshd-guard.lock

log() { printf '%s [fleur-sshd-guard] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

sshd_alive() {
  local pid
  pid="$(cat "$SSHD_PID" 2>/dev/null)" || return 1
  [ -n "$pid" ] && grep -qa "/usr/sbin/sshd" "/proc/$pid/cmdline" 2>/dev/null
}

ensure_sshd() {
  sshd_alive && return 0
  # sshd refuses to start unless this directory is root-owned and not group/world-writable.
  mkdir -p /run/sshd && chown root:root /run/sshd && chmod 0755 /run/sshd
  /usr/sbin/sshd -f /etc/ssh/sshd_config -E "$SSHD_LOG" </dev/null 9>&-
  local rc=$?
  # The daemonised sshd returns 0 even if it dies afterwards, so check the listener.
  sleep 2 9>&-
  if [ "$rc" -eq 0 ] && sshd_alive; then
    log "sshd started"
    return 0
  fi
  log "ERROR: sshd failed to start (rc=$rc): $(tail -n 1 "$SSHD_LOG" 2>/dev/null)"
  return 1
}

case "${1:---once}" in
  --once)
    ensure_sshd
    ;;
  --daemon)
    exec 9>"$GUARD_LOCK"
    flock -n 9 || exit 0
    failing=0
    while true; do
      # Log a persistent failure once rather than on every cycle.
      if out="$(ensure_sshd)"; then
        failing=0
        [ -n "$out" ] && printf '%s\n' "$out"
      elif [ "$failing" -eq 0 ]; then
        failing=1
        printf '%s\n' "$out"
      fi
      sleep "$INTERVAL" 9>&-
    done
    ;;
  *)
    echo "usage: $0 [--once|--daemon]" >&2
    exit 2
    ;;
esac
