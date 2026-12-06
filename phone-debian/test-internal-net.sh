#!/bin/bash
set -euo pipefail

WORK=$(mktemp -d)
trap 'docker compose -f "$WORK/compose.yml" down -v >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

cat > "$WORK/compose.yml" <<'EOF'
services:
  db:
    image: postgres:16-alpine
    environment:
      POSTGRES_PASSWORD: test
    networks: [backend]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 2s
      timeout: 2s
      retries: 15
  api:
    image: alpine:3.20
    command: ["sleep", "30"]
    networks: [backend, edge]
    depends_on:
      db:
        condition: service_healthy
networks:
  backend:
    internal: true
  edge: {}
EOF

docker compose -f "$WORK/compose.yml" up -d
# Verify api resolves db on internal network and db cannot reach internet
docker compose -f "$WORK/compose.yml" exec -T api sh -c "nc -z -w 2 db 5432 && echo INTERNAL_DNS_TCP_OK"
if docker compose -f "$WORK/compose.yml" exec -T db sh -c "wget -T 2 -qO- https://example.com >/dev/null 2>&1"; then
  echo "UNEXPECTED_EGRESS_ON_INTERNAL"
  exit 1
else
  echo "INTERNAL_ISOLATION_OK"
fi
