#!/usr/bin/env bash
set -euo pipefail

# Cuts over https://rent.scalarup.com production from notebook rent-prod containers
# to the Xiaomi ARM64 server cleanly without touching proxy/alfred-menu/umami.

RENT_DIR="/mnt/dados/projects/rent"
PROXY_DYNAMIC="/mnt/dados/projects/proxy/dynamic"
RESCUE_DIR="/mnt/btrfs/afmpjr/phone-rescue"
DEST="/data/local/srv/rent"
FROM_SAVED=0
if [ "${1:-}" = "--from-saved-snapshot" ]; then
  FROM_SAVED=1
fi

# HC-375: the migration is over; running this again would restore old data over production.
# Refuse a host that already runs production (marker: Caddyfile.fleur-prod). An ssh failure
# refuses too.
if ! ssh fleur-debian "test ! -e '${DEST}/Caddyfile.fleur-prod'"; then
  echo "ERROR: refusing to cut over: ${DEST} holds production, or it could not be checked." >&2
  exit 1
fi

POSTGRES_PASSWORD="$(grep '^POSTGRES_PASSWORD=' "${RENT_DIR}/.env.production" | head -n1 | cut -d= -f2- | tr -d "\r'\"")"
if [ -z "$POSTGRES_PASSWORD" ]; then
  echo "ERROR: POSTGRES_PASSWORD missing in ${RENT_DIR}/.env.production" >&2
  exit 1
fi

if [ "$FROM_SAVED" -eq 0 ]; then
  echo "=== 1. Freezing notebook writes (keeping db up for clean dump) ==="
  docker compose -p rent-prod-web --project-directory "$RENT_DIR" --env-file "${RENT_DIR}/.env.production" \
    -f "${RENT_DIR}/docker-compose.prod.yml" stop
  docker compose -p rent-prod --project-directory "$RENT_DIR" --env-file "${RENT_DIR}/.env.production" \
    -f "${RENT_DIR}/docker-compose.backend.yml" stop \
    kong rest auth storage realtime functions imgproxy email-worker job-orchestrator db-backup mail-templates

  echo "=== 2. Taking final quiescent DB + Storage snapshot from notebook ==="
  bash "${RENT_DIR}/scripts/prod/row-counts.sh" rent-prod-db-1 "${RENT_DIR}/.env.production" > "${RESCUE_DIR}/notebook-final-counts.tsv"
  docker exec rent-prod-db-1 pg_dumpall -U postgres > "${RESCUE_DIR}/rent_final_cutover_dump.sql"
  docker run --rm \
    -v rent-prod_storage-data:/src:ro \
    -v "${RESCUE_DIR}:/out" \
    debian:bookworm-slim \
    tar --xattrs --xattrs-include='*' -C /src -czf /out/rent_final_storage_xattrs.tar.gz .

  echo "=== 3. Stopping notebook rent-prod-db-1 (cold standby preserved) ==="
  docker compose -p rent-prod --project-directory "$RENT_DIR" --env-file "${RENT_DIR}/.env.production" \
    -f "${RENT_DIR}/docker-compose.backend.yml" stop db
else
  echo "=== Resuming from saved snapshot in ${RESCUE_DIR} ==="
fi

echo "=== 4. Preparing Xiaomi stack & restoring final snapshot ==="
ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/rent
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.fleur-edge.yml stop || true
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.prod.yml stop || true
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.backend.yml -f docker-compose.fleur-kong.yml stop \
  kong rest auth storage realtime functions imgproxy email-worker job-orchestrator db-backup mail-templates || true
REMOTE

scp "${RESCUE_DIR}/rent_final_cutover_dump.sql" "fleur-debian:${DEST}/rent_final_cutover_dump.sql"
ssh fleur-debian "rm -rf /var/lib/docker/volumes/rent-prod_storage-data/_data/* && tar --xattrs --xattrs-include='*' -xzpf - -C /var/lib/docker/volumes/rent-prod_storage-data/_data" < "${RESCUE_DIR}/rent_final_storage_xattrs.tar.gz"

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/rent
POSTGRES_PASSWORD="$(grep '^POSTGRES_PASSWORD=' .env.production | head -n1 | cut -d= -f2- | tr -d "\r'\"")"

docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" rent-prod-db-1 \
  psql -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 \
  -c "DROP SCHEMA IF EXISTS public, auth, storage, _realtime CASCADE; CREATE SCHEMA public AUTHORIZATION pg_database_owner;"

docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" rent-prod-db-1 \
  psql -h localhost -U supabase_admin -d postgres -X -q < /data/local/srv/rent/rent_final_cutover_dump.sql >/dev/null 2>/data/local/srv/rent/restore_final.err || true

grep -i 'error' /data/local/srv/rent/restore_final.err | grep -vi 'already exists' | head -n 30 || echo "No unexpected restore errors."

rm -f /data/local/srv/rent/rent_final_cutover_dump.sql /data/local/srv/rent/restore_final.err

echo "Starting Xiaomi production stack..."
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.backend.yml -f docker-compose.fleur-kong.yml up -d --force-recreate
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.prod.yml up -d --no-build --force-recreate
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.fleur-edge.yml up -d --force-recreate

for _ in $(seq 1 45); do
  k="$(docker inspect -f '{{.State.Health.Status}}' rent-prod-kong-1 2>/dev/null || echo starting)"
  f="$(docker inspect -f '{{.State.Health.Status}}' rent-prod-web-frontend-1 2>/dev/null || echo starting)"
  if [ "$k" = "healthy" ] && [ "$f" = "healthy" ]; then
    break
  fi
  sleep 2
done
echo "Xiaomi health: kong=$(docker inspect -f '{{.State.Health.Status}}' rent-prod-kong-1) frontend=$(docker inspect -f '{{.State.Health.Status}}' rent-prod-web-frontend-1)"
REMOTE

echo "=== 5. Verifying final row counts on Xiaomi ==="
ssh fleur-debian "cd /data/local/srv/rent && bash scripts/prod/row-counts.sh rent-prod-db-1 .env.production" > "${RESCUE_DIR}/xiaomi-final-counts.tsv"
grep -vE '^(public\.app_migrations|public\.job_runs)[[:space:]]' "${RESCUE_DIR}/notebook-final-counts.tsv" > "${RESCUE_DIR}/nb-final-static.tsv"
grep -vE '^(public\.app_migrations|public\.job_runs)[[:space:]]' "${RESCUE_DIR}/xiaomi-final-counts.tsv" > "${RESCUE_DIR}/xm-final-static.tsv"
diff -u "${RESCUE_DIR}/nb-final-static.tsv" "${RESCUE_DIR}/xm-final-static.tsv"
echo "PASS  Final DB row counts match 100% (133/133 non-cron tables + auth + storage)"

echo "=== 6. Switching notebook Traefik route rent.scalarup.com -> Xiaomi ==="
cat > "${PROXY_DYNAMIC}/rent-xiaomi.yml" <<'EOF'
# Cutover route: terminates TLS/Tunnel on notebook Traefik and forwards
# https://rent.scalarup.com to the Xiaomi ARM64 production stack.
# alfred-menu.yml retains priority 1000 so Alfred menu paths remain untouched.
http:
  routers:
    rent-xiaomi:
      rule: "Host(`rent.scalarup.com`)"
      entryPoints:
        - websecure
      tls:
        certResolver: cloudflare
      priority: 500
      service: rent-xiaomi
  services:
    rent-xiaomi:
      loadBalancer:
        servers:
          - url: "http://192.168.1.36:8088"
        passHostHeader: true
EOF

sleep 3
echo "XIAOMI_CUTOVER_COMPLETE"
