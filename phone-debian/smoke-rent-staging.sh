#!/usr/bin/env bash
set -euo pipefail

# Runs smoke checks against the rent staging deployment on Xiaomi fleur (http://192.168.1.36:8088).
# Reads SUPABASE_ANON_KEY from /mnt/dados/projects/rent/.env.production without printing it.

BASE="http://192.168.1.36:8088"
ANON_KEY="$(grep '^SUPABASE_ANON_KEY=' /mnt/dados/projects/rent/.env.production | head -n1 | cut -d= -f2- | tr -d "\r'\"")"
if [ -z "$ANON_KEY" ]; then
  echo "ERROR: SUPABASE_ANON_KEY missing" >&2
  exit 1
fi

echo "1. Checking container health on fleur..."
ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
for _ in $(seq 1 30); do
  status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' rent-prod-kong-1 2>/dev/null || echo missing)"
  if [ "$status" = "healthy" ]; then
    break
  fi
  sleep 2
done
echo "kong health: $(docker inspect -f '{{.State.Health.Status}}' rent-prod-kong-1)"
docker ps --format "table {{.Names}}\t{{.Status}}"
REMOTE

check_code() {
  local label="$1" url="$2" expected="$3" header="${4:-}"
  local code
  if [ -n "$header" ]; then
    code="$(curl -s -o /dev/null -w '%{http_code}' -H "$header" "$url")"
  else
    code="$(curl -s -o /dev/null -w '%{http_code}' "$url")"
  fi
  echo "[$code == $expected] $label"
  [ "$code" = "$expected" ]
}

echo "2. Checking HTTP routes and headers against $BASE..."
check_code "SPA root /" "$BASE/" 200
check_code "SPA /properties" "$BASE/properties" 200

headers="$(curl -sI "$BASE/")"
for h in "content-security-policy:" "x-frame-options:" "x-content-type-options:" "referrer-policy:"; do
  echo "$headers" | grep -qi "^$h" || { echo "Missing security header: $h" >&2; exit 1; }
done
echo "[OK] Security headers present"

check_code "Auth health with apikey" "$BASE/auth/v1/health" 200 "apikey: $ANON_KEY"
check_code "Rest without apikey rejected" "$BASE/rest/v1/pricing_plans" 401
check_code "Rest pricing_plans with apikey" "$BASE/rest/v1/pricing_plans?select=id" 200 "apikey: $ANON_KEY"

plans_count="$(curl -s -H "apikey: $ANON_KEY" "$BASE/rest/v1/pricing_plans?select=id" | wc -c)"
echo "[OK] pricing_plans payload bytes: $plans_count"

echo "3. Checking public storage object without apikey..."
pub_obj="$(ssh fleur-debian "docker exec rent-prod-db-1 psql -U postgres -d postgres -tAc \"SELECT bucket_id || '/' || name FROM storage.objects WHERE bucket_id IN ('property-images','avatars') LIMIT 1;\"" | tr -d '\r\n')"
if [ -n "$pub_obj" ]; then
  check_code "Public storage object $pub_obj" "$BASE/storage/v1/object/public/$pub_obj" 200
else
  echo "[SKIP] No public storage object found"
fi

echo "SMOKE_TEST_PASSED"
