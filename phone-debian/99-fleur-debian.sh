#!/system/bin/sh
# Magisk service.d autostart for Fleur Debian 12 + Docker + SSH server

export PATH=/system/bin:/system/xbin:/vendor/bin
# Magisk service.d runs with umask 000
umask 022

(
  i=0
  while [ "$i" -lt 60 ]; do
    if [ "$(/system/bin/getprop sys.boot_completed)" = "1" ] && /system/bin/ip route show table wlan0 2>/dev/null | /system/bin/grep -q "^default"; then
      break
    fi
    i=$((i + 1))
    /system/bin/sleep 2
  done

  echo "fleur_server" > /sys/power/wake_lock 2>/dev/null || true
  /system/bin/sh /data/local/debian-scripts/start-fleur-server.sh > /data/adb/fleur-boot.log 2>&1
) &
