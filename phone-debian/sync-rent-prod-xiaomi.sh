#!/usr/bin/env bash
set -euo pipefail

# HC-367: do NOT run this sync (nor any rent `up`) until rent PR #387 is merged and the
# local rent checkout includes it. The fleur override no longer replaces the Kong
# entrypoint, and the pre-#387 entrypoint (eval) breaks on this host.

# Syncs the clean Rent repo and production .env.production (https://rent.scalarup.com)
# onto the Xiaomi server (/data/local/srv/rent) and publishes the ARM64 frontend.
#
# HC-366: the frontend image is built HERE (notebook) and shipped with
# `docker save | ssh docker load`. Never build on the phone: it takes the device and the
# public site down. The running image is tagged before the swap and restored if the new
# container does not become healthy.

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

# Compose reads the build args from .env.production; the compose file stays untouched.
compose_local() {
  docker compose --project-directory "${SRC}" --env-file "${SRC}/.env.production" \
    -f "${SRC}/docker-compose.prod.yml" "$@"
}

TARGET_IMAGE="$(compose_local config --images frontend)"
REVISION="$(git -C "${SRC}" rev-parse --short=8 HEAD)"
# A separate tag, so the notebook's own ${TARGET_IMAGE} is never overwritten with ARM64.
BUILD_IMAGE="${TARGET_IMAGE%:*}:xiaomi-${REVISION}"

echo "4. Building ${BUILD_IMAGE} (linux/arm64) on this machine..."
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# The bun/Vite stage runs natively ($BUILDPLATFORM); only the nginx runtime is ARM64.
sed -E 's/^FROM (oven\/bun:[^ ]+) AS build$/FROM --platform=$BUILDPLATFORM \1 AS build/' \
  "${SRC}/Dockerfile" > "${work}/Dockerfile"
if ! grep -q '^FROM --platform=\$BUILDPLATFORM ' "${work}/Dockerfile"; then
  echo "ERROR: build stage not found in ${SRC}/Dockerfile" >&2
  exit 1
fi
cat > "${work}/override.yml" <<EOF
services:
  frontend:
    image: ${BUILD_IMAGE}
    build:
      dockerfile: ${work}/Dockerfile
      platforms: [linux/arm64]
EOF
BUILDX_BAKE_ENTITLEMENTS_FS=0 compose_local -f "${work}/override.yml" build frontend

arch="$(docker image inspect -f '{{.Architecture}}' "${BUILD_IMAGE}")"
if [ "${arch}" != "arm64" ]; then
  echo "ERROR: ${BUILD_IMAGE} is ${arch}, expected arm64" >&2
  exit 1
fi

echo "5. Shipping ${BUILD_IMAGE} to the Xiaomi..."
docker save "${BUILD_IMAGE}" | ssh fleur-debian "docker load"

echo "6. Tagging rollback image, swapping the frontend (no build on the phone)..."
ssh fleur-debian "bash -s -- '${DEST}' '${TARGET_IMAGE}' '${BUILD_IMAGE}'" <<'REMOTE'
set -euo pipefail
dest="$1" target="$2" build="$3"
container="rent-prod-web-frontend-1"
cd "$dest"

# </dev/null: this script arrives on stdin, which compose must not consume.
swap() {
  docker compose --project-directory "$dest" --env-file .env.production \
    -f docker-compose.prod.yml up -d --no-build frontend </dev/null
}

healthy() {
  for _ in $(seq 1 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$container" 2>/dev/null)" = "healthy" ] && return 0
    sleep 2
  done
  return 1
}

previous="$(docker inspect -f '{{.Image}}' "$container")"
rollback="${target%:*}:rollback-$(date -u +%Y%m%dT%H%M%SZ)"
docker tag "$previous" "$rollback"
echo "Rollback tag: $rollback"

docker tag "$build" "$target"
if ! swap || ! healthy; then
  echo "ERROR: new frontend is not healthy, restoring $rollback" >&2
  docker tag "$rollback" "$target"
  swap
  healthy || echo "ERROR: rollback container is not healthy either" >&2
  exit 1
fi
echo "Frontend healthy on $build"
REMOTE

echo "XIAOMI_PROD_SYNC_AND_DEPLOY_OK"
