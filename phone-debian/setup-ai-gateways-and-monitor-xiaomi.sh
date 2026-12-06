#!/usr/bin/env bash
set -euo pipefail

# Migrate freelm-gateway, freelm-gateway-private, shared_freellmapi, and shared_monitor (+ Telegram alerting)
# from notebook to Xiaomi (/data/local/srv/ai-gateways), keeping localhost:4000/4001 on notebook via SSH tunnel.

REMOTE_DIR="/data/local/srv/ai-gateways"
FREELM_DIR="/mnt/dados/projects/freelm-gateway"
SHARED_DIR="/mnt/dados/projects/shared-services"

echo "=== 1. Snapshotting shared-services_freellmapi_data and preparing Xiaomi dirs ==="
ssh fleur-debian "mkdir -p ${REMOTE_DIR}/freelm-cache-pub ${REMOTE_DIR}/freelm-cache-priv ${REMOTE_DIR}/freellmapi-data ${REMOTE_DIR}/monitor/monitor-scripts ${REMOTE_DIR}/monitor/monitor-status"

docker run --rm -v shared-services_freellmapi_data:/src:ro alpine:3.20 tar -C /src -cf - . \
  | ssh fleur-debian "rm -rf ${REMOTE_DIR}/freellmapi-data/* && tar -C ${REMOTE_DIR}/freellmapi-data -xf -"

# Sync env files safely (no secrets printed)
scp -q "${FREELM_DIR}/.env" "fleur-debian:${REMOTE_DIR}/.freelm.env"
python3 - <<'PY' | ssh fleur-debian "cat > ${REMOTE_DIR}/.env && chmod 600 ${REMOTE_DIR}/.env"
from pathlib import Path

wanted = {}
for src in (
    Path("/mnt/dados/projects/freelm-gateway/.env"),
    Path("/mnt/dados/projects/shared-services/.env"),
):
    if not src.is_file():
        continue
    for line in src.read_text(encoding="utf-8").splitlines():
        if not line or line.lstrip().startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        if k in {"FREELM_GATEWAY_KEY", "OPENROUTER_API_KEY", "GEMINI_API_KEY", "FREELLMAPI_ENCRYPTION_KEY", "TELEGRAM_BOT_TOKEN", "TELEGRAM_CHAT_ID"}:
            wanted[k] = v

for k, v in sorted(wanted.items()):
    print(f"{k}={v}")
PY

ssh fleur-debian "cp ${REMOTE_DIR}/.env ${REMOTE_DIR}/monitor/.env && chmod 600 ${REMOTE_DIR}/monitor/.env"

# Copy monitor helper scripts (alert-all.sh, alert.sh, telegram-curl.sh) and write Xiaomi run.sh + targets.conf
scp -q \
  "${SHARED_DIR}/monitor-scripts/alert-all.sh" \
  "${SHARED_DIR}/monitor-scripts/alert.sh" \
  "${SHARED_DIR}/monitor-scripts/telegram-curl.sh" \
  "fleur-debian:${REMOTE_DIR}/monitor/monitor-scripts/"

# Copy existing monitor state so transitions aren't re-alerted as brand new
if compgen -G "${SHARED_DIR}/monitor-status/.state-*.json" >/dev/null; then
  scp -q "${SHARED_DIR}/monitor-status/.state-*.json" "fleur-debian:${REMOTE_DIR}/monitor/monitor-status/" || true
fi

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
cd /data/local/srv/ai-gateways

chmod 755 monitor/monitor-scripts/*.sh

cat > monitor/monitor-scripts/targets.conf <<'TARGETS'
# name|friendly|check_url
rent|RouteRent|https://rent.scalarup.com/
# marble|Marble|http://127.0.0.1:5174/
# marble-api|Marble API|http://127.0.0.1:8011/up
kaneo|Kaneo|http://127.0.0.1:5173/api/health
wa-links|WA Links|http://127.0.0.1:8100/healthz
evolution|Evolution API|http://127.0.0.1:8089/
umami|Umami|http://127.0.0.1:3000/api/heartbeat
freellmapi|FreeLLMAPI|http://127.0.0.1:3001/api/ping
freelm|FreeLM Gateway|http://127.0.0.1:4000/health
TARGETS

cat > monitor/monitor-scripts/run.sh <<'RUNSH'
#!/bin/sh
CONF="/opt/monitor/monitor-scripts/targets.conf"
STATUS_DIR="/opt/monitor/monitor-status"

check() {
  name="$1"; url="$2"
  code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 8 "$url" 2>/dev/null)
  [ -n "$code" ] || code="000"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  case "$code" in
    200|301|302|304) status="ok" ;;
    *) status="fail" ;;
  esac
  printf '{"target":"%s","url":"%s","http_code":"%s","status":"%s","checked_at":"%s"}\n' \
    "$name" "$url" "$code" "$status" "$ts" > "${STATUS_DIR}/$name.json"
  echo "$ts $name $url -> $code ($status)" >> "${STATUS_DIR}/history.log"
}

while true; do
  while IFS='|' read -r name friendly url; do
    case "$name" in ''|'#'*) continue ;; esac
    check "$name" "$url"
  done < "$CONF"

  date -u +%Y-%m-%dT%H:%M:%SZ > "${STATUS_DIR}/heartbeat"
  /opt/monitor/monitor-scripts/alert-all.sh || true
  sleep "${CHECK_INTERVAL_SECONDS:-900}"
done
RUNSH
chmod 755 monitor/monitor-scripts/run.sh

cat > docker-compose.yml <<'COMPOSE'
name: ai-gateways-xiaomi

services:
  freelm:
    image: ghcr.io/shihabshahrier/freelm:latest
    container_name: freelm-gateway
    user: "1000:1000"
    restart: unless-stopped
    command: ["serve", "--host", "0.0.0.0", "--port", "4000"]
    ports:
      - "127.0.0.1:4000:4000"
    env_file:
      - .freelm.env
    environment:
      HOME: /data/freelm
      FREELM_CACHE_DIR: /data/freelm
      FREELM_PERSIST: "1"
      FREELM_SERVER_KEY: ${FREELM_GATEWAY_KEY:?}
    volumes:
      - ./freelm-cache-pub:/data/freelm
    healthcheck:
      test: ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health', timeout=4)\" || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 10s

  freelm-private:
    image: ghcr.io/shihabshahrier/freelm:latest
    container_name: freelm-gateway-private
    user: "1000:1000"
    restart: unless-stopped
    command: ["serve", "--host", "0.0.0.0", "--port", "4000"]
    ports:
      - "127.0.0.1:4001:4000"
    environment:
      HOME: /data/freelm
      FREELM_CACHE_DIR: /data/freelm
      FREELM_KEYLESS: "never"
      FREELM_PERSIST: "1"
      FREELM_SERVER_KEY: ${FREELM_GATEWAY_KEY:?}
      FREELM_GATEWAY_KEY: ${FREELM_GATEWAY_KEY:?}
      OPENROUTER_API_KEY: ${OPENROUTER_API_KEY:-}
      GEMINI_API_KEY: ${GEMINI_API_KEY:-}
    volumes:
      - ./freelm-cache-priv:/data/freelm
    healthcheck:
      test: ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health', timeout=4)\" || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 10s

  freellmapi:
    image: ghcr.io/tashfeenahmed/freellmapi:latest
    container_name: shared_freellmapi
    user: "1000:1000"
    restart: unless-stopped
    ports:
      - "0.0.0.0:3001:3001"
    environment:
      HOME: /tmp
      NODE_ENV: production
      PORT: "3001"
      ENCRYPTION_KEY: ${FREELLMAPI_ENCRYPTION_KEY:?}
    volumes:
      - ./freellmapi-data:/app/server/data
    healthcheck:
      test: ["CMD", "node", "-e", "fetch('http://127.0.0.1:3001/api/ping').then(r=>{if(!r.ok)process.exit(1)}).catch(()=>process.exit(1))"]
      interval: 30s
      timeout: 5s
      start_period: 15s
      retries: 3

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

chown -R 1000:1000 freelm-cache-pub freelm-cache-priv freellmapi-data

echo "=== 2. Pulling ARM64 images and starting ai-gateways-xiaomi ==="
docker compose --env-file .env -f docker-compose.yml pull
docker compose --env-file .env -f docker-compose.yml up -d
REMOTE

echo "=== 3. Stopping notebook freelm-gateway*, shared_freellmapi, shared_monitor & disabling monitor-alert.timer ==="
docker stop freelm-gateway freelm-gateway-private shared_freellmapi shared_monitor || true
systemctl --user disable --now monitor-alert.timer || true

echo "=== 4. Installing xiaomi-freelm-tunnel.service (127.0.0.1:4000/4001 -> Xiaomi) ==="
cat > /home/afmpjr/.config/systemd/user/xiaomi-freelm-tunnel.service <<'UNIT'
[Unit]
Description=SSH loopback tunnel for Xiaomi FreeLM gateways (:4000 and :4001)
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/ssh -F /home/afmpjr/.ssh/config -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -L 127.0.0.1:4000:127.0.0.1:4000 -L 127.0.0.1:4001:127.0.0.1:4001 fleur-debian
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
UNIT

systemctl --user daemon-reload
systemctl --user enable --now xiaomi-freelm-tunnel.service

echo "AI_GATEWAYS_MIGRATED"
