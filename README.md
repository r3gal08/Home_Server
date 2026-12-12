# Home_Server

Declarative Ansible automation, rootless Podman Quadlets, and bare-metal edge networking (WireGuard + split-horizon `dnsmasq` + Caddy DNS-01 TLS) targeting **Rocky Linux**.

---

## Repository Structure

```text
Home_Server/
├── ansible/                 # Primary Ansible playbooks, inventory, and 15 roles
│   ├── README.md            # Operator runbook (setup, Vault, playbooks, tags, day-2 ops)
│   ├── site.yml             # Master infrastructure playbook
│   ├── inventory/           # Capability-grouped inventory, group_vars, and host_vars
│   ├── playbooks/           # Domain playbooks (bootstrap_ssh, base, edge, media, elastic, apps)
│   └── roles/               # Functional roles (common, podman_quadlet, wireguard, caddy, etc.)
├── docs/                    # Architecture diagrams, reference guides, and WebUI configuration
│   ├── proxy-guide.md       # Bare-metal Caddy + WireGuard + split-horizon dnsmasq guide
│   ├── arr-guide.md         # *arr + Gluetun + Jellyfin zero-copy hardlink & WebUI setup
│   ├── vpn-guide.md         # Gluetun Mullvad WireGuard kill-switch & qBittorrent binding
│   ├── Quadlet_Migration_Reference.md
│   └── plex-to-jellyfin-migration.md
├── googleDrive/
│   └── driveVault/          # Custom Go age-encrypted Google Drive backup CLI (main.go)
└── legacy/                  # Archived pre-Ansible Bash install scripts & standalone configs
```

---

## Quick Start

See **[ansible/README.md](./ansible/README.md)** for full control-node setup, SSH bootstrap, Ansible Vault encryption, dry-run (`--check --diff`) commands, and day-2 workflows.
