#!/usr/bin/env bash
set -euo pipefail

# HC-367: do NOT run this sync (nor any rent `up`) until rent PR #387 is merged and the
# local rent checkout includes it. The fleur override no longer replaces the Kong
# entrypoint, and the pre-#387 entrypoint (eval) breaks on this host.

# Syncs the clean Rent repo and production .env.production (https://rent.scalarup.com)
# onto the Xiaomi server (/data/local/srv/rent) and builds the ARM64 frontend image.

SRC="/mnt/dados/projects/rent"
DEST="/data/local/srv/rent"

echo "1. Syncing /mnt/dados/projects/rent -> Xiaomi ${DEST}..."
tar -C "${SRC}" \
  --exclude='.git' \
  --exclude='node_modules' \
  --exclude='backups' \
  --exclude='reports' \
  --exclude='test-results' \
  --exclude='playwright-report' \
  --exclude='.env*' \
  -czf - . | ssh fleur-debian "tar -xzf - -C '${DEST}'"

echo "2. Copying production .env.production (preserving https://rent.scalarup.com)..."
ssh fleur-debian "cat > '${DEST}/.env.production' && chmod 600 '${DEST}/.env.production'" < "${SRC}/.env.production"

echo "3. Writing Caddyfile.fleur-prod (behind notebook Traefik) and overrides..."
ssh fleur-debian "cat > '${DEST}/Caddyfile.fleur-prod'" <<'EOF'
{
	admin off
	auto_https off
}

:8088 {
	encode zstd gzip

	@api path /auth/v1/* /rest/v1/* /storage/v1/* /realtime/v1/* /functions/v1/*
	handle @api {
		header Strict-Transport-Security "max-age=31536000; includeSubDomains"
		reverse_proxy kong:8000 {
			transport http {
				response_header_timeout 200s
			}
		}
	}

	handle {
		header {
			Content-Security-Policy "default-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'none'; form-action 'self'; script-src 'self' https://js.stripe.com https://maps.googleapis.com https://maps.gstatic.com https://analytics.scalarup.com; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' data: https://fonts.gstatic.com; img-src 'self' data: blob: https:; connect-src 'self' https://rent.scalarup.com wss://rent.scalarup.com https://maps.googleapis.com https://maps.gstatic.com https://analytics.scalarup.com; frame-src https://js.stripe.com https://hooks.stripe.com https://www.google.com; worker-src 'self' blob:; manifest-src 'self'"
			X-Frame-Options "DENY"
			X-Content-Type-Options "nosniff"
			Referrer-Policy "strict-origin-when-cross-origin"
			Strict-Transport-Security "max-age=31536000; includeSubDomains"
			-Server
		}
		reverse_proxy frontend:8080
	}
}
EOF

ssh fleur-debian "cat > '${DEST}/docker-compose.fleur-edge.yml'" <<'EOF'
name: rent-fleur-edge
services:
  caddy:
    image: caddy:2.8-alpine
    restart: unless-stopped
    ports:
      - "0.0.0.0:8088:8088"
    volumes:
      - ./Caddyfile.fleur-prod:/etc/caddy/Caddyfile:ro
    networks: [gateway]
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /tmp
networks:
  gateway:
    external: true
EOF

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

echo "4. Building ARM64 routerent-frontend:local for https://rent.scalarup.com (zero downtime)..."
ssh fleur-debian "cd '${DEST}' && docker compose --project-directory '${DEST}' --env-file .env.production -f docker-compose.prod.yml build"

echo "XIAOMI_PROD_SYNC_AND_BUILD_OK"
