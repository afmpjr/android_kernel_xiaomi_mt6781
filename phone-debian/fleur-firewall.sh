#!/usr/bin/env bash
set -euo pipefail

# Restrict inbound Wi-Fi (wlan0) access on Xiaomi to the notebook LAN IP,
# key-only SSH rescue from the local subnet, DHCP/ICMP, and established replies.
# Covers both host INPUT and Docker FORWARD (DOCKER-USER).

LAN_IFACE="${FLEUR_LAN_IFACE:-wlan0}"
ALLOWED_IPS="${FLEUR_ALLOWED_LAN_IPS:-192.168.1.61/32}"
RESCUE_SSH_CIDR="${FLEUR_RESCUE_SSH_CIDR:-192.168.1.0/24}"
SSH_PORT="${FLEUR_SSH_PORT:-2222}"
CHAIN="FLEUR-LAN-GUARD"
CHAIN6="FLEUR-LAN6-GUARD"

iptables -N "${CHAIN}" 2>/dev/null || true
iptables -F "${CHAIN}"

iptables -A "${CHAIN}" ! -i "${LAN_IFACE}" -j RETURN
iptables -A "${CHAIN}" -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
for ip in ${ALLOWED_IPS}; do
  iptables -A "${CHAIN}" -s "${ip}" -j RETURN
done
if [[ -n "${RESCUE_SSH_CIDR}" ]]; then
  iptables -A "${CHAIN}" -s "${RESCUE_SSH_CIDR}" -p tcp --dport "${SSH_PORT}" -j RETURN
fi
iptables -A "${CHAIN}" -p udp --sport 67 --dport 68 -j RETURN
iptables -A "${CHAIN}" -p icmp -j RETURN
iptables -A "${CHAIN}" -j DROP

iptables -C INPUT -j "${CHAIN}" 2>/dev/null || iptables -I INPUT 1 -j "${CHAIN}"
if iptables -L DOCKER-USER >/dev/null 2>&1; then
  iptables -C DOCKER-USER -j "${CHAIN}" 2>/dev/null || iptables -I DOCKER-USER 1 -j "${CHAIN}"
fi

ip6tables -N "${CHAIN6}" 2>/dev/null || true
ip6tables -F "${CHAIN6}"

ip6tables -A "${CHAIN6}" ! -i "${LAN_IFACE}" -j RETURN
ip6tables -A "${CHAIN6}" -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
ip6tables -A "${CHAIN6}" -p ipv6-icmp -j RETURN
ip6tables -A "${CHAIN6}" -p udp --sport 547 --dport 546 -j RETURN
ip6tables -A "${CHAIN6}" -j DROP

ip6tables -C INPUT -j "${CHAIN6}" 2>/dev/null || ip6tables -I INPUT 1 -j "${CHAIN6}"
if ip6tables -L DOCKER-USER >/dev/null 2>&1; then
  ip6tables -C DOCKER-USER -j "${CHAIN6}" 2>/dev/null || ip6tables -I DOCKER-USER 1 -j "${CHAIN6}"
fi

echo "FLEUR_FIREWALL_OK"
