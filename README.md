# Home_Server

[![Rocky Linux](https://img.shields.io/badge/OS-Rocky%20Linux-10B981?logo=rockylinux&logoColor=white)](https://rockylinux.org/)
[![Ansible](https://img.shields.io/badge/IaC-Ansible-EE0000?logo=ansible&logoColor=white)](https://www.ansible.com/)
[![Podman](https://img.shields.io/badge/Containers-Podman%20Quadlets-892CA0?logo=podman&logoColor=white)](https://podman.io/)
[![WireGuard](https://img.shields.io/badge/VPN-WireGuard-88171A?logo=wireguard&logoColor=white)](https://www.wireguard.com/)
[![Caddy](https://img.shields.io/badge/Proxy-Caddy%20DNS--01-1F88C0?logo=caddy&logoColor=white)](https://caddyserver.com/)
[![Elastic](https://img.shields.io/badge/Observability-Elastic%20Stack-005571?logo=elastic&logoColor=white)](https://www.elastic.co/)
[![Grafana](https://img.shields.io/badge/Metrics-Prometheus%20%2B%20Grafana-F46800?logo=grafana&logoColor=white)](https://grafana.com/)
[![Go](https://img.shields.io/badge/CLI-Go%20(driveVault)-00ADD8?logo=go&logoColor=white)](ansible/roles/rclone/files/drivevault/main.go)

Production-style **Infrastructure as Code (IaC)** for a self-hosted Rocky Linux bare-metal server. Built around **multiple idempotent Ansible roles** that provision rootless Podman Quadlets, zero-exposure edge networking, full-stack Elastic observability, an automated media pipeline behind a VPN kill-switch, and custom Go tooling.

---

## Architecture

```mermaid
flowchart LR
    subgraph Control["Control Node (Ansible + Vault)"]
        ANS["ansible-playbook site.yml<br/>20 Roles · --check --diff"]
    end

    subgraph Remote["Remote Client (5G / Wi-Fi)"]
        WGClient["WireGuard Split-Tunnel<br/>AllowedIPs: 10.66.66.0/24"]
    end

    Router["Home Router<br/>UDP 51820 ONLY<br/>(TCP 80/443 Closed)"]

    subgraph Host["Rocky Linux Bare-Metal Server (SELinux Enforcing · firewalld)"]
        subgraph Edge["Bare-Metal Edge Layer"]
            WG["WireGuard wg0<br/>10.66.66.1/24"]
            DNS["Split-Horizon dnsmasq<br/>*.&lt;domain&gt;.duckdns.org → 10.66.66.1"]
            Caddy["Caddy :443<br/>DuckDNS DNS-01 TLS + lan_wg_only"]
        end

        subgraph Quadlets["Rootless Podman Quadlets (systemd --user · cgroup v2)"]
            Media["Media &amp; *arr Stack<br/>Jellyfin · Sonarr · Radarr · Prowlarr<br/>Gluetun (Mullvad Kill-Switch) · qBittorrent"]
            Elastic["Observability &amp; Metrics<br/>Elasticsearch · Kibana · Fleet / Elastic Agent<br/>Prometheus (prm) · Grafana (grf) · Node &amp; SMART Exporters"]
            Apps["Self-Hosted Apps &amp; Utilities<br/>Donetick · Nightlio · Minecraft · Hermes AI"]
        end
    end

    ANS -. "SSH (ed25519) + su" .-> Host
    WGClient -->|"UDP 51820"| Router --> WG
    WG -->|"DNS :53"| DNS
    WG -->|"HTTPS :443"| Caddy
    Caddy --> Media
    Caddy --> Elastic
    Caddy --> Apps
```

---

## Engineering Highlights

- **Zero-Exposure Edge & Trusted HTTPS:** Only `51820/udp` is forwarded on the router—ports `80` and `443` remain closed to the public internet. Remote peers connect over a split-tunnel WireGuard interface (`wg0`), resolve internal subdomains via split-horizon `dnsmasq`, and reach a custom Caddy binary (`caddy-dns/duckdns`) that automates Let's Encrypt DNS-01 certificates while rejecting non-private IPs via `(lan_wg_only)`.
- **Rootless Containers as Native `systemd` Units:** All containerized workloads run as **rootless Podman Quadlets** under `user@.service` with `Delegate=yes` cgroup v2 resource limits, `loginctl enable-linger`, and enforced SELinux `container_file_t` contexts—no Docker daemon and no root-owned containers.
- **Defense-in-Depth & Secret Hygiene:**
  - Dedicated unprivileged SSH user with zero `sudoers` rules (`become_method = su`).
  - Pre-flight **Ansible Vault guard** in the `common` role that aborts execution if `vault.yml` is ever left unencrypted on disk.
  - Least-privilege `0640` `.env` secret files, `firewalld` zone isolation, and a **Gluetun Mullvad WireGuard kill-switch** that forces torrent traffic exclusively through the VPN network namespace.
- **Idempotent Day-2 Operations:** Full `--check --diff` dry-run support, non-destructive secret management (`force_env=false` by default so routine runs never clobber live tokens), zero-downtime `wg syncconf` peer updates and Caddy reloads, plus opt-in extra-var flags for binary/image upgrades and peer pruning.
- **Self-Hosted Observability:** Containerized Elasticsearch and Kibana with automated internal CA/TLS certificate generation (`elastic-setup-certs`) and host-level Elastic Agent / Fleet Server enrollment, alongside a curated Prometheus (`prm`) + Grafana (`grf`) metrics stack with bare-metal `node_exporter` and `smartctl_exporter` drive health telemetry.
- **Custom Go Encryption CLI (`driveVault`):** A statically compiled Go CLI built and deployed via Ansible for client-side `age`-encrypted Google Drive archiving backed by `rclone`—featuring per-file 256-bit random passphrases, obfuscated `<hex>.bin` remote filenames, SHA-256 verification on restore, and a local CSV ledger.

---

## Infrastructure Layers & Services

| Layer | Playbook | Roles | What It Provisions |
| :--- | :--- | :--- | :--- |
| **Bootstrap** | `playbooks/bootstrap_ssh.yml` | `ssh_bootstrap` | One-time `ed25519` SSH key generation and host authorization |
| **Foundation** | `playbooks/base.yml` | `common`, `configure_mount`, `podman_quadlet` | OS/Vault assertions, EPEL, SELinux tooling, `firewalld`, `/etc/fstab` UUID mounts, cgroup v2 delegation & lingering for rootless Quadlets |
| **Edge Networking** | `playbooks/edge.yml` | `wireguard`, `caddy` | Inbound WireGuard (`wg0`) with QR peer provisioning, split-horizon `dnsmasq`, custom Caddy with DuckDNS DNS-01 TLS & 5-minute DDNS timer |
| **Media Pipeline** | `playbooks/media.yml` | `media_common`, `media_vpn`, `media_arr`, `jellyfin` | Zero-copy hardlink storage layout, Gluetun Mullvad kill-switch + qBittorrent, Prowlarr/Radarr/Sonarr, and Jellyfin media server |
| **Observability** | `playbooks/elastic.yml` | `elastic_stack`, `elastic_agent` | TLS-enabled Elasticsearch & Kibana Quadlets, automated cert/password bootstrap, and host-level Fleet Server / Elastic Agent |
| **Metrics & SMART** | `playbooks/monitoring.yml` | `monitoring_exporters`, `monitoring_stack` | Curated host `node_exporter` & `smartctl_exporter` (SATA SSD + standby-safe HDD SMART) and rootless Prometheus (`prm`) & Grafana (`grf`) Quadlets with provisioned dashboards |
| **Apps & Utilities** | `playbooks/apps.yml` | `donetick`, `nightlio`, `minecraft`, `yt_downloader`, `rclone` | Task tracker (Donetick), journaling app (Nightlio), modded Minecraft server, custom rootless `yt-dlp` container, and `rclone` + `driveVault` Go CLI |
| **AI Agents** | `playbooks/agents.yml` | `hermes` | Outbound-only rootless Hermes Agent trust-zone Quadlet (`hrm-web`) for scheduled Gemini + Tavily cybersecurity briefings over Discord |

---

## Repository Structure

```text
Home_Server/
├── ansible/                           # Primary Ansible IaC (8 domain playbooks, 20 roles)
│   ├── README.md                      # Operator runbook (setup, Vault, playbooks, tags, day-2 ops)
│   ├── site.yml                       # Master infrastructure playbook (full dependency-ordered convergence)
│   ├── inventory/                     # Capability-grouped inventory, group_vars, host_vars, vault.yml.example
│   ├── playbooks/                     # Domain playbooks (bootstrap_ssh, base, edge, media, elastic, monitoring, apps, agents)
│   └── roles/                         # 20 modular roles (incl. Go driveVault CLI in roles/rclone/files/drivevault/)
└── docs/                              # Architecture diagrams and operational reference guides
    ├── security-guide.md              # SELinux Enforcing, MCS (:z/:Z), Linux capabilities, systemd sandboxing & secrets
    ├── proxy-guide.md                 # Bare-metal Caddy + WireGuard + split-horizon dnsmasq deep dive
    ├── quadlet-guide.md               # Rootless Podman Quadlet architecture, SELinux, cgroup v2 & Notify=healthy
    ├── arr-guide.md                   # *arr + Gluetun + Jellyfin zero-copy hardlink & WebUI setup
    └── vpn-guide.md                   # Gluetun Mullvad WireGuard kill-switch & qBittorrent binding
```

---

## Quick Start

> See [`ansible/README.md`](ansible/README.md) for full control-node setup, Vault schema, tag reference, and day-2 operational workflows.

```bash
cd ansible

# 1. Install pinned Ansible collections
ansible-galaxy collection install -r requirements.yml

# 2. Bootstrap SSH key auth & create an encrypted Ansible Vault
ANSIBLE_HOST_KEY_CHECKING=False ansible-playbook playbooks/bootstrap_ssh.yml -k
cp inventory/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
ansible-vault encrypt inventory/group_vars/all/vault.yml
EDITOR=vim ansible-vault edit inventory/group_vars/all/vault.yml

# 3. Preview changes with dry-run diffs, then converge the full stack
ansible-playbook site.yml -K --ask-vault-pass --check --diff
ansible-playbook site.yml -K --ask-vault-pass
```

---

## Documentation

| Guide | Description |
| :--- | :--- |
| [Ansible Deployment Guide](ansible/README.md) | Control node setup, Vault encryption, playbook/tag matrix, and day-2 operations (`force_env`, peer management, vhosts, storage mounts) |
| [Security Architecture & Hardening Guide](docs/security-guide.md) | SELinux Enforcing & MCS container isolation (`:z` vs `:Z`), `bin_t`/`httpd_exec_t` labels, Linux capabilities (`CAP_SYS_RAWIO`), `systemd` sandboxing, and secrets hygiene |
| [Rootless Podman Quadlet Guide](docs/quadlet-guide.md) | System-wide rootless Quadlet architecture (`/etc/containers/systemd/users/`), cgroup v2 delegation, SELinux labels, network topologies, and `Notify=healthy` orchestration |
| [Reverse Proxy & WireGuard Guide](docs/proxy-guide.md) | Sequence diagrams and config breakdown for stealth WireGuard + split-horizon `dnsmasq` + Caddy DNS-01 TLS |
| [Media Automation & Jellyfin Guide](docs/arr-guide.md) | Zero-copy hardlink directory architecture, Jellyfin VAAPI setup, and post-deploy `*arr` WebUI configuration |
| [VPN Kill-Switch Guide](docs/vpn-guide.md) | Gluetun Mullvad WireGuard namespace isolation and qBittorrent binding |
