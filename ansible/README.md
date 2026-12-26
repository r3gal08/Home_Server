# Home_Server Ansible Deployment Guide

Idempotent Ansible automation for deploying bare-metal edge networking (`wireguard`, `dnsmasq`, `caddy`) and rootless Podman Quadlet stacks onto Rocky Linux.

---

## 1. Control Node Setup

The fastest way to bootstrap any Linux or WSL control node (Fedora, Ubuntu, Rocky, etc.) is the included virtual environment script, which creates an isolated `ansible/.venv` with a Python-compatible `ansible-core` version and installs the pinned collections from `requirements.yml`:

```bash
cd ansible
./setup-venv.sh
source .venv/bin/activate
```

*(Because Rocky Linux 8 managed nodes use system Python 3.6 for `dnf` and SELinux bindings, `setup-venv.sh` requires Python 3.10–3.12 to install `ansible-core` 2.16. On newer Fedora/Ubuntu control nodes shipping Python 3.13+, install `python3.12` first via `sudo dnf install -y python3.12`. Pass `./setup-venv.sh --upgrade` to refresh `ansible-core` and collections.)*

> **Directory Permissions Note:** Ansible ignores `ansible.cfg` if the working directory is world-writable (`0777`, common on mounted filesystems). Ensure standard directory permissions (`0755`) or explicitly export `ANSIBLE_CONFIG="$PWD/ansible.cfg"`.

---

## 2. One-Time SSH Key Bootstrap

Generates `~/.ssh/id_ed25519` on the control node (if missing) and authorizes it for `admin` on `homeserver`:

```bash
cd ansible
ANSIBLE_HOST_KEY_CHECKING=False ansible-playbook playbooks/bootstrap_ssh.yml -k
```

- `-k` prompts once for `admin`'s SSH password (`sshpass` required). No `-K` is needed.
- Subsequent runs authenticate automatically via `~/.ssh/id_ed25519`.

---

## 3. Encrypted Ansible Vault Setup

Create `inventory/group_vars/all/vault.yml` (gitignored) and encrypt it **before** entering real secrets so plaintext never touches disk or cloud sync:

```bash
cd ansible
cp inventory/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
ansible-vault encrypt inventory/group_vars/all/vault.yml

# Edit secrets anytime in vim (decrypted only in a temp buffer, re-encrypted on :wq):
EDITOR=vim ansible-vault edit inventory/group_vars/all/vault.yml
```

> **Safety Net:** The `common` role checks `vault.yml` on disk before running and aborts immediately if it ever detects an unencrypted `vault.yml`.

---

## 4. Playbooks & Role Tags Reference

Privilege escalation uses `su` (`become_method = su` in `ansible.cfg`), so `-K` prompts for the **`root` password** (keeping `admin` completely unprivileged with zero `sudoers` rules).

| Playbook | Target Group(s) | Roles & `--tags` |
| :--- | :--- | :--- |
| `site.yml` | All groups | Full infrastructure convergence in dependency order |
| `playbooks/bootstrap_ssh.yml` | `all` | `ssh_bootstrap` |
| `playbooks/base.yml` | `all` | `common`, `configure_mount`, `podman_quadlet` (`base`) |
| `playbooks/edge.yml` | `edge_nodes` | `wireguard`, `caddy` (`edge`) |
| `playbooks/media.yml` | `media_nodes` | `media_common`, `media_vpn`, `media_arr`, `jellyfin` (`media`) |
| `playbooks/elastic.yml` | `elastic_servers`, `elastic_agents` | `elastic_stack`, `elastic_agent` (`elastic`) |
| `playbooks/monitoring.yml` | `monitoring_exporters`, `monitoring_servers` | `monitoring_exporters`, `monitoring_stack` (`monitoring`) |
| `playbooks/apps.yml` | `app_nodes` | `donetick`, `nightlio`, `minecraft`, `yt_downloader`, `rclone` (`apps`) |
| `playbooks/agents.yml` | `agent_nodes` | `hermes` (`agents`) |

### Common Commands

```bash
# Inspect inventory groups & validate syntax across all playbooks (local only):
ansible-inventory --graph
ansible-playbook site.yml --syntax-check

# Dry-run (read-only preview with unified diffs) any playbook or full site:
ansible-playbook playbooks/edge.yml -K --ask-vault-pass --check --diff
ansible-playbook site.yml -K --ask-vault-pass --check --diff

# Apply full convergence or a single tagged role:
ansible-playbook site.yml -K --ask-vault-pass
ansible-playbook playbooks/apps.yml -K --ask-vault-pass --tags donetick
```

---

## 5. Day-2 Operations & CLI Flags

### Useful Extra-Var (`-e`) Flags
- **`-e force_env=true`** — Overwrites existing remote `.env` files (`caddy.env`, `glt.env`, `elastic.env`, `grf.env`, `dt.env`, `ngo.env`, `hrm-web.env`) or `rclone.conf` with updated Vault secrets and triggers service reloads/restarts (defaults to `false` so routine runs never clobber live secrets).
- **`-e monitoring_upgrade_binaries=true`** — Re-downloads the pinned `/usr/local/bin/node_exporter` and `/usr/local/bin/smartctl_exporter` binaries and restarts both host exporter units.
- **`-e caddy_upgrade_binary=true`** — Re-downloads the latest custom `/usr/local/bin/caddy` binary with `caddy-dns/duckdns` and restarts Caddy.
- **`-e yt_downloader_force_rebuild=true`** — Forces a clean rootless rebuild of `localhost/ytj:latest` (pulls latest `yt-dlp` / `deno`).
- **`-e hermes_force_cron=true`** — Removes and recreates declarative Hermes cron jobs (e.g., after editing schedules or prompts in `roles/hermes/defaults/main.yml`).
- **`-e rclone_upgrade=true`** — Upgrades `/usr/bin/rclone` from the official upstream RPM.
- **`-e wireguard_prune_unlisted_peers=true`** — Revokes and deletes any WireGuard client `.conf` on the server that was removed from `wireguard_peers`.

### Adding a WireGuard Client Peer
1. Add the peer and static IP under `wireguard_peers` in `inventory/host_vars/homeserver.yml`:
   ```yaml
   wireguard_peers:
     - name: "iphone"
       ip: "10.66.66.2"
     - name: "laptop"
       ip: "10.66.66.3"
   ```
2. Apply `wireguard` (generates keys on-host and live-syncs `wg0` via `wg syncconf` without dropping active tunnels):
   ```bash
   ansible-playbook playbooks/edge.yml -K --ask-vault-pass --tags wireguard
   ```
3. Display the QR code on `homeserver` for mobile apps:
   ```bash
   su -c "qrencode -t ansiutf8 < /etc/wireguard/clients/laptop.conf"
   ```

### Exposing Another Local App via Caddy HTTPS (Over WireGuard/LAN)
1. Add 2 lines under `caddy_vhosts` in `inventory/host_vars/homeserver.yml`:
   ```yaml
   caddy_vhosts:
     - subdomain: "jf"
       upstream: "127.0.0.1:8096"
     - subdomain: "dt"
       upstream: "127.0.0.1:2021"
   ```
2. Apply `caddy` (renders `/etc/caddy/conf.d/dt.caddy` and zero-downtime reloads Caddy; split-horizon `dnsmasq` already resolves `*.<domain>.duckdns.org` automatically):
   ```bash
   ansible-playbook playbooks/edge.yml -K --ask-vault-pass --tags caddy
   ```

### Persisting Storage Drives (`/etc/fstab`)
1. Inspect the partition UUID and filesystem type on `homeserver` (unmounting any temporary `/mnt` test mount first):
   ```bash
   lsblk -no NAME,FSTYPE,SIZE,UUID,MOUNTPOINT /dev/sdb1
   ```
2. Configure the mount under `host_mounts` in `inventory/host_vars/homeserver.yml`:
   ```yaml
   host_mounts:
     - path: "/mnt/storage"
       src: "UUID=<sdb1-uuid>"
       fstype: "xfs"
       opts: "defaults,nofail,noatime"
   ```
3. Apply `configure_mount` (writes `/etc/fstab`, mounts immediately, ensures `0755` traversal permissions, and applies SELinux labels):
   ```bash
   ansible-playbook playbooks/base.yml -K --ask-vault-pass --tags configure_mount
   ```
