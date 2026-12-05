# Bare-Metal Caddy Reverse Proxy (DuckDNS + WireGuard)

## Architecture

```mermaid
flowchart LR
    WG["WireGuard / LAN Client"] -->|"HTTPS :443<br/>jf.<domain>.duckdns.org"| Caddy["Caddy (Bare Metal)<br/>/usr/local/bin/caddy"]
    Caddy -->|"HTTP 127.0.0.1:8096"| JF["Jellyfin Container<br/>(Network=host)"]
    LAN["Local TV / LAN Client"] -->|"Direct HTTP :8096<br/>+ DLNA/Discovery"| JF
    Caddy -.->|"DNS-01 TXT API<br/>(no public port 80/443)"| Duck["DuckDNS / Let's Encrypt"]
```

- **WireGuard-only HTTPS:** Caddy obtains real Let's Encrypt certificates via **DuckDNS DNS-01** (`github.com/caddy-dns/duckdns`), so you never need to port-forward `80` or `443` on your router.
- **Defense-in-depth:** The `(lan_wg_only)` snippet aborts any request whose source IP is outside `private_ranges` (RFC1918 LAN + standard WireGuard subnets).
- **Local access untouched:** Jellyfin's `8096/tcp`, `1900/udp`, and `7359/udp` ports stay open in `firewalld` for direct LAN playback and DLNA auto-discovery.

---

## Drop-In Directory Layout

There are **two** drop-in directories used here:

| Path | Purpose |
| :--- | :--- |
| `/etc/caddy/Caddyfile` | Main config with reusable snippets `(duckdns_tls)` and `(lan_wg_only)` + `import /etc/caddy/conf.d/*.caddy` |
| `/etc/caddy/conf.d/*.caddy` | **Caddy site drop-ins** — add new services (e.g., `nightlio.caddy`, `jellyseerr.caddy`) as standalone files without editing the main `Caddyfile` |
| `/etc/caddy/caddy.env` | Restricted secrets file (`root:caddy`, `640`) holding `DUCKDNS_DOMAIN` and `DUCKDNS_API_TOKEN` |
| `/etc/systemd/system/caddy.service.d/override.conf` | **Systemd drop-in** — loads `/etc/caddy/caddy.env` and points `ExecStart`/`ExecReload` to `/usr/local/bin/caddy` so `dnf upgrade` never overwrites the DuckDNS plugin |

---

## Deployment

```bash
# 1. Install Caddy + DuckDNS binary, SELinux boolean, firewalld 443/tcp, and configs
sudo ./baremetal/scripts/install-caddy.sh

# 2. Fill in your DuckDNS subdomain and token
sudo nano /etc/caddy/caddy.env

# 3. Validate the Caddyfile (loading env vars first)
sudo bash -c 'set -a; source /etc/caddy/caddy.env; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile'

# 4. Enable and start Caddy
sudo systemctl enable --now caddy.service

# 5. Watch initial Let's Encrypt DNS-01 cert issuance (~30–60s on first boot)
journalctl -u caddy.service -f
```

### Adding Another Service Later
1. Create `baremetal/etc/caddy/conf.d/<service>.caddy`:
   ```caddyfile
   <subname>.{$DUCKDNS_DOMAIN}.duckdns.org {
   	import duckdns_tls
   	import lan_wg_only
   	reverse_proxy 127.0.0.1:<port>
   }
   ```
2. Re-run `sudo ./baremetal/scripts/install-caddy.sh` — it preserves `/etc/caddy/caddy.env` and gracefully reloads Caddy with zero downtime.

---

## WireGuard & Jellyfin Notes

1. **DuckDNS IP for WireGuard-only access:**
   - Because port `443` is not forwarded on your router, `jf.<domain>.duckdns.org` needs to resolve to your server's **LAN or WireGuard IP** when you're connected over WireGuard.
   - Two ways to do this:
     - **Option A (Simplest if DuckDNS is only for internal/WG use):** Point a dedicated DuckDNS subdomain directly to your server's LAN/WireGuard IP (e.g. `192.168.x.x` or `10.x.x.x`)—DuckDNS accepts private IPs! *(Keep your existing `duck` script updating a separate DuckDNS domain for your public WireGuard endpoint.)*
     - **Option B (Split-horizon DNS):** Run local DNS (e.g., Pi-hole / AdGuard Home / Unbound / `dnsmasq`) as your WireGuard client's `DNS =` server and override `jf.<domain>.duckdns.org` to your server's LAN/WireGuard IP.
2. **Jellyfin Known Proxies (recommended):**
   - In Jellyfin, go to **Dashboard → Networking → Known proxies** and add `127.0.0.1`.
   - This lets Jellyfin trust Caddy's `X-Forwarded-For` header and log your real WireGuard client IP instead of `127.0.0.1`.
3. **Upgrading the custom Caddy binary later:**
   ```bash
   sudo ./baremetal/scripts/install-caddy.sh --upgrade-binary
   ```
