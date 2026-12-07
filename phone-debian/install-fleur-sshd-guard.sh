#!/usr/bin/env bash
# Installs the boot scripts and the sshd guard on the phone, then applies them
# without a reboot. Fails if dockerd restarts or the container count changes.
set -euo pipefail

SERIAL="${FLEUR_ADB_SERIAL:-SOCAAUSKL7WONBX8}"
DIR="$(cd "$(dirname "$0")" && pwd)"
DEST=/data/local/debian-scripts

root() { adb -s "$SERIAL" shell "su -c '$1'"; }
state() {
  root 'p=$(pidof dockerd); echo "dockerd=$p containers=$(nsenter -t $p -m -- /usr/bin/docker ps -q | wc -l)"'
}

before="$(state)"
echo "before: $before"

# Keep the first backup: a re-run must not overwrite the original scripts
root "[ -d $DEST/backup ] || { mkdir $DEST/backup && cp -p $DEST/*.sh $DEST/backup/; }"
for f in mount-debian.sh start-fleur-server.sh fleur-sshd-guard.sh; do
  adb -s "$SERIAL" push "$DIR/$f" "/data/local/tmp/$f" >/dev/null
  root "mv /data/local/tmp/$f $DEST/$f && chown 0:0 $DEST/$f && chmod 0755 $DEST/$f"
done

# Stop an older guard so the new version takes over
root 'pkill -f "[f]leur-sshd-guard.sh --daemon" || true'
sleep 1
root "sh $DEST/start-fleur-server.sh"

after="$(state)"
echo "after:  $after"
[ "$before" = "$after" ] || { echo "ERROR: Docker state changed" >&2; exit 1; }
