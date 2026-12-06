#!/usr/bin/env bash
set -euo pipefail

SERIAL="SOCAAUSKL7WONBX8"
LOCAL_SCRIPT="/mnt/dados/projects/fleur-kernel/phone-debian/98-fleur-battery-guard.sh"

adb -s "${SERIAL}" push "${LOCAL_SCRIPT}" /data/local/tmp/98-fleur-battery-guard.sh
adb -s "${SERIAL}" shell 'su -c "if [ -f /dev/.fleur-battery-guard.lock/pid ]; then kill \$(cat /dev/.fleur-battery-guard.lock/pid) 2>/dev/null || true; fi; rm -rf /dev/.fleur-battery-guard.lock; mv /data/local/tmp/98-fleur-battery-guard.sh /data/adb/service.d/98-fleur-battery-guard.sh && chmod 0755 /data/adb/service.d/98-fleur-battery-guard.sh && chown 0:0 /data/adb/service.d/98-fleur-battery-guard.sh"'
adb -s "${SERIAL}" shell -n 'su -c "sh -c \"setsid /data/adb/service.d/98-fleur-battery-guard.sh </dev/null >/dev/null 2>&1 &\""'
sleep 2
adb -s "${SERIAL}" shell 'su -c "PID=\$(cat /dev/.fleur-battery-guard.lock/pid 2>/dev/null || true); echo GUARD_PID=\$PID; [ -n \"\$PID\" ] && tr \"\\0\" \" \" < /proc/\$PID/cmdline && echo; cat /sys/class/power_supply/battery/charging_enabled /sys/class/power_supply/battery/status /sys/class/power_supply/battery/capacity | tr \"\\n\" \" \"; echo"'
