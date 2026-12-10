# Digital Photo Frame

A self-hosted digital photo frame for an ordinary desktop machine. A small Node.js server stores and serves your photos, a web UI lets you configure everything, and any screen can show the slideshow by pointing a browser at it — with built-in Wi-Fi setup and a rescue hotspot if the machine ever drops off the network.

Tested target: full desktop **Ubuntu 26.04**, Firefox as the kiosk display. The server itself runs anywhere Node.js does; any browser can drive a screen, so no X11/Xorg is required.

## How it works

- **`server.js`** — the config server. Serves HTTPS on port `443` by default (`$PORT` overrides); a plain-HTTP compatibility endpoint stays alive on `3737` (`$HTTP_PORT`) so old kiosk URLs and bookmarks keep working. It serves the admin web UI at `/`, tracks playback state in small JSON files next to itself, and drives displays live over Socket.IO.
- **`public/display.html`** — the slideshow screen. Open it on any display device (`/display?d=<id>`); it syncs photo changes with the server in real time. Non-master displays hide fullscreen controls; the master (display id 1) is the kiosk screen.
- **`public/index.html` + `app.js`** — the admin UI: playback settings, Wi-Fi panel, display management.

## Features

- 📥 **Photos arrive over Samba** — drop image files onto the frame's `photos` share (`\\<frame-host>\photos`, set up by the installer); there is no web upload. Files are served read-only under `/photos`.
- 🔄 **Playback control** — time between photos, screen rotation (0°/90°/180°/270°), and a folder filter that limits which subfolders of `photos/` are shown
- 🖥️ **Multiple displays** — duplicate the master into extra screens (`/display?d=2`, …); each can get its own name, interval and rotation
- 🔁 **Kiosk mode** — systemd services keep the server running and launch the browser fullscreen with the screen always-on (see `install-photo-frame.sh`)
- 📶 **Wi-Fi that repairs itself** — scan nearby networks, connect via NetworkManager, and if the machine ever has no Wi-Fi, it broadcasts a rescue hotspot so you can fix the network from your phone (full details: [`WIFI.md`](WIFI.md))

## Organizing photos

Photos arrive on the frame through the Samba share named **photos** (`\\<frame-host>\photos`,
configured during installation) — connect from any PC or phone and drop files in wherever you like.
The server checks `photos/` for new files every few seconds, so anything you add shows up in the
UI and on the screen without a restart. The only requirement is that files land with a recognized image
extension; subfolder names are completely free-form.

What the server picks up:

- **Recognized extensions:** JPEG (`.jpg`, `.jpeg`), PNG (`.png`), GIF (`.gif`) and WebP (`.webp`). Matching is case-insensitive, so mixed casing is fine.
- **Everything else is ignored**, not deleted — video clips, RAW files, PDFs or a messy pile of unnamed dumps just sit there invisibly until you organize them.

Suggested layout — subfolders are how the frame groups things (each one shows up in the
admin UI's *Folder filter* dropdown):

```
photos/
├── family/
│   ├── birthdays/       2024-lena-6th.jpg …
│   └── holidays/
├── trips/
│   └── portugal-2025/
└── unsorted/            ← scratch pile; files here still show under "All folders"
```

How filtering decides what plays:

- **"All folders"** (the default) shows every recognized image anywhere in `photos/`.
- Picking a folder in the admin UI plays that folder **and everything below it**, so one tidy folder can hold several years at once — e.g. set the filter to `trips/portugal-2025` and only that trip's photos show.
- Each registered display can get its **own** folder filter (e.g. dedicate a second screen to `family/birthdays`). Mirrored displays always follow the master instead — change what they show by editing the master.

### Collections (group photos into themed sets)

A folder filter selects a *physical* subtree of `photos/`; **collections** are logical groupings
of photo paths kept server-side in `albums.json` — no copies, no moves. Create one on the admin
UI (*Collections* card), tick the photos you want, then point any display at it with that
display's **Collection** dropdown, which overrides its folder filter.

- Members are references, so moving or renaming files over the Samba share follows them into
  the collection; if exactly one same-named photo appears anywhere in the tree it is re-homed,
  while genuinely ambiguous moves leave the member listed until they can be resolved safely.
- Removed photos drop out of collections automatically.
- Mirrored displays follow their master's collection — change what they show by editing the master.

API: `GET/POST /api/albums` and `PUT/DELETE /api/albums/:id` (rename with `{name}`;
membership/reorder with `{photoIds:[...]}`). A display gets a collection via
`PUT /api/displays/:id` with `{collection:"<album id>"}`; send `""` to clear it.

A few practical notes:

- The admin library lists files **newest-modified first**, so recent drops sit at the top; date-prefix your folder names (`2025/`, `holidays-winter/`) to keep anything browsable.
- Photos rotated via EXIF are fine — the kiosk browser corrects orientation on render. If a file ever shows sideways, it came from an app that writes broken orientation metadata, not the frame.
- There's no rename-on-drop or dedupe: filenames can repeat across folders (each photo keeps its own path), so you don't have to worry about collisions when merging albums into one share.

## Quick start (manual)

```bash
npm ci            # installs express, socket.io
npm start         # = node server.js  → https://localhost/  (port 443; trust it via the
                  #   root CA installed by the installer — see "HTTPS" below)
```

Point a second browser window at `https://<this-machine>/display?d=1` (port 443 by default) to see the slideshow — or use `http://<this-machine>:3737/display?d=1` if you prefer plain HTTP. The installer makes it kiosk-mode with the systemd unit below.

## Installing on a frame machine (Ubuntu)

```bash
sudo bash install-photo-frame.sh          # latest main
sudo bash install-photo-frame.sh v1.2.0   # or any branch/tag (REPO_URL/REPO_REF can override)
```

The installer:

1. installs OS dependencies (nodejs, npm, firefox, git, rsync)
2. clones the app from GitHub into `/opt/photo-frame`, **preserving** `photos/` and the JSON config files — re-runs refresh code while keeping your setup
3. installs the config server as a systemd user service (`photo-frame.service`)
4. installs a Firefox kiosk service that opens `https://127.0.0.1/display?d=1` fullscreen at login, with DPMS/screensaver disabled and logind idle ignored
5. adds the Wi-Fi sudoers rule (`NOPASSWD: nmcli`) plus default hotspot settings in `wifi.json`
6. sets up a Samba share named **photos** (password asked during install)

The installer **asks you for** the Samba share password and the rescue-hotspot
password during setup (hidden input, 8–63 chars, no spaces) — there are no
placeholder defaults. For unattended runs, preset them via environment instead:
`SMB_PASSWORD=... WIFI_PASSWORD=... sudo bash install-photo-frame.sh`.

To take a frame down again, **keeping your photos**:

```bash
sudo bash uninstall-photo-frame.sh   # undoes everything except files in photos/
```

It reverses every side effect of the installer (systemd services + login autostart, the
trust-store cert, the nmcli sudo rule, logind/GNOME keep-awake tweaks, and the Samba share)
but leaves `photos/` untouched so a later reinstall picks up exactly where you left off.
Options: `--remove-photos` (destructive, requires typing a confirmation phrase),
`--keep-config` (also keeps the JSON config files). See the script header for details.

## Configuration files

All live next to `server.js`:

| File | Contents |
| --- | --- |
| `settings.json` | global playback defaults: `interval`, `rotation`, `folderFilter` |
| `displays.json` | registered displays (master is always id 1); each has name, interval, rotation, folder filter, collection, group |
| `albums.json` | collections: name + ordered list of photo-path references per collection — managed from the admin UI, never edited by hand |
| `current.json` | id of the photo currently showing on the master |
| `wifi.json` | rescue-hotspot config (`enabled`, `ssid`, `password`, `ip`) — edit from the admin UI or see [`WIFI.md`](WIFI.md) |

## URLs & API

| Path | Purpose |
| --- | --- |
| `/` | admin web UI |
| `/display?d=N` | slideshow screen for display N (default: master) |
| `/current.jpg` | the current photo, no-cache — handy for status widgets |
| `/photos/*` | browse photos read-only — they arrive over the Samba share, there is no web upload endpoint |
| `/api/settings`, `/api/displays…`, `/api/folders` | playback + display management |
| `/api/wifi/status`, `scan`, `connect`, `hotspot` | Wi-Fi panel backend — details in [`WIFI.md`](WIFI.md) |

## HTTPS & the self-signed certificate

On first start the server generates a self-signed **RSA-3072** certificate in `certs/`
(valid 10 years) and serves **HTTPS on port 443**. Its SubjectAltName covers localhost,
loopback, every local IPv4 address and the rescue-hotspot IP — so `https://<ip>/` works
from any device on your network or joined to the hotspot.

- tls.js issues a small private **root CA** (`certs/ca.crt`) and signs the server leaf
  with it, then serves the full chain. That's what browsers need in order to trust it —
  a bare self-signed leaf is never trusted by Firefox/NSS (see `ensure-firefox-trust.sh`).
  The installer adds the root CA to the system trust store; on this machine the kiosk
  service also imports it into its own Firefox profile automatically, so the display
  shows no warning. On other devices, download the root once from **`/cert.pem`** and
  install it as a trusted root; until then those browsers show a warning — this server
  is LAN-only with no login.
- Binding 443 as a non-root user: the installer's systemd unit grants
  `CAP_NET_BIND_SERVICE`. For manual runs use `$PORT=<high-port>` while testing, or
  `sudo setcap cap_net_bind_service=+ep "$(readlink -f "$(command -v node)")"`.
- The plain-HTTP endpoint on 3737 is purely for compatibility (old kiosk URLs,
  bookmarks). Set `PHOTOFRAME_HTTP_ONLY=1` to serve HTTPS only; `$PORT` and
  `$HTTP_PORT` override both ports.

## License

[GPL-3.0](LICENSE)
