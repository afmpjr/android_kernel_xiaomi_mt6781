#!/usr/bin/env bash
# Links the standard Android folders into ~/profile. Run as root inside Debian.
# Idempotent. Never removes anything but an empty directory or a symlink.
set -euo pipefail

PROFILE="${PROFILE_DIR:-/root/profile}"
SDCARD="${SDCARD_DIR:-/sdcard}"
FOLDERS="Alarms Audiobooks DCIM Documents Download Movies Music Notifications Pictures Podcasts Recordings Ringtones"

mkdir -p "$PROFILE"
rc=0
for folder in $FOLDERS; do
  name="${folder,,}"
  [ "$folder" = Download ] && name=downloads
  link="$PROFILE/$name"
  if [ -d "$link" ] && [ ! -L "$link" ]; then
    rmdir "$link" 2>/dev/null || { echo "SKIPPED: $link is a non-empty directory" >&2; rc=1; continue; }
  elif [ -e "$link" ] && [ ! -L "$link" ]; then
    echo "SKIPPED: $link already exists and is not a link" >&2
    rc=1
    continue
  fi
  ln -sfn "$SDCARD/$folder" "$link"
done
[ "$rc" = 0 ] && echo "LINKS_OK"
exit "$rc"
