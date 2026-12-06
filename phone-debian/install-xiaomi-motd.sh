#!/usr/bin/env bash
set -euo pipefail

# Install Xiaomi SSH MOTD (option C detailed), disable duplicate PrintMotd notice,
# seed kaneo backup stamp, and alias Starship hostname localhost -> xiaomi.

KANEO_LATEST="$(find /mnt/btrfs/afmpjr/backups/kaneo -maxdepth 1 -type f -name 'kaneo-*.dump' -printf '%f\t%s\n' | sort -r | head -n1 || true)"
KANEO_STAMP=""
if [[ -n "${KANEO_LATEST}" ]]; then
  fname="${KANEO_LATEST%%$'\t'*}"
  fsize_bytes="${KANEO_LATEST#*$'\t'}"
  raw_stamp="${fname#kaneo-}"
  raw_stamp="${raw_stamp%.dump}"
  fsize_h="$(numfmt --to=iec-i --suffix=B "${fsize_bytes}" | sed 's/iB//')"
  KANEO_STAMP="${raw_stamp} ${fsize_h}"
fi

scp -q /mnt/dados/projects/fleur-kernel/phone-debian/10-xiaomi-status fleur-debian:/etc/update-motd.d/10-xiaomi-status

ssh fleur-debian "KANEO_STAMP='${KANEO_STAMP}' bash -s" <<'REMOTE'
set -euo pipefail

chmod 0755 /etc/update-motd.d/10-xiaomi-status
rm -f /etc/update-motd.d/10-uname

# Remove duplicate legal boilerplate (pam_motd.so noupdate + sshd PrintMotd yes printed /etc/motd twice)
# and suppress noisy external "Last login:" line (now shown neatly inside the MOTD card)
truncate -s 0 /etc/motd
sed -i 's/^PrintMotd yes/PrintMotd no/' /etc/ssh/sshd_config.d/99-fleur.conf
if ! grep -q '^PrintMotd no' /etc/ssh/sshd_config.d/99-fleur.conf; then
  printf 'PrintMotd no\n' >> /etc/ssh/sshd_config.d/99-fleur.conf
fi
sed -i 's/^PrintLastLog yes/PrintLastLog no/' /etc/ssh/sshd_config.d/99-fleur.conf
if ! grep -q '^PrintLastLog no' /etc/ssh/sshd_config.d/99-fleur.conf; then
  printf 'PrintLastLog no\n' >> /etc/ssh/sshd_config.d/99-fleur.conf
fi

# Test sshd config and reload main listener
/usr/sbin/sshd -t -f /etc/ssh/sshd_config
if [[ -s /run/sshd.pid ]]; then
  kill -HUP "$(cat /run/sshd.pid)"
fi

# Seed Kaneo last-backup marker if present
if [[ -n "${KANEO_STAMP:-}" ]]; then
  printf '%s\n' "${KANEO_STAMP}" > /data/local/srv/kaneo/.last-backup
fi

# Update Starship prompt to show 'xiaomi' instead of 'localhost' without altering Android UTS hostname
python3 - <<'PY'
from pathlib import Path

cfg_path = Path("/root/.config/starship.toml")
cfg = cfg_path.read_text(encoding="utf-8") if cfg_path.is_file() else ""
if "[hostname]" not in cfg:
    cfg = cfg.rstrip() + '\n\n[hostname]\nssh_only = false\naliases = { "localhost" = "xiaomi" }\n'
    cfg_path.write_text(cfg, encoding="utf-8")
PY

# Verify MOTD output cleanly
/etc/update-motd.d/10-xiaomi-status
REMOTE
