#!/usr/bin/env bash
set -euo pipefail

# Build, sync, deploy, migrate, and seed Marble on Xiaomi (/data/local/srv/marble).
# Uses 5 lean ARM64 containers (~140 MiB RAM total): postgres, redis, backend, queue, nginx static SPA.
# Replaces LocalStack with Laravel's built-in private local disk ('serve' => true + signed URLs).

MARBLE_DIR="/mnt/dados/projects/marble"
REMOTE_DIR="/data/local/srv/marble"

echo "=== 1. Building frontend-web static SPA bundle for https://marble-api.dev.localhost/api ==="
(
  cd "${MARBLE_DIR}/frontend-web"
  VITE_API_URL="https://marble-api.dev.localhost/api" npm run build
)

echo "=== 2. Preparing ${REMOTE_DIR} on Xiaomi ==="
ssh fleur-debian "mkdir -p ${REMOTE_DIR}/backend ${REMOTE_DIR}/frontend-dist"

tar -C "${MARBLE_DIR}/frontend-web/dist" -cf - . \
  | ssh fleur-debian "rm -rf ${REMOTE_DIR}/frontend-dist/* && tar -C ${REMOTE_DIR}/frontend-dist -xf -"

tar -C "${MARBLE_DIR}/backend" \
  --exclude='storage/logs/*.log' \
  --exclude='.phpunit.cache' \
  --exclude='.phpunit.result.cache' \
  -cf - . \
  | ssh fleur-debian "tar -C ${REMOTE_DIR}/backend -xf -"

scp -q "${MARBLE_DIR}/.env" "fleur-debian:${REMOTE_DIR}/.env"

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/marble

cat > nginx.conf <<'NGINX'
server {
    listen 80;
    server_name _;
    root /usr/share/nginx/html;
    index index.html;

    location /assets/ {
        expires 7d;
        add_header Cache-Control "public, immutable";
        try_files $uri =404;
    }

    location /models/ {
        expires 7d;
        add_header Cache-Control "public";
        try_files $uri =404;
    }

    location / {
        try_files $uri $uri/ /index.html;
    }
}
NGINX

# Ensure backend/.env matches Xiaomi lean local-disk configuration (preserving APP_KEY)
python3 - <<'PY'
from pathlib import Path
env_path = Path("/data/local/srv/marble/backend/.env")
if not env_path.is_file():
    env_path.write_text(Path("/data/local/srv/marble/backend/.env.example").read_text(encoding="utf-8"), encoding="utf-8")

overrides = {
    "APP_ENV": "production",
    "APP_DEBUG": "false",
    "APP_DEMO": "true",
    "APP_URL": "https://marble-api.dev.localhost",
    "PHP_CLI_SERVER_WORKERS": "4",
    "DB_CONNECTION": "pgsql",
    "DB_HOST": "database",
    "DB_PORT": "5432",
    "DB_DATABASE": "marble_local",
    "DB_USERNAME": "marble_admin",
    "CACHE_STORE": "redis",
    "QUEUE_CONNECTION": "redis",
    "REDIS_HOST": "cache",
    "REDIS_PORT": "6379",
    "FILESYSTEM_DISK": "local",
    "AWS_ACCESS_KEY_ID": "",
    "AWS_SECRET_ACCESS_KEY": "",
    "AWS_ENDPOINT": "",
    "AWS_URL": "",
}
lines = env_path.read_text(encoding="utf-8").splitlines()
seen = set()
out = []
for line in lines:
    if line and not line.lstrip().startswith("#") and "=" in line:
        k = line.split("=", 1)[0].strip()
        if k in overrides:
            out.append(f"{k}={overrides[k]}")
            seen.add(k)
            continue
    out.append(line)
for k, v in overrides.items():
    if k not in seen:
        out.append(f"{k}={v}")
env_path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY

cat > docker-compose.yml <<'COMPOSE'
name: marble-xiaomi

services:
  database:
    image: postgres:15-alpine
    container_name: marble_database
    restart: unless-stopped
    ports:
      - "127.0.0.1:54321:5432"
    environment:
      POSTGRES_DB: marble_local
      POSTGRES_USER: marble_admin
      POSTGRES_PASSWORD: ${MARBLE_DB_PASSWORD:-marble_secret_pass}
    volumes:
      - db_data:/var/lib/postgresql/data
    networks:
      - marble_network
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U marble_admin -d marble_local"]
      interval: 5s
      timeout: 5s
      retries: 10

  cache:
    image: redis:7-alpine
    container_name: marble_cache
    restart: unless-stopped
    volumes:
      - cache_data:/data
    networks:
      - marble_network
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 5s
      retries: 10

  backend:
    build:
      context: ./backend
      dockerfile: Dockerfile
    image: marble-backend:local
    container_name: marble_backend
    restart: unless-stopped
    user: "1000:1000"
    ports:
      - "0.0.0.0:8011:8000"
    volumes:
      - ./backend:/var/www/html
    environment: &backend_env
      APP_ENV: production
      APP_DEBUG: "false"
      APP_DEMO: "true"
      APP_URL: https://marble-api.dev.localhost
      PHP_CLI_SERVER_WORKERS: "4"
      DB_CONNECTION: pgsql
      DB_HOST: database
      DB_PORT: "5432"
      DB_DATABASE: marble_local
      DB_USERNAME: marble_admin
      DB_PASSWORD: ${MARBLE_DB_PASSWORD:-marble_secret_pass}
      CACHE_STORE: redis
      QUEUE_CONNECTION: redis
      REDIS_HOST: cache
      REDIS_PORT: "6379"
      FILESYSTEM_DISK: local
      AWS_ACCESS_KEY_ID: ""
      AWS_SECRET_ACCESS_KEY: ""
      AWS_DEFAULT_REGION: us-east-1
      AWS_BUCKET: marble-user-data
      AWS_ENDPOINT: ""
      AWS_URL: ""
      GEMINI_API_KEY: ${GEMINI_API_KEY:-}
      OPENAI_API_KEY: ${OPENAI_API_KEY:-}
      CLOUDFLARE_ACCOUNT_ID: ${CLOUDFLARE_ACCOUNT_ID:-}
      CLOUDFLARE_API_TOKEN: ${CLOUDFLARE_API_TOKEN:-}
      OPENROUTER_API_KEY: ${OPENROUTER_API_KEY:-}
      BODY_ESTIMATE_PROVIDERS: ${BODY_ESTIMATE_PROVIDERS:-cloudflare,openrouter,ollama}
      OLLAMA_VISION_MODEL: ${OLLAMA_VISION_MODEL:-qwen2.5vl:7b}
      OLLAMA_TIMEOUT_SECONDS: ${OLLAMA_TIMEOUT_SECONDS:-580}
    depends_on:
      database:
        condition: service_healthy
      cache:
        condition: service_healthy
    networks:
      - marble_network
    healthcheck:
      test: ["CMD-SHELL", "curl -sf http://127.0.0.1:8000/up >/dev/null || exit 1"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 20s

  queue:
    image: marble-backend:local
    container_name: marble_queue
    restart: unless-stopped
    user: "1000:1000"
    entrypoint: []
    command: ["php", "artisan", "queue:work", "--tries=3", "--backoff=5", "--sleep=2"]
    volumes:
      - ./backend:/var/www/html
    environment: *backend_env
    depends_on:
      backend:
        condition: service_healthy
    networks:
      - marble_network

  frontend-web:
    image: nginx:1.27-alpine
    container_name: marble_frontend_web
    restart: unless-stopped
    ports:
      - "0.0.0.0:5174:80"
    volumes:
      - ./frontend-dist:/usr/share/nginx/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro
    depends_on:
      backend:
        condition: service_healthy
    networks:
      - marble_network
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1/ >/dev/null || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3

networks:
  marble_network:
    driver: bridge

volumes:
  db_data:
  cache_data:
COMPOSE

chown -R 1000:1000 /data/local/srv/marble/backend

echo "=== 3. Building marble-backend:local (ARM64) and starting Marble stack ==="
docker compose --env-file .env -f docker-compose.yml up -d --build

for _ in $(seq 1 30); do
  if docker exec marble_backend curl -sf http://127.0.0.1:8000/up >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# Ensure APP_KEY is set if empty
if ! grep -q '^APP_KEY=base64:' /data/local/srv/marble/backend/.env; then
  docker exec marble_backend php artisan key:generate --force
fi

echo "=== 4. Seeding Marble database (DatabaseSeeder + SimulationSeeder + FemaleSimulationSeeder + RecipeSeeder + LeaderboardSeeder) ==="
docker exec marble_backend php artisan db:seed --force
docker exec marble_backend php artisan db:seed --class=SimulationSeeder --force
docker exec marble_backend php artisan db:seed --class=FemaleSimulationSeeder --force
docker exec marble_backend php artisan db:seed --class=RecipeSeeder --force
docker exec marble_backend php artisan db:seed --class=LeaderboardSeeder --force

docker compose --env-file .env -f docker-compose.yml ps
REMOTE
