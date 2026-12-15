#!/usr/bin/env bash
set -euo pipefail

# Prints live health, RAM, disk, battery, and Docker stats from Xiaomi fleur.

ssh fleur-debian 'bash -s' <<'REMOTE'
set -euo pipefail
echo "=== Memory ==="
free -h
echo "=== Disk ==="
df -h / /var/lib/docker
echo "=== Containers ==="
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
echo "=== Docker Stats ==="
docker stats --no-stream --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}"
echo "=== Battery & Thermal ==="
cat /sys/class/power_supply/battery/status /sys/class/power_supply/battery/capacity /sys/class/power_supply/battery/temp 2>/dev/null | tr '\n' ' '
echo ""
REMOTE
