#!/system/bin/sh
set -eu

RF="/data/local/debian"
SCRIPT_DIR="/data/local/debian-scripts"

sh "$SCRIPT_DIR/mount-debian.sh"

# Fix Android policy routing & oem_fwd so Docker bridge traffic (docker0 / br-*) forwards via wlan0
echo 1 > /proc/sys/net/ipv4/ip_forward
ip rule show | grep -q "^17499:" || ip rule add from all to 172.16.0.0/12 lookup main pref 17499
ip rule show | grep -q "^17500:" || ip rule add from 172.16.0.0/12 lookup wlan0 pref 17500
ip rule show | grep -q "^17501:" || ip rule add iif docker0 lookup wlan0 pref 17501
iptables -C oem_fwd -i docker0 -j ACCEPT 2>/dev/null || iptables -I oem_fwd -i docker0 -j ACCEPT
iptables -C oem_fwd -o docker0 -j ACCEPT 2>/dev/null || iptables -I oem_fwd -o docker0 -j ACCEPT
iptables -C oem_fwd -i br-+ -j ACCEPT 2>/dev/null || iptables -I oem_fwd -i br-+ -j ACCEPT
iptables -C oem_fwd -o br-+ -j ACCEPT 2>/dev/null || iptables -I oem_fwd -o br-+ -j ACCEPT

# If Debian sshd + dockerd are already running, verify & exit cleanly
if pgrep -f "/usr/sbin/sshd -f /etc/ssh/sshd_config" >/dev/null 2>&1 && \
   chroot "$RF" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin docker info >/dev/null 2>&1; then
  echo "=== Already Running ==="
  chroot "$RF" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin docker version --format "{{.Server.Version}}"
  exit 0
fi

# Clean any leftover daemon processes before launching clean pivot_root namespace
pkill -f "/usr/sbin/sshd -f /etc/ssh/sshd_config" 2>/dev/null || true
pkill -x dockerd 2>/dev/null || true
pkill -x containerd 2>/dev/null || true
sleep 1

# Start sshd, containerd, and dockerd inside a clean unshare+pivot_root mount namespace
mkdir -p "$RF/.old_root"
unshare -m /system/bin/sh -c '
  RF="$1"
  LD_SO="$RF/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1"
  LIB_PATH="$RF/lib/aarch64-linux-gnu:$RF/usr/lib/aarch64-linux-gnu"
  "$LD_SO" --library-path "$LIB_PATH" "$RF/bin/mount" --make-rprivate /
  cd "$RF"
  "$LD_SO" --library-path "$LIB_PATH" "$RF/usr/sbin/pivot_root" . .old_root
  exec /usr/bin/env -i HOME=/root TMPDIR=/tmp PATH=/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash -c '\''
      umount -l /.old_root 2>/dev/null || true
      mount --make-rshared / 2>/dev/null || true
      mkdir -p /run/sshd /var/log

      /usr/sbin/sshd -f /etc/ssh/sshd_config </dev/null >/var/log/sshd.log 2>&1

      rm -f /run/containerd/containerd.pid /run/containerd/containerd.sock
      nohup containerd </dev/null >/var/log/containerd.log 2>&1 &
      for i in 1 2 3 4 5 6 7 8 9 10; do
        [ -S /run/containerd/containerd.sock ] && break
        sleep 1
      done

      rm -f /var/run/docker.pid /var/run/docker.sock
      nohup dockerd --containerd /run/containerd/containerd.sock </dev/null >/var/log/dockerd.log 2>&1 &
      for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        docker info >/dev/null 2>&1 && break
        sleep 1
      done
      if [ -x /usr/local/sbin/fleur-firewall.sh ]; then
        /usr/local/sbin/fleur-firewall.sh >/var/log/fleur-firewall.log 2>&1 || true
      fi
      if [ -x /usr/local/sbin/start-alfred-bridges.sh ]; then
        /usr/local/sbin/start-alfred-bridges.sh >/var/log/alfred-bridges-boot.log 2>&1 || true
      fi
      if [ -x /usr/local/sbin/xiaomi-update-watch.sh ]; then
        setsid /usr/local/sbin/xiaomi-update-watch.sh --daemon </dev/null >/var/log/xiaomi-update-watch.log 2>&1 &
      fi
      if [ -x /usr/local/sbin/start-kaneo-dispatch.sh ]; then
        /usr/local/sbin/start-kaneo-dispatch.sh >/var/log/kaneo-dispatch-boot.log 2>&1 || true
      fi
    '\''
' -- "$RF"

echo "=== Services Status ==="
ps -C sshd,containerd,dockerd -o pid,comm 2>/dev/null || true
chroot "$RF" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin \
  /bin/bash -c 'ss -tlnp | grep 2222 || true; docker version --format "{{.Server.Version}}"'
