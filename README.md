# Digital Photo Frame

A self-hosted digital photo frame for an ordinary desktop machine. A small Node.js server stores and serves your photos, a web UI lets you upload and configure everything, and any screen can show the slideshow by pointing a browser at it — with built-in Wi-Fi setup and a rescue hotspot if the machine ever drops off the network.

Tested target: full desktop **Ubuntu 26.04**, Firefox as the kiosk display. The server itself runs anywhere Node.js does; any browser can drive a screen, so no X11/Xorg is required.

## How it works

- **`server.js`** — the config server (port `3737`, override with `$PORT`). It serves the admin web UI at `/`, uploads photos, tracks playback state in small JSON files next to itself, and drives displays live over Socket.IO.
- **`public/display.html`** — the slideshow screen. Open it on any display device (`/display?d=<id>`); it syncs photo changes with the server in real time. Non-master displays hide fullscreen controls; the master (display id 1) is the kiosk screen.
- **`public/index.html` + `app.js`** — the admin UI: upload photos, playback settings, Wi-Fi panel, display management.

## Features

- 📤 **Upload & rotate** — JPEG/PNG/GIF/WebP up to 25 MB each; photos are stored under `photos/` and exposed read-only at `/photos`
- 🔄 **Playback control** — time between photos, screen rotation (0°/90°/180°/270°), and a folder filter that limits which subfolders of `photos/` are shown
- 🖥️ **Multiple displays** — duplicate the master into extra screens (`/display?d=2`, …); each can get its own name, interval and rotation
- 🔁 **Kiosk mode** — systemd services keep the server running and launch the browser fullscreen with the screen always-on (see `install-photo-frame.sh`)
- 📶 **Wi-Fi that repairs itself** — scan nearby networks, connect via NetworkManager, and if the machine ever has no Wi-Fi, it broadcasts a rescue hotspot so you can fix the network from your phone (full details: [`WIFI.md`](WIFI.md))

## Quick start (manual)

```bash
npm ci            # installs express, multer, socket.io
npm start         # = node server.js  → http://localhost:3737/
```

Point a second browser window at `http://<this-machine>:3737/display?d=1` to see the slideshow, or make it kiosk-mode with the systemd unit below.

## Installing on a frame machine (Ubuntu)

```bash
sudo bash install-photo-frame.sh /path/to/photo-frame-src.zip
```

The installer:

1. installs OS dependencies (nodejs, npm, firefox, unzip, rsync)
2. unpacks the app into `/opt/photo-frame`, **preserving** `photos/` and the JSON config files on re-runs
3. installs the config server as a systemd user service (`photo-frame.service`)
4. installs a Firefox kiosk service that opens `http://127.0.0.1:3737/display?d=1` fullscreen at login, with DPMS/screensaver disabled and logind idle ignored
5. adds the Wi-Fi sudoers rule (`NOPASSWD: nmcli`) plus default hotspot settings in `wifi.json`
6. sets up a Samba share named **photos** (see its prompt to change the default SMB password)

⚠️ The installer ships with placeholder passwords (`changeme` for Samba, `changeme12345678` for the hotspot AP) — change them after first install.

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
| `/api/photos` (`POST`) · `/photos/*` | upload photos / browse them read-only |
| `/api/settings`, `/api/displays…`, `/api/folders` | playback + display management |
| `/api/wifi/status`, `scan`, `connect`, `hotspot` | Wi-Fi panel backend — details in [`WIFI.md`](WIFI.md) |

## License

[GPL-3.0](LICENSE)
