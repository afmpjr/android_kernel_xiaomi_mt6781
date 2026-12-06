#!/usr/bin/env bash
set -euo pipefail

OUT_TAR="/mnt/btrfs/afmpjr/phone-rescue/debian12-bookworm-arm64.tar"
CID=$(docker create --platform linux/arm64 debian:bookworm-slim)
trap 'docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT

docker export "$CID" -o "${OUT_TAR}"
gzip -f "${OUT_TAR}"
ls -lh "${OUT_TAR}.gz"
