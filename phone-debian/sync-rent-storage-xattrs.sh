#!/usr/bin/env bash
set -euo pipefail

# Copies rent-prod_storage-data from the notebook to Xiaomi fleur preserving extended attributes (xattrs),
# which supabase/storage-api requires on STORAGE_BACKEND=file objects.

OUT_DIR="/mnt/btrfs/afmpjr/phone-rescue"
ARCHIVE="${OUT_DIR}/rent_storage_xattrs.tar.gz"
DEST="/data/local/srv/rent"

# HC-374: step 2 wipes the rent-prod storage volume on the phone. Refuse to touch a host that
# already runs production (marker: Caddyfile.fleur-prod). An ssh failure refuses too.
if ! ssh fleur-debian "test ! -e '${DEST}/Caddyfile.fleur-prod'"; then
  echo "ERROR: refusing to overwrite storage: ${DEST} holds production, or it could not be checked." >&2
  exit 1
fi

echo "1. Packing notebook rent-prod_storage-data with --xattrs via debian:bookworm-slim..."
docker run --rm \
  -v rent-prod_storage-data:/src:ro \
  -v "${OUT_DIR}:/out" \
  debian:bookworm-slim \
  tar --xattrs --xattrs-include='*' -C /src -czf /out/rent_storage_xattrs.tar.gz .

echo "Archive size: $(du -h "${ARCHIVE}" | cut -f1)"

echo "2. Extracting onto fleur-debian rent-prod_storage-data preserving xattrs..."
ssh fleur-debian "rm -rf /var/lib/docker/volumes/rent-prod_storage-data/_data/* && tar --xattrs --xattrs-include='*' -xzpf - -C /var/lib/docker/volumes/rent-prod_storage-data/_data" < "${ARCHIVE}"

echo "3. Verifying xattrs in container..."
ssh fleur-debian "docker exec rent-prod-storage-1 ls -la /var/lib/storage/stub/stub/avatars/"
