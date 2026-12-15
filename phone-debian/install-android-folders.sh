#!/usr/bin/env bash
# Installs the /sdcard boot mount, applies it to the running Debian namespace and
# creates the ~/profile links, without a reboot. Fails if Docker state changes.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
. "$DIR/lib-fleur-adb.sh"
DEST=/data/local/debian-scripts
SSH_HOST="${FLEUR_SSH_HOST:-xiaomi}"

state() {
  root 'p=$(pidof dockerd); echo "dockerd=$p containerd=$(pidof containerd) containers=$(nsenter -t $p -m -- /usr/bin/docker ps -q | wc -l)"'
}

before="$(state)"
echo "before: $before"

push_root "$DIR/mount-debian.sh" "$DEST/mount-debian.sh"
ssh "$SSH_HOST" bash -s <"$DIR/apply-sdcard-live.sh"
ssh "$SSH_HOST" bash -s <"$DIR/link-android-folders.sh"

after="$(state)"
echo "after:  $after"
[ "$before" = "$after" ] || { echo "ERROR: Docker state changed" >&2; exit 1; }
