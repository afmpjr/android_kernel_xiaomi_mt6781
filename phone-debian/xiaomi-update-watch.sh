#!/usr/bin/env bash
set -euo pipefail

# Deterministic weekly update checker for Xiaomi server (zero auto-install, zero reboot).
# Checks Debian APT upgrades/security patches, Claude Code latest vs local,
# and Docker/AGY versions; sends a concise Telegram notice only when pending
# updates exist (deduped for 7 days unless the pending set changes).

STATE_DIR="/var/lib/xiaomi-update-watch"
STATE_FILE="${STATE_DIR}/last.state"
LOG_FILE="/var/log/xiaomi-update-watch.log"
PID_FILE="/run/xiaomi-update-watch.pid"
ENV_FILE="/data/local/srv/ai-gateways/monitor/.env"
TG_CURL="/data/local/srv/ai-gateways/monitor/monitor-scripts/telegram-curl.sh"
INTERVAL_SEC="${UPDATE_CHECK_INTERVAL_SEC:-86400}"     # check once/day
NOTIFY_TTL_SEC="${UPDATE_NOTIFY_TTL_SEC:-604800}"      # re-notify every 7 days

mkdir -p "${STATE_DIR}"

log() {
  printf '%s [xiaomi-update-watch] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"${LOG_FILE}" 2>/dev/null || true
}

send_telegram() {
  local text="$1"
  [ -f "${ENV_FILE}" ] || { log "missing ${ENV_FILE}"; return 1; }
  [ -x "${TG_CURL}" ] || { log "missing ${TG_CURL}"; return 1; }
  # shellcheck disable=SC1090
  . "${ENV_FILE}"
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] || { log "missing telegram creds"; return 1; }
  TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN}" "${TG_CURL}" -fsS -o /dev/null \
    -X POST "https://api.telegram.org/bot__TG_TOKEN__/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "parse_mode=Markdown" \
    --data-urlencode "text=${text}"
}

run_check() {
  local mode="${1:-daemon}"
  apt-get update -qq >/dev/null 2>&1 || true

  local sim_out total_upg sec_upg sec_pkgs
  sim_out="$(apt-get -s upgrade 2>/dev/null || true)"
  total_upg="$(printf '%s\n' "${sim_out}" | grep -c '^Inst ' || true)"
  sec_upg="$(printf '%s\n' "${sim_out}" | grep '^Inst ' | grep -c 'Debian-Security' || true)"
  sec_pkgs="$(printf '%s\n' "${sim_out}" | awk '/^Inst / && /Debian-Security/ {print $2}' | head -n 8 | tr '\n' ' ' | sed 's/ $//')"

  local claude_cur claude_latest agy_cur docker_ver
  claude_cur="$(/root/.local/bin/claude --version 2>/dev/null | awk '{print $1}' || echo '?')"
  claude_latest="$(curl -fsS --max-time 6 https://registry.npmjs.org/@anthropic-ai/claude-code/latest 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -n 1 || true)"
  [ -n "${claude_latest}" ] || claude_latest="?"
  agy_cur="$(/root/.local/bin/agy --version 2>/dev/null | head -n 1 || echo '?')"
  docker_ver="$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"

  local claude_need=0
  if [ "${claude_latest}" != "?" ] && [ "${claude_cur}" != "?" ] && [ "${claude_cur}" != "${claude_latest}" ]; then
    claude_need=1
  fi

  local fp="apt:${total_upg}:${sec_upg}:${sec_pkgs}|claude:${claude_cur}->${claude_latest}|agy:${agy_cur}|docker:${docker_ver}"
  local now_epoch last_fp="" last_epoch=0
  now_epoch="$(date -u +%s)"
  if [ -f "${STATE_FILE}" ]; then
    last_fp="$(sed -n 's/^FP=//p' "${STATE_FILE}" | head -n 1 || true)"
    last_epoch="$(sed -n 's/^EPOCH=//p' "${STATE_FILE}" | head -n 1 || echo 0)"
  fi
  [ -n "${last_epoch}" ] || last_epoch=0

  local has_updates=0
  if [ "${total_upg}" -gt 0 ] || [ "${claude_need}" -eq 1 ]; then
    has_updates=1
  fi

  local msg
  msg="📱 *Xiaomi Server — Relatório de Atualizações*
• *Debian APT:* \`${total_upg}\` pacote(s) pendente(s) (\`${sec_upg}\` de segurança)"
  if [ -n "${sec_pkgs}" ]; then
    msg="${msg}
  └ Segurança: \`${sec_pkgs}\`"
  fi
  if [ "${claude_need}" -eq 1 ]; then
    msg="${msg}
• *Claude Code:* \`${claude_cur}\` → nova \`${claude_latest}\`"
  else
    msg="${msg}
• *Claude Code:* \`${claude_cur}\` (atual)"
  fi
  msg="${msg}
• *AGY:* \`${agy_cur}\` · *Docker:* \`${docker_ver}\`
• *Ação:* nenhuma automática. Para aplicar Debian: \`ssh fleur-debian \"apt-get update && apt-get upgrade\"\`"

  if [ "${mode}" = "--dry-run" ]; then
    printf '%s\n' "${msg}"
    return 0
  fi

  local should_send=0
  if [ "${mode}" = "--notify-now" ]; then
    should_send=1
  elif [ "${has_updates}" -eq 1 ]; then
    if [ "${fp}" != "${last_fp}" ] || [ $((now_epoch - last_epoch)) -ge "${NOTIFY_TTL_SEC}" ]; then
      should_send=1
    fi
  fi

  if [ "${should_send}" -eq 1 ]; then
    if send_telegram "${msg}"; then
      printf 'EPOCH=%s\nFP=%s\n' "${now_epoch}" "${fp}" > "${STATE_FILE}"
      log "sent Telegram update report (apt=${total_upg}, sec=${sec_upg}, claude=${claude_cur}->${claude_latest})"
    else
      log "failed to send Telegram update report"
      return 1
    fi
  else
    log "no notification needed (has_updates=${has_updates}, apt=${total_upg}, sec=${sec_upg})"
  fi
}

case "${1:-}" in
  --dry-run|--notify-now|--once)
    run_check "${1:-}"
    ;;
  --daemon|"")
    if [ -f "${PID_FILE}" ]; then
      old="$(cat "${PID_FILE}" 2>/dev/null || true)"
      if [ -n "${old}" ] && [ "${old}" != "$$" ] && kill -0 "${old}" 2>/dev/null; then
        echo "xiaomi-update-watch already running (PID ${old})"
        exit 0
      fi
    fi
    echo "$$" > "${PID_FILE}"
    while true; do
      run_check "daemon" || true
      sleep "${INTERVAL_SEC}"
    done
    ;;
  *)
    echo "Usage: $0 [--dry-run|--notify-now|--once|--daemon]" >&2
    exit 2
    ;;
esac
