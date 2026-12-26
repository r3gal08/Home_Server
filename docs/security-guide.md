# Security Architecture & Hardening Guide

`Home_Server` is designed around **defense in depth**: rather than relying on a single perimeter (like a firewall or VPN), every layer—edge networking, host accounts, SELinux labels, Linux capabilities, systemd sandboxing, rootless containers, and secret storage—enforces least privilege independently.

```mermaid
flowchart TB
    Edge["1. Edge & Network Boundary<br/>Router: 51820/udp ONLY · WireGuard wg0 zone · Caddy (lan_wg_only) · Closed exporter ports"]
    Host["2. Host Accounts & Privilege Boundary<br/>Unprivileged SSH (admin, zero sudoers, su) · System accounts (&lt;1000, /sbin/nologin)"]
    SELinux["3. SELinux Enforcing & MCS<br/>Type Enforcement (bin_t, httpd_exec_t, container_t) · MCS category isolation (:z vs :Z)"]
    Sandbox["4. Process & Container Sandboxing<br/>Rootless Podman Quadlets (0640 root:admin) · cgroup v2 caps · systemd ProtectSystem/PrivateTmp · CAP_SYS_RAWIO only"]
    Agents["5. Autonomous Agent &amp; Inside-Out SSRF Boundary<br/>Zero PublishPort · slirp4netns no-loopback · Tavily cloud web_extract · Split Discord/cron toolsets · :ro,Z config/SOUL"]
    Secrets["6. Secrets &amp; Data Hygiene<br/>Encrypted Ansible Vault pre-flight guard · 0640 .env (force_env=false) · On-host WG keygen · age-encrypted driveVault"]

    Edge --> Host --> SELinux --> Sandbox --> Agents --> Secrets
```

---

## 1. SELinux Enforcing & Multi-Category Security (MCS)

Rocky Linux runs with **SELinux Enforcing** across the entire host (no permissive mode and no blanket `audit2allow` workarounds).

### Anatomy of an SELinux Label
Every process (`ps -eZ`) and file (`ls -Z`) carries a 4-part security context:

```text
system_u : system_r : container_t : s0:c123,c456
   │          │            │             │
  user       role        type        MCS level (sensitivity + categories)
```

SELinux enforces two orthogonal checks whenever a process accesses a file or spawns a binary:
1. **Type Enforcement (TE):** Does the process's **type** have policy permission to read, write, or execute the target's **type**?
2. **Multi-Category Security (MCS):** Are the process's **categories** a superset of the target file's categories?

### Type Enforcement Across `Home_Server`

| Component | Deployed File Label | Runtime Process Domain | Why This Label Matters |
| :--- | :--- | :--- | :--- |
| **Custom Caddy binary** (`/usr/local/bin/caddy`) | `httpd_exec_t` | `httpd_t` | Keeps the custom DuckDNS Caddy binary inside RHEL/Rocky's confined web server domain instead of dropping it into `unconfined_service_t`. Paired with the persistent boolean `httpd_can_network_connect=on` so Caddy can reach local backends (`127.0.0.1:*`) and ACME/DuckDNS APIs. |
| **Host exporter & CLI binaries** (`node_exporter`, `smartctl_exporter`, `drivevault`) | `bin_t` | `unconfined_service_t` | Standard system executable label. Guarantees `systemd` (`init_t`) can execute binaries installed outside RPMs without hitting `203/EXEC` (`Permission denied`). |
| **`/usr/sbin/smartctl`** (invoked by `smartctl_exporter`) | `fsdaemon_exec_t` | `fsdaemon_t` | Allows `smartctl` to transition cleanly into its native SMART daemon domain. *(Because of this domain transition, `NoNewPrivileges` is intentionally omitted from `smartctl_exporter.service` to prevent `nnp_transition` AVC denials.)* |
| **Podman containers & bind mounts** | `container_file_t` | `container_t` | Restricts containerized workloads strictly to volumes and host directories explicitly labeled `container_file_t` and mounted into that container. |

> [!NOTE]
> **Why `bin_t` is applied explicitly (`sefcontext` + `restorecon`):**
> An interactive SSH session (`admin` or `root`) runs in `unconfined_t` and can execute almost any file regardless of its label. `systemd`, however, runs in the confined `init_t` domain and refuses to execute binaries that carry non-executable labels like `tmp_t` or `user_home_t` (which can happen when extracting or staging archives). Registering `bin_t` with `sefcontext` and running `restorecon` guarantees `systemd` can always start and upgrade the service cleanly.

### Multi-Category Security (MCS): Isolating Containers from Each Other
All rootless Podman containers (`prm`, `grf`, `jf`, `qbt`, `dt`, `es01`, etc.) share the **exact same SELinux type** (`container_t`), and their bind-mounted files share `container_file_t`. Without MCS, Type Enforcement alone would allow a compromised container to access another container's `container_file_t` files if it ever broke out of its mount namespace.

To close that gap, Podman assigns every running container a **unique random pair of MCS categories** (from `c0`–`c1023`):

```mermaid
flowchart LR
    subgraph Procs["Running Container Processes (all type: container_t)"]
        PRM["prm<br/>container_t:s0:c10,c20"]
        GRF["grf<br/>container_t:s0:c30,c40"]
    end

    subgraph Files["Host Bind Mounts (all type: container_file_t)"]
        PRIV["Private Mount (:Z)<br/>container_file_t:s0:c10,c20"]
        SHARED["Shared Mount (:z)<br/>container_file_t:s0 (no categories)"]
    end

    PRM -->|"✅ c10,c20 ⊇ c10,c20"| PRIV
    GRF -. "❌ c30,c40 ⊉ c10,c20 (Blocked)" .-> PRIV
    PRM -->|"✅ c10,c20 ⊇ ∅"| SHARED
    GRF -->|"✅ c30,c40 ⊇ ∅"| SHARED
```

* **`:Z` (uppercase — Private MCS label):** Stamps the container's unique categories (`s0:c10,c20`) onto the host directory so **only that single container** can access it (used on single-owner mounts like `/fleet-certs:Z`).
* **`:z` (lowercase — Shared MCS label):** Labels the mount with `s0` (empty category set), allowing **any container that explicitly bind-mounts that path** to access it—combined with `:ro,z` whenever write access isn't needed (e.g., `prm/prometheus.yml`, `grf/provisioning`, `grf/dashboards`, and Jellyfin's `/media:ro,z`).

### Persistent Bind-Mount Labeling (`selinux_dir.yml`)
Host bind-mount directories are provisioned through [`ansible/roles/podman_quadlet/tasks/selinux_dir.yml`](../ansible/roles/podman_quadlet/tasks/selinux_dir.yml), which:
1. Verifies via `mountpoint -q` that any parent path under `host_mounts` (like `/mnt/storage`) is actually mounted before creating directories—preventing accidental writes to the OS SSD if the storage HDD is detached.
2. Registers a persistent policy rule with `community.general.sefcontext` (`<dir>(/.*)?` → `container_file_t`) and applies it with `restorecon -irv` so labels survive future relabels.

---

## 2. Host Daemon Hardening & Linux Capabilities

Because custom Go binaries labeled `bin_t` run in `unconfined_service_t` under SELinux, host-level daemons (`node_exporter`, `smartctl_exporter`) are hardened through **dedicated accounts, Linux capabilities, and `systemd` mount sandboxing** rather than running as `root`.

### Non-Interactive System Accounts
Both exporters run under dedicated system accounts created with `system: true` (UID/GID `< 1000`), `shell: /sbin/nologin`, `home: /nonexistent`, and `create_home: false`—giving them zero login shell, no password, and no home directory.

### Least-Privilege Linux Capabilities (`smartctl_exporter` Case Study)
Upstream's default `smartctl_exporter.service` runs as `User=root` and binds to `0.0.0.0:9633`. In [`smartctl_exporter.service.j2`](../ansible/roles/monitoring_exporters/templates/smartctl_exporter.service.j2), root is eliminated completely by splitting file access and kernel permissions into two minimal pieces:

```ini
User=smartctl_exporter
Group=smartctl_exporter
SupplementaryGroups=disk           # 1. File permission to open /dev/sd* (root:disk 0660)

CapabilityBoundingSet=CAP_SYS_RAWIO # 2. Hard ceiling: can never hold any other root capability
AmbientCapabilities=CAP_SYS_RAWIO   # 3. Preserves CAP_SYS_RAWIO across execve() into /usr/sbin/smartctl
```

* **`SupplementaryGroups=disk`** grants filesystem permission to open `/dev/sda` and `/dev/sdb`.
* **`CAP_SYS_RAWIO`** grants the single kernel capability required for SATA SAT pass-through `ioctl` queries (ordinary group permissions alone are blocked by the kernel for raw drive commands).
* **`AmbientCapabilities=`** preserves that capability across `execve()` when the non-root `smartctl_exporter` process spawns `/usr/sbin/smartctl` (normally, the kernel strips capabilities on `execve()` for non-root users).
* **`CapabilityBoundingSet=`** caps the process and its children so they can never acquire any other capability.

### `systemd` Filesystem & Namespace Sandboxing

| Directive | Used On | What It Enforces |
| :--- | :--- | :--- |
| **`ProtectSystem=strict`** | `node_exporter`, `smartctl_exporter` | Remounts the entire OS filesystem tree (`/`, `/etc`, `/usr`, `/var`) **read-only** inside the service's mount namespace. Neither exporter needs to write to disk. |
| **`ProtectHome=yes`** | `smartctl_exporter` | Completely hides `/home`, `/root`, and `/run/user` behind empty inaccessible mounts. |
| **`ProtectHome=read-only`** | `node_exporter` | Blocks all writes to `/home` and `/root` while still allowing `statfs()` to report disk usage if `/home` is a separate partition. |
| **`PrivateTmp=yes`** | `node_exporter`, `smartctl_exporter` | Gives each service its own isolated `/tmp` and `/var/tmp` mount namespace (preventing temp-file snooping or symlink attacks) and auto-deletes it when the unit stops. |

---

## 3. Rootless Containers & Host Privilege Separation

* **No `sudoers` for SSH user (`admin`):** SSH login uses `ed25519` keys for the unprivileged `admin` user, which has zero `sudoers` rules. Ansible escalates only via `become_method = su` (`-K`).
* **Immutable Quadlet Units (`/etc/containers/systemd/users/`):** All `.container`, `.volume`, `.network`, and `.env` files are deployed as `root:admin` (`0640`) rather than inside `~admin/.config/containers/systemd/`. The unprivileged `user@1000.service` manager can read and execute units, while a compromised container or `admin` process cannot tamper with unit definitions or inject privileged flags.
* **User Namespace Containment:** All containers run rootless under `admin`'s subordinate UID/GID ranges (`/etc/subuid`, `/etc/subgid`). Even containers that run as `uid 0` internally (e.g., `elastic-setup-certs` or LinuxServer `PUID=0`) map to unprivileged `admin` on the host—zero host root privileges.
* **Resource Isolation (cgroup v2):** `/etc/systemd/system/user@.service.d/delegate.conf` (`Delegate=yes`) enables kernel-enforced `PodmanArgs=--memory ...` ceilings on every container so a memory leak or OOM spike cannot destabilize the host.

---

## 4. Network & Edge Hardening

* **Zero Public TCP Exposure:** Only `51820/udp` (WireGuard) is forwarded on the home router. Ports `80` and `443` remain closed to the public internet (see [`proxy-guide.md`](proxy-guide.md)).
* **Dedicated `firewalld` Zone for `wg0`:** The `wireguard` zone permits only `dns` (`53`), `https` (`443`), and `ssh` (`22`). Internal LAN application ports (like Grafana `:3000` or Kibana `:5601`) are never exposed on `wg0`; remote peers reach them strictly over Caddy HTTPS (`(lan_wg_only)` + Let's Encrypt DNS-01 TLS).
* **Zero-Port Internal Services & Local-Only Scraping:**
  * Prometheus (`prm`) declares **no `PublishPort=`** at all—only Grafana (`grf`) reaches `http://prm:9090` over `monitoring.network`.
  * `node_exporter` (`:9100`) and `smartctl_exporter` (`:9633`) bind strictly to the LAN IP (`192.168.2.56`, never `0.0.0.0` or `wg0`), and **both ports remain closed in `firewalld`**. Rootless Podman's `slirp4netns` reaches `192.168.2.56` over the host's trusted `lo` routing table while external LAN devices are dropped by `firewalld`.
* **Kernel-Level VPN Kill Switch:** qBittorrent (`qbt`) shares Gluetun's network namespace (`Network=container:glt`), forcing all torrent egress through Mullvad WireGuard `iptables` rules (see [`vpn-guide.md`](vpn-guide.md)).

---

## 5. Autonomous AI Agent Isolation & Inside-Out SSRF Hardening (`hrm-web`)

Traditional workloads (`jf`, `grf`, `dt`) never fetch arbitrary URLs chosen from untrusted external text. Autonomous LLM agents like [`hrm-web`](../ansible/roles/hermes/templates/hrm-web.container.j2) (Hermes Agent) invert the classic perimeter model: every morning at 07:00, `hrm-web` searches public CVE/advisory feeds and extracts third-party pages, creating an **inside-out (Confused Deputy / SSRF)** threat model.

### Why Host/LAN Listeners Matter Inside-Out (Even Behind `wg0`)
From the outside internet, `wg0` (`51820/udp`, with split-horizon `dnsmasq` bound strictly to `10.66.66.1` for remote WireGuard peers) is the only open ingress path, and `hrm-web` declares **zero `PublishPort=`** mappings (`HERMES_DASHBOARD=0`). However, because `hrm-web` runs *on* `homeserver`, its outbound sockets originate **already inside** the edge firewall:
* `homeserver` itself owns `192.168.2.56` (host LAN IP, where `node_exporter :9100`, `smartctl_exporter :9633`, `qbt :8080`, `*arr`, `grf :3000`, and `jf :8096` listen) and `10.66.66.1` (`wg0`, where Caddy listens on `:443` with `(lan_wg_only)`).
* Because rootless Podman's user-mode `slirp4netns` initiates outbound connections from the host routing context, a container performing local HTTP extraction could otherwise be tricked by an embedded prompt injection into probing `http://192.168.2.56:9100/metrics` or LAN devices (`192.168.2.0/24`) and summarizing responses back to Discord.

### Layered Controls Applied to `hrm-web`
1. **Network & Loopback Isolation:**
   * Excluded from all internal Podman bridge networks (`monitoring.network`, `elastic.network`, `media.network`, `ngo.network`).
   * `Network=slirp4netns:allow_host_loopback=false,enable_ipv6=false` disables `slirp4netns`'s `10.0.2.2` host-loopback gateway and IPv6 routes.
2. **Cloud-Offloaded Extraction (`web.backend: tavily`):**
   * Both `web_search` and `web_extract` are pinned to Tavily's cloud API alongside `security.allow_private_urls: false` in [`config.yaml.j2`](../ansible/roles/hermes/templates/config.yaml.j2). Scraped article URLs are fetched from Tavily's external servers rather than `homeserver`'s network stack, neutralizing local RFC 1918/LAN SSRF probes.
3. **Toolset Lockdown, Turn Caps & Split-Surface Memory Protection:**
   * `agent.disabled_toolsets` strips `terminal`, `file`, `execute_code`, `browser`, `delegation`, `cronjob`, and `mcp`; `cron.allow_agent_scheduling: false` blocks autonomous schedule creation; `agent.max_turns: 15` caps token burn per invocation.
   * **Split-surface `platform_toolsets`:** Interactive Discord sessions (fail-closed behind `DISCORD_ALLOWED_USERS`) receive `[web, memory]` so standing preferences can be saved across days, while unattended scheduled cron runs (`platform_toolsets.cli: [web]`) still inject `MEMORY.md` as read-only context **without** loading the `memory` write tool during unsupervised web scraping.
4. **Read-Only (`:ro,Z`) Configs/Skills & Private MCS Isolation:**
   * Declarative files in `/etc/containers/systemd/users/hrm-web` (`config.yaml`, `SOUL.md`, `skills/cyber-brief`) are bind-mounted directly into `/opt/data` with `:ro,Z` (matching `prm` and `grf`), while mutable runtime state (`state.db`, `memories/`, `cron/`, `logs/`) lives inside `hrm-web-data.volume` under unprivileged container user `hermes` (`uid 10000`, mapped to a host `/etc/subuid` ID). Kernel `EROFS` mount enforcement prevents the agent from ever modifying its own config, persona, or skill definitions.
5. **Future Internal Monitoring Trust-Zone Guardrail (`prm` Admin API):**
   * Because Prometheus (`prm`) runs with unauthenticated `--web.enable-admin-api` and `--web.enable-lifecycle` inside `monitoring.network`, future internal triage Quadlets (`hrm-ops`) must **never** join `monitoring.network`; instead, they should query via Grafana (`:3000`) using `mcp-grafana --disable-write` and a `Viewer`-role Grafana Service Account token.

---

## 6. Secrets & Backup Hygiene

* **Ansible Vault Pre-Flight Guard:** Before applying any role, [`common/tasks/main.yml`](../ansible/roles/common/tasks/main.yml) inspects `inventory/group_vars/all/vault.yml` on the control node and aborts immediately if it does not begin with `$ANSIBLE_VAULT;`.
* **Non-Destructive Runtime Secrets (`0640` + `force_env=false`):** Passwords, API tokens, and JWT keys stay out of `.container` files and live in `root:admin` (or `root:caddy`) `0640` `.env` files. Routine Ansible runs leave live `.env` files untouched unless `-e force_env=true` is explicitly passed.
* **On-Host WireGuard Key Generation:** WireGuard server and peer private keys / PSKs are generated directly on `homeserver` (`0600`) and never leave the host or touch control-node temp files.
* **Zero-Knowledge Cloud Archiving (`driveVault`):** Client-side `age` encryption with per-file 256-bit random passphrases, obfuscated `<hex>.bin` remote filenames, and SHA-256 restore verification before anything touches Google Drive via `rclone`.

---

## 7. Day-2 Security Verification Commands

Run on `homeserver` (`su -` for root-scoped checks):

```bash
# Inspect SELinux file labels on custom binaries & Quadlet bind mounts
ls -Z /usr/local/bin/caddy /usr/local/bin/node_exporter /usr/local/bin/smartctl_exporter
ls -Zd /etc/containers/systemd/users/prm /etc/containers/systemd/users/grf

# Inspect running SELinux domains and container MCS categories (s0:cX,cY)
ps -eZ | grep -E 'caddy|node_exporter|smartctl_exporter|prometheus|grafana'

# Check for any recent SELinux AVC denials
ausearch -m AVC,USER_AVC -ts recent

# Verify effective Linux capabilities on smartctl_exporter (should show only cap_sys_rawio)
grep -E '^(CapEff|CapBnd|CapAmb):' /proc/$(pgrep -x smartctl_exporter)/status

# Audit listening sockets and active firewalld zones
ss -tulpn
firewall-cmd --list-all-zones | grep -E '^[a-z]|interfaces:|services:|ports:'
```
