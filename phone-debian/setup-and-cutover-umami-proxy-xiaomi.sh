#!/usr/bin/env bash
set -euo pipefail

# Migrates shared_umami (+ dedicated Postgres/Redis), Traefik v3.6, and cloudflared-scalarup
# to the Xiaomi server so https://rent.scalarup.com and https://analytics.scalarup.com run 24/7
# independently of the notebook. Keeps notebook Traefik running for *.localhost routes.

PROXY_DIR="/mnt/dados/projects/proxy"
SHARED_DIR="/mnt/dados/projects/shared-services"
RESCUE_DIR="/mnt/btrfs/afmpjr/phone-rescue"
DEST="/data/local/srv/edge"

echo "=== 1. Staging /data/local/srv/edge config, acme.json, certs and .env on Xiaomi ==="
ssh fleur-debian "mkdir -p '${DEST}/acme' '${DEST}/certs' '${DEST}/dynamic'"
scp /home/afmpjr/.local/share/traefik-acme/acme.json "fleur-debian:${DEST}/acme/acme.json"
scp "${PROXY_DIR}/certs/local.pem" "${PROXY_DIR}/certs/local-key.pem" "fleur-debian:${DEST}/certs/"
scp "${PROXY_DIR}/dynamic/tls.yml" "fleur-debian:${DEST}/dynamic/tls.yml"
ssh fleur-debian "chmod 600 '${DEST}/acme/acme.json' '${DEST}/certs/local-key.pem'"

{
  cat "${PROXY_DIR}/.env"
  echo ""
  grep -E '^(POSTGRES_MASTER_PASSWORD|UMAMI_DB_PASSWORD|UMAMI_APP_SECRET)=' "${SHARED_DIR}/.env"
} | ssh fleur-debian "cat > '${DEST}/.env' && chmod 600 '${DEST}/.env'"

ssh fleur-debian "cat > '${DEST}/docker-compose.yml'" <<'EOF'
name: edge-xiaomi
services:
  umami-postgres:
    image: postgres:15-alpine
    container_name: umami-postgres
    restart: unless-stopped
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: ${POSTGRES_MASTER_PASSWORD:?}
    volumes:
      - umami_pgdata:/var/lib/postgresql/data
    networks:
      edge_net:
        aliases:
          - umami_postgres
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 5s
      timeout: 5s
      retries: 5

  umami-redis:
    image: redis:7-alpine
    container_name: umami-redis
    restart: unless-stopped
    command: redis-server --save 60 1 --loglevel warning
    volumes:
      - umami_redisdata:/data
    networks:
      edge_net:
        aliases:
          - umami_redis
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 5s
      retries: 5

  umami:
    image: ghcr.io/umami-software/umami:postgresql-latest
    container_name: shared_umami
    restart: unless-stopped
    environment:
      DATABASE_URL: postgresql://umami_user:${UMAMI_DB_PASSWORD:?}@umami_postgres:5432/umami_db?connection_limit=5&pool_timeout=10
      REDIS_URL: redis://umami_redis:6379/3
      APP_SECRET: ${UMAMI_APP_SECRET:?}
      DISABLE_TELEMETRY: "1"
      COLLECT_API_ENDPOINT: /api/send
    ports:
      - "0.0.0.0:3000:3000"
    networks:
      - edge_net
      - gateway
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=gateway"
      - "traefik.http.routers.umami.rule=Host(`analytics.scalarup.com`)"
      - "traefik.http.routers.umami.entrypoints=websecure"
      - "traefik.http.routers.umami.tls=true"
      - "traefik.http.routers.umami.tls.certresolver=cloudflare"
      - "traefik.http.services.umami.loadbalancer.server.port=3000"
    depends_on:
      umami-postgres:
        condition: service_healthy
      umami-redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:3000/api/heartbeat || exit 1"]
      interval: 30s
      timeout: 5s
      start_period: 20s
      retries: 3

  traefik:
    image: traefik:v3.6
    container_name: traefik
    restart: unless-stopped
    command:
      - --providers.docker=true
      - --providers.docker.exposedbydefault=false
      - --providers.docker.network=gateway
      - --providers.file.directory=/etc/traefik/dynamic
      - --providers.file.watch=true
      - --entrypoints.web.address=:80
      - --entrypoints.websecure.address=:443
      - --entrypoints.web.http.redirections.entrypoint.to=websecure
      - --entrypoints.web.http.redirections.entrypoint.scheme=https
      - --entrypoints.websecure.transport.respondingtimeouts.readtimeout=600s
      - --entrypoints.websecure.transport.respondingtimeouts.writetimeout=600s
      - --entrypoints.websecure.transport.respondingtimeouts.idletimeout=600s
      - --certificatesresolvers.cloudflare.acme.email=juniormendonca@gmail.com
      - --certificatesresolvers.cloudflare.acme.storage=/etc/traefik/acme/acme.json
      - --certificatesresolvers.cloudflare.acme.dnschallenge=true
      - --certificatesresolvers.cloudflare.acme.dnschallenge.provider=cloudflare
      - --certificatesresolvers.cloudflare.acme.dnschallenge.disablepropagationcheck=true
      - --certificatesresolvers.cloudflare.acme.dnschallenge.delaybeforecheck=30
    environment:
      - CF_DNS_API_TOKEN=${CF_DNS_API_TOKEN:?}
    ports:
      - "0.0.0.0:80:80"
      - "0.0.0.0:443:443"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./dynamic:/etc/traefik/dynamic:ro
      - ./certs:/etc/traefik/certs:ro
      - ./acme:/etc/traefik/acme
    networks:
      - gateway

  cloudflared:
    image: cloudflare/cloudflared:latest
    container_name: cloudflared-scalarup
    user: "1000:1000"
    restart: unless-stopped
    command: tunnel run
    environment:
      - TUNNEL_TOKEN=${CF_TUNNEL_TOKEN:?}
    networks:
      - gateway
    depends_on:
      - traefik

networks:
  edge_net:
    driver: bridge
  gateway:
    external: true

volumes:
  umami_pgdata:
  umami_redisdata:
EOF

echo "=== 2. Stopping notebook shared_umami and snapshotting umami_db ==="
docker stop shared_umami
docker exec -u postgres shared_postgres pg_dumpall -U postgres --roles-only \
  | grep -E '^(CREATE|ALTER) ROLE (umami_user|postgres)\b' > "${RESCUE_DIR}/umami_roles.sql"
docker exec -u postgres shared_postgres pg_dump -U postgres -d umami_db > "${RESCUE_DIR}/umami_db.sql"

docker exec -u postgres shared_postgres psql -d umami_db -tAc "
  SELECT 'website=' || count(*) FROM website
  UNION ALL SELECT 'website_event=' || count(*) FROM website_event
  UNION ALL SELECT 'session=' || count(*) FROM session;
" > "${RESCUE_DIR}/umami-nb-counts.txt"
cat "${RESCUE_DIR}/umami-nb-counts.txt"

echo "=== 3. Restoring umami_db on Xiaomi and starting umami + traefik + cloudflared ==="
ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/edge
docker compose --env-file .env -f docker-compose.yml up -d umami-postgres
for _ in $(seq 1 30); do
  if docker exec umami-postgres pg_isready -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
REMOTE

scp "${RESCUE_DIR}/umami_roles.sql" "${RESCUE_DIR}/umami_db.sql" "fleur-debian:${DEST}/"

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/edge
docker exec -i umami-postgres psql -U postgres -d postgres -X -q < "${PWD}/umami_roles.sql" || true
docker exec umami-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS umami_db;"
docker exec umami-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE umami_db OWNER umami_user;"
docker exec -i umami-postgres psql -U postgres -d umami_db -v ON_ERROR_STOP=1 -X -q < "${PWD}/umami_db.sql" >/dev/null
rm -f "${PWD}/umami_roles.sql" "${PWD}/umami_db.sql"

docker compose --env-file .env -f docker-compose.yml up -d

for _ in $(seq 1 45); do
  st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' shared_umami 2>/dev/null || echo starting)"
  if [ "$st" = "healthy" ]; then
    break
  fi
  sleep 2
done

echo "Waiting for cloudflared tunnel connector registration..."
for _ in $(seq 1 30); do
  if docker logs cloudflared-scalarup 2>&1 | grep -q "Registered tunnel connection"; then
    break
  fi
  sleep 2
done
docker logs --tail 15 cloudflared-scalarup
docker ps --filter "name=umami|traefik|cloudflared" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
REMOTE

echo "=== 4. Stopping notebook cloudflared-scalarup (100% traffic now direct on Xiaomi) ==="
docker stop cloudflared-scalarup

echo "XIAOMI_UMAMI_CLOUDFLARED_OK"
