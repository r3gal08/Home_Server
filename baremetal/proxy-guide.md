# Bare-Metal Reverse Proxy & WireGuard Reference

## Architecture

```mermaid
flowchart LR
    Phone["Remote Device (WireGuard)<br/>10.66.66.2/32 · Split-Tunnel"]
    Router["Home Router<br/>Forward 51820/udp ONLY"]
    LAN["LAN / Nvidia Shield"]

    subgraph Host["Rocky Linux Server"]
        WG["wg0 (10.66.66.1/24)<br/>firewalld: wireguard zone"]
        DNS["dnsmasq (10.66.66.1:53)<br/>*.fuckoleary.duckdns.org → 10.66.66.1"]
        Caddy["Caddy (:443)<br/>DuckDNS DNS-01 TLS + lan_wg_only"]
        Apps["Local Services<br/>Jellyfin :8096 · Donetick :2021 · etc."]
    end

    Phone -->|"UDP :51820"| Router --> WG
    WG -->|"DNS :53"| DNS
    WG -->|"HTTPS :443"| Caddy --> Apps
    LAN -->|"Direct LAN ports<br/>(unchanged)"| Apps
```

- **Stealth remote access:** Only `51820/udp` is forwarded on your router. Ports `80` and `443` stay closed to the public internet.
- **Valid HTTPS without public ports:** Caddy uses `github.com/caddy-dns/duckdns` (DNS-01 TXT records) for Let's Encrypt certs and aborts any non-`private_ranges` IP via `(lan_wg_only)`.
- **Split-tunnel + split-horizon DNS:** Peers route only `10.66.66.0/24` through WireGuard (`AllowedIPs`). `dnsmasq` on `wg0` resolves `*.fuckoleary.duckdns.org` → `10.66.66.1` inside the tunnel while public DuckDNS keeps pointing to your home WAN IP.

---

## How a Remote Request Works (Ex: 5G → Jellyfin)

```mermaid
sequenceDiagram
    participant Phone as Phone on 5G
    participant Duck as Public DuckDNS
    participant WG as WireGuard wg0 (51820/udp)
    participant DNS as dnsmasq (10.66.66.1:53)
    participant Caddy as Caddy (10.66.66.1:443)
    participant JF as Jellyfin (127.0.0.1:8096)

    Note over Phone,Duck: 1. Establish WireGuard tunnel (public DNS)
    Phone->>Duck: Resolve fuckoleary.duckdns.org
    Duck-->>Phone: Home public WAN IP
    Phone->>WG: WireGuard handshake (Curve25519 + PSK)
    WG-->>Phone: Encrypted tunnel active (10.66.66.2 ↔ 10.66.66.1)

    Note over Phone,DNS: 2. Resolve app subdomain inside tunnel (split-horizon)
    Phone->>DNS: Resolve jf.fuckoleary.duckdns.org
    DNS-->>Phone: 10.66.66.1 (wildcard match, never queries DuckDNS)

    Note over Phone,JF: 3. Stream over HTTPS inside WireGuard
    Phone->>Caddy: HTTPS GET jf.fuckoleary.duckdns.org (443)
    Caddy->>JF: Proxy HTTP to 127.0.0.1:8096
    JF-->>Caddy: Media stream
    Caddy-->>Phone: Encrypted response (trusted Let's Encrypt cert)
```

- **Why DuckDNS is still required even though `dnsmasq` answers inside WireGuard:**
  1. **Bootstrapping WireGuard:** Before the tunnel is open, your phone can't reach `10.66.66.1` yet—it needs public DuckDNS to find your home WAN IP for `51820/udp`.
  2. **Trusted HTTPS certs:** Let's Encrypt only signs real public domains (not private names like `jellyfin` or `.local`). Because `jf.fuckoleary.duckdns.org` is a real DuckDNS subdomain, Caddy uses DuckDNS's API to publish a temporary `_acme-challenge` TXT record and obtain/auto-renew a trusted Let's Encrypt cert for `jf.fuckoleary.duckdns.org` (and any future `<app>.fuckoleary.duckdns.org` drop-in) every ~60 days—giving you valid HTTPS on phones/browsers with zero self-signed cert warnings and no public port `80`/`443` needed.
- **No per-subdomain setup on DuckDNS:** You only register `fuckoleary.duckdns.org`. Inside WireGuard, `dnsmasq`'s `address=/fuckoleary.duckdns.org/10.66.66.1` wildcard automatically resolves `jf.`, `dt.`, `rarr.`, etc. to `10.66.66.1`.
- **Everyday 5G traffic stays off the tunnel:** Queries for non-DuckDNS sites (e.g. `youtube.com`) are forwarded by `dnsmasq` to `1.1.1.1`/`8.8.8.8`, and because `AllowedIPs = 10.66.66.0/24`, their actual data goes straight over 5G.

---

## Key Files

| Repo Path | Deployed Path | Purpose |
| :--- | :--- | :--- |
| `baremetal/etc/caddy/Caddyfile` | `/etc/caddy/Caddyfile` | Global config, `(duckdns_tls)` & `(lan_wg_only)` snippets, imports `conf.d/*.caddy` |
| `baremetal/etc/caddy/conf.d/*.caddy` | `/etc/caddy/conf.d/*.caddy` | Per-service proxy drop-ins (e.g. `jf.caddy`) |
| `baremetal/etc/caddy/caddy.env.example` | `/etc/caddy/caddy.env` | Secrets (`DUCKDNS_DOMAIN`, `DUCKDNS_API_TOKEN`) — `root:caddy`, `640` |
| `baremetal/etc/systemd/system/caddy.service.d/override.conf` | `/etc/systemd/system/caddy.service.d/override.conf` | Loads `caddy.env` and runs `/usr/local/bin/caddy` (survives `dnf upgrade`) |
| `baremetal/etc/dnsmasq.d/wireguard.conf` | `/etc/dnsmasq.d/wireguard.conf` | Split-horizon DNS bound strictly to `wg0` (`10.66.66.1`) |
| `baremetal/etc/systemd/system/dnsmasq.service.d/override.conf` | `/etc/systemd/system/dnsmasq.service.d/override.conf` | Starts `dnsmasq` after `wg-quick@wg0.service` |
| `baremetal/scripts/install-caddy.sh` | — | Installs Caddy + DuckDNS binary, SELinux `httpd_can_network_connect`, `443/tcp`, configs |
| `baremetal/scripts/install-wireguard.sh` | — | Installs WG + `dnsmasq` + `qrencode`, generates `wg0.conf`, configures `wireguard` zone |
| `baremetal/scripts/wg-add-peer.sh` | — | Creates a split-tunnel peer with PSK, restarts `wg0`, prints QR code |

---

## Quick Deploy

```bash
# 1. Deploy Caddy
sudo ./baremetal/scripts/install-caddy.sh
sudo nano /etc/caddy/caddy.env                # set DUCKDNS_DOMAIN & DUCKDNS_API_TOKEN
sudo systemctl enable --now caddy.service

# 2. Deploy WireGuard + split-horizon dnsmasq
sudo ./baremetal/scripts/install-wireguard.sh

# 3. On your router: forward ONLY UDP 51820 -> server's static LAN IP
#    Ensure baremetal/usr/local/bin/duck cronjob is updating your public IP.

# 4. Add a phone/laptop peer & scan the QR code in the WireGuard app
sudo ./baremetal/scripts/wg-add-peer.sh iphone
```

---

## Adding Another Service

1. Create `baremetal/etc/caddy/conf.d/<app>.caddy`:
   ```caddyfile
   <app>.{$DUCKDNS_DOMAIN}.duckdns.org {
   	import duckdns_tls
   	import lan_wg_only

   	reverse_proxy 127.0.0.1:<port>
   }
   ```
2. Re-run `sudo ./baremetal/scripts/install-caddy.sh` (preserves `caddy.env` and reloads Caddy).
3. No `dnsmasq` or WireGuard changes needed—`*.fuckoleary.duckdns.org` resolves automatically.

---

## Diagnostics & Maintenance

```bash
# Validate Caddyfile with secrets loaded
sudo bash -c 'set -a; source /etc/caddy/caddy.env; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile'

# Watch Caddy cert issuance & proxy logs / test Jellyfin locally
journalctl -u caddy.service -f
curl -I --resolve jf.fuckoleary.duckdns.org:443:127.0.0.1 https://jf.fuckoleary.duckdns.org

# Check WireGuard handshakes, firewalld zone, and split-horizon DNS
sudo wg show
sudo firewall-cmd --zone=wireguard --list-all
dig @10.66.66.1 jf.fuckoleary.duckdns.org +short   # expects 10.66.66.1

# Re-display a peer's QR code / upgrade custom Caddy binary
sudo qrencode -t ansiutf8 < /etc/wireguard/clients/iphone.conf
sudo ./baremetal/scripts/install-caddy.sh --upgrade-binary
```

## Notes
- **Jellyfin client IP logging:** In Jellyfin **Dashboard → Networking → Known proxies**, add `127.0.0.1` so Jellyfin logs real WireGuard IPs (`10.66.66.x`) instead of `127.0.0.1`.
- **Home Wi-Fi with WireGuard OFF:** Direct LAN access (`http://<server-ip>:8096`) works as-is. To also use `https://jf.fuckoleary.duckdns.org` on LAN without WireGuard, add a local DNS override on your router (or Pi-hole) pointing `*.fuckoleary.duckdns.org` → `<server-lan-ip>`.
