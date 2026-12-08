#!/usr/bin/env bash
set -euo pipefail

# Restores the rent-prod database dump and storage snapshot onto Xiaomi fleur.
# Reads POSTGRES_PASSWORD only on the remote host without echoing any secrets.

DEST="/data/local/srv/rent"

# HC-373: DEST is also the production directory. Refuse to touch a host that already runs
# production (marker: Caddyfile.fleur-prod). An ssh failure refuses too.
if ! ssh fleur-debian "test ! -e '${DEST}/Caddyfile.fleur-prod'"; then
  echo "ERROR: refusing to restore staging: ${DEST} holds production, or it could not be checked." >&2
  exit 1
fi

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/rent

POSTGRES_PASSWORD="$(grep '^POSTGRES_PASSWORD=' .env.production | head -n1 | cut -d= -f2- | tr -d "\r'\"")"
if [ -z "$POSTGRES_PASSWORD" ]; then
  echo "ERROR: POSTGRES_PASSWORD not found in .env.production" >&2
  exit 1
fi

echo "Waiting for rent-prod-db-1..."
for _ in $(seq 1 30); do
  if docker exec rent-prod-db-1 pg_isready -h localhost -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "Dropping pre-seeded auth/storage schemas so dump tables match exactly..."
docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" rent-prod-db-1 \
  psql -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -c "DROP SCHEMA IF EXISTS auth CASCADE; DROP SCHEMA IF EXISTS storage CASCADE;"

echo "Restoring rent_staging_dump.sql as supabase_admin..."
docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" rent-prod-db-1 \
  psql -h localhost -U supabase_admin -d postgres -X -q < /data/local/srv/rent/rent_staging_dump.sql >/dev/null 2>/data/local/srv/rent/restore.err || true

echo "Checking restore errors (excluding already exists / role already exists)..."
grep -i 'error' /data/local/srv/rent/restore.err | grep -vi 'already exists' | head -n 30 || echo "No unexpected errors."

echo "Checking restored row counts..."
docker exec rent-prod-db-1 psql -h localhost -U postgres -d postgres -tAc "
  SELECT 'public.app_migrations=' || count(*) FROM public.app_migrations
  UNION ALL SELECT 'public.pricing_plans=' || count(*) FROM public.pricing_plans
  UNION ALL SELECT 'public.properties=' || count(*) FROM public.properties
  UNION ALL SELECT 'auth.users=' || count(*) FROM auth.users
  UNION ALL SELECT 'auth.schema_migrations=' || count(*) FROM auth.schema_migrations
  UNION ALL SELECT 'storage.buckets=' || count(*) FROM storage.buckets
  UNION ALL SELECT 'storage.objects=' || count(*) FROM storage.objects
  UNION ALL SELECT 'storage.migrations=' || count(*) FROM storage.migrations;
"

echo "Populating rent-prod_storage-data Docker volume..."
docker volume create rent-prod_storage-data >/dev/null
docker run --rm \
  -v /data/local/srv/rent/rent_storage_snapshot:/src:ro \
  -v rent-prod_storage-data:/dst \
  alpine:3.20 \
  sh -c "rm -rf /dst/* && cp -a /src/stub /dst/ && ls -la /dst/stub"
REMOTE
