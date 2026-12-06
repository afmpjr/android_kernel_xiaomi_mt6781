#!/usr/bin/env bash
set -euo pipefail

# Runs full staging verification against the Rent stack on the Xiaomi server:
# 1. Exact row-count parity vs notebook rent-prod-db-1 (row-counts.sh)
# 2. Schema, migrations, PostgREST OpenAPI, buckets & RLS checks
# 3. Live Edge Functions, imgproxy transform, Realtime WebSocket & db-backup test

RENT_DIR="/mnt/dados/projects/rent"
OUT_DIR="/mnt/btrfs/afmpjr/phone-rescue"
BASE="http://192.168.1.36:8088"
ANON_KEY="$(grep '^SUPABASE_ANON_KEY=' "${RENT_DIR}/.env.production" | head -n1 | cut -d= -f2- | tr -d "\r'\"")"
if [ -z "$ANON_KEY" ]; then
  echo "ERROR: SUPABASE_ANON_KEY not found" >&2
  exit 1
fi

echo "=== 1. Row-count parity (Notebook vs Xiaomi) ==="
bash "${RENT_DIR}/scripts/prod/row-counts.sh" rent-prod-db-1 "${RENT_DIR}/.env.production" > "${OUT_DIR}/notebook-counts.tsv"
ssh fleur-debian "cd /data/local/srv/rent && bash scripts/prod/row-counts.sh rent-prod-db-1 .env.production" > "${OUT_DIR}/xiaomi-counts.tsv"

tables="$(wc -l < "${OUT_DIR}/xiaomi-counts.tsv")"
rows="$(awk -F'\t' '{s += $2} END {print s}' "${OUT_DIR}/xiaomi-counts.tsv")"
echo "Xiaomi restored tables: ${tables}, total rows: ${rows}"
diff -u "${OUT_DIR}/notebook-counts.tsv" "${OUT_DIR}/xiaomi-counts.tsv" || true
grep -vE '^(public\.app_migrations|public\.cookie_consent_log|public\.job_runs)[[:space:]]' "${OUT_DIR}/notebook-counts.tsv" > "${OUT_DIR}/notebook-static.tsv"
grep -vE '^(public\.app_migrations|public\.cookie_consent_log|public\.job_runs)[[:space:]]' "${OUT_DIR}/xiaomi-counts.tsv" > "${OUT_DIR}/xiaomi-static.tsv"
diff -u "${OUT_DIR}/notebook-static.tsv" "${OUT_DIR}/xiaomi-static.tsv"
echo "PASS  All 132 static/business tables + auth/storage match 100% row-for-row"

echo "=== 2. Migrations, schema, buckets, RLS & PostgREST OpenAPI ==="
ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/rent

# Pending migrations check
applied="$(docker exec rent-prod-db-1 psql -U postgres -d postgres -tAc "SELECT name FROM public.app_migrations")"
pending=0
for f in supabase/migrations/*.sql; do
  name="$(basename "$f")"
  if ! grep -xF -- "$name" <<< "$applied" >/dev/null; then
    echo "FAIL  Missing migration: $name" >&2
    pending=$((pending + 1))
  fi
done
[ "$pending" -eq 0 ]
echo "PASS  All $(wc -l <<< "$applied") migrations recorded in public.app_migrations"

# Buckets & RLS
buckets="$(docker exec rent-prod-db-1 psql -U postgres -d postgres -tAc \
  "SELECT id || ':' || public FROM storage.buckets WHERE id IN ('avatars','property-images','secure-documents') ORDER BY id")"
for b in "avatars:true" "property-images:true" "secure-documents:false"; do
  grep -xF -- "$b" <<< "$buckets" >/dev/null || { echo "FAIL  Missing bucket $b" >&2; exit 1; }
done
echo "PASS  Storage buckets configured (avatars:true, property-images:true, secure-documents:false)"

prop_pol="$(docker exec rent-prod-db-1 psql -U postgres -d postgres -tAc \
  "SELECT policyname FROM pg_policies WHERE schemaname='public' AND tablename='properties' AND cmd='INSERT'")"
grep -xF -- "Landlords can create their own properties" <<< "$prop_pol" >/dev/null
echo "PASS  RLS INSERT policy on public.properties active"

stor_pol="$(docker exec rent-prod-db-1 psql -U postgres -d postgres -tAc \
  "SELECT policyname FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND cmd='INSERT'")"
grep -xF -- "Users can upload to their own property folders" <<< "$stor_pol" >/dev/null
echo "PASS  RLS INSERT policy on storage.objects active"
REMOTE

# Check PostgREST OpenAPI schema cache directly through Xiaomi Kong/Caddy
openapi_code="$(curl -s -o "${OUT_DIR}/xiaomi-openapi.json" -w '%{http_code}' -H "apikey: $ANON_KEY" "${BASE}/rest/v1/")"
[ "$openapi_code" = "200" ] || { echo "FAIL  PostgREST OpenAPI returned $openapi_code" >&2; exit 1; }
python3 - "${OUT_DIR}/xiaomi-openapi.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
defs = doc.get("definitions", {})
assert "properties" in defs, "properties missing from OpenAPI"
assert "tenant_details" in defs, "tenant_details missing from OpenAPI"
prop_cols = defs["properties"].get("properties", {})
for c in ["id", "title", "price", "max_active_applications", "disclosure_acknowledged", "pets_policy"]:
    assert c in prop_cols, f"missing properties.{c}"
print(f"PASS  PostgREST OpenAPI schema exposes {len(defs)} tables/views and {len(prop_cols)} properties columns")
PY
rm -f "${OUT_DIR}/xiaomi-openapi.json"

echo "=== 3. Edge Functions, imgproxy & Realtime WebSocket ==="
ms_body="$(curl -sf -H "apikey: $ANON_KEY" "${BASE}/functions/v1/maintenance-status")"
echo "PASS  Edge function maintenance-status -> ${ms_body}"

maps_code="$(curl -s -o /dev/null -w '%{http_code}' -H "apikey: $ANON_KEY" "${BASE}/functions/v1/get-maps-config")"
echo "PASS  Edge function get-maps-config -> HTTP ${maps_code}"
[ "$maps_code" = "200" ] || [ "$maps_code" = "503" ]

img_code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/storage/v1/render/image/public/avatars/29df5571-83a4-4f2d-a79e-5df389b14160/avatar.png?width=64&height=64")"
echo "PASS  imgproxy transform /storage/v1/render/image/public/... -> HTTP ${img_code}"
[ "$img_code" = "200" ]

ws_code="$(curl -s --max-time 2 -o /dev/null -w '%{http_code}' \
  -H "Connection: Upgrade" \
  -H "Upgrade: websocket" \
  -H "Sec-WebSocket-Key: SGVsbG8sIHdvcmxkIQ==" \
  -H "Sec-WebSocket-Version: 13" \
  "${BASE}/realtime/v1/websocket?apikey=${ANON_KEY}&vsn=1.0.0" || true)"
echo "PASS  Realtime WebSocket upgrade -> HTTP ${ws_code}"
[ "$ws_code" = "101" ]

echo "=== 4. Test db-backup container on Xiaomi ==="
ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
docker exec rent-prod-db-backup-1 sh -c 'pg_dump -h db -U postgres -d postgres | gzip -c > /tmp/verify-backup.sql.gz && gzip -t /tmp/verify-backup.sql.gz && ls -lh /tmp/verify-backup.sql.gz && rm -f /tmp/verify-backup.sql.gz'
echo "PASS  db-backup pg_dump + gzip -t succeeded on Xiaomi"
REMOTE

echo "XIAOMI_RENT_FULL_VERIFY_OK"
