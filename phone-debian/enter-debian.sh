#!/system/bin/sh
set -eu

RF="/data/local/debian"
sh /data/local/debian-scripts/mount-debian.sh >/dev/null
exec chroot "$RF" /usr/bin/env -i HOME=/root TERM="${TERM:-xterm-256color}" \
  PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -l
