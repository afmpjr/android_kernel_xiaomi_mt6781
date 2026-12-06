#!/usr/bin/env bash
set -euo pipefail

# Verify all Xiaomi services are reachable by friendly HTTPS hostnames from the notebook.
# Does not print secrets.

CURL_TLS=()
if ! curl -sS -o /dev/null https://tasks.dev.localhost/api/health 2>/dev/null; then
  MKCERT_CA="$(mkcert -CAROOT)/rootCA.pem"
  echo "INFO: system curl does not trust mkcert root CA directly; testing with --cacert ${MKCERT_CA}"
  CURL_TLS=(--cacert "${MKCERT_CA}")
fi

check_code() {
  local name="$1"
  local url="$2"
  local expected="$3"
  shift 3
  local code
  code="$(curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' "$@" "$url")"
  echo "${name} | ${url} -> HTTP ${code} (expected ${expected})"
  if [[ "$code" != "$expected" ]]; then
    echo "FAIL: ${name} returned HTTP ${code}, expected ${expected}" >&2
    exit 1
  fi
}

check_code "rent (public Cloudflare)" "https://rent.scalarup.com/" "200"
check_code "kaneo (tasks)" "https://tasks.dev.localhost/api/health" "200"
check_code "wa-links healthz" "https://wa-links.dev.localhost/healthz" "200"
check_code "wa-links unauth" "https://wa-links.dev.localhost/" "401"

WA_TOKEN="$(ssh fleur-debian "sed -n 's/^WA_LINKS_WEB_AUTH_TOKEN=//p' /data/local/srv/wa-links/.env")"
if [[ -z "${WA_TOKEN}" ]]; then
  echo "FAIL: WA_LINKS_WEB_AUTH_TOKEN empty on Xiaomi" >&2
  exit 1
fi
check_code "wa-links auth (Bearer)" "https://wa-links.dev.localhost/" "200" -H "Authorization: Bearer ${WA_TOKEN}"
check_code "wa-links auth (Basic)" "https://wa-links.dev.localhost/" "200" -u "admin:${WA_TOKEN}"

check_code "wa-links collector" "https://wa-links-api.dev.localhost/healthz" "200"
check_code "evolution api" "https://evolution.dev.localhost/" "200"
check_code "umami heartbeat" "https://analytics.dev.localhost/api/heartbeat" "200"
check_code "alfred health" "https://alfred.dev.localhost/health" "200"
check_code "alfred menu" "https://rent.scalarup.com/7tot6lsi5arzup4zks7jhtf7/menu/" "200"

echo "ALL_XIAOMI_HOSTNAMES_OK"
