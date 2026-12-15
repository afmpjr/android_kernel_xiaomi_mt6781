#!/usr/bin/env bash
set -euo pipefail

# Migrates evolution_db (postgres), redis, alfred_evolution_api, wa-links, and wa-links-web
# from the notebook to the Xiaomi server without disrupting notebook shared_postgres (kaneo/umami).

DEST="/data/local/srv/wa-links"
RESCUE_DIR="/mnt/btrfs/afmpjr/phone-rescue"
FROM_SAVED=0
if [ "${1:-}" = "--from-saved" ]; then
  FROM_SAVED=1
fi

if [ "$FROM_SAVED" -eq 0 ]; then
  echo "=== 1. Stopping notebook wa-links and evolution-api cleanly (keeping shared_postgres for kaneo/umami) ==="
  docker stop \
    wa-links-wa-links-web-1 \
    wa-links-wa-links-1 \
    wa-links-fetcher-wa-links-fetcher-1 \
    wa-links-media-wa-links-media-1 \
    wa-links-transcript-wa-links-transcript-extractor-1 \
    alfred_evolution_api

  echo "=== 2. Snapshotting evolution_db and wa-links SQLite/data from notebook ==="
  docker exec -u postgres shared_postgres pg_dumpall -U postgres --roles-only \
    | grep -E '^(CREATE|ALTER) ROLE (evolution_user|wa_links_ro|postgres)\b' > "${RESCUE_DIR}/evolution_roles.sql"
  docker exec -u postgres shared_postgres pg_dump -U postgres -d evolution_db > "${RESCUE_DIR}/evolution_db.sql"

  docker exec -u postgres shared_postgres psql -U postgres -d evolution_db -tAc "
    SELECT 'pg.Instance=' || count(*) FROM \"Instance\"
    UNION ALL SELECT 'pg.Message=' || count(*) FROM \"Message\"
    UNION ALL SELECT 'pg.Chat=' || count(*) FROM \"Chat\";
  " > "${RESCUE_DIR}/walinks-nb-pg-counts.txt"

  python3 - <<'PY' > "${RESCUE_DIR}/walinks-nb-sqlite-counts.txt"
import sqlite3
def dump_counts(prefix, path):
    c = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    tables = [r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '%_fts%' ORDER BY 1")]
    for t in tables:
        n = c.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0]
        print(f"{prefix}.{t}={n}")
dump_counts("main", "/mnt/btrfs/afmpjr/wa-links/wa-links.sqlite3")
dump_counts("knowledge", "/mnt/btrfs/afmpjr/wa-links-knowledge/knowledge.sqlite3")
PY
  cat "${RESCUE_DIR}/walinks-nb-pg-counts.txt" "${RESCUE_DIR}/walinks-nb-sqlite-counts.txt"

  echo "=== 3. Streaming wa-links SQLite, media, knowledge and backups to Xiaomi ==="
  tar -C /mnt/btrfs/afmpjr -czf - wa-links wa-links-web wa-links-knowledge wa-links-backups \
    | ssh fleur-debian "tar -xzpf - -C '${DEST}/data' && chown -R 1000:1000 '${DEST}/data'"

  echo "=== 4. Starting Xiaomi wa-links-postgres and restoring evolution_db ==="
  ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/wa-links
docker compose --env-file .env -f docker-compose.yml up -d postgres
for _ in $(seq 1 30); do
  if docker exec wa-links-postgres pg_isready -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
REMOTE

  scp "${RESCUE_DIR}/evolution_roles.sql" "${RESCUE_DIR}/evolution_db.sql" "fleur-debian:${DEST}/"
else
  echo "=== Resuming from files already transferred to Xiaomi ${DEST} ==="
fi

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/wa-links
docker exec -i wa-links-postgres psql -U postgres -d postgres -X -q < "${PWD}/evolution_roles.sql" || true
docker exec wa-links-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS evolution_db;"
docker exec wa-links-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE evolution_db OWNER evolution_user;"
docker exec -i wa-links-postgres psql -U postgres -d evolution_db -v ON_ERROR_STOP=1 -X -q < "${PWD}/evolution_db.sql" >/dev/null
rm -f "${PWD}/evolution_roles.sql" "${PWD}/evolution_db.sql"

echo "=== 5. Starting redis, alfred_evolution_api, wa-links and wa-links-web on Xiaomi ==="
docker compose --env-file .env -f docker-compose.yml up -d

for _ in $(seq 1 45); do
  w1="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' wa-links-wa-links-1 2>/dev/null || echo starting)"
  w2="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' wa-links-wa-links-web-1 2>/dev/null || echo starting)"
  if [ "$w1" = "healthy" ] && [ "$w2" = "healthy" ]; then
    break
  fi
  sleep 2
done
docker ps --filter "name=wa-links|alfred_evolution_api" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
REMOTE

echo "XIAOMI_WALINKS_CUTOVER_OK"
