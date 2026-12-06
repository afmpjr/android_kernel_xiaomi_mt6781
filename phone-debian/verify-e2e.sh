#!/bin/bash
set -euo pipefail

echo "=== 1. Container outbound network & DNS (apk update) ==="
docker run --rm --memory=128m --pids-limit=32 alpine:3.20 sh -c "apk update && echo ALPINE_NET_OK"

echo "=== 2. docker build test ==="
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/Dockerfile" <<'EOF'
FROM alpine:3.20
RUN echo "BUILT_ON_FLEUR_ARM64" > /hello.txt
CMD ["cat", "/hello.txt"]
EOF
docker build -t fleur-build-test:local "$WORK"
docker run --rm fleur-build-test:local

echo "=== 3. docker compose + postgres:16-alpine (SYSVIPC/shmget) + port publish + docker exec ==="
mkdir -p "$WORK/pgtest"
cat > "$WORK/pgtest/compose.yml" <<'EOF'
services:
  db:
    image: postgres:16-alpine
    environment:
      POSTGRES_PASSWORD: fleur_test_password
      POSTGRES_USER: fleur
      POSTGRES_DB: fleurdb
    ports:
      - "15432:5432"
EOF

docker compose -f "$WORK/pgtest/compose.yml" up -d
for i in $(seq 1 30); do
  if docker compose -f "$WORK/pgtest/compose.yml" exec -T db pg_isready -U fleur -d fleurdb >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

docker compose -f "$WORK/pgtest/compose.yml" exec -T db psql -U fleur -d fleurdb -c "SELECT version(), 1+1 AS math_ok;"
docker compose -f "$WORK/pgtest/compose.yml" down -v
docker rmi fleur-build-test:local

echo "=== ALL E2E TESTS PASSED ==="
