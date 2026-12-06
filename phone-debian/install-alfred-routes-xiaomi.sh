#!/usr/bin/env bash
set -euo pipefail

SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"

echo "=== 1. Installing Xiaomi Traefik dynamic route for Telegram Mini App /menu ==="
ssh "${SSH_HOST}" 'cat > /data/local/srv/edge/dynamic/alfred-menu.yml <<'\''EOF'\''
http:
  routers:
    alfred-menu:
      rule: "Host(`rent.scalarup.com`) && (PathPrefix(`/7tot6lsi5arzup4zks7jhtf7/menu`) || PathPrefix(`/7tot6lsi5arzup4zks7jhtf7/api/menu`))"
      entryPoints:
        - websecure
      tls:
        certResolver: cloudflare
      middlewares:
        - alfred-menu-strip
        - alfred-menu-limit
        - alfred-menu-headers
      service: alfred-xiaomi-local
      priority: 1000
  services:
    alfred-xiaomi-local:
      loadBalancer:
        servers:
          - url: "http://alfred-assistant:8000"
  middlewares:
    alfred-menu-strip:
      stripPrefix:
        prefixes:
          - "/7tot6lsi5arzup4zks7jhtf7"
    alfred-menu-limit:
      rateLimit:
        average: 20
        burst: 60
        period: 1s
    alfred-menu-headers:
      headers:
        contentTypeNosniff: true
        referrerPolicy: no-referrer
        customResponseHeaders:
          X-Robots-Tag: "noindex, nofollow"
EOF
chown 0:0 /data/local/srv/edge/dynamic/alfred-menu.yml
chmod 0644 /data/local/srv/edge/dynamic/alfred-menu.yml'

sleep 2

echo "=== 2. Verifying local and public Alfred endpoints ==="
CURL_TLS=()
if ! curl -sS -o /dev/null https://alfred.dev.localhost/health 2>/dev/null; then
  CURL_TLS=(--cacert "$(mkcert -CAROOT)/rootCA.pem")
fi

CODE_LOCAL="$(curl -sS "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' https://alfred.dev.localhost/health)"
CODE_MENU="$(curl -sS -o /dev/null -w '%{http_code}' https://rent.scalarup.com/7tot6lsi5arzup4zks7jhtf7/menu/)"
echo "alfred.dev.localhost/health -> HTTP ${CODE_LOCAL}"
echo "rent.scalarup.com/7tot6lsi5arzup4zks7jhtf7/menu/ -> HTTP ${CODE_MENU}"
[ "${CODE_LOCAL}" = "200" ]
[ "${CODE_MENU}" = "200" ]
echo "INSTALL_ALFRED_ROUTES_XIAOMI_OK"
