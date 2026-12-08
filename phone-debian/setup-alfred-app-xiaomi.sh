#!/usr/bin/env bash
set -euo pipefail

# Deploy slim arm64 Alfred assistant + llm-router to Xiaomi (/data/local/srv/alfred),
# plus host Python venv + bridge scripts for Step 5.
# Excludes data/models (2.6 GB unused GGUF) and x86_64 host-only daemons.

DIR="$(cd "$(dirname "$0")" && pwd)"
SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"
SRC_DIR="/home/afmpjr/Work/alfred"
DST_DIR="/data/local/srv/alfred"

echo "=== 1. Syncing app, config, data (excluding models/), second-brain, and bridge scripts ==="
ssh "${SSH_HOST}" "mkdir -p ${DST_DIR}/hostctl ${DST_DIR}/scripts /data/local/srv/second-brain/inbox"

rsync -a --delete --exclude='__pycache__' "${SRC_DIR}/app/" "${SSH_HOST}:${DST_DIR}/app/"
rsync -a "${SRC_DIR}/hostctl/agent_projects.conf" "${SSH_HOST}:${DST_DIR}/hostctl/agent_projects.conf"
rsync -a --delete --exclude='models/' --exclude='models' --exclude='monitor/' --exclude='monitor' --exclude='*.bak-*' "${SRC_DIR}/data/" "${SSH_HOST}:${DST_DIR}/data/"
rsync -a --delete /mnt/dados/projects/second-brain/ "${SSH_HOST}:/data/local/srv/second-brain/"
rsync -a \
  "${DIR}/alfred-telegram-bridge.py" \
  "${SRC_DIR}/scripts/alfred-slack-bridge.py" \
  "${SRC_DIR}/scripts/approval_core.py" \
  "${SSH_HOST}:${DST_DIR}/scripts/"

echo "=== 2. Syncing .env with Xiaomi-safe runtime overrides ==="
rsync -a "${SRC_DIR}/.env" "${SSH_HOST}:${DST_DIR}/.env"
ssh "${SSH_HOST}" "python3 - '${DST_DIR}/.env' <<'PY'
import sys
from pathlib import Path

env_path = Path(sys.argv[1])
lines = env_path.read_text(encoding='utf-8').splitlines()
overrides = {
    'HOST': '0.0.0.0',
    'PORT': '8000',
    'ENABLE_CONTAINER_SLACK_SOCKET': '0',
    'WHATSAPP_API_URL': 'http://host.docker.internal:8089',
    'TTS_WARMUP_ENABLED': 'false',
    'NEEDLE_TOOL_ROUTING_ENABLED': 'false',
    'OLLAMA_URL': 'http://127.0.0.1:11434',
    'OLLAMA_PHONE_URL': 'http://127.0.0.1:11434',
}
filtered = [l for l in lines if not any(l.startswith(f'{k}=') for k in overrides)]
for k, v in overrides.items():
    filtered.append(f'{k}={v}')
env_path.write_text('\n'.join(filtered) + '\n', encoding='utf-8')
PY
chown -R 0:0 ${DST_DIR} /data/local/srv/second-brain
chmod -R go-w ${DST_DIR}
chmod 600 ${DST_DIR}/.env
# alfred-monitor runs as uid 1001 and must keep writing its thread state (ALF-23).
if [ -d ${DST_DIR}/data/monitor ]; then chown -R 1001:1001 ${DST_DIR}/data/monitor; fi"

echo "=== 3. Writing arm64 Dockerfile, lean requirements, and docker-compose.yml ==="
ssh "${SSH_HOST}" "cat > ${DST_DIR}/requirements.arm64.txt <<'EOF'
aiohttp>=3.11
annotated-types>=0.8
anyio>=4.8
certifi>=2025.1
click>=8.1
edge-tts>=7.0
fastapi>=0.115
feedparser>=6.0
h11>=0.14
httpcore>=1.0
httpx>=0.28
idna>=3.10
Jinja2>=3.1
MarkupSafe>=3.0
packaging>=24.0
psutil>=7.0
pydantic>=2.10
python-dotenv>=1.0
python-multipart>=0.0.20
PyYAML>=6.0
starlette>=0.45
tabulate>=0.9
typing_extensions>=4.12
uvicorn[standard]>=0.34
websockets>=14.0
yt-dlp>=2025.1
EOF

cat > ${DST_DIR}/Dockerfile.arm64 <<'EOF'
FROM python:3.12-slim

WORKDIR /app

RUN apt-get update -qq && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl tzdata && \
    rm -rf /var/lib/apt/lists/*

COPY requirements.arm64.txt /tmp/requirements.arm64.txt
RUN pip install --no-cache-dir -r /tmp/requirements.arm64.txt && rm -f /tmp/requirements.arm64.txt

COPY app /app/app

ENV PYTHONUNBUFFERED=1
ENV PYTHONPATH=/app
ENV HOST=0.0.0.0
ENV PORT=8000

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl -fsS http://127.0.0.1:8000/health >/dev/null || exit 1

CMD [\"uvicorn\", \"app.main:app\", \"--host\", \"0.0.0.0\", \"--port\", \"8000\"]
EOF

cat > ${DST_DIR}/docker-compose.yml <<'EOF'
name: alfred-xiaomi
services:
  alfred:
    build:
      context: .
      dockerfile: Dockerfile.arm64
    image: alfred-xiaomi:arm64
    container_name: alfred-assistant
    restart: unless-stopped
    command: [\"uvicorn\", \"app.main:app\", \"--host\", \"0.0.0.0\", \"--port\", \"8000\"]
    ports:
      - \"0.0.0.0:8030:8000\"
    env_file:
      - .env
    extra_hosts:
      - \"host.docker.internal:host-gateway\"
    volumes:
      - ./app:/app/app:ro
      - ./.env:/app/.env
      - ./data:/app/data
      - ./hostctl/agent_projects.conf:/app/opencode-allowlist/agent_projects.conf:ro
      - /data/local/srv/second-brain:/vault/second-brain:ro
      - /data/local/srv/second-brain/inbox:/sb-inbox:rw
      - /etc/localtime:/etc/localtime:ro
    environment:
      - ENABLE_CONTAINER_SLACK_SOCKET=0
      - WHATSAPP_API_URL=http://host.docker.internal:8089
      - TTS_WARMUP_ENABLED=false
    networks:
      - gateway
    security_opt:
      - no-new-privileges:true
    deploy:
      resources:
        limits:
          memory: 768M

  llm-router:
    image: alfred-xiaomi:arm64
    container_name: alfred-llm-router
    restart: unless-stopped
    command: [\"uvicorn\", \"app.llm_router.main:app\", \"--host\", \"0.0.0.0\", \"--port\", \"8000\"]
    ports:
      - \"127.0.0.1:8031:8000\"
    env_file:
      - .env
    volumes:
      - ./app:/app/app:ro
      - ./.env:/app/.env
      - ./data:/app/data
      - /etc/localtime:/etc/localtime:ro
    networks:
      - gateway
    security_opt:
      - no-new-privileges:true
    deploy:
      resources:
        limits:
          memory: 256M

networks:
  gateway:
    external: true
EOF"

echo "=== 4. Preparing host bridge venv on Xiaomi ==="
ssh "${SSH_HOST}" "if ! dpkg -s python3-venv >/dev/null 2>&1; then DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-venv; fi
if [ ! -x ${DST_DIR}/.venv/bin/pip ]; then rm -rf ${DST_DIR}/.venv && python3 -m venv ${DST_DIR}/.venv; fi
${DST_DIR}/.venv/bin/pip install -q --upgrade pip httpx websockets"

echo "=== 5. Building and starting alfred-xiaomi containers ==="
ssh "${SSH_HOST}" "cd ${DST_DIR} && docker compose up -d --build"

echo "=== 6. Waiting for /health on alfred-assistant (:8030) and llm-router (:8031) ==="
ssh "${SSH_HOST}" 'for i in $(seq 1 30); do
  if curl -fsS http://127.0.0.1:8030/health >/dev/null && curl -fsS http://127.0.0.1:8031/health >/dev/null; then
    echo "ALFRED_CONTAINERS_HEALTHY"
    exit 0
  fi
  sleep 2
done
docker logs --tail 40 alfred-assistant || true
docker logs --tail 20 alfred-llm-router || true
exit 1'
