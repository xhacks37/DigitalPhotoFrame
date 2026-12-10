# WiFi setup & the rescue hotspot

This is how the photo frame machine configures its own network, and what happens
if it ever loses Wi-Fi.

## The idea

- **Control panel → WiFi** (`/` on port 443 — HTTPS by default; the old
  `http://…:3737/` endpoint still works for compatibility): scan nearby networks, enter an
  SSID + password, click *Connect & save*. The server applies it through
  NetworkManager (`nmcli`) and verifies the machine really landed on that network.
- **Rescue hotspot**: a watchdog runs in the config server. Whenever this machine
  has *no* Wi-Fi connection of its own, it starts broadcasting a fallback access
  point (default SSID `PhotoFrame-Setup`, password defaults to `ChangeMe` until
  replaced in the config UI, address `192.168.42.1`). Join it from any phone or laptop and open the panel at
  **https://192.168.42.1/** (port 443, self-signed certificate — your browser
  will ask you to accept it once) to fix the network settings. When Wi-Fi comes
  back, the hotspot switches itself off.
- The WiFi panel shows the current state live: connected SSID, or "broadcasting
  rescue hotspot" with its name/password/URL right there on screen.

## Requirements

Changing Wi-Fi needs NetworkManager access, and the config server runs as an
ordinary user service. `install-photo-frame.sh` installs this for you:

```text
# /etc/sudoers.d/50-photo-frame-wifi  (chmod 440)
<server-user> ALL=(ALL) NOPASSWD: /usr/bin/nmcli
<server-user> ALL=(ALL) NOPASSWD: /usr/bin/smbpasswd   # forced default-password update (Samba share)
```

If you run the app some other way, either install that sudoers rule or start the
server as root. Without it, WiFi operations return a clear error and the panel
shows a warning — everything else keeps working.

## Configuration (`wifi.json`, next to `server.js`)

```json
{
  "enabled": true,
  "ssid": "PhotoFrame-Setup",
  "password": "ChangeMe",
  "ip": "192.168.42.1"
}
```

- `enabled` — master switch for the rescue hotspot (also a checkbox in the panel)
- `ssid` / `password` — credentials of the fallback AP (8–63 char password; blank
  = open network). The installer writes `ChangeMe` unless you preset
  `WIFI_PASSWORD`; while that default is still saved, the config UI's blocking
  "Replace default passwords" dialog forces a real one.
- `ip` — IPv4 address of the AP; the panel URL becomes `https://<ip>/`
  (port 443 by default). The server's certificate chain covers this address and its
  root CA is installed as a trusted root on the frame itself, so the frame's own
  browser sees no warning either. Your phone still needs to import `/cert.pem` once
  as a trusted root if you want to browse there without warnings.

Change these from the panel (**Save hotspot settings**). The server recreates the
NetworkManager connection `PhotoFrame-AP` with `autoconnect=no`, a NetworkManager **shared** IPv4 setup (built-in DHCP
server serving clients at `192.168.42.x`), and WPA2-PSK, so the AP only ever
starts when the watchdog wants it.

## API (for scripting)

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/api/wifi/status` | live state: `mode` (`infrastructure`/`ap`/`offline`), current SSID, AP running?, panel URL |
| POST | `/api/wifi/scan` | nearby networks (`{ ssid, signal, security }[]`) |
| POST | `/api/wifi/connect` | `{ ssid, password }` → connect & verify; on failure the rescue hotspot comes back |
| PUT | `/api/wifi/hotspot` | `{ enabled?, ssid?, password?, ip? }` |

Example: put a fresh machine on your home network from the command line:

```bash
curl -k -X POST https://127.0.0.1/api/wifi/connect \
  -H 'Content-Type: application/json' \
  -d '{"ssid":"HomeNet","password":"s3cr3t!"}'
```

## Manual fallback (no sudo rule, SSH access available)

```bash
# create + start the rescue hotspot as root:
sudo nmcli con add type wifi ifname wlan0 con-name PhotoFrame-AP ssid PhotoFrame-Setup \
  ipv4.method manual ipv4.addresses 192.168.42.1/24 ipv6.method ignore \
  802-11-wireless.mode ap wifi-sec.key-mgmt wpa-psk wifi-sec.psk changeme12345678 \
  connection.autoconnect no
sudo nmcli con up PhotoFrame-AP
# stop it again:
sudo nmcli con down PhotoFrame-AP
```

(Replace `wlan0` with your interface — check `nmcli device status`.)

## Troubleshooting

- **5 GHz AP won't start** — some adapters/regulatory domains refuse it. The
  server automatically retries on 2.4 GHz channel 6.
- **Interface not found** — set `PHOTOFRAME_IFACE=wlan0` (or your interface) in
  the service environment, or rename it with `nmcli con`/NetworkManager.
- **Don't want the hotspot at all** — untick it in the panel, or start the
  server with `PHOTOFRAME_DISABLE_WIFI=1`.
- **Check what happened** — `journalctl -u photo-frame.service -f` shows the
  watchdog's actions (`No Wi-Fi connection — starting fallback hotspot`, …).
