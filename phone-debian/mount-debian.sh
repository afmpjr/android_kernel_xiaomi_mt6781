#!/system/bin/sh
set -eu
umask 022

RF="/data/local/debian"
# Extracted as root: must not come from a directory the shell user can write
TAR="/data/local/debian-scripts/debian12-bookworm-arm64.tar.gz"

if [ ! -x "$RF/usr/bin/dpkg" ]; then
  if [ ! -f "$TAR" ]; then
    echo "ERRO: rootfs tarball não encontrado em $TAR" >&2
    exit 1
  fi
  mkdir -p "$RF"
  tar --numeric-owner -xzf "$TAR" -C "$RF"
  rm -f "$RF/.dockerenv"
fi

echo "fleur" > "$RF/etc/hostname"
cat > "$RF/etc/hosts" <<'EOF'
127.0.0.1 localhost fleur
::1 localhost ip6-localhost ip6-loopback
EOF

cat > "$RF/etc/resolv.conf" <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

mkdir -p "$RF/proc" "$RF/sys" "$RF/dev" "$RF/dev/pts" "$RF/dev/shm" \
         "$RF/run" "$RF/run/sshd" "$RF/tmp" "$RF/sys/fs/cgroup" "$RF/sdcard" \
         "$RF/var/lib/docker" "$RF/var/lib/containerd"
chmod 1777 "$RF/tmp" "$RF/dev/shm"

DOCKER_IMG="$RF/var/lib/docker-data.img"
if [ ! -f "$DOCKER_IMG" ]; then
  truncate -s 32G "$DOCKER_IMG"
  mkfs.ext4 -F -b 4096 -O ^orphan_file,^metadata_csum_seed -L docker-data "$DOCKER_IMG"
fi

is_mounted() {
  grep -qs " $1 " /proc/mounts
}

# Make $RF its own mountpoint BEFORE submounts so pivot_root preserves everything cleanly
is_mounted "$RF"                || mount --bind "$RF" "$RF"
is_mounted "$RF/proc"           || mount -t proc proc "$RF/proc"
is_mounted "$RF/sys"            || mount -t sysfs sysfs "$RF/sys"
is_mounted "$RF/dev"            || mount --bind /dev "$RF/dev"
mkdir -p "$RF/dev/pts" "$RF/dev/shm"
is_mounted "$RF/dev/pts"        || mount --bind /dev/pts "$RF/dev/pts"
is_mounted "$RF/dev/shm"        || mount -t tmpfs -o rw,nosuid,nodev,size=256m tmpfs "$RF/dev/shm"
chmod 1777 "$RF/dev/shm"
is_mounted "$RF/run"            || mount -t tmpfs -o rw,nosuid,nodev,mode=0755,size=128m tmpfs "$RF/run"
mkdir -p "$RF/run/sshd"
chown 0:0 "$RF/run/sshd"
chmod 0755 "$RF/run/sshd"
is_mounted "$RF/tmp"            || mount -t tmpfs -o rw,nosuid,nodev,size=512m tmpfs "$RF/tmp"
is_mounted "$RF/sys/fs/cgroup"  || mount --bind /sys/fs/cgroup "$RF/sys/fs/cgroup"
# Android shared storage. /storage/emulated/0 is still an empty tmpfs this early in
# the boot, so bind the backing directory. A failure here must never stop the boot.
MEDIA="/data/media/0"
if [ -d "$MEDIA" ] && [ "$(stat -c %d:%i "$MEDIA")" != "$(stat -c %d:%i "$RF/sdcard")" ]; then
  mount --bind "$MEDIA" "$RF/sdcard" || echo "WARN: could not mount $MEDIA on $RF/sdcard"
fi
if ! is_mounted "$RF/var/lib/docker"; then
  rm -rf "$RF/var/lib/docker"/*
  LOOP_DEV=$(losetup -f)
  chroot "$RF" /sbin/losetup -b 4096 --direct-io=on "$LOOP_DEV" /var/lib/docker-data.img
  mount -t ext4 -o rw,noatime "$LOOP_DEV" "$RF/var/lib/docker"
fi
mkdir -p "$RF/var/lib/docker/containerd"
is_mounted "$RF/var/lib/containerd" || mount --bind "$RF/var/lib/docker/containerd" "$RF/var/lib/containerd"

echo "MOUNTS_OK"
