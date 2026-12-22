#!/system/bin/sh
# Hysteresis battery guard for Xiaomi fleur (MT6781) 24/7 server:
# keeps Li-Ion capacity between 75% and 95% to prevent swelling/wear from 100% float charging.

umask 022

LOCK="/dev/.fleur-battery-guard.lock"
BAT="/sys/class/power_supply/battery"
HIGH=95
LOW=75

# Single instance guard via mkdir atomic lock
if ! mkdir "$LOCK" 2>/dev/null; then
  OLD_PID="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
    exit 0
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo "$$" > "$LOCK/pid"

# Wait until sysfs appears on early boot
i=0
while [ ! -r "$BAT/capacity" ] && [ "$i" -lt 30 ]; do
  sleep 2
  i=$((i + 1))
done

while true; do
  cap="$(cat "$BAT/capacity" 2>/dev/null || echo 50)"
  chg="$(cat "$BAT/charging_enabled" 2>/dev/null || echo 1)"

  if [ "$cap" -ge "$HIGH" ] 2>/dev/null && [ "$chg" != "0" ]; then
    echo 0 > "$BAT/charging_enabled" 2>/dev/null || true
  elif [ "$cap" -le "$LOW" ] 2>/dev/null && [ "$chg" != "1" ]; then
    echo 1 > "$BAT/charging_enabled" 2>/dev/null || true
  fi

  sleep 60
done
