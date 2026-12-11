#!/bin/bash
set -euo pipefail

#
# Install & deploy script for bare-metal inbound WireGuard server (wg0)
# + split-horizon dnsmasq (bound strictly to wg0 at 10.66.66.1) on Rocky Linux.
#
# Usage:
#   sudo ./baremetal/scripts/install-wireguard.sh [duckdns_domain]
#
# If [duckdns_domain] is omitted, it is read automatically from /etc/caddy/caddy.env.
#
# What it does:
#   1. Installs wireguard-tools, dnsmasq, and qrencode (via DNF/EPEL).
#   2. Generates server keys & /etc/wireguard/wg0.conf (only if not already present).
#   3. Configures dnsmasq on wg0 (10.66.66.1) so *.<domain>.duckdns.org resolves to
#      10.66.66.1 over WireGuard while public DuckDNS stays on your home WAN IP.
#   4. Configures firewalld:
#        - default zone: 51820/udp (WireGuard handshake)
#        - dedicated 'wireguard' zone on wg0: dns (53), https (443), ssh (22)
#   5. Enables and starts wg-quick@wg0.service and dnsmasq.service.
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BAREMETAL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
WG_PORT=51820
WG_SERVER_IP="10.66.66.1"
WG_SUBNET="${WG_SERVER_IP}/24"

# 1. Require root execution
if [ "$EUID" -ne 0 ]; then
  echo "ERROR: This script must be run as root or with sudo:"
  echo "  sudo $0 [duckdns_domain]"
  exit 1
fi

# 2. DuckDNS subdomain (defaults to fuckoleary)
DUCKDNS_DOMAIN="${1:-fuckoleary}"

echo "==> Installing inbound WireGuard + split-horizon dnsmasq"
echo "    DuckDNS domain: ${DUCKDNS_DOMAIN}.duckdns.org"
echo "    WG interface:   wg0 (${WG_SUBNET}, UDP ${WG_PORT})"

# 3. Install required packages & ensure WireGuard kernel module is loaded
dnf install -y wireguard-tools dnsmasq qrencode
modprobe wireguard || true

# 4. Generate server keys and /etc/wireguard/wg0.conf (idempotent — never overwrite existing)
umask 077
mkdir -p /etc/wireguard/clients

if [ ! -f /etc/wireguard/wg0.conf ]; then
  echo "==> Generating WireGuard server keypair and /etc/wireguard/wg0.conf..."
  SERVER_PRIV="$(wg genkey)"

  # Compute public key cleanly in memory without writing to temporary files
  SERVER_PUB="$(printf '%s' "${SERVER_PRIV}" | wg pubkey)"

  printf '%s\n' "${SERVER_PRIV}" > /etc/wireguard/server_private.key
  printf '%s\n' "${SERVER_PUB}"  > /etc/wireguard/server_public.key
  chmod 600 /etc/wireguard/server_private.key
  chmod 644 /etc/wireguard/server_public.key

  cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${WG_SUBNET}
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV}
EOF
  chmod 600 /etc/wireguard/wg0.conf
  echo "    Created /etc/wireguard/wg0.conf (server public key: ${SERVER_PUB})"
else
  echo "==> Preserving existing /etc/wireguard/wg0.conf."
fi

# 5. Deploy split-horizon dnsmasq config + systemd ordering drop-in
echo "==> Deploying dnsmasq split-horizon DNS config for wg0..."
mkdir -p /etc/dnsmasq.d /etc/systemd/system/dnsmasq.service.d

cp -v "${BAREMETAL_DIR}/etc/dnsmasq.d/wireguard.conf" /etc/dnsmasq.d/wireguard.conf
chmod 644 /etc/dnsmasq.d/wireguard.conf

# Ensure /etc/dnsmasq.conf loads /etc/dnsmasq.d/
if ! grep -Eq '^[[:space:]]*conf-dir=/etc/dnsmasq\.d' /etc/dnsmasq.conf; then
  echo "Adding 'conf-dir=/etc/dnsmasq.d' to /etc/dnsmasq.conf"
  echo "conf-dir=/etc/dnsmasq.d,.rpmnew,.rpmsave,.rpmorig" >> /etc/dnsmasq.conf
fi

cp -v "${BAREMETAL_DIR}/etc/systemd/system/dnsmasq.service.d/override.conf" \
  /etc/systemd/system/dnsmasq.service.d/override.conf
chmod 644 /etc/systemd/system/dnsmasq.service.d/override.conf

dnsmasq --test

# 6. Configure firewalld (if active)
if systemctl is-active --quiet firewalld; then
  echo "==> Configuring firewalld..."
  # Open WireGuard UDP port on default zone (forward ONLY 51820/udp on your router)
  firewall-cmd --add-port="${WG_PORT}/udp" --permanent

  # Dedicated 'wireguard' zone for wg0: allows DNS (53), HTTPS/Caddy (443), and SSH (22)
  # Port 53 is intentionally NOT opened on the default/LAN zone
  if ! firewall-cmd --get-zones | grep -qw wireguard; then
    firewall-cmd --permanent --new-zone=wireguard
  fi
  firewall-cmd --permanent --zone=wireguard --add-interface=wg0
  firewall-cmd --permanent --zone=wireguard --add-service=dns
  firewall-cmd --permanent --zone=wireguard --add-service=https
  firewall-cmd --permanent --zone=wireguard --add-service=ssh
  firewall-cmd --reload
  echo "    Opened ${WG_PORT}/udp on default zone; assigned wg0 to 'wireguard' zone (dns, https, ssh)."
else
  echo "==> Notice: firewalld is not active. Skipping firewall configuration."
fi

# 7. Enable & start WireGuard first, then dnsmasq
echo "==> Enabling and starting wg-quick@wg0 and dnsmasq..."
systemctl daemon-reload
systemctl enable --now wg-quick@wg0.service

# Ensure runtime wg0 interface is bound to the 'wireguard' zone immediately
if systemctl is-active --quiet firewalld; then
  firewall-cmd --zone=wireguard --change-interface=wg0 2>/dev/null || true
fi

systemctl enable --now dnsmasq.service
systemctl restart dnsmasq.service

echo ""
echo "==> WireGuard + dnsmasq deployment complete!"
echo ""
echo "Next steps:"
echo "  1. On your home router, forward UDP port ${WG_PORT} -> this server's LAN IP."
echo "     (Do NOT forward TCP 80 or 443.)"
echo "  2. Generate a phone/laptop peer & QR code:"
echo "       sudo ./baremetal/scripts/wg-add-peer.sh iphone"
echo "  3. Verify DNS & WireGuard status:"
echo "       sudo wg show"
echo "       dig @${WG_SERVER_IP} jf.${DUCKDNS_DOMAIN}.duckdns.org +short"
