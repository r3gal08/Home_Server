#!/bin/bash
set -euo pipefail

#
# Install & deploy script for bare-metal Caddy reverse proxy (with DuckDNS DNS-01)
# on Rocky Linux / RHEL-family systems.
#
# Usage:
#   sudo ./baremetal/scripts/install-caddy.sh [--upgrade-binary]
#
# What it does:
#   1. Installs the base Caddy package (via EPEL) to scaffold the caddy user,
#      /var/lib/caddy, base caddy.service unit, and SELinux defaults.
#   2. Downloads the official Caddy binary built with github.com/caddy-dns/duckdns to
#      /usr/local/bin/caddy (kept separate from /usr/bin/caddy so dnf upgrades never clobber it).
#   3. Configures SELinux (httpd_can_network_connect) and firewalld (443/tcp only).
#   4. Deploys /etc/caddy/Caddyfile, /etc/caddy/conf.d/*.caddy, /etc/caddy/caddy.env (if missing),
#      and /etc/systemd/system/caddy.service.d/override.conf.
#

# Pass --upgrade-binary to update the custom /usr/local/bin/caddy binary
# (Caddy + caddy-dns/duckdns), since dnf upgrade only updates the unused base RPM.
UPGRADE_BINARY=false
if [ "${1:-}" = "--upgrade-binary" ]; then
  UPGRADE_BINARY=true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BAREMETAL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 1. Require root execution
if [ "$EUID" -ne 0 ]; then
  echo "ERROR: This script must be run as root or with sudo:"
  echo "  sudo $0 [--upgrade-binary]"
  exit 1
fi

# 2. Install base Caddy package (if not already installed)
if ! rpm -q caddy &>/dev/null; then
  echo "==> Installing base Caddy package..."
  dnf install -y caddy
else
  echo "==> Base Caddy RPM already installed."
fi

# 3. Download official Caddy binary with caddy-dns/duckdns plugin to /usr/local/bin/caddy
CADDY_CUSTOM_BIN="/usr/local/bin/caddy"
if [ ! -x "${CADDY_CUSTOM_BIN}" ] || [ "${UPGRADE_BINARY}" = true ]; then
  ARCH="$(uname -m)"
  case "${ARCH}" in
    x86_64)  CADDY_ARCH="amd64" ;;
    aarch64) CADDY_ARCH="arm64" ;;
    *)
      echo "ERROR: Unsupported architecture: ${ARCH}"
      exit 1
      ;;
  esac

  echo "==> Downloading Caddy (${CADDY_ARCH}) with github.com/caddy-dns/duckdns..."
  TMP_BIN="$(mktemp)"
  trap 'rm -f "${TMP_BIN}"' EXIT
  curl -fsSL \
    "https://caddyserver.com/api/download?os=linux&arch=${CADDY_ARCH}&p=github.com/caddy-dns/duckdns" \
    -o "${TMP_BIN}"
  install -m 0755 -o root -g root "${TMP_BIN}" "${CADDY_CUSTOM_BIN}"
  rm -f "${TMP_BIN}"
  trap - EXIT

  # Match SELinux context of the RPM binary so systemd executes it cleanly
  chcon --reference=/usr/bin/caddy "${CADDY_CUSTOM_BIN}" 2>/dev/null || true

  if ! "${CADDY_CUSTOM_BIN}" list-modules | grep -q "dns.providers.duckdns"; then
    echo "ERROR: Downloaded Caddy binary does not include dns.providers.duckdns!"
    exit 1
  fi
  echo "    Installed ${CADDY_CUSTOM_BIN} with dns.providers.duckdns module."
else
  echo "==> Custom Caddy binary already present at ${CADDY_CUSTOM_BIN} (pass --upgrade-binary to update)."
fi

# 4. SELinux: RHEL/Rocky labels web servers & reverse proxies under httpd_t, which
#    blocks outbound connections by default. Enabling httpd_can_network_connect (-P = persistent)
#    allows Caddy to proxy to local backends (127.0.0.1:8096) and reach DuckDNS/Let's Encrypt.
echo "==> Enabling SELinux boolean httpd_can_network_connect..."
setsebool -P httpd_can_network_connect 1

# 5. Configure firewalld (443/tcp for HTTPS only; leaves Jellyfin 8096/1900/7359 untouched)
if systemctl is-active --quiet firewalld; then
  echo "==> Opening 443/tcp in firewalld..."
  firewall-cmd --add-port=443/tcp --permanent
  firewall-cmd --reload
  echo "    Firewall port 443/tcp opened (do NOT port-forward 443 on your router if WireGuard-only)."
else
  echo "==> Notice: firewalld is not active. Skipping firewall configuration."
fi

# 6. Deploy Caddyfile and conf.d drop-ins
echo "==> Deploying Caddy configs to /etc/caddy/..."
mkdir -p /etc/caddy/conf.d
cp -v "${BAREMETAL_DIR}/etc/caddy/Caddyfile" /etc/caddy/Caddyfile
cp -v "${BAREMETAL_DIR}/etc/caddy/conf.d/"*.caddy /etc/caddy/conf.d/

chown root:caddy /etc/caddy/Caddyfile /etc/caddy/conf.d/*.caddy
chmod 640 /etc/caddy/Caddyfile /etc/caddy/conf.d/*.caddy

# 7. Seed /etc/caddy/caddy.env only if it doesn't already exist (never overwrite live secrets)
ENV_FILE="/etc/caddy/caddy.env"
ENV_SEEDED=false
if [ ! -f "${ENV_FILE}" ]; then
  cp -v "${BAREMETAL_DIR}/etc/caddy/caddy.env.example" "${ENV_FILE}"
  chown root:caddy "${ENV_FILE}"
  chmod 640 "${ENV_FILE}"
  ENV_SEEDED=true
  echo "==> Seeded ${ENV_FILE} from template — edit it with your real DuckDNS values!"
else
  echo "==> Preserving existing ${ENV_FILE}."
fi

# 8. Deploy systemd drop-in override
echo "==> Deploying systemd drop-in to /etc/systemd/system/caddy.service.d/..."
mkdir -p /etc/systemd/system/caddy.service.d
cp -v "${BAREMETAL_DIR}/etc/systemd/system/caddy.service.d/override.conf" \
  /etc/systemd/system/caddy.service.d/override.conf
chown root:root /etc/systemd/system/caddy.service.d/override.conf
chmod 644 /etc/systemd/system/caddy.service.d/override.conf

systemctl daemon-reload

echo ""
echo "==> Caddy deployment complete!"
echo ""
if [ "${ENV_SEEDED}" = true ] || grep -q "your-duckdns-token" "${ENV_FILE}"; then
  echo "Next steps:"
  echo "  1. Edit ${ENV_FILE} with your real DUCKDNS_DOMAIN and DUCKDNS_API_TOKEN:"
  echo "       sudo nano ${ENV_FILE}"
  echo "  2. Validate config:"
  echo "       sudo bash -c 'set -a; source ${ENV_FILE}; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile'"
  echo "  3. Enable and start Caddy:"
  echo "       sudo systemctl enable --now caddy.service"
else
  echo "Reloading/restarting Caddy..."
  systemctl enable --now caddy.service
  systemctl reload-or-restart caddy.service
  echo "  Check logs: journalctl -u caddy.service -f"
fi
