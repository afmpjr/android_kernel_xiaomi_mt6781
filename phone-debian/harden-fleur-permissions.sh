#!/system/bin/sh
# Removes non-root write access from everything root executes on the Fleur phone.
# Idempotent; changes ownership and modes only and restarts nothing.
set -eu

SCRIPTS=/data/local/debian-scripts
SERVICE_D=/data/adb/service.d
RF=/data/local/debian

# fix_tree DIR [own]: drop group/other write; with "own", also hand it to root
fix_tree() {
  [ -d "$1" ] || return 0
  if [ "${2:-}" = own ]; then
    find "$1" -xdev \( ! -user 0 -o ! -group 0 \) -exec chown -h 0:0 {} +
  fi
  find "$1" -xdev ! -type l \( -perm -0020 -o -perm -0002 \) -exec chmod go-w {} +
}

fix_tree "$SCRIPTS" own
fix_tree "$SERVICE_D" own
fix_tree "$RF/root/projects/scripts" own
fix_tree "$RF/data/local/projects" own
# Container data may belong to a container user: modes only
fix_tree "$RF/data/local/srv/alfred"
fix_tree "$RF/data/local/srv/wa-links/repo"

# /run is a tmpfs mounted 1777 by older versions of mount-debian.sh
if grep -qs " $RF/run tmpfs " /proc/mounts; then
  chmod 0755 "$RF/run"
fi
# Created by the battery guard under the Magisk umask 000
fix_tree /dev/.fleur-battery-guard.lock

echo "PERMISSIONS_OK"
