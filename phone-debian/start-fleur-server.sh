#!/system/bin/sh
set -eu
# Magisk service.d runs with umask 000; daemons and directories must not inherit it.
umask 022

RF="/data/local/debian"
SCRIPT_DIR="/data/local/debian-scripts"
GUARD="/usr/local/sbin/fleur-sshd-guard.sh"
DEB_PATH="PATH=/usr/sbin:/usr/bin:/sbin:/bin"
NOTIFY="/usr/local/sbin/fleur-boot-notify.py"

install_guard() {
  mkdir -p "$RF/usr/local/sbin" &&
    cp "$SCRIPT_DIR/fleur-sshd-guard.sh" "$RF$GUARD" &&
    chmod 0755 "$RF$GUARD"
}

# One Telegram notice per boot. Detached on exit, so a failed boot is reported too
# and a slow network never delays the boot. The notifier deduplicates by boot_id.
notify_boot() {
  rc=$?
  cp "$SCRIPT_DIR/fleur-boot-notify.py" "$RF$NOTIFY" && chmod 0755 "$RF$NOTIFY" || return 0
  pid="$(pidof dockerd 2>/dev/null | awk '{print $1}')" || pid=""
  if [ -n "$pid" ]; then
    enter="nsenter -t $pid -m --"
  else
    enter="chroot $RF"
  fi
  $enter /usr/bin/env -i HOME=/root "$DEB_PATH" \
    TZ="$(getprop persist.sys.timezone)" \
    FLEUR_BOOT_ID="$(cat /proc/sys/kernel/random/boot_id)" \
    FLEUR_BOOT_EPOCH="$(awk '/^btime/ {print $2}' /proc/stat)" \
    FLEUR_BOOT_RC="$rc" \
    /bin/bash -c "setsid /usr/bin/python3 $NOTIFY </dev/null >>/var/log/fleur-boot-notify.log 2>&1 &" ||
    echo "ERROR: could not launch fleur-boot-notify.py"
}
trap notify_boot EXIT

# A running dockerd means the Debian namespace already exists. Do not remount from here.
DOCKERD_PID="$(pidof dockerd 2>/dev/null | awk '{print $1}')" || DOCKERD_PID=""
in_debian() {
  nsenter -t "$DOCKERD_PID" -m -- /usr/bin/env -i "$DEB_PATH" "$@"
}
DOCKER_HEALTHY=0
if [ -n "$DOCKERD_PID" ] && in_debian docker info >/dev/null 2>&1; then
  DOCKER_HEALTHY=1
else
  sh "$SCRIPT_DIR/mount-debian.sh"
fi

# Fix Android policy routing & oem_fwd so Docker bridge traffic (docker0 / br-*) forwards via wlan0
echo 1 > /proc/sys/net/ipv4/ip_forward
ip rule show | grep -q "^17499:" || ip rule add from all to 172.16.0.0/12 lookup main pref 17499
ip rule show | grep -q "^17500:" || ip rule add from 172.16.0.0/12 lookup wlan0 pref 17500
ip rule show | grep -q "^17501:" || ip rule add iif docker0 lookup wlan0 pref 17501
iptables -C oem_fwd -i docker0 -j ACCEPT 2>/dev/null || iptables -I oem_fwd -i docker0 -j ACCEPT
iptables -C oem_fwd -o docker0 -j ACCEPT 2>/dev/null || iptables -I oem_fwd -o docker0 -j ACCEPT
iptables -C oem_fwd -i br-+ -j ACCEPT 2>/dev/null || iptables -I oem_fwd -i br-+ -j ACCEPT
iptables -C oem_fwd -o br-+ -j ACCEPT 2>/dev/null || iptables -I oem_fwd -o br-+ -j ACCEPT

# Healthy Docker: only look after sshd, never restart production because of it
if [ "$DOCKER_HEALTHY" = 1 ]; then
  echo "=== Docker already running ==="
  install_guard || echo "ERROR: could not install fleur-sshd-guard.sh"
  SSHD_RC=0
  in_debian "$GUARD" --once || SSHD_RC=$?
  [ "$SSHD_RC" = 0 ] || echo "ERROR: sshd is down (rc=$SSHD_RC), see /var/log/sshd.log"
  in_debian /bin/bash -c "setsid $GUARD --daemon </dev/null >>/var/log/fleur-sshd-guard.log 2>&1 &"
  in_debian docker version --format "{{.Server.Version}}"
  exit "$SSHD_RC"
fi

install_guard || echo "ERROR: could not install fleur-sshd-guard.sh"

# Docker is down or unresponsive: clean leftovers before launching a new namespace.
# The guard goes first so it cannot revive sshd in the old namespace.
pkill -f "fleur-sshd-guard.sh --daemon" 2>/dev/null || true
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
      umask 022
      mkdir -p /var/log

      # A failing sshd is reported but must not stop Docker from starting
      /usr/local/sbin/fleur-sshd-guard.sh --once || echo "ERROR: sshd is down (rc=$?), see /var/log/sshd.log"
      setsid /usr/local/sbin/fleur-sshd-guard.sh --daemon </dev/null >>/var/log/fleur-sshd-guard.log 2>&1 &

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
