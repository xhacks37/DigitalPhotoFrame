# Digital Photo Frame

A self-hosted digital photo frame for an ordinary desktop machine. A small Node.js server stores and serves your photos, a web UI lets you configure everything, and any screen can show the slideshow by pointing a browser at it — with built-in Wi-Fi setup and a rescue hotspot if the machine ever drops off the network.

Tested target: full desktop **Ubuntu 26.04**, Firefox as the kiosk display. The server itself runs anywhere Node.js does; any browser can drive a screen, so no X11/Xorg is required.

## How it works

- **`server.js`** — the config server. Serves HTTPS on port `443` by default (`$PORT` overrides); a plain-HTTP compatibility endpoint stays alive on `3737` (`$HTTP_PORT`) so old kiosk URLs and bookmarks keep working. It serves the admin web UI at `/`, tracks playback state in small JSON files next to itself, and drives displays live over Socket.IO.
- **`public/display.html`** — the slideshow screen. Open it on any display device (`/display?d=<id>`); it syncs photo changes with the server in real time. Non-master displays hide fullscreen controls; the master (display id 1) is the kiosk screen.
- **`public/index.html` + `app.js`** — the admin UI: playback settings, Wi-Fi panel, display management.

## Features

- 📥 **Photos arrive over Samba** — drop image files onto the frame's `photos` share (`\\<frame-host>\photos`, set up only on installs run with --beta); there is no web upload. Files are served read-only under `/photos`.
- 📶 **Hotspot QR codes** — while the frame broadcasts its fallback hotspot, the display shows a scannable code to join that Wi-Fi; once a device connects it swaps to a second code pointing at the setup panel, so nobody has to type anything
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

### Tag-drop folders (one photo, many folders)

Want a photo in more than one folder without making a second copy on the SSD? Put it in a
folder whose name is a comma-separated list of its destinations, for example:

```
photos/holidays/christmas/1993/craig,erin/photo.jpg
```

Within a few seconds the frame hard-links `photo.jpg` into **both** `.../1993/craig/` and
`.../1993/erin/` (created automatically if missing), removes the source copy from the
`craig,erin` folder, and deletes that folder once it is empty. The photo exists exactly once
on disk but appears in every tagged folder — selecting either one in the Folder filter plays it.

A **space inside a comma-separated tag nests it**, so `"christmas 1999,craig"` sends the photo
into both `christmas/1999/` (created as nested folders) and `craig/`. Spaces only ever act
inside comma-named bundles — ordinary folder names containing spaces are untouched.

Rules and edge cases:

- A directory is treated as a tag drop **only** when its name contains a comma; such folders are plumbing and never appear in the UI, the folder dropdown or the playlist themselves.
- Each name segment (space-separated within a tag) may not contain `/`, `\`, leading dots, Windows-illegal characters (`<>:"|?*`) or control characters. If any segment is invalid the whole folder is ignored (logged once) and its files stay untouched; tags are capped at 8 nested levels.
- If a file with the same name but different content already sits in one of the tag folders, nothing is overwritten: the photo waits in the bundle folder until you clear the conflict, after which linking resumes automatically on the next sweep.
- Files are only linked after being quiet for ~2 seconds, so a photo still arriving over Samba is never half-linked.
- Deleting one copy from a Windows PC (over the share) unlinks just that reference — the photo survives in the other tagged folders until the last one goes away.

### USB auto-import

Plug in any USB stick or card reader whose top-level folder is named `pics` and the frame copies everything inside it into the photo library automatically — tag-drop sub-folders (comma names) still get linked to their folders a few seconds later. Name clashes never overwrite an existing photo: the incoming file gets a `_1`, `_2` … suffix instead; symlinks are skipped, and an import is refused with a warning if it would leave less than 500 MB free on the SSD. Every import is reported in the web UI as a summary modal (files copied, size, renames, skips, warnings) with an **OK** button — the same message is logged to the server journal.

> 📖 Full beginner-friendly guide — how pickup works, tag-drop rules, safety rules and troubleshooting: see [PHOTO-IMPORTS.md](PHOTO-IMPORTS.md).

**No photos on your frame yet?** Scan the QR below (or click it) for the same import guide — USB stick or SMB drop, no commands needed:

[![Scan for the photo import guide](assets/qr-photo-imports.png)](https://github.com/xhacks37/Frame/blob/main/PHOTO-IMPORTS.md)

A frame that finds no photos at all shows this same QR on its own screen.

How filtering decides what plays:

- **"All folders"** (the default) shows every recognized image anywhere in `photos/`.
- Picking a folder in the admin UI plays that folder **and everything below it**, so one tidy folder can hold several years at once — e.g. set the filter to `trips/portugal-2025` and only that trip's photos show.
- Each registered display can get its **own** folder filter (e.g. dedicate a second screen to `family/birthdays`). Mirrored displays always follow the master instead — change what they show by editing the master.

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

Flags: `--beta` installs from the `beta` branch and keeps local input enabled for
testing — and keeps itself up to date: a timer checks origin/beta once a day at
04:00 local time and auto-installs new pushes (syntax-gated, with backup/rollback);
`--tailscale` installs Tailscale and enables it at boot (no login — signing in
happens on demand from the Settings UI, which can also install Tailscale itself
if the flag was skipped).


The installer:

1. installs OS dependencies (nodejs, npm, firefox, git, rsync)
2. clones the app from GitHub into `/opt/photo-frame`, **preserving** `photos/` and the JSON config files — re-runs refresh code while keeping your setup
3. installs the config server as a systemd user service (`photo-frame.service`)
4. installs a Firefox kiosk service that opens `https://127.0.0.1/display?d=1` fullscreen at login, with DPMS/screensaver disabled and logind idle ignored
5. adds a sudoers drop-in granting full passwordless sudo plus default hotspot
   settings in `wifi.json`
6. with `--beta` only: installs Samba if missing and sets up a share named
   **photos** (password defaults to `ChangeMe`). A normal install never touches
   SMB — manage an existing share manually, or re-run with `--beta`

The installer does **not** prompt for secrets — it runs fully unattended.
The dpf account login and the Samba share password both start on `ChangeMe`;
the config UI blocks until you replace them. Changing the account password also
re-syncs the Samba share (the share can be changed over SSH separately with
`sudo smbpasswd -a <user>`). To skip the Samba default, preset it via environment:
`SMB_PASSWORD=... sudo bash install-photo-frame.sh`. The rescue-hotspot AP is
always open — no password at all.

To take a frame down again, **keeping your photos**:

```bash
sudo bash uninstall-photo-frame.sh   # undoes everything except files in photos/
```

It reverses every side effect of the installer (systemd services + login autostart, the
trust-store cert, the sudoers drop-in, logind/GNOME keep-awake tweaks, and the
Samba share)
but leaves `photos/` untouched so a later reinstall picks up exactly where you left off.
Options: `--remove-photos` (destructive, requires typing a confirmation phrase),
`--keep-config` (also keeps the JSON config files). See the script header for details.

## Configuration files

All live next to `server.js`:

| File | Contents |
| --- | --- |
| `settings.json` | global playback defaults: `interval`, `rotation`, `folderFilter` |
| `displays.json` | registered displays (master is always id 1); each has name, interval, rotation, folder filter and group |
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
