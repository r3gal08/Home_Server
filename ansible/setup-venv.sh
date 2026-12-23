#!/usr/bin/env bash
#
# Bootstrap a local Python virtual environment (.venv) and pinned Ansible Galaxy
# collections for running Home_Server playbooks from any Linux/WSL control node.
#
# Usage:
#   cd ansible
#   ./setup-venv.sh            # Create/update .venv and install collections
#   ./setup-venv.sh --upgrade  # Upgrade pip/ansible-core and force-refresh collections
#   source .venv/bin/activate  # Activate the environment in your current shell
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${SCRIPT_DIR}/.venv"
REQ_GALAXY="${SCRIPT_DIR}/requirements.yml"
UPGRADE=false

if [[ "${1:-}" == "--upgrade" ]]; then
    UPGRADE=true
elif [[ -n "${1:-}" ]]; then
    echo "Usage: $0 [--upgrade]" >&2
    exit 1
fi

# Rocky Linux 8 managed nodes require ansible-core 2.16 (the final release supporting
# target Python 3.6 / /usr/libexec/platform-python for dnf and SELinux bindings).
# ansible-core 2.16 requires Python 3.10–3.12 on the control node.
PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "${PYTHON_BIN}" ]]; then
    for candidate in python3.12 python3.11 python3.10 python3; do
        if command -v "${candidate}" >/dev/null 2>&1; then
            cand_path="$(command -v "${candidate}")"
            cand_major="$("${cand_path}" -c 'import sys; print(sys.version_info.major)')"
            cand_minor="$("${cand_path}" -c 'import sys; print(sys.version_info.minor)')"
            if (( cand_major == 3 && cand_minor >= 10 && cand_minor <= 12 )); then
                PYTHON_BIN="${cand_path}"
                break
            fi
        fi
    done
fi

if [[ -z "${PYTHON_BIN}" ]]; then
    SYS_PY="$(python3 --version 2>/dev/null || echo 'none')"
    cat >&2 <<EOF
ERROR: Python 3.10–3.12 is required on the control node (found: ${SYS_PY}).

Why: Rocky Linux 8 managed nodes use Python 3.6 (/usr/libexec/platform-python) for dnf
and SELinux bindings, which requires ansible-core 2.16 (incompatible with Python 3.13+).

Install Python 3.12 and re-run:
  Fedora / RHEL / Rocky:  sudo dnf install -y python3.12
  Ubuntu / Debian:        sudo apt install -y python3.12 python3.12-venv
EOF
    exit 1
fi

PY_VER="$("${PYTHON_BIN}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
ANSIBLE_CORE_SPEC="${ANSIBLE_CORE_SPEC:-ansible-core>=2.16,<2.17}"
echo "==> Using Python ${PY_VER} (${PYTHON_BIN}) with ${ANSIBLE_CORE_SPEC}"

# Verify non-Python control-node CLI prerequisites
if ! command -v ssh >/dev/null 2>&1; then
    echo "WARNING: 'ssh' not found in PATH." >&2
fi

# Create virtual environment if missing
if [[ ! -d "${VENV_DIR}" ]]; then
    echo "==> Creating virtual environment at ${VENV_DIR}"
    "${PYTHON_BIN}" -m venv "${VENV_DIR}"
else
    echo "==> Reusing existing virtual environment at ${VENV_DIR}"
fi

PIP_FLAGS=()
GALAXY_FLAGS=()
if [[ "${UPGRADE}" == "true" ]]; then
    PIP_FLAGS+=(--upgrade)
    GALAXY_FLAGS+=(--force)
fi

echo "==> Installing Python dependencies (${ANSIBLE_CORE_SPEC})"
"${VENV_DIR}/bin/pip" install --quiet --upgrade pip
"${VENV_DIR}/bin/pip" install "${PIP_FLAGS[@]}" "${ANSIBLE_CORE_SPEC}"

echo "==> Installing pinned Ansible Galaxy collections from requirements.yml"
"${VENV_DIR}/bin/ansible-galaxy" collection install "${GALAXY_FLAGS[@]}" -r "${REQ_GALAXY}"

echo ""
echo "==> Control-node environment ready!"
"${VENV_DIR}/bin/ansible-playbook" --version | head -n 4
echo ""
echo "Activate in your shell with:"
echo "  source ${VENV_DIR}/bin/activate"
