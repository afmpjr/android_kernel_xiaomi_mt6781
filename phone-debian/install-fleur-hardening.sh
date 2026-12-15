#!/usr/bin/env bash
# Installs the boot scripts root-owned and hardens permissions, without a reboot.
# Does not run the boot script. Fails if dockerd/containerd or the containers change.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
. "$DIR/lib-fleur-adb.sh"
DEST=/data/local/debian-scripts

state() {
  root 'p=$(pidof dockerd); echo "dockerd=$p containerd=$(pidof containerd) containers=$(nsenter -t $p -m -- /usr/bin/docker ps -q | wc -l)"'
}

before="$(state)"
echo "before: $before"

# Lock the directory first, so nothing can be swapped while files are installed
root "chown 0:0 $DEST && chmod 0755 $DEST"
for f in start-fleur-server.sh mount-debian.sh enter-debian.sh fleur-sshd-guard.sh fleur-boot-notify.py setup-debian-docker.sh harden-fleur-permissions.sh; do
  push_root "$DIR/$f" "$DEST/$f"
done
push_root "$DIR/authorized_keys" "$DEST/authorized_keys" 0644
for f in 98-fleur-battery-guard.sh 99-fleur-debian.sh; do
  push_root "$DIR/$f" "/data/adb/service.d/$f"
done
root "sh $DEST/harden-fleur-permissions.sh"

after="$(state)"
echo "after:  $after"
[ "$before" = "$after" ] || { echo "ERROR: Docker state changed" >&2; exit 1; }
