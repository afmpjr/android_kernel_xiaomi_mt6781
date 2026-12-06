#!/usr/bin/env bash
set -euo pipefail

# Put Marble on Xiaomi in cold standby (removes containers while preserving DB/Redis volumes & image)
# and removes Marble targets from shared_monitor to prevent false incident alerts.

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail

cd /data/local/srv/marble
docker compose --env-file .env -f docker-compose.yml down

sed -i '/^marble|/s/^/# /; /^marble-api|/s/^/# /' /data/local/srv/ai-gateways/monitor/monitor-scripts/targets.conf
rm -f /data/local/srv/ai-gateways/monitor/monitor-status/marble*.json \
      /data/local/srv/ai-gateways/monitor/monitor-status/.state-marble*.json

docker ps --format 'table {{.Names}}\t{{.Status}}'
free -h
REMOTE
