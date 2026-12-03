#!/bin/bash
set -euo pipefail

#
# Install script for the *arr media automation Quadlet stack
# (Prowlarr + Radarr + Sonarr + shared media.network)
# Deploys to /etc/containers/systemd/users/
#
# Must be run as root / sudo.
#

TARGET_USER="${1:-admin}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARR_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
QUADLET_DIR="/etc/containers/systemd/users"

# 1. Require root execution
if [ "$EUID" -ne 0 ]; then
  echo "ERROR: This script must be run as root or with sudo:"
  echo "  sudo $0 [target_user]"
  exit 1
fi

# 2. Verify target user exists
if ! id "${TARGET_USER}" &>/dev/null; then
  echo "ERROR: User '${TARGET_USER}' does not exist on this system."
  echo "Usage: sudo $0 <existing_username>"
  exit 1
fi

echo "==> Installing *arr stack Quadlets for user: ${TARGET_USER}"
echo "    Source:      ${ARR_DIR}"
echo "    Destination: ${QUADLET_DIR}"

# 3. Configure firewalld ports (if active)
if systemctl is-active --quiet firewalld; then
  echo "==> Configuring firewalld ports..."
  # 9696/tcp: Prowlarr WebUI
  # 7878/tcp: Radarr WebUI
  # 8989/tcp: Sonarr WebUI
  # Note: Gluetun HTTP proxy (8888) is intentionally kept internal to media.network
  firewall-cmd --add-port=9696/tcp --permanent
  firewall-cmd --add-port=7878/tcp --permanent
  firewall-cmd --add-port=8989/tcp --permanent
  firewall-cmd --reload
  echo "    Firewall ports (9696/tcp, 7878/tcp, 8989/tcp) opened successfully."
else
  echo "==> Notice: firewalld is not active. Skipping firewall configuration."
fi

# 4. Ensure destination Quadlet directory exists
mkdir -p "${QUADLET_DIR}"

# 5. Create unified media directory tree on the host
# All containers mount /home/<user>/media:/media so hardlinks work instantaneously
MEDIA_DIR="/home/${TARGET_USER}/media"
mkdir -p \
  "${MEDIA_DIR}/downloads/movies" \
  "${MEDIA_DIR}/downloads/tv" \
  "${MEDIA_DIR}/movies" \
  "${MEDIA_DIR}/tv"

chown "${TARGET_USER}:${TARGET_USER}" \
  "${MEDIA_DIR}" \
  "${MEDIA_DIR}/downloads" \
  "${MEDIA_DIR}/downloads/movies" \
  "${MEDIA_DIR}/downloads/tv" \
  "${MEDIA_DIR}/movies" \
  "${MEDIA_DIR}/tv"

chmod 750 \
  "${MEDIA_DIR}" \
  "${MEDIA_DIR}/downloads" \
  "${MEDIA_DIR}/downloads/movies" \
  "${MEDIA_DIR}/downloads/tv" \
  "${MEDIA_DIR}/movies" \
  "${MEDIA_DIR}/tv"

# SELinux: label media tree so rootless containers can read/write
chcon -R -t container_file_t "${MEDIA_DIR}" 2>/dev/null || true
echo "==> Unified media directory ready at ${MEDIA_DIR}"

# 6. Copy Quadlet files
QUADLET_FILES=(
  "media.network"
  "parr.container"
  "parr-config.volume"
  "rarr.container"
  "rarr-config.volume"
  "sarr.container"
  "sarr-config.volume"
)

for file in "${QUADLET_FILES[@]}"; do
  cp -v "${ARR_DIR}/${file}" "${QUADLET_DIR}/"
  chown "root:${TARGET_USER}" "${QUADLET_DIR}/${file}"
  chmod 640 "${QUADLET_DIR}/${file}"
done

echo ""
echo "==> Installation complete!"
echo ""
echo "Next steps (as user '${TARGET_USER}'):"
echo "  1. Re-run vpn/scripts/install.sh if you haven't deployed the updated glt/qbt Quadlets yet:"
echo "       sudo ../../vpn/scripts/install.sh ${TARGET_USER}"
echo "  2. Reload systemd user units:"
echo "       systemctl --user daemon-reload"
echo "  3. Restart VPN + qBittorrent so they attach to media.network and enable the HTTP proxy:"
echo "       systemctl --user restart glt.service qbt.service"
echo "  4. Start the *arr stack:"
echo "       systemctl --user start parr.service rarr.service sarr.service"
