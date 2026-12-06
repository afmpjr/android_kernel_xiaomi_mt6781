#!/usr/bin/env bash
set -euo pipefail

# Stop/remove the 3 free-LLM gateways (freelm-gateway, freelm-gateway-private, shared_freellmapi)
# on Xiaomi while keeping shared_monitor 24/7, and cleanly disable notebook integrations.

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/ai-gateways

docker compose --env-file .env -f docker-compose.yml rm -sf freelm freelm-private freellmapi 2>/dev/null || true

cat > docker-compose.yml <<'COMPOSE'
name: ai-gateways-xiaomi

services:
  monitor:
    image: alpine:3.20
    container_name: shared_monitor
    restart: unless-stopped
    network_mode: host
    entrypoint: ["/bin/sh", "-c", "apk add --no-cache curl tzdata coreutils >/dev/null 2>&1; exec /opt/monitor/monitor-scripts/run.sh"]
    environment:
      CHECK_INTERVAL_SECONDS: "900"
    volumes:
      - ./monitor:/opt/monitor
    healthcheck:
      test: ["CMD-SHELL", "test -f /opt/monitor/monitor-status/heartbeat"]
      interval: 60s
      timeout: 5s
      retries: 3
      start_period: 25s
COMPOSE

sed -i '/^freellmapi|/s/^/# /; /^freelm|/s/^/# /' monitor/monitor-scripts/targets.conf
rm -f monitor/monitor-status/freellmapi.json monitor/monitor-status/freelm.json \
      monitor/monitor-status/.state-freellmapi.json monitor/monitor-status/.state-freelm.json

docker compose --env-file .env -f docker-compose.yml ps
REMOTE

systemctl --user disable --now xiaomi-freelm-tunnel.service || true
rm -f /home/afmpjr/.config/systemd/user/xiaomi-freelm-tunnel.service

python3 /mnt/dados/projects/scripts/freelm-provider-install.py --remove
bash /mnt/dados/projects/scripts/freelm-enable.sh off || true

echo "STOP_AI_GATEWAYS_OK"
