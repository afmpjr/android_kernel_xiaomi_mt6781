#!/usr/bin/env bash
set -euo pipefail

# Dev toolchain for Xiaomi (Debian 12 arm64) so kaneo-dispatch rounds can run
# repo gates: make, unzip, xz, Node (tarball) and Bun (official installer).
# Android kernel is 4.19: every binary is smoke-tested and only linked into
# /usr/local/bin when it actually runs; otherwise the rent Makefile falls back
# to its Docker path ("zero host deps").

SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"
NODE_VERSION="${NODE_VERSION:-v26.13.1}"
BUN_VERSION="${BUN_VERSION:-1.4.2}"

ssh "${SSH_HOST}" "NODE_VERSION='${NODE_VERSION}' BUN_VERSION='${BUN_VERSION}' bash -s" <<'REMOTE'
set -uo pipefail
export HOME=/root
export DEBIAN_FRONTEND=noninteractive

echo "=== 1. apt: make, unzip, xz-utils, git-lfs-free basics ==="
apt-get update -qq
apt-get install -y -qq make unzip xz-utils ca-certificates libatomic1 >/dev/null
make --version | head -n 1

echo "=== 2. Node ${NODE_VERSION} (nodejs.org linux-arm64 tarball) ==="
if ! /usr/local/lib/nodejs/bin/node --version >/dev/null 2>&1; then
  mkdir -p /usr/local/lib/nodejs
  cd /tmp
  if ! curl -fsSL -o node.tar.xz "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-arm64.tar.xz"; then
    echo "exact Node ${NODE_VERSION} unavailable, falling back to latest v22 LTS line"
    base="https://nodejs.org/dist/latest-v22.x"
    file="$(curl -fsSL "${base}/SHASUMS256.txt" | awk '/linux-arm64.tar.xz/ {print $2; exit}')"
    curl -fsSL -o node.tar.xz "${base}/${file}"
  fi
  tar -xJf node.tar.xz -C /usr/local/lib/nodejs --strip-components=1
  rm -f node.tar.xz
fi
if /usr/local/lib/nodejs/bin/node --version >/dev/null 2>&1; then
  ln -sf /usr/local/lib/nodejs/bin/node /usr/local/bin/node
  ln -sf /usr/local/lib/nodejs/bin/npm /usr/local/bin/npm
  ln -sf /usr/local/lib/nodejs/bin/npx /usr/local/bin/npx
  echo "NODE_OK $(node --version) npm $(npm --version)"
else
  echo "NODE_FAIL: binary does not run on this kernel"
fi

echo "=== 3. Bun ${BUN_VERSION} (official installer, smoke-tested) ==="
if ! /root/.bun/bin/bun --version >/dev/null 2>&1; then
  curl -fsSL https://bun.sh/install | bash -s "bun-v${BUN_VERSION}" >/tmp/bun-install.log 2>&1 \
    || curl -fsSL https://bun.sh/install | bash >/tmp/bun-install.log 2>&1 \
    || true
fi
if /root/.bun/bin/bun --version >/dev/null 2>&1; then
  ln -sf /root/.bun/bin/bun /usr/local/bin/bun
  ln -sf /root/.bun/bin/bun /usr/local/bin/bunx
  echo "BUN_OK $(bun --version)"
else
  echo "BUN_FAIL: bun does not run here (kernel 4.19?); rent Makefile will use its Docker path"
  tail -n 5 /tmp/bun-install.log 2>/dev/null || true
  rm -f /usr/local/bin/bun /usr/local/bin/bunx
fi

echo "=== 4. Summary ==="
for t in make node npm bun docker git gh claude agy asv kaneo; do
  p="$(PATH=/root/.local/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin command -v "$t" 2>/dev/null || true)"
  printf '%-8s %s\n' "$t" "${p:-MISSING}"
done
REMOTE
echo "SETUP_DEV_TOOLCHAIN_XIAOMI_DONE"
