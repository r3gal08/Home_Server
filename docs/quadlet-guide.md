# Rootless Podman Quadlet Architecture & Reference

All containerized workloads in this repository run as **rootless Podman Quadlets** managed natively by `systemd --user`—eliminating any root-privileged container daemon (`dockerd`) and replacing imperative `docker-compose` stacks with declarative `systemd` unit files.

---

## 1. Host Foundation (`podman_quadlet` Role)

```mermaid
flowchart LR
    Ansible["Ansible Control Node<br/>(renders .container / .volume / .network)"]
    Dir["/etc/containers/systemd/users/<br/>(root:admin · 0640)"]
    Gen["Quadlet Generator<br/>(daemon-reload)"]
    Mgr["user@1000.service<br/>(linger enabled · Delegate=yes)"]
    Pods["Rootless Containers<br/>(unprivileged user namespace)"]

    Ansible -->|"Templates & Secrets"| Dir --> Gen --> Mgr --> Pods
```

The [`podman_quadlet`](../ansible/roles/podman_quadlet/tasks/main.yml) foundation role configures four prerequisites on Rocky Linux before any workload role runs:

1. **System-Wide Rootless Unit Directory (`/etc/containers/systemd/users/`):**
   Instead of placing units inside `~/.config/containers/systemd/` (where a compromised user process could modify its own unit files or read world-accessible configs), Ansible deploys all `.container`, `.volume`, `.network`, and `.env` files to `/etc/containers/systemd/users/` owned by `root:admin` with `0640` permissions. The unprivileged `admin` user session can read and execute the units, while only `root` can modify them.
2. **Session Lingering (`loginctl enable-linger admin`):**
   Starts `user@<uid>.service` automatically at boot and keeps rootless containers running when no SSH session is active.
3. **cgroup v2 Resource Delegation (`Delegate=yes`):**
   By default, `systemd` does not delegate `memory`, `cpu`, or `pids` cgroup controllers to unprivileged user managers, causing `PodmanArgs=--memory ...` limits to fail or be ignored. [`podman_quadlet`](../ansible/roles/podman_quadlet/tasks/main.yml) installs `/etc/systemd/system/user@.service.d/delegate.conf` with `Delegate=yes` so hard memory caps (`512m` to `10g`) are enforced by the kernel.
4. **Non-Interactive User D-Bus Environment:**
   Non-interactive Ansible SSH tasks do not inherit `pam_systemd` session variables, so the role exports `XDG_RUNTIME_DIR=/run/user/<uid>` and `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/<uid>/bus` (`podman_user_bus_env`) for all `systemctl --user` handlers and service tasks.

---

## 2. Compose-to-Quadlet Directive Mapping

| Docker Compose | Podman Quadlet | Notes |
| :--- | :--- | :--- |
| `networks: <name>:` | `<name>.network` (`NetworkName=<name>`) | Dedicated Podman bridge with internal DNS resolution |
| `volumes: <name>:` | `<name>.volume` (`VolumeName=<name>`) | Persistent named volume in rootless storage |
| `env_file: .env` | `EnvironmentFile=/etc/containers/systemd/users/<app>.env` | Runtime container secrets (`0640`); non-secret settings are rendered via Ansible Jinja2 |
| `depends_on: condition: service_healthy` | `After=` + `Requires=` + `Notify=healthy` | Native `systemd` ordering gated on `sd_notify(READY=1)` |
| `mem_limit:` / `ulimits:` | `PodmanArgs=--memory 2g --ulimit memlock=-1:-1` | Requires cgroup v2 `Delegate=yes` on `user@.service` |
| `devices: - /dev/dri:/dev/dri` | `PodmanArgs=--device=/dev/dri:/dev/dri` | GPU render-node passthrough (e.g., Jellyfin VAAPI transcoding) |
| `ports: "8080:8080"` | `PublishPort=8080:8080` | Supports `/tcp` (default) and `/udp` |
| `healthcheck:` | `HealthCmd=`, `HealthInterval=`, `HealthRetries=` | Direct mapping inside `[Container]` |

---

## 3. Network Topologies Used Across Roles

| Pattern | Quadlet Directive | Roles Using It | Why This Topology Is Chosen |
| :--- | :--- | :--- | :--- |
| **Isolated Bridge** | `Network=elastic.network`<br/>`Network=media.network`<br/>`Network=monitoring.network`<br/>`Network=ngo.network` | `elastic_stack`, `media_arr`, `media_vpn`, `monitoring_stack`, `nightlio` | Groups related services onto a private subnet with container-name DNS (`http://es01:9200`, `http://parr:9696`, `http://prm:9090`, `http://ngo-api:8000`) while isolating unrelated apps. |
| **Shared Container Namespace** | `Network=container:glt` | `media_vpn` ([`qbt.container.j2`](../ansible/roles/media_vpn/templates/qbt.container.j2)) | Attaches qBittorrent directly into Gluetun's network stack so all egress traffic is subject to Gluetun's kernel `iptables` VPN kill switch (see [`vpn-guide.md`](vpn-guide.md)). |
| **Host Networking** | `Network=host` | `jellyfin` ([`jellyfin.container.j2`](../ansible/roles/jellyfin/templates/jellyfin.container.j2)) | Avoids bridge NAT so local DLNA/SSDP multicast discovery (`1900/udp`, `7359/udp`) works reliably across LAN devices. |
| **Default Pasta / Slirp4netns** | *(omitted)* + `PublishPort=` | `donetick`, `minecraft`, `yt_downloader` | Standalone single-container workloads that only expose one host port and need no east-west container DNS. |
| **Outbound-Only Hardened Slirp4netns** | `Network=slirp4netns:allow_host_loopback=false,enable_ipv6=false` *(no `PublishPort=`)* | `hermes` ([`hrm-web.container.j2`](../ansible/roles/hermes/templates/hrm-web.container.j2)) | Outbound-only WAN AI research zone: disables `10.0.2.2` host loopback forwarding, disables IPv6 routes, and exposes zero listening host ports. |

---

## 4. Storage, SELinux & User Namespaces

### Named Volumes vs. Host Bind Mounts
- **Application state & databases** use named `.volume` Quadlets (e.g., `dt-data.volume`, `elastic-esdata01.volume`). Where an application generates large ephemeral artifacts alongside critical state, volumes are split—for example, [`jellyfin`](../ansible/roles/jellyfin/templates/jellyfin.container.j2) separates `jellyfin-config.volume:/config` (database, plugins, user metadata) from `jellyfin-cache.volume:/cache` (transcode chunks and image thumbnails) so `/config` backups stay small and `/cache` can be purged safely.
- **Large media and download trees** on `/mnt/storage` use host bind mounts with `AssertPathExists=` in `[Unit]` and a pre-flight `mountpoint -q` check in [`selinux_dir.yml`](../ansible/roles/podman_quadlet/tasks/selinux_dir.yml) so containers refuse to start or create directories on the OS root disk if `/mnt/storage` is unmounted.

### SELinux Contexts (`container_file_t`, `:z`, `:Z`)
Rocky Linux runs with **SELinux Enforcing** (see [`security-guide.md`](security-guide.md) for a full breakdown of SELinux type enforcement, MCS container isolation, and host daemon hardening):
- Host directories created via [`podman_quadlet/tasks/selinux_dir.yml`](../ansible/roles/podman_quadlet/tasks/selinux_dir.yml) receive persistent `container_file_t` policy rules (`sefcontext` + `restorecon`).
- Multi-container shared mounts (such as `/mnt/storage/media:/media:z` across `qbt`, `rarr`, `sarr`, and `:ro,z` on `jf`) use lowercase `:z` (shared MCS label), while single-container exclusive mounts (such as `/fleet-certs:Z`) use uppercase `:Z` (private MCS label).

### User Namespace Mapping (`UserNS=keep-id` vs. Rootless `User=0`)
- **`UserNS=keep-id`** (used in [`ytd.container.j2`](../ansible/roles/yt_downloader/templates/ytd.container.j2)): Maps the host `admin` UID/GID directly to the same UID/GID inside the container so files written to host bind mounts remain owned by `admin` rather than subordinate `/etc/subuid` ranges.
- **`User=0` in rootless mode** (used in [`elastic-setup-certs.container.j2`](../ansible/roles/elastic_stack/templates/elastic-setup-certs.container.j2)): Runs as `uid 0` *inside* the user namespace (needed for `chown`/`chmod` on generated TLS certificates), which maps transparently to the unprivileged `admin` UID on the host with zero host privilege escalation.

---

## 5. Multi-Service Orchestration & Readiness (Elastic Stack Case Study)

### Breaking Circular Init Dependencies with Oneshot Quadlets
In a traditional Docker Compose Elastic deployment, a single `setup` container generates TLS certificates first, passes a file-existence health check so `es01` can boot, and *keeps running* in the background waiting for `es01` to become healthy before setting `kibana_system` passwords:

```mermaid
flowchart LR
    A["Compose setup starts"] --> B["Generate certs"]
    B --> C["Healthcheck passes<br/>(cert file exists)"]
    C --> D["es01 starts"]
    D --> E["setup waits for es01"]
    E --> F["setup sets password"]
    F --> G["kibana starts"]
```

`systemd` unit ordering (`After=`) waits for a unit to reach an **active** state—not an intermediate health check on a still-running setup script. Keeping certificate generation and post-boot password configuration in a single unit creates a circular dependency (`es01` needs `setup` to finish certs, while `setup` needs `es01` running to set passwords).

In [`ansible/roles/elastic_stack/`](../ansible/roles/elastic_stack/tasks/main.yml), the workflow is split into two `Type=oneshot` (`RemainAfterExit=yes`) units bracketing `elastic-es01`:

```mermaid
flowchart LR
    A["elastic-setup-certs<br/>(Type=oneshot)"] --> B["elastic-es01<br/>(Notify=healthy)"]
    B --> C["elastic-setup-passwords<br/>(Type=oneshot)"]
    C --> D["elastic-kibana"]
```

### Readiness Gating with `Notify=healthy`
By default, `systemd` marks a container unit active as soon as the container process spawns—long before a heavy service like Elasticsearch finishes JVM initialization. Setting `Notify=healthy` in [`elastic-es01.container.j2`](../ansible/roles/elastic_stack/templates/elastic-es01.container.j2) instructs Podman to delay `sd_notify(READY=1)` until `HealthCmd` succeeds:

```mermaid
sequenceDiagram
    participant systemd as systemd --user
    participant es01 as elastic-es01
    participant hc as HealthCmd
    participant pw as elastic-setup-passwords

    systemd->>es01: Start container
    Note over es01: JVM initializing...
    loop Every 10s
        systemd->>hc: Run HealthCmd
        hc-->>systemd: unhealthy
    end
    Note over es01: HTTPS API ready
    systemd->>hc: Run HealthCmd
    hc-->>systemd: healthy
    es01-->>systemd: sd_notify(READY=1)
    systemd->>pw: Start (After=elastic-es01.service)
    Note over pw: Configures kibana_system password
    pw-->>systemd: Exit 0 (RemainAfterExit=yes)
```

### Deploy-Time Jinja2 Rendering vs. Runtime `EnvironmentFile=`
Unlike Docker Compose, Quadlet's `systemd` generator runs at `daemon-reload` time (before `EnvironmentFile=` is loaded) and **does not perform `${VAR}` variable expansion** inside `.container` directives (`PublishPort=`, `Environment=foo=${BAR}`).
- **Non-secret configuration** (ports, memory caps, cluster names, versions, host paths) is rendered directly into unit files at deploy time by Ansible's Jinja2 templates (`{{ elastic_es_port }}`, `{{ jellyfin_memory }}`).
- **Secrets** (passwords, JWT keys, WireGuard private keys) remain out of unit files and are loaded at container runtime via `0640` `EnvironmentFile=` files (`elastic.env`, `glt.env`, `dt.env`, `ngo.env`). Where two containers expect the same secret under different variable names (e.g., `KIBANA_PASSWORD` and `ELASTICSEARCH_PASSWORD`), [`elastic.env.j2`](../ansible/roles/elastic_stack/templates/elastic.env.j2) populates both keys from a single Ansible Vault variable.

---

## 6. Day-2 `systemd --user` Operations

Run these commands on `homeserver` as `admin`:

```bash
# Reload Quadlet generator and inspect generated systemd units (dry-run)
/usr/libexec/podman/quadlet -dryrun -user
systemctl --user daemon-reload

# Check status or follow logs for any Quadlet-backed service
systemctl --user list-units 'elastic-*' 'prm*' 'grf*' 'jellyfin*' 'glt*' 'qbt*' 'parr*' 'rarr*' 'sarr*' 'hrm-*'
systemctl --user status jellyfin.service
journalctl --user -u elastic-es01.service -f

# Restart a service (note: restarting glt.service also requires restarting qbt.service)
systemctl --user restart dt.service
systemctl --user restart glt.service qbt.service
```
