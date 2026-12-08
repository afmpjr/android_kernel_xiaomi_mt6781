#!/usr/bin/env bash
set -euo pipefail

# Deploy alfred-monitor (Slack task threads, ALF-23) to the Xiaomi.
# Touches only the alfred-monitor container. The service lives in
# docker-compose.override.yml so setup-alfred-app-xiaomi.sh does not erase it.

SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"
SRC_DIR="${ALFRED_SRC_DIR:-/home/afmpjr/Work/alfred}"
ENV_MONITOR="${ALFRED_ENV_MONITOR:-/home/afmpjr/Work/alfred/.env.monitor}"
DST_DIR="/data/local/srv/alfred"

# Without task_thread.py the source predates ALF-23 and would bring back the spam.
[ -f "${SRC_DIR}/monitor/task_thread.py" ] || { echo "ERROR: ${SRC_DIR} lacks ALF-23" >&2; exit 1; }

echo "=== 1. Syncing monitor sources ==="
ssh "${SSH_HOST}" "mkdir -p ${DST_DIR}/monitor ${DST_DIR}/data/monitor"
rsync -a --delete --exclude='__pycache__' "${SRC_DIR}/monitor/" "${SSH_HOST}:${DST_DIR}/monitor/"
rsync -a "${SRC_DIR}/Dockerfile.monitor" "${SSH_HOST}:${DST_DIR}/Dockerfile.monitor"
rsync -a --chmod=F600 "${ENV_MONITOR}" "${SSH_HOST}:${DST_DIR}/.env.monitor"

echo "=== 2. Writing compose override ==="
ssh "${SSH_HOST}" "cat > ${DST_DIR}/docker-compose.override.yml" <<'YAML'
services:
  monitor:
    build:
      context: .
      dockerfile: Dockerfile.monitor
    image: alfred-monitor:arm64
    container_name: alfred-monitor
    restart: unless-stopped
    env_file:
      - .env
      - .env.monitor
    environment:
      - MONITOR_PROJECTS_ROOT=/mnt/dados/projects
      - MONITOR_STATE_DIR=/var/lib/alfred-monitor
      - MONITOR_LLM_ROUTER_URL=http://alfred-llm-router:8000
      # Same as the host gitconfig: mode bits differ on the mirrored repos.
      - GIT_CONFIG_COUNT=2
      - GIT_CONFIG_KEY_0=core.filemode
      - GIT_CONFIG_VALUE_0=false
      - GIT_CONFIG_KEY_1=safe.directory
      - GIT_CONFIG_VALUE_1=*
    volumes:
      - /data/local/projects:/mnt/dados/projects:ro
      - ./data/monitor:/var/lib/alfred-monitor
      - /etc/localtime:/etc/localtime:ro
    networks:
      - gateway
    security_opt:
      - no-new-privileges:true
    deploy:
      resources:
        limits:
          memory: 256M
YAML

echo "=== 3. Building, baselining without Slack, starting ==="
# The container runs as uid 1001. A first run with no Slack token records the
# current HEADs, so the existing backlog is not announced on the channels.
ssh "${SSH_HOST}" "set -e
cd ${DST_DIR}
chown -R 1001:1001 data/monitor
docker compose build monitor
if [ ! -f data/monitor/state.json ]; then
  docker compose run --rm --no-deps -e SLACK_BOT_TOKEN= monitor \
    python -c 'import asyncio, main; main.store.load(); asyncio.run(main.check_all_due())'
fi
docker compose up -d --no-deps monitor"

echo "=== 4. Waiting for health ==="
ssh "${SSH_HOST}" 'for i in $(seq 1 30); do
  [ "$(docker inspect -f "{{.State.Health.Status}}" alfred-monitor)" = healthy ] && { echo MONITOR_HEALTHY; exit 0; }
  sleep 3
done
docker logs --tail 40 alfred-monitor
exit 1'
