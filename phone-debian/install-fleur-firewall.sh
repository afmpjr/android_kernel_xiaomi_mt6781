#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
. "${DIR}/lib-fleur-adb.sh"

scp -q "${DIR}/fleur-firewall.sh" fleur-debian:/usr/local/sbin/fleur-firewall.sh
ssh fleur-debian "chmod 0755 /usr/local/sbin/fleur-firewall.sh && chown 0:0 /usr/local/sbin/fleur-firewall.sh && /usr/local/sbin/fleur-firewall.sh && iptables -L FLEUR-LAN-GUARD -v -n"

if adb -s "${SERIAL}" get-state >/dev/null 2>&1; then
  push_root "${DIR}/start-fleur-server.sh" /data/local/debian-scripts/start-fleur-server.sh
  echo "BOOT_SCRIPT_SYNCED_VIA_ADB"
else
  echo "INFO: ADB device ${SERIAL} not connected; boot script update in /data/local/debian-scripts/start-fleur-server.sh skipped for now"
fi
