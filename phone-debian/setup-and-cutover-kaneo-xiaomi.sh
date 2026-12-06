#!/usr/bin/env bash
set -euo pipefail

# Migrates Kaneo (container + kaneo PostgreSQL database + dedicated Redis) to Xiaomi,
# keeps notebook shared_postgres running without host port 54320 (for Umami/timers/HC-323),
# sets up a systemd user SSH tunnel binding 127.0.0.1:54320 & 127.0.0.1:5173 cleanly,
# and routes https://tasks.dev.localhost via notebook Traefik -> Xiaomi.

KANEO_SRC="/mnt/dados/projects/kaneo"
SHARED_DIR="/mnt/dados/projects/shared-services"
PROXY_DYNAMIC="/mnt/dados/projects/proxy/dynamic"
RESCUE_DIR="/mnt/btrfs/afmpjr/phone-rescue"
DEST="/data/local/srv/kaneo"
UNIT_DIR="/home/afmpjr/.config/systemd/user"

echo "=== 1. Staging ${DEST}/.env and docker-compose.yml on Xiaomi ==="
ssh fleur-debian "mkdir -p '${DEST}'"
{
  cat "${KANEO_SRC}/.env"
  echo ""
  grep -E '^POSTGRES_MASTER_PASSWORD=' "${SHARED_DIR}/.env"
} | ssh fleur-debian "cat > '${DEST}/.env' && chmod 600 '${DEST}/.env'"

ssh fleur-debian "cat > '${DEST}/docker-compose.yml'" <<'EOF'
name: kaneo-xiaomi
services:
  postgres:
    image: postgres:15-alpine
    container_name: kaneo-postgres
    restart: unless-stopped
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: ${POSTGRES_MASTER_PASSWORD:?}
    ports:
      - "127.0.0.1:54320:5432"
    volumes:
      - kaneo_pgdata:/var/lib/postgresql/data
    networks:
      kaneo_net:
        aliases:
          - postgres
          - shared_postgres
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 5s
      timeout: 5s
      retries: 5

  redis:
    image: redis:7-alpine
    container_name: kaneo-redis
    restart: unless-stopped
    command: redis-server --save 60 1 --loglevel warning
    volumes:
      - kaneo_redisdata:/data
    networks:
      kaneo_net:
        aliases:
          - redis
          - shared_redis
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 5s
      retries: 5

  kaneo:
    image: ghcr.io/usekaneo/kaneo:${KANEO_IMAGE_TAG:-latest}
    container_name: kaneo
    restart: unless-stopped
    env_file:
      - .env
    environment:
      NODE_ENV: production
      PORT: "5173"
      KANEO_CLIENT_URL: ${KANEO_CLIENT_URL:-https://tasks.dev.localhost}
      DATABASE_URL: postgresql://${POSTGRES_USER}:${POSTGRES_PASSWORD}@shared_postgres:5432/${POSTGRES_DB:-kaneo}
      REDIS_URL: ${REDIS_URL:-redis://shared_redis:6379/3}
      AUTH_SECRET: ${AUTH_SECRET:?}
      ADMIN_EMAIL: ${ADMIN_EMAIL:-juniormendonca@gmail.com}
    ports:
      - "0.0.0.0:5173:5173"
    networks:
      - kaneo_net
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD", "wget", "-Y", "off", "--quiet", "--spider", "http://127.0.0.1:5173/api/health"]
      interval: 30s
      timeout: 5s
      start_period: 45s
      retries: 3

networks:
  kaneo_net:
    driver: bridge

volumes:
  kaneo_pgdata:
  kaneo_redisdata:
EOF

echo "=== 2. Pausing kaneo-dispatch + stopping notebook kaneo container ==="
systemctl --user stop kaneo-dispatch.service || true
docker stop kaneo

echo "=== 3. Taking quiescent kaneo DB snapshot & baseline counts ==="
docker exec -u postgres shared_postgres pg_dumpall -U postgres --roles-only \
  | grep -E '^(CREATE|ALTER) ROLE (kaneo_user|kaneo_cli|kaneo_gate_admin|postgres)\b|^GRANT .*(kaneo_user|kaneo_cli|kaneo_gate_admin)' > "${RESCUE_DIR}/kaneo_roles.sql"
docker exec -u postgres shared_postgres pg_dump -U postgres -d kaneo > "${RESCUE_DIR}/kaneo_db.sql"

docker exec -u postgres shared_postgres psql -U postgres -d kaneo -tAc "
  SELECT 'task=' || count(*) FROM task
  UNION ALL SELECT 'project=' || count(*) FROM project
  UNION ALL SELECT 'activity=' || count(*) FROM activity
  UNION ALL SELECT 'label=' || count(*) FROM label
  UNION ALL SELECT 'user=' || count(*) FROM \"user\";
" > "${RESCUE_DIR}/kaneo-nb-counts.txt"
cat "${RESCUE_DIR}/kaneo-nb-counts.txt"

echo "=== 4. Restoring kaneo DB and starting Kaneo stack on Xiaomi ==="
ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/kaneo
docker compose --env-file .env -f docker-compose.yml up -d postgres
for _ in $(seq 1 30); do
  if docker exec kaneo-postgres pg_isready -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
REMOTE

scp "${RESCUE_DIR}/kaneo_roles.sql" "${RESCUE_DIR}/kaneo_db.sql" "fleur-debian:${DEST}/"

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/kaneo
docker exec -i kaneo-postgres psql -U postgres -d postgres -X -q < "${PWD}/kaneo_roles.sql" || true
docker exec kaneo-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS kaneo;"
docker exec kaneo-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE kaneo OWNER kaneo_user;"
docker exec -i kaneo-postgres psql -U postgres -d kaneo -v ON_ERROR_STOP=1 -X -q < "${PWD}/kaneo_db.sql" >/dev/null
rm -f "${PWD}/kaneo_roles.sql" "${PWD}/kaneo_db.sql"

docker compose --env-file .env -f docker-compose.yml up -d
for _ in $(seq 1 45); do
  st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' kaneo 2>/dev/null || echo starting)"
  if [ "$st" = "healthy" ]; then
    break
  fi
  sleep 2
done
docker ps --filter "name=kaneo" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
REMOTE

echo "=== 5. Freeing 127.0.0.1:54320 on notebook shared_postgres and starting SSH tunnel ==="
docker compose --project-directory "${SHARED_DIR}" --env-file "${SHARED_DIR}/.env" \
  -f "${SHARED_DIR}/docker-compose.yml" -f "${SHARED_DIR}/docker-compose.xiaomi-ports.yml" \
  up -d --no-deps postgres

cat > "${UNIT_DIR}/xiaomi-kaneo-tunnel.service" <<'EOF'
[Unit]
Description=SSH loopback tunnel for Xiaomi Kaneo (:5173) and Postgres (:54320)
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/ssh -F /home/afmpjr/.ssh/config -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -L 127.0.0.1:54320:127.0.0.1:54320 -L 127.0.0.1:5173:127.0.0.1:5173 fleur-debian
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now xiaomi-kaneo-tunnel.service

for _ in $(seq 1 20); do
  if curl -sf http://127.0.0.1:5173/api/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "=== 6. Adding Traefik route https://tasks.dev.localhost -> Xiaomi ==="
cat > "${PROXY_DYNAMIC}/kaneo-xiaomi.yml" <<'EOF'
http:
  routers:
    kaneo-xiaomi:
      rule: "Host(`tasks.dev.localhost`)"
      entryPoints:
        - web
        - websecure
      tls: {}
      middlewares:
        - local-only@file
      priority: 500
      service: kaneo-xiaomi
  services:
    kaneo-xiaomi:
      loadBalancer:
        servers:
          - url: "http://192.168.1.36:5173"
        passHostHeader: true
EOF

echo "=== 7. Resuming kaneo-dispatch.service ==="
systemctl --user start kaneo-dispatch.service

echo "XIAOMI_KANEO_CUTOVER_OK"
