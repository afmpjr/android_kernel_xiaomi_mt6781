#!/usr/bin/env bash
set -euo pipefail

# Verify freelm-gateway*, shared_freellmapi, and shared_monitor on Xiaomi + notebook loopback & Traefik.

CURL_TLS=()
if ! curl -sS -o /dev/null https://freellmapi.dev.localhost/api/ping 2>/dev/null; then
  CURL_TLS=(--cacert "$(mkcert -CAROOT)/rootCA.pem")
fi

c4000="$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:4000/health)"
c4001="$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:4001/health)"
cfapi="$(curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' https://freellmapi.dev.localhost/api/ping)"

echo "freelm-gateway (:4000 via tunnel) -> HTTP ${c4000}"
echo "freelm-gateway-private (:4001 via tunnel) -> HTTP ${c4001}"
echo "freellmapi.dev.localhost -> HTTP ${cfapi}"

[[ "${c4000}" == "200" && "${c4001}" == "200" && "${cfapi}" == "200" ]]

ssh fleur-debian "ls -la /data/local/srv/ai-gateways/monitor/monitor-status && head -n 20 /data/local/srv/ai-gateways/monitor/monitor-status/heartbeat"
echo "VERIFY_AI_GATEWAYS_OK"
