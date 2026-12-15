#!/usr/bin/env bash
set -euo pipefail

# Syncs the wa-links repo, builds the ARM64 image (target final), pulls Postgres/Redis/Evolution
# ARM64 images, and stages .env + docker-compose.yml on the Xiaomi server (zero notebook downtime).

SRC="/mnt/dados/projects/wa-links"
ALFRED_INFRA="/home/afmpjr/Work/alfred/infra"
DEST="/data/local/srv/wa-links"

echo "1. Preparing directories and syncing wa-links repo -> Xiaomi ${DEST}/repo..."
ssh fleur-debian "mkdir -p '${DEST}/repo' '${DEST}/data/wa-links' '${DEST}/data/wa-links-web' '${DEST}/data/wa-links-knowledge' '${DEST}/data/wa-links-backups' '${DEST}/evolution_instances'"
tar -C "${SRC}" \
  --exclude='.git' \
  --exclude='.venv' \
  --exclude='__pycache__' \
  --exclude='.pytest_cache' \
  --exclude='.ruff_cache' \
  --exclude='.env*' \
  -czf - . | ssh fleur-debian "tar -xzf - -C '${DEST}/repo' && chmod -R go-w '${DEST}/repo'"

echo "2. Merging wa-links/.env + alfred/infra/.env into Xiaomi ${DEST}/.env (secrets protected)..."
{
  cat "${SRC}/.env"
  echo ""
  echo "# --- Xiaomi Host Path & Network Overrides ---"
  echo "WA_LINKS_DATA_DIR=${DEST}/data/wa-links"
  echo "WA_LINKS_DB_PATH="
  echo "WA_LINKS_BACKUP_DIR=${DEST}/data/wa-links-backups"
  echo "WA_LINKS_WEB_STATE_DIR=${DEST}/data/wa-links-web"
  echo "WA_LINKS_KNOWLEDGE_DIR=${DEST}/data/wa-links-knowledge"
  echo "WA_LINKS_UID=1000"
  echo "WA_LINKS_GID=1000"
  echo "WA_LINKS_PUBLISH_HOST=0.0.0.0"
  echo "WA_LINKS_WEB_PUBLISH_HOST=0.0.0.0"
  echo "WA_LINKS_WEB_ALLOWED_HOSTS=127.0.0.1:8100,localhost:8100,192.168.1.36:8100"
  echo "WA_LINKS_EVOLUTION_BASE_URL=http://evolution-api:8080"
  echo ""
  echo "# --- Evolution API & Dedicated Postgres Secrets ---"
  grep -E '^(AUTHENTICATION_API_KEY|POSTGRES_MASTER_PASSWORD|EVOLUTION_DB_PASSWORD)=' "${ALFRED_INFRA}/.env"
  echo "EVOLUTION_SERVER_URL=http://192.168.1.36:8089"
} | ssh fleur-debian "cat > '${DEST}/.env' && chmod 600 '${DEST}/.env'"

echo "3. Writing ${DEST}/docker-compose.yml on Xiaomi..."
ssh fleur-debian "cat > '${DEST}/docker-compose.yml'" <<'EOF'
name: wa-links-xiaomi
services:
  postgres:
    image: postgres:15-alpine
    container_name: wa-links-postgres
    restart: unless-stopped
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: ${POSTGRES_MASTER_PASSWORD:?}
    volumes:
      - pgdata:/var/lib/postgresql/data
    networks:
      walinks_net:
        aliases:
          - postgres
          - shared_postgres
          - db
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 5s
      timeout: 5s
      retries: 5

  redis:
    image: redis:7-alpine
    container_name: wa-links-redis
    restart: unless-stopped
    command: redis-server --save 60 1 --loglevel warning
    volumes:
      - redisdata:/data
    networks:
      walinks_net:
        aliases:
          - redis
          - shared_redis
          - cache
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 5s
      retries: 5

  evolution-api:
    image: evoapicloud/evolution-api:latest
    container_name: alfred_evolution_api
    restart: unless-stopped
    ports:
      - "0.0.0.0:8089:8080"
    environment:
      SERVER_URL: ${EVOLUTION_SERVER_URL:-http://192.168.1.36:8089}
      AUTHENTICATION_API_KEY: ${AUTHENTICATION_API_KEY:?}
      DATABASE_PROVIDER: postgresql
      DATABASE_CONNECTION_URI: postgresql://evolution_user:${EVOLUTION_DB_PASSWORD:?}@shared_postgres:5432/evolution_db?schema=public
      DATABASE_SAVE_DATA_INSTANCE: "true"
      DATABASE_SAVE_DATA_NEW_MESSAGE: "true"
      DATABASE_SAVE_MESSAGE_UPDATE: "true"
      DATABASE_SAVE_DATA_CONTACTS: "true"
      DATABASE_SAVE_DATA_CHATS: "true"
      CACHE_REDIS_ENABLED: "true"
      CACHE_REDIS_URI: redis://shared_redis:6379/6
      CACHE_REDIS_PREFIX_KEY: evolution
    volumes:
      - ./evolution_instances:/evolution/instances
    networks:
      walinks_net:
        aliases:
          - evolution-api
          - alfred_evolution_api
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy

  wa-links:
    image: wa-links:y8-5d93ea4
    container_name: wa-links-wa-links-1
    restart: unless-stopped
    env_file:
      - .env
    environment:
      WA_LINKS_DATA_DIR: /data/local/srv/wa-links/data/wa-links
    user: "1000:1000"
    volumes:
      - type: bind
        source: /data/local/srv/wa-links/data/wa-links
        target: /data/local/srv/wa-links/data/wa-links
    ports:
      - "0.0.0.0:8099:8099"
    networks:
      - walinks_net
    depends_on:
      postgres:
        condition: service_healthy
      evolution-api:
        condition: service_started
    healthcheck:
      test:
        - CMD-SHELL
        - >-
          python -c "import os,urllib.request;
          urllib.request.urlopen('http://127.0.0.1:' +
          os.environ.get('WA_LINKS_PORT', '8099') + '/healthz', timeout=3)"
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s

  wa-links-web:
    image: wa-links:y8-5d93ea4
    container_name: wa-links-wa-links-web-1
    restart: unless-stopped
    command: ["python", "-m", "wa_links.web"]
    environment:
      WA_LINKS_DATA_DIR: /data/local/srv/wa-links/data/wa-links
      WA_LINKS_WEB_HOST: 0.0.0.0
      WA_LINKS_WEB_PORT: "8100"
      WA_LINKS_WEB_ALLOWED_HOSTS: 127.0.0.1:8100,localhost:8100,192.168.1.36:8100,wa-links.dev.localhost
      WA_LINKS_WEB_STATE_DIR: /data/local/srv/wa-links/data/wa-links-web
      WA_LINKS_WEB_KNOWLEDGE_DIR: /data/local/srv/wa-links/data/wa-links-knowledge
      WA_LINKS_TRANSCRIPT_MAX_TEXT_CHARS: "200000"
      WA_LINKS_WEB_WRITE_ENABLED: "true"
      WA_LINKS_WEB_AUTH_TOKEN: ${WA_LINKS_WEB_AUTH_TOKEN:?}
      WA_LINKS_WEB_PUBLISH_HOST: 0.0.0.0
    user: "1000:1000"
    read_only: true
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    tmpfs:
      - /tmp
    networks:
      - web_noegress
    volumes:
      - type: bind
        source: /data/local/srv/wa-links/data/wa-links
        target: /data/local/srv/wa-links/data/wa-links
        read_only: true
      - type: bind
        source: /data/local/srv/wa-links/data/wa-links-web
        target: /data/local/srv/wa-links/data/wa-links-web
      - type: bind
        source: /data/local/srv/wa-links/data/wa-links-knowledge
        target: /data/local/srv/wa-links/data/wa-links-knowledge
        read_only: true
    ports:
      - "0.0.0.0:8100:8100"
    healthcheck:
      test:
        - CMD-SHELL
        - >-
          python -c "import os,urllib.request;
          urllib.request.urlopen('http://127.0.0.1:' +
          os.environ.get('WA_LINKS_WEB_PORT', '8100') + '/healthz', timeout=3)"
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s

networks:
  walinks_net:
    driver: bridge
  web_noegress:
    driver: bridge
    driver_opts:
      com.docker.network.bridge.enable_ip_masquerade: "false"

volumes:
  pgdata:
  redisdata:
EOF

echo "4. Pulling ARM64 postgres/redis/evolution-api and building wa-links:y8-5d93ea4 on Xiaomi..."
ssh fleur-debian "cd '${DEST}' && docker compose --env-file .env -f docker-compose.yml pull postgres redis evolution-api && docker build --target final -t wa-links:y8-5d93ea4 '${DEST}/repo'"

echo "XIAOMI_WALINKS_BUILD_OK"
