#!/usr/bin/env bash
# Exposes the Android shared storage (/data/media/0) on /sdcard of the RUNNING
# Debian namespace, without a reboot. Run as root inside Debian. Idempotent.
# At boot, mount-debian.sh does the same bind from the Android side.
#
# The Android tree is not reachable from this namespace and kernel 4.19 has no
# open_tree/move_mount, so userdata (the filesystem holding /) is mounted a second
# time on a private mountpoint, only long enough to bind media/0 from it.
set -euo pipefail

TARGET=/sdcard

current() { findmnt -n -o FSROOT --mountpoint "$TARGET" | tail -n1; }

if [ "$(current)" = /media/0 ]; then
  echo "SDCARD_OK (already mounted)"
  exit 0
fi

# / must be <userdata>/local/debian, otherwise media/0 is somewhere else
[ "$(findmnt -n -o FSROOT /)" = /local/debian ] || { echo "ERROR: unexpected root mount" >&2; exit 1; }
dev="$(findmnt -n -v -o SOURCE /)"
fstype="$(findmnt -n -o FSTYPE /)"

work="$(mktemp -d /run/fleur-media.XXXXXX)"
cleanup() {
  if mountpoint -q "$work/data"; then umount "$work/data"; fi
  if [ -d "$work/data" ]; then rmdir "$work/data"; fi
  if mountpoint -q "$work"; then umount "$work"; fi
  rmdir "$work"
}
trap cleanup EXIT

# Private parent: the temporary userdata mount must not propagate anywhere
mount --bind "$work" "$work"
mount --make-private "$work"
mkdir "$work/data"
mount -t "$fstype" -o nosuid,nodev,noatime "$dev" "$work/data"
[ -d "$work/data/media/0" ] || { echo "ERROR: media/0 not found" >&2; exit 1; }

# Drop the empty boot placeholder; if it is busy, the bind simply stacks over it
umount "$TARGET" 2>/dev/null || true
mount --bind "$work/data/media/0" "$TARGET"

[ "$(current)" = /media/0 ] || { echo "ERROR: $TARGET not mounted" >&2; exit 1; }
echo "SDCARD_OK"
