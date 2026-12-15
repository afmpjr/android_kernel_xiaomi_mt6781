#!/usr/bin/env bash
# Installs the boot notice on the phone and runs the boot script without a
# reboot, which sends the notice for the current boot if none was sent yet.
# Fails if dockerd restarts or the container count changes.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
. "$DIR/lib-fleur-adb.sh"
DEST=/data/local/debian-scripts

state() {
  root 'p=$(pidof dockerd); echo "dockerd=$p containerd=$(pidof containerd) containers=$(nsenter -t $p -m -- /usr/bin/docker ps -q | wc -l)"'
}

# The boot script restarts an unresponsive Docker: refuse to run it in that case
root 'nsenter -t $(pidof dockerd) -m -- /usr/bin/docker info >/dev/null 2>&1' ||
  { echo "ERROR: Docker is not healthy, nothing installed" >&2; exit 1; }
before="$(state)"
echo "before: $before"

for f in start-fleur-server.sh fleur-boot-notify.py; do
  push_root "$DIR/$f" "$DEST/$f"
done
root "sh $DEST/start-fleur-server.sh"

after="$(state)"
echo "after:  $after"
[ "$before" = "$after" ] || { echo "ERROR: Docker state changed" >&2; exit 1; }
