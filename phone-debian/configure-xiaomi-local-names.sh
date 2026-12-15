#!/usr/bin/env bash
set -euo pipefail

# Idempotently update Xiaomi compose definitions for local *.dev.localhost routing:
# - wa-links-web: allow Host wa-links.dev.localhost
# - shared_umami: publish 0.0.0.0:3000:3000 for notebook Traefik -> analytics.dev.localhost

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail

python3 - <<'PY'
from pathlib import Path

wl = Path("/data/local/srv/wa-links/docker-compose.yml")
wl_text = wl.read_text(encoding="utf-8")
old_hosts = "WA_LINKS_WEB_ALLOWED_HOSTS: 127.0.0.1:8100,localhost:8100,192.168.1.36:8100"
new_hosts = "WA_LINKS_WEB_ALLOWED_HOSTS: 127.0.0.1:8100,localhost:8100,192.168.1.36:8100,wa-links.dev.localhost"
if "wa-links.dev.localhost" not in wl_text:
    assert old_hosts in wl_text, f"Expected line not found in {wl}"
    wl.write_text(wl_text.replace(old_hosts, new_hosts, 1), encoding="utf-8")
    print("Updated wa-links ALLOWED_HOSTS")
else:
    print("wa-links ALLOWED_HOSTS already includes wa-links.dev.localhost")

edge = Path("/data/local/srv/edge/docker-compose.yml")
edge_text = edge.read_text(encoding="utf-8")
anchor = '      COLLECT_API_ENDPOINT: /api/send\n    networks:\n      - edge_net\n      - gateway'
replacement = '      COLLECT_API_ENDPOINT: /api/send\n    ports:\n      - "0.0.0.0:3000:3000"\n    networks:\n      - edge_net\n      - gateway'
if '"0.0.0.0:3000:3000"' not in edge_text:
    assert anchor in edge_text, f"Expected umami anchor not found in {edge}"
    edge.write_text(edge_text.replace(anchor, replacement, 1), encoding="utf-8")
    print("Updated edge umami ports")
else:
    print("edge umami ports already include 3000")
PY

cd /data/local/srv/wa-links
docker compose --env-file .env -f docker-compose.yml up -d --no-deps wa-links-web

cd /data/local/srv/edge
docker compose --env-file .env -f docker-compose.yml up -d --no-deps umami
REMOTE
