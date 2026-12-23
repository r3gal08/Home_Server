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

# Prefer Python 3.12/3.11/3.10 when available (supports ansible-core 2.16 for Rocky 8 Python 3.6 targets);
# fall back to system python3 (e.g., Python 3.13 on Fedora, which requires ansible-core 2.18+).
PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "${PYTHON_BIN}" ]]; then
    for candidate in python3.12 python3.11 python3.10 python3; do
        if command -v "${candidate}" >/dev/null 2>&1; then
            PYTHON_BIN="$(command -v "${candidate}")"
            break
        fi
    done
fi

if [[ -z "${PYTHON_BIN}" ]]; then
    echo "ERROR: No python3 interpreter found in PATH." >&2
    exit 1
fi

PY_VER="$("${PYTHON_BIN}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
PY_MINOR="$("${PYTHON_BIN}" -c 'import sys; print(sys.version_info.minor)')"

if (( PY_MINOR >= 13 )); then
    ANSIBLE_CORE_SPEC="${ANSIBLE_CORE_SPEC:-ansible-core>=2.18,<2.19}"
    echo "==> Detected Python ${PY_VER} (${PYTHON_BIN}); using ${ANSIBLE_CORE_SPEC}"
else
    ANSIBLE_CORE_SPEC="${ANSIBLE_CORE_SPEC:-ansible-core>=2.16,<2.17}"
    echo "==> Detected Python ${PY_VER} (${PYTHON_BIN}); using ${ANSIBLE_CORE_SPEC}"
fi

# Verify non-Python control-node CLI prerequisites
MISSING_TOOLS=()
for tool in ssh git; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        MISSING_TOOLS+=("${tool}")
    fi
done
if (( ${#MISSING_TOOLS[@]} > 0 )); then
    echo "WARNING: Missing recommended control-node tools in PATH: ${MISSING_TOOLS[*]}" >&2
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
