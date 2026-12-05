# Bare-Metal Inbound WireGuard + Split-Horizon DNS

## Architecture

```mermaid
flowchart LR
    Phone["Phone (WireGuard App)<br/>10.66.66.2/32<br/>AllowedIPs: 10.66.66.0/24"]
    Router["Home Router<br/>Port Forward: 51820/udp ONLY"]

    subgraph Host["Rocky Linux Server"]
        WG["wg0 (10.66.66.1/24)<br/>firewalld zone: wireguard"]
        DNS["dnsmasq (10.66.66.1:53)<br/>*.domain.duckdns.org → 10.66.66.1"]
        Caddy["Caddy (:443)<br/>Let's Encrypt TLS + lan_wg_only"]
        JF["Jellyfin (127.0.0.1:8096)"]
    end

    Phone -->|"Encrypted UDP :51820<br/>Endpoint: domain.duckdns.org"| Router --> WG
    WG -->|"DNS :53"| DNS
    WG -->|"HTTPS :443<br/>jf.domain.duckdns.org"| Caddy --> JF
```

### Why This Design Is Minimal & Safe
- **Only `51820/udp` exposed on your router:** WireGuard silently drops all unauthenticated packets (stealth — port scans see nothing). Ports `80` and `443` stay closed to the public internet.
- **No IP forwarding or NAT needed:** Because peers use split-tunnel (`AllowedIPs = 10.66.66.0/24`), traffic terminates directly on this server (`10.66.66.1`). That avoids fragile `iptables` NAT rules and never interferes with Podman or Gluetun's Mullvad VPN.
- **Dedicated `firewalld` `wireguard` zone:** Port `53` (`dnsmasq`) is only reachable on `wg0`—never exposed to your LAN or the internet.
- **Automatic split-horizon DNS:** Public DuckDNS continues pointing to your home WAN IP (so your phone can connect to `<domain>.duckdns.org:51820`), while `dnsmasq` on `wg0` resolves `jf.<domain>.duckdns.org` (and any future subdomain you add to `/etc/caddy/conf.d/`) straight to `10.66.66.1`.

---

## Deployment Steps

### 1. Deploy WireGuard + `dnsmasq` on the Server
```bash
# Reads DUCKDNS_DOMAIN automatically from /etc/caddy/caddy.env
sudo ./baremetal/scripts/install-wireguard.sh
```

### 2. Forward `51820/udp` on Your Home Router
In your router's port-forwarding settings:
- **External / Internal Port:** `51820`
- **Protocol:** `UDP`
- **Destination IP:** Your Rocky Linux server's static LAN IP (make sure your router has a DHCP reservation for the server so its LAN IP doesn't change).
- Do **not** forward TCP `80` or `443`.

### 3. Make Sure DuckDNS Updates Your Public IP
Verify your existing [duck](file:///home/f3gal08/workspace/Home_Server/baremetal/usr/local/bin/duck) cronjob is updating `<domain>.duckdns.org` with your home public IP so your WireGuard endpoint stays current if your ISP changes your IP.

### 4. Add Your Phone (and Scan the QR Code)
```bash
sudo ./baremetal/scripts/wg-add-peer.sh iphone
```
Open the **WireGuard** app on your phone → **`+`** → **Create from QR code** → scan the terminal output.

*(To re-display a peer's QR code later: `sudo qrencode -t ansiutf8 < /etc/wireguard/clients/iphone.conf`.)*

---

## Diagnostics & Verification

### 1. Check WireGuard interface and `firewalld` zone on the server
```bash
sudo wg show
sudo firewall-cmd --zone=wireguard --list-all
```
Expected: `wg0` listening on `51820`, `interfaces: wg0`, `services: dns https ssh`.

### 2. Test `dnsmasq` split-horizon DNS locally on `10.66.66.1`
```bash
# Should return 10.66.66.1
dig @10.66.66.1 jf.<your-domain>.duckdns.org +short

# Should still resolve public domains normally via 1.1.1.1
dig @10.66.66.1 cloudflare.com +short
```

### 3. Test from Your Phone (Turn Wi-Fi OFF → Cellular Data!)
1. Toggle the WireGuard tunnel **ON** on cellular data.
2. On the server, run `sudo wg show` — you should see `latest handshake: X seconds ago` and non-zero `transfer:` bytes under your phone's peer.
3. Open your phone browser or Jellyfin app and go to:
   `https://jf.<your-domain>.duckdns.org`
4. Confirm you get a valid HTTPS padlock and Jellyfin loads cleanly.

*(Recommended in Jellyfin: **Dashboard → Networking → Known proxies** → add `127.0.0.1` so Jellyfin logs your WireGuard peer IP `10.66.66.2` instead of `127.0.0.1`.)*
