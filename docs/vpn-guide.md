# VPN + qBittorrent Stack: Architecture & Setup Guide

## How It Works

```mermaid
flowchart LR
    subgraph Host["Host Machine (Rocky Linux)"]
        subgraph MediaNet["media.network (Podman Bridge)"]
            Arr["*arr Stack<br/>(rarr / sarr / parr)"]
            subgraph GluetunNS["Gluetun's Network Namespace (glt)"]
                G["Gluetun Container (glt)"]
                Q["qBittorrent Container (qbt)"]
                G --- Q
            end
        end
        FW["firewalld :8080"]
    end

    Internet["Internet / Torrent Peers"]
    Mullvad["Mullvad VPN Server"]
    Browser["LAN Browser"]

    Browser -->|"WebUI :8080"| FW --> GluetunNS
    Arr -->|"Internal API :8080"| GluetunNS
    G -->|"WireGuard Tunnel<br/>(encrypted)"| Mullvad -->|"Exit traffic"| Internet
```

The key concept: **qBittorrent (`qbt`) has no network of its own.** It lives entirely inside Gluetun's network namespace via `Network=container:glt`. Every single outbound packet — torrent peer connections, DHT, DNS lookups, and tracker announces — enters and exits through Gluetun's Mullvad WireGuard tunnel.

Meanwhile, the \*arr apps (`parr`, `rarr`, `sarr`) sit outside the VPN on `media.network`: they query indexers/metadata directly over HTTPS (avoiding VPN rate-limits and Cloudflare blocks, per Servarr best practices) and talk to qBittorrent's WebUI internally at `http://glt:8080`.

---

## Files

| File | Purpose |
|------|---------|
| [`glt.container.j2`](../ansible/roles/media_vpn/templates/glt.container.j2) | VPN gateway container (Mullvad WireGuard), attached to `media.network` |
| [`qbt.container.j2`](../ansible/roles/media_vpn/templates/qbt.container.j2) | Headless torrent client (`Network=container:glt`), mounts `/mnt/storage/media:/media:z` |
| [`qbt-data.volume`](../ansible/roles/media_vpn/files/qbt-data.volume) | Persistent named volume for qBittorrent settings & resume data |
| [`glt.env.j2`](../ansible/roles/media_vpn/templates/glt.env.j2) | Renders `/etc/containers/systemd/users/glt.env` (`root:admin`, `0640`) from Ansible Vault |
| [`media_vpn/tasks/main.yml`](../ansible/roles/media_vpn/tasks/main.yml) | Ansible role tasks (kernel modules, firewalld, and Quadlet deployment) |

---

## The Kill Switch — How It Works

Gluetun's kill switch is **on by default and cannot accidentally be disabled.**

When Gluetun starts, it configures `iptables` rules inside its network namespace that **only allow outbound internet traffic through the WireGuard tunnel interface (`tun0`/`wg0`)**:

```text
ALLOW outbound internet traffic on the VPN tunnel interface
ALLOW local WebUI traffic on port 8080 (lo + media.network via FIREWALL_INPUT_PORTS=8080)
DROP everything else
```

If the VPN connection drops:
1. The WireGuard tunnel interface goes down
2. **All outbound internet traffic is blocked** — no DNS leaks, no peer connections, nothing
3. Gluetun automatically attempts to reconnect
4. Once reconnected, traffic resumes through the new tunnel

Because `qbt` shares this exact network namespace, it is subject to the same kernel `iptables` rules. It physically **cannot** send torrent traffic outside the tunnel.

> [!IMPORTANT]
> Unlike software-level kill switches in desktop VPN apps (which can fail or race), this kill switch operates at the **kernel firewall level** inside an isolated network namespace.

---

## Why Ports & Networks Are Declared on `glt`, Not `qbt`

```ini
# In glt.container:
Network=media.network
Environment=FIREWALL_INPUT_PORTS=8080
PublishPort=8080:8080      # ← qBittorrent's WebUI port, declared HERE

# In qbt.container:
Network=container:glt      # ← shares Gluetun's network, NO ports here
```

Because `qbt` sets `Network=container:glt`, it has no separate IP address or interfaces—when qBittorrent binds `:8080`, it binds inside `glt`'s network namespace:
- `PublishPort=8080:8080` exposes the WebUI to the host/LAN.
- `Network=media.network` + `FIREWALL_INPUT_PORTS=8080` allows `rarr` and `sarr` to send torrents to `http://glt:8080` over the internal Podman bridge without exposing torrent traffic outside the VPN.

---

## Mullvad WireGuard Credentials

1. Authenticate to the [Mullvad account portal](https://mullvad.net/en/account) and open the [WireGuard config generator](https://mullvad.net/en/account/wireguard-config).
2. Generate a key and download a `.conf` file:

```ini
[Interface]
PrivateKey = aB1cD2eF3gH4iJ5kL6mN7oP8qR9sT0uV1wX2yZ3a4=    ← WIREGUARD_PRIVATE_KEY
Address = 10.68.123.45/32                                      ← WIREGUARD_ADDRESSES
```

3. Store `vault_mullvad_wg_private_key` and `vault_mullvad_wg_addresses` in the encrypted Ansible Vault (`ansible/inventory/group_vars/all/vault.yml`), which renders `/etc/containers/systemd/users/glt.env` on deployment.

> [!CAUTION]
> On the host, `glt.env` holds `WIREGUARD_PRIVATE_KEY` (`root:admin`, `chmod 0640`) and is preserved untouched on routine playbook runs unless `-e force_env=true` is passed. Keep Mullvad keys strictly inside encrypted `vault.yml`—never commit plaintext `.env` files to Git.

---

## Dependency Chain

```mermaid
flowchart TD
    DT["default.target<br/>(user session start)"]
    NET["network-online.target"]
    MNET["media-network.service"]
    GL["glt.service"]
    QB["qbt.service"]

    DT -->|"WantedBy"| GL
    DT -->|"WantedBy"| QB
    NET -->|"After + Wants"| GL
    MNET -->|"Requires + After"| GL
    GL -->|"Requires + After"| QB
```

- `glt.service` waits for host networking and `media.network`, then establishes the Mullvad tunnel.
- `qbt.service` has `Requires=glt.service` + `After=glt.service` — it **will not start** unless `glt` is running, and **stops** if `glt` stops.
- Whenever `glt.service` restarts, restart `qbt.service` as well (`systemctl --user restart glt.service qbt.service`) so `qbt` attaches to the fresh network namespace.

---

## Deployment Steps (via Ansible)

```bash
cd ansible

# 1. Populate vault_mullvad_wg_private_key & vault_mullvad_wg_addresses in Vault
EDITOR=vim ansible-vault edit inventory/group_vars/all/vault.yml

# 2. Deploy Gluetun + qBittorrent (media_common runs automatically as a dependency)
ansible-playbook playbooks/media.yml -K --ask-vault-pass --tags media_vpn

# 3. On homeserver (as admin): verify Gluetun connected & get initial qBittorrent WebUI password
podman logs --tail 40 glt
podman logs qbt | grep -i password
```

---

## Required qBittorrent WebUI Settings (`http://<server-ip>:8080`)

1. **Bind strictly to Gluetun's VPN interface *(prevents `DHT: 0 nodes` / metadata stalls)*:**
   - **Settings → Advanced → Network interface:** **`tun0`** *(prevents libtorrent from binding to `eth0` during container startup and acts as a second kill switch)*.
   - **Settings → Advanced → Optional IP address to bind to:** **`All IPv4 addresses`** *(avoid hardcoding the `10.x.x.x` IP so binding survives Mullvad key rotation)*.

2. **Connection & BitTorrent Protocol:**
   - **Settings → Connection → Proxy Server → Type:** **`None`**
   - **Settings → Connection → Peer connection protocol:** **`TCP and uTP`**
   - **Settings → BitTorrent:** Enable **DHT** and **PeX**; set **Encryption mode** to **`Allow encryption`** *(not "Require encryption")*.

3. **Downloads, Categories & Extension Filtering *(for \*arr hardlinks & safety)*:**
   - **Settings → Downloads → Default Torrent Management Mode:** **`Automatic`**
   - **Settings → Downloads → Default Save Path:** `/media/downloads`
   - **Categories:** `movies` (`/media/downloads/movies`) and `tv` (`/media/downloads/tv`)
   - **Settings → Downloads → Excluded file names:** Enable and block risky executable/script extensions (`*.exe`, `*.bat`, `*.cmd`, `*.scr`, `*.vbs`, `*.js`, `*.ps1`, `*.msi`, `*.lnk`, `*.dll`).

---

## Verifying the VPN Is Working

From inside the `qbt` container, check the egress public IP:

```bash
podman exec qbt curl -s https://am.i.mullvad.net/connected
```

Expected output:
> `You are connected to Mullvad (server ...). Your IP address is ...`

If `glt` is down, this command will **time out** (kill switch working).

### Troubleshooting Logs
```bash
# Gluetun tunnel, MTU, and public IP logs
podman logs --tail 40 glt

# qBittorrent interface binding, DHT, and WebAPI logs
podman exec qbt tail -n 40 /config/qBittorrent/logs/qbittorrent.log
```
