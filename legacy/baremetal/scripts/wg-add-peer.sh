#!/bin/bash
set -euo pipefail

#
# Generate a new split-tunnel WireGuard client peer, append it to /etc/wireguard/wg0.conf,
# live-reload wg0 without dropping existing connections, and print a QR code for mobile.
#
# Usage:
#   sudo ./baremetal/scripts/wg-add-peer.sh <peer-name> [duckdns_domain]
#
# Example:
#   sudo ./baremetal/scripts/wg-add-peer.sh iphone
#

PEER_NAME="${1:-}"
DUCKDNS_DOMAIN="${2:-}"
WG_CONF="/etc/wireguard/wg0.conf"
CLIENTS_DIR="/etc/wireguard/clients"
WG_PORT=51820
WG_SERVER_IP="10.66.66.1"

# 1. Require root execution
if [ "$EUID" -ne 0 ]; then
  echo "ERROR: This script must be run as root or with sudo:"
  echo "  sudo $0 <peer-name> [duckdns_domain]"
  exit 1
fi

# 2. Validate peer name
if [ -z "${PEER_NAME}" ] || ! [[ "${PEER_NAME}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Usage: sudo $0 <peer-name> [duckdns_domain]"
  echo "  peer-name may only contain letters, numbers, '-' and '_'."
  exit 1
fi

if [ ! -f "${WG_CONF}" ] || [ ! -f /etc/wireguard/server_public.key ]; then
  echo "ERROR: ${WG_CONF} not found. Run install-wireguard.sh first."
  exit 1
fi

CLIENT_CONF="${CLIENTS_DIR}/${PEER_NAME}.conf"
if [ -f "${CLIENT_CONF}" ]; then
  echo "ERROR: Peer '${PEER_NAME}' already exists at ${CLIENT_CONF}."
  echo "To re-display its QR code:"
  echo "  sudo qrencode -t ansiutf8 < ${CLIENT_CONF}"
  exit 1
fi

# 3. DuckDNS subdomain (defaults to fuckoleary)
DUCKDNS_DOMAIN="${2:-fuckoleary}"

# 4. Pick the next available IP in 10.66.66.2 .. 10.66.66.254
NEXT_OCTET=""
for octet in $(seq 2 254); do
  if ! grep -q "10\.66\.66\.${octet}/32" "${WG_CONF}"; then
    NEXT_OCTET="${octet}"
    break
  fi
done

# When converting this to ansible I would prefer to just statically define any and all wireguard IPs in an inventory files of some sort
if [ -z "${NEXT_OCTET}" ]; then
  echo "ERROR: No free IPs left in 10.66.66.0/24."
  exit 1
fi

PEER_IP="10.66.66.${NEXT_OCTET}"
SERVER_PUB="$(cat /etc/wireguard/server_public.key)"

# 5. Generate client keypair + preshared key
umask 077
CLIENT_PRIV="$(wg genkey)"
CLIENT_PUB="$(printf '%s' "${CLIENT_PRIV}" | wg pubkey)"
CLIENT_PSK="$(wg genpsk)"

# 6. Append peer to /etc/wireguard/wg0.conf
cat >> "${WG_CONF}" <<EOF

# Peer: ${PEER_NAME}
[Peer]
PublicKey = ${CLIENT_PUB}
PresharedKey = ${CLIENT_PSK}
AllowedIPs = ${PEER_IP}/32
EOF

# 7. Restart wg0 so the new peer is picked up
if systemctl is-active --quiet wg-quick@wg0.service; then
  systemctl restart wg-quick@wg0.service
fi

# 8. Write split-tunnel client config
mkdir -p "${CLIENTS_DIR}"
cat > "${CLIENT_CONF}" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${PEER_IP}/32
DNS = ${WG_SERVER_IP}

[Peer]
PublicKey = ${SERVER_PUB}
PresharedKey = ${CLIENT_PSK}
Endpoint = ${DUCKDNS_DOMAIN}.duckdns.org:${WG_PORT}
AllowedIPs = 10.66.66.0/24
PersistentKeepalive = 25
EOF
chmod 600 "${CLIENT_CONF}"

echo "==> Created peer '${PEER_NAME}' (${PEER_IP}/32)"
echo "    Saved client config to: ${CLIENT_CONF}"
echo ""
echo "Scan this QR code in the WireGuard mobile app (+ -> Scan from QR code):"
echo ""
qrencode -t ansiutf8 < "${CLIENT_CONF}"
