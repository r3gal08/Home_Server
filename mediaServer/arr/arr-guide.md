# Media Automation Stack (*arr + Gluetun VPN + Jellyfin)

## Architecture & Traffic Flow

```mermaid
flowchart LR
    subgraph Host["Host Machine"]
        subgraph MediaNet["media.network (Podman Bridge)"]
            P["Prowlarr / parr (:9696)"]
            R["Radarr / rarr (:7878)"]
            S["Sonarr / sarr (:8989)"]
            subgraph GluetunNS["Gluetun Network Namespace (glt)"]
                G["Gluetun VPN<br/>HTTP Proxy :8888<br/>Kill Switch"]
                Q["qBittorrent (:8080)"]
                G --- Q
            end
        end
        JF["Jellyfin (:8096)<br/>Host Network"]
    end

    Mullvad["Mullvad WireGuard VPN"]
    Indexers["Torrent Indexers"]
    Peers["Torrent Peers / Trackers"]

    R <-->|"Internal API"| P
    S <-->|"Internal API"| P
    R -->|"Add torrents :8080"| Q
    S -->|"Add torrents :8080"| Q
    R -->|"Library refresh :8096"| JF
    S -->|"Library refresh :8096"| JF

    P -->|"Indexer queries via<br/>HTTP Proxy :8888"| G
    G -->|"Encrypted WireGuard Tunnel"| Mullvad
    Mullvad --> Indexers
    Mullvad --> Peers
```

### How Anonymity Works Across Every Hop
- **qBittorrent (all torrent peer, DHT, tracker, and DNS traffic):** Lives inside Gluetun's network namespace (`Network=container:glt`). Every packet is forced through Mullvad's WireGuard tunnel (`wg0`) with Gluetun's kernel-level iptables kill switch.
- **Prowlarr (all indexer searches & `.torrent` fetches):** Routes through Gluetun's built-in HTTP proxy (`http://glt:8888`), which is internal-only on `media.network` (not exposed on the host firewall) and exits through the same Mullvad WireGuard tunnel. If the VPN drops, the proxy fails closed — no IP leaks.
- **Radarr & Sonarr:** Talk to Prowlarr (`http://parr:9696`) and qBittorrent (`http://glt:8080`) internally over `media.network`, and notify Jellyfin (`http://host.containers.internal:8096`) on the host network. They never query torrent indexers directly because Prowlarr proxies those requests.

---

## Unified Directory Layout (Zero-Copy Hardlinks)

```text
/home/admin/media/
├── downloads/           ← qBittorrent saves here
│   ├── movies/          ← qBittorrent category: movies
│   └── tv/              ← qBittorrent category: tv
├── movies/              ← Radarr root folder (Jellyfin Movies library)
└── tv/                  ← Sonarr root folder (Jellyfin Shows library)
```

`qbt`, `rarr`, and `sarr` all mount the exact same volume:
```ini
Volume=/home/admin/media:/media:z
```
Because source (`/media/downloads/...`) and destination (`/media/movies/...` or `/media/tv/...`) live on the same mount point inside the container, Radarr and Sonarr create **hardlinks** instead of copying files:
- Instant imports (even for 50 GB remuxes)
- Zero duplicate disk usage
- qBittorrent can keep seeding cleanly in `/media/downloads` while Jellyfin reads clean, properly-named files in `/media/movies` and `/media/tv`

> [!IMPORTANT]
> In Jellyfin (**Dashboard → Libraries**), make sure your libraries point specifically to `/media/movies` and `/media/tv` — **not** `/media` — so Jellyfin never scans `/media/downloads`.

---

## Deployment Steps

```bash
# 1. Deploy the *arr Quadlets and shared media.network
sudo ./mediaServer/arr/scripts/install.sh admin

# 2. Deploy the updated Gluetun + qBittorrent Quadlets
sudo ./vpn/scripts/install.sh admin

# 3. Reload systemd user units (as admin)
systemctl --user daemon-reload

# 4. Restart Gluetun + qBittorrent to attach to media.network & start the HTTP proxy
systemctl --user restart glt.service qbt.service

# 5. Start Prowlarr, Radarr, and Sonarr
systemctl --user start parr.service rarr.service sarr.service
```

---

## First-Time WebUI Configuration

### 1. qBittorrent (`http://<server-ip>:8080`)
1. Go to **Settings → Downloads**:
   - Set **Default Torrent Management Mode** to **Automatic**.
   - Set **Default Save Path** to `/media/downloads`.
2. Right-click **Categories** in the left sidebar and add (or let Radarr/Sonarr create automatically):
   - `movies` → Save path: `/media/downloads/movies`
   - `tv` → Save path: `/media/downloads/tv`
3. *(Optional)* Under **Settings → BitTorrent**, set your preferred **Seeding Limits** (ratio or time) and choose **Pause them** (not Delete — let Radarr/Sonarr handle removal via "Remove Completed" if desired).

### 2. Prowlarr (`http://<server-ip>:9696`)
1. **Route all indexers through Gluetun's HTTP Proxy:**
   - Go to **Settings → Indexers → Indexer Proxies → `+` → HTTP(S)**.
   - **Name:** `Gluetun VPN`
   - **Tags:** `vpn`
   - **Host:** `glt`
   - **Port:** `8888`
   - Click **Test** and **Save**.
2. **Add Indexers:**
   - Go to **Indexers → Add Indexer**.
   - Pick your preferred public/private torrent indexers and add the **`vpn`** tag to every indexer so all traffic routes through `glt:8888`.
3. **Sync Indexers to Radarr & Sonarr:**
   - Grab API keys from Radarr (**Settings → General → API Key**) and Sonarr (**Settings → General → API Key**).
   - In Prowlarr, go to **Settings → Apps → `+`**:
     - **Radarr:** Prowlarr Server = `http://parr:9696`, Radarr Server = `http://rarr:7878`, API Key = `<radarr-api-key>`, Sync Level = `Full Sync`.
     - **Sonarr:** Prowlarr Server = `http://parr:9696`, Sonarr Server = `http://sarr:8989`, API Key = `<sonarr-api-key>`, Sync Level = `Full Sync`.
4. *(Optional)* Add qBittorrent under **Settings → Download Clients** (`Host: glt`, `Port: 8080`) if you also want to manually search and send torrents straight from Prowlarr.

### 3. Radarr (`http://<server-ip>:7878`)
1. **Root Folder & Hardlinks:**
   - **Settings → Media Management** → enable **Show Advanced**.
   - Confirm **Use Hardlinks instead of Copy** is checked.
   - *(Recommended)* Enable **Rename Movies** so folders/files match Jellyfin's naming standard.
   - Click **Add Root Folder** → `/media/movies`.
2. **Download Client:**
   - **Settings → Download Clients → `+` → qBittorrent**.
   - **Host:** `glt` | **Port:** `8080` | **Username/Password:** your qBittorrent credentials.
   - **Category:** `movies`.
   - Click **Test** and **Save**.
3. **Jellyfin Auto-Refresh:**
   - In Jellyfin, go to **Dashboard → API Keys → `+`** and create a key (e.g., `ArrStack`).
   - In Radarr, go to **Settings → Connect → `+` → Emby / Jellyfin**.
   - **Host:** `host.containers.internal` (or your server LAN IP) | **Port:** `8096` | **API Key:** `<jellyfin-api-key>`.
   - Enable **Update Library** → **Test** and **Save**.

### 4. Sonarr (`http://<server-ip>:8989`)
Repeat the exact same 3 steps as Radarr, with:
- **Root Folder:** `/media/tv`
- **qBittorrent Category:** `tv`
- **Jellyfin Connect:** Same host (`host.containers.internal`), port (`8096`), and API key.

---

## Verification Commands

### 1. Confirm Prowlarr's HTTP proxy exits via Mullvad VPN
```bash
podman exec parr curl -x http://glt:8888 -s https://am.i.mullvad.net/connected
```
Expected: `You are connected to Mullvad (server se-...). Your IP address is ...`

### 2. Confirm qBittorrent exits via Mullvad VPN
```bash
podman exec qbt curl -s https://am.i.mullvad.net/connected
```

### 3. Confirm hardlinks are working (after your first import)
```bash
ls -li /home/admin/media/downloads/movies/<torrent-folder> /home/admin/media/movies/<movie-folder>
```
Both files should show the **exact same inode number** (first column) and a link count of `2` (third column), proving zero extra disk space was used.
