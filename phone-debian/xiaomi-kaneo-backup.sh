#!/usr/bin/env bash
set -euo pipefail
umask 077

# Nightly custom-format pg_dump backup of the Xiaomi Kaneo database -> /mnt/btrfs/afmpjr/backups/kaneo/
# Keeps the newest 14 dumps and fails loudly if pg_dump or pg_restore --list fails.

BACKUP_DIR="/mnt/btrfs/afmpjr/backups/kaneo"
mkdir -p "${BACKUP_DIR}"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
tmp="${BACKUP_DIR}/.kaneo-${stamp}.dump.tmp"
out="${BACKUP_DIR}/kaneo-${stamp}.dump"

ssh fleur-debian "docker exec -u postgres kaneo-postgres pg_dump -U postgres -Fc kaneo" > "${tmp}"
test -s "${tmp}"
pg_restore --list "${tmp}" >/dev/null
mv -f "${tmp}" "${out}"
chmod 600 "${out}"

dump_size="$(du -h "${out}" | cut -f1)"
ssh fleur-debian "printf '%s %s\n' '${stamp}' '${dump_size}' > /data/local/srv/kaneo/.last-backup" >/dev/null 2>&1 || true

# Prune older dumps keeping newest 14
mapfile -t dumps < <(find "${BACKUP_DIR}" -maxdepth 1 -type f -name 'kaneo-*.dump' -printf '%f\n' | sort -r)
if [ "${#dumps[@]}" -gt 14 ]; then
  for old in "${dumps[@]:14}"; do
    rm -f -- "${BACKUP_DIR}/${old}"
  done
fi

echo "XIAOMI_KANEO_BACKUP_OK ${out} ($(du -h "${out}" | cut -f1))"
