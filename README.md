# Digital Photo Frame

A self-hosted digital photo frame for an ordinary desktop machine. A small Node.js server stores and serves your photos, a web UI lets you configure everything, and any screen can show the slideshow by pointing a browser at it — with built-in Wi-Fi setup and a rescue hotspot if the machine ever drops off the network.

Tested target: full desktop **Ubuntu 26.04**, Firefox as the kiosk display. The server itself runs anywhere Node.js does; any browser can drive a screen, so no X11/Xorg is required.

## How it works

- **`server.js`** — the config server. Serves HTTPS on port `443` by default (`$PORT` overrides); a plain-HTTP compatibility endpoint stays alive on `3737` (`$HTTP_PORT`) so old kiosk URLs and bookmarks keep working. It serves the admin web UI at `/`, tracks playback state in small JSON files next to itself, and drives displays live over Socket.IO.
- **`public/display.html`** — the slideshow screen. Open it on any display device (`/display?d=<id>`); it syncs photo changes with the server in real time. Non-master displays hide fullscreen controls; the master (display id 1) is the kiosk screen.
- **`public/index.html` + `app.js`** — the admin UI: playback settings, Wi-Fi panel, display management.

## Features

- 🚫 **Photo upload is disabled** — drop files into the `photos/` folder yourself, or re-enable uploads by setting `ALLOW_PHOTO_UPLOAD=1` in the server's environment (then JPEG/PNG/GIF/WebP up to 25 MB each are stored under `photos/`, auto-rotated on ingest, and exposed read-only at `/photos`).
- 🔄 **Playback control** — time between photos, screen rotation (0°/90°/180°/270°), and a folder filter that limits which subfolders of `photos/` are shown
- 🖥️ **Multiple displays** — duplicate the master into extra screens (`/display?d=2`, …); each can get its own name, interval and rotation
- 🔁 **Kiosk mode** — systemd services keep the server running and launch the browser fullscreen with the screen always-on (see `install-photo-frame.sh`)
- 📶 **Wi-Fi that repairs itself** — scan nearby networks, connect via NetworkManager, and if the machine ever has no Wi-Fi, it broadcasts a rescue hotspot so you can fix the network from your phone (full details: [`WIFI.md`](WIFI.md))

## Quick start (manual)

```bash
npm ci            # installs express, multer, socket.io
npm start         # = node server.js  → https://localhost/  (port 443; the browser warns about
                  #   the self-signed cert — see below, or use http://localhost:3737/)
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

## Configuration files

All live next to `server.js`:

| File | Contents |
| --- | --- |
| `settings.json` | global playback defaults: `interval`, `rotation`, `folderFilter` |
| `displays.json` | registered displays (master is always id 1); each has name, interval, rotation, folder filter, group |
| `current.json` | id of the photo currently showing on the master |
| `wifi.json` | rescue-hotspot config (`enabled`, `ssid`, `password`, `ip`) — edit from the admin UI or see [`WIFI.md`](WIFI.md) |

## URLs & API

| Path | Purpose |
| --- | --- |
| `/` | admin web UI |
| `/display?d=N` | slideshow screen for display N (default: master) |
| `/current.jpg` | the current photo, no-cache — handy for status widgets |
| `/api/photos` (`POST`) · `/photos/*` | photo uploads (disabled unless `ALLOW_PHOTO_UPLOAD=1`; answers 403 otherwise) / browse read-only |
| `/api/settings`, `/api/displays…`, `/api/folders` | playback + display management |
| `/api/wifi/status`, `scan`, `connect`, `hotspot` | Wi-Fi panel backend — details in [`WIFI.md`](WIFI.md) |

## HTTPS & the self-signed certificate

On first start the server generates a self-signed **RSA-3072** certificate in `certs/`
(valid 10 years) and serves **HTTPS on port 443**. Its SubjectAltName covers localhost,
loopback, every local IPv4 address and the rescue-hotspot IP — so `https://<ip>/` works
from any device on your network or joined to the hotspot.

- Browsers will warn until they trust it. The installer adds the cert to the system CA
  store; otherwise download it once from **`/cert.pem`** and import it, or just click
  through — this server is LAN-only with no login.
- Binding 443 as a non-root user: the installer's systemd unit grants
  `CAP_NET_BIND_SERVICE`. For manual runs use `$PORT=<high-port>` while testing, or
  `sudo setcap cap_net_bind_service=+ep "$(readlink -f "$(command -v node)")"`.
- The plain-HTTP endpoint on 3737 is purely for compatibility (old kiosk URLs,
  bookmarks). Set `PHOTOFRAME_HTTP_ONLY=1` to serve HTTPS only; `$PORT` and
  `$HTTP_PORT` override both ports.

## License

[GPL-3.0](LICENSE)
