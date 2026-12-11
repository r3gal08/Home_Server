# Home_Server Ansible Deployment Guide

Idempotent Ansible automation for deploying bare-metal networking and rootless Podman Quadlet stacks onto Rocky Linux.

---

## 1. Control Node Setup (WSL2 or Linux Host)

Install `ansible-core` and required Galaxy collections on your WSL2 / Linux control node:

```bash
# Ubuntu/Debian WSL2 example:
sudo apt update && sudo apt install -y ansible sshpass

# Or Fedora/Rocky control node:
# sudo dnf install -y ansible-core sshpass

cd ansible
ansible-galaxy collection install -r requirements.yml
```

> **WSL2 `/mnt/c` Note:** Windows-mounted folders under `/mnt/c/...` default to `0777` permissions in WSL2, which causes Ansible to ignore `ansible.cfg` in the current directory for security. Either prefix commands with `ANSIBLE_CONFIG=./ansible.cfg` (or export `export ANSIBLE_CONFIG="$PWD/ansible.cfg"`), or enable `[automount] options = "metadata,umask=22,fmask=11"` in `/etc/wsl.conf`.

---

## 2. One-Time SSH Key Bootstrap

Generate the default Ed25519 keypair (`~/.ssh/id_ed25519`) on your control node if missing and install it into `admin`'s `authorized_keys` on `192.168.2.56`:

```bash
cd ansible
ANSIBLE_CONFIG=./ansible.cfg ANSIBLE_HOST_KEY_CHECKING=False \
  ansible-playbook playbooks/bootstrap_ssh.yml -k
```

- `-k` prompts once for `admin`'s SSH login password (`sshpass` package required for `-k`). No `-K` (`root`) is needed for key bootstrap.
- After this finishes, all future runs authenticate via `~/.ssh/id_ed25519` automatically without `-k`.

---

## 3. Initialize Your Encrypted Vault

Create `inventory/group_vars/all/vault.yml` from the example template and encrypt it immediately with AES-256:

```bash
cd ansible
cp inventory/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
ansible-vault encrypt inventory/group_vars/all/vault.yml

# Edit secrets anytime in vim (decrypted only in a temporary buffer, re-encrypted on :wq):
EDITOR=vim ansible-vault edit inventory/group_vars/all/vault.yml
```

> **Safety Net:** The `common` role automatically checks `vault.yml` before every run and aborts immediately if it ever detects an unencrypted `vault.yml` on disk.

---

## 4. Running Playbooks

```bash
cd ansible
export ANSIBLE_CONFIG="$PWD/ansible.cfg"

# Inspect inventory group/host layout and validate playbook syntax (local only):
ansible-inventory --graph
ansible-playbook site.yml --syntax-check

# Dry-run (check mode + diff) Phase 1 base setup:
ansible-playbook playbooks/base.yml -K --check --diff

# Apply Phase 1 base host & rootless Podman Quadlet prerequisites:
ansible-playbook playbooks/base.yml -K

# Run the full infrastructure convergence (pass --ask-vault-pass once vault.yml exists):
ansible-playbook site.yml -K --ask-vault-pass

# Run a single functional role by tag:
ansible-playbook site.yml -K --ask-vault-pass --tags jellyfin

# Force-overwrite existing remote .env files with updated Vault secrets:
ansible-playbook site.yml -K --ask-vault-pass --tags caddy -e force_env=true
```
