#!/usr/bin/env bash
set -euo pipefail

# Starts rent-prod backend, frontend, and Caddy staging edge on Xiaomi fleur,
# then prints container status, memory stats, and host RAM/swap usage.

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/rent

echo "Starting rent-prod backend..."
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.backend.yml -f docker-compose.fleur-kong.yml up -d

echo "Starting rent-prod-web frontend..."
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.prod.yml up -d

echo "Starting rent-fleur-edge Caddy (:8088)..."
docker compose --project-directory /data/local/srv/rent --env-file .env.production -f docker-compose.fleur-edge.yml up -d

echo "=== Container Status ==="
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

echo "=== Host Memory ==="
free -h

echo "=== Container Memory Stats ==="
docker stats --no-stream --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}"
REMOTE
