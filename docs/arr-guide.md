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
                G["Gluetun VPN<br/>Kill Switch"]
                Q["qBittorrent (:8080)"]
                G --- Q
            end
        end
        JF["Jellyfin (:8096)<br/>Host Network"]
    end

    Mullvad["Mullvad WireGuard VPN"]
    Indexers["Torrent Indexers (HTTPS)"]
    Peers["Torrent Peers / Trackers"]

    R <-->|"Internal API"| P
    S <-->|"Internal API"| P
    R -->|"Add torrents :8080"| Q
    S -->|"Add torrents :8080"| Q
    R -->|"Library refresh :8096"| JF
    S -->|"Library refresh :8096"| JF

    P -->|"Direct HTTPS"| Indexers
    G -->|"Encrypted WireGuard Tunnel"| Mullvad --> Peers
```

### VPN Scope: Why Only Torrent Downloads Use Mullvad
Per official **Servarr** and **TRaSH Guides** recommendations, only the torrent client (`qbt`) runs behind the VPN:
- **qBittorrent (`qbt`):** Lives inside Gluetun's network namespace (`Network=container:glt`). Every BitTorrent peer connection, DHT packet, tracker announce, and DNS query exits strictly through Mullvad's WireGuard tunnel (`wg0`) with Gluetun's kernel-level `iptables` kill switch.
- **Prowlarr (`parr`), Radarr (`rarr`), & Sonarr (`sarr`):** Run on `media.network` and make standard **HTTPS** requests directly (not through Mullvad). Copyright monitoring only observes BitTorrent peer swarms—never HTTPS web/API queries—and keeping \*arr off shared VPN exit IPs avoids indexer rate-limiting, Cloudflare blocks, and private-tracker bans.
- **Internal bridge communication:** `glt` attaches to `media.network` with `FIREWALL_INPUT_PORTS=8080` so `rarr` and `sarr` can send torrents to `http://glt:8080`, and notify Jellyfin at `http://host.containers.internal:8096`.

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

# 2. Deploy Gluetun + qBittorrent Quadlets
sudo ./mediaServer/vpn/scripts/install.sh admin

# 3. Reload systemd user units (as admin)
systemctl --user daemon-reload

# 4. Restart Gluetun + qBittorrent so they attach to media.network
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
1. **Add Indexers:**
   - Go to **Indexers → Add Indexer** and pick your preferred public/private torrent indexers (leave **Tags** blank—queries go directly over HTTPS).
2. **Sync Indexers to Radarr & Sonarr:**
   - Grab API keys from Radarr (**Settings → General → API Key**) and Sonarr (**Settings → General → API Key**).
   - In Prowlarr, go to **Settings → Apps → `+`**:
     - **Radarr:** Prowlarr Server = `http://parr:9696`, Radarr Server = `http://rarr:7878`, API Key = `<radarr-api-key>`, Sync Level = `Full Sync`.
     - **Sonarr:** Prowlarr Server = `http://parr:9696`, Sonarr Server = `http://sarr:8989`, API Key = `<sonarr-api-key>`, Sync Level = `Full Sync`.
3. *(Optional)* Add qBittorrent under **Settings → Download Clients** (`Host: glt`, `Port: 8080`) if you also want to manually grab one-off non-movie/TV torrents straight from Prowlarr.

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

### 1. Confirm qBittorrent exits via Mullvad VPN
```bash
podman exec qbt curl -s https://am.i.mullvad.net/connected
```
Expected: `You are connected to Mullvad (server ...). Your IP address is ...`

### 2. Confirm Prowlarr bypasses the VPN (direct HTTPS)
```bash
podman exec parr curl -s https://am.i.mullvad.net/connected
```
Expected: `You are not connected to Mullvad. Your IP address is ...`

### 3. Confirm hardlinks are working (after your first import)
```bash
ls -li /home/admin/media/downloads/movies/<torrent-folder> /home/admin/media/movies/<movie-folder>
```
Both files should show the **exact same inode number** (first column) and a link count of `2` (third column), proving zero extra disk space was used.
