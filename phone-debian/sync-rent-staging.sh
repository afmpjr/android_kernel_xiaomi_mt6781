#!/usr/bin/env bash
set -euo pipefail

# HC-367: do NOT run this sync (nor any rent `up`) until rent PR #387 is merged and the
# local rent checkout includes it. The fleur override no longer replaces the Kong
# entrypoint, and the pre-#387 entrypoint (eval) breaks on this host.

SRC="/mnt/dados/projects/rent"
DEST="/data/local/srv/rent"

# HC-369: DEST is also the production directory. Refuse to touch a host that already runs
# production (marker: Caddyfile.fleur-prod). An ssh failure refuses too.
if ! ssh fleur-debian "test ! -e '${DEST}/Caddyfile.fleur-prod'"; then
  echo "ERROR: refusing to sync staging: ${DEST} holds production, or it could not be checked." >&2
  exit 1
fi

# 1. Sync repo tree (excluding heavy/local-only artifacts and env files)
tar -C "${SRC}" \
  --exclude='.git' \
  --exclude='node_modules' \
  --exclude='backups' \
  --exclude='reports' \
  --exclude='test-results' \
  --exclude='playwright-report' \
  --exclude='.env*' \
  -czf - . | ssh fleur-debian "tar -xzf - -C '${DEST}'"

# 2. Prepare staging .env.production on fleur preserving real secrets, pointing URLs to http://192.168.1.36:8088
ssh fleur-debian "cat > '${DEST}/.env.production'" < "${SRC}/.env.production"
ssh fleur-debian "
  sed -i 's|^FRONTEND_HOST=.*|FRONTEND_HOST=192.168.1.36:8088|;
          s|^API_HOST=.*|API_HOST=192.168.1.36:8088|;
          s|^SITE_URL=.*|SITE_URL=http://192.168.1.36:8088|;
          s|^API_EXTERNAL_URL=.*|API_EXTERNAL_URL=http://192.168.1.36:8088|;
          s|^VITE_SUPABASE_URL=.*|VITE_SUPABASE_URL=http://192.168.1.36:8088|;
          s|^VITE_SITE_URL=.*|VITE_SITE_URL=http://192.168.1.36:8088|;
          s|^VITE_APP_DOMAIN=.*|VITE_APP_DOMAIN=192.168.1.36:8088|;
          s|^VITE_SITE_INDEXABLE=.*|VITE_SITE_INDEXABLE=false|;
          s|^BACKUP_DIR=.*|BACKUP_DIR=./backups|;
          s|^ADDITIONAL_REDIRECT_URLS=.*|ADDITIONAL_REDIRECT_URLS=http://192.168.1.36:8088/**|;
          s|^HSTS_SECONDS=.*|HSTS_SECONDS=0|' '${DEST}/.env.production'
"

# 3. Create staging Caddy edge compose on port 8088 (HTTP for local LAN testing without TLS conflicts)
ssh fleur-debian "cat > '${DEST}/Caddyfile.fleur-staging' <<'EOF'
{
	admin off
	auto_https off
}

:8088 {
	encode zstd gzip

	@api path /auth/v1/* /rest/v1/* /storage/v1/* /realtime/v1/* /functions/v1/*
	handle @api {
		reverse_proxy kong:8000 {
			transport http {
				response_header_timeout 200s
			}
		}
	}

	handle {
		header {
			Content-Security-Policy \"default-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'none'; form-action 'self'; script-src 'self' https://js.stripe.com https://maps.googleapis.com https://maps.gstatic.com https://analytics.scalarup.com; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' data: https://fonts.gstatic.com; img-src 'self' data: blob: https:; connect-src 'self' http://192.168.1.36:8088 ws://192.168.1.36:8088 https://maps.googleapis.com https://maps.gstatic.com https://analytics.scalarup.com; frame-src https://js.stripe.com https://hooks.stripe.com https://www.google.com; worker-src 'self' blob:; manifest-src 'self'\"
			X-Frame-Options \"DENY\"
			X-Content-Type-Options \"nosniff\"
			Referrer-Policy \"strict-origin-when-cross-origin\"
			-Server
		}
		reverse_proxy frontend:8080
	}
}
EOF
cat > '${DEST}/docker-compose.fleur-edge.yml' <<'EOF'
name: rent-fleur-edge
services:
  caddy:
    image: caddy:2.8-alpine
    restart: unless-stopped
    ports:
      - \"0.0.0.0:8088:8088\"
    volumes:
      - ./Caddyfile.fleur-staging:/etc/caddy/Caddyfile:ro
    networks: [gateway]
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /tmp
networks:
  gateway:
    external: true
EOF"

ssh fleur-debian "cat > '${DEST}/docker-compose.fleur-kong.yml'" <<'EOF'
services:
  realtime:
    entrypoint:
      - /usr/bin/tini
      - -s
      - -g
      - --
      - /bin/bash
      - -c
      - |
        script="$$(sed 's/-u nobody/-u www-data/g' /app/run.sh)"
        exec /bin/bash -c "$$script" _ "$$@"
      - _
EOF

echo "RENT_STAGING_SYNC_OK"
