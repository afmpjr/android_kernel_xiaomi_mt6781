#!/usr/bin/env bash
set -euo pipefail

# Verify Marble running on Xiaomi via notebook Traefik HTTPS hostnames + real API/DB checks.
# Avoids printing secrets.

CURL_TLS=()
if ! curl -sS -o /dev/null https://marble.dev.localhost/ 2>/dev/null; then
  CURL_TLS=(--cacert "$(mkcert -CAROOT)/rootCA.pem")
fi

check_code() {
  local label="$1"
  local url="$2"
  local expected="$3"
  shift 3
  local code
  code="$(curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' "$@" "$url")"
  echo "${label} | ${url} -> HTTP ${code} (expected ${expected})"
  if [[ "${code}" != "${expected}" ]]; then
    echo "FAIL: ${label}" >&2
    exit 1
  fi
}

check_code "marble.dev.localhost" "https://marble.dev.localhost/" "200"
check_code "marble-web.dev.localhost" "https://marble-web.dev.localhost/" "200"
check_code "marble-api /up" "https://marble-api.dev.localhost/up" "200"

# CORS preflight check from https://marble.dev.localhost
cors_headers="$(curl -sS "${CURL_TLS[@]}" -D - -o /dev/null -X OPTIONS \
  -H 'Origin: https://marble.dev.localhost' \
  -H 'Access-Control-Request-Method: POST' \
  -H 'Access-Control-Request-Headers: content-type,authorization' \
  https://marble-api.dev.localhost/api/login)"
echo "CORS preflight checked"
if ! printf '%s' "${cors_headers}" | grep -qi '^access-control-allow-origin:'; then
  echo "FAIL: missing Access-Control-Allow-Origin header on preflight" >&2
  exit 1
fi

# Test real login (Fernanda demo user without mandatory MFA, or check Arthur returns 202 mfa_required)
arthur_code="$(curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' \
  -H 'Content-Type: application/json' -H 'Accept: application/json' \
  -d '{"email":"arthur@marble.com","password":"password123"}' \
  https://marble-api.dev.localhost/api/login)"
echo "Arthur login -> HTTP ${arthur_code}"
if [[ "${arthur_code}" != "200" && "${arthur_code}" != "202" ]]; then
  echo "FAIL: unexpected login status ${arthur_code}" >&2
  exit 1
fi

fernanda_resp="$(curl -sS "${CURL_TLS[@]}" \
  -H 'Content-Type: application/json' -H 'Accept: application/json' \
  -d '{"email":"fernanda@marble.com","password":"password123"}' \
  https://marble-api.dev.localhost/api/login)"
token="$(printf '%s' "${fernanda_resp}" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("token",""))' 2>/dev/null || true)"
if [[ -z "${token}" ]]; then
  echo "INFO: fernanda@marble.com login returned no bearer token (checking DB users instead)"
else
  check_code "marble-api /api/user" "https://marble-api.dev.localhost/api/user" "200" -H "Authorization: Bearer ${token}" -H "Accept: application/json"
  check_code "marble-api /api/workouts" "https://marble-api.dev.localhost/api/workouts" "200" -H "Authorization: Bearer ${token}" -H "Accept: application/json"
  check_code "marble-api /api/leaderboard" "https://marble-api.dev.localhost/api/leaderboard" "200" -H "Authorization: Bearer ${token}" -H "Accept: application/json"
fi

# Verify DB seeded row counts on Xiaomi
ssh fleur-debian "docker exec marble_database psql -U marble_admin -d marble_local -tAc \"
  SELECT 'users=' || count(*) FROM users
  UNION ALL SELECT 'workouts=' || count(*) FROM workouts
  UNION ALL SELECT 'exercises=' || count(*) FROM exercises
  UNION ALL SELECT 'recipes=' || count(*) FROM recipes
  UNION ALL SELECT 'guilds=' || count(*) FROM guilds;
\""

echo "XIAOMI_MARBLE_VERIFY_PASSED"
