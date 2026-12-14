#!/bin/bash
# PhotoFrame first-boot provisioning - runs once, as root, on the installed
# system. Idempotent (marker-guarded); safe to re-run manually to fix things.
set -u
MARKER=/var/lib/pf-provision.done
[ -e "$MARKER" ] && exit 0
touch "$MARKER" 2>/dev/null || true
exec >>/var/log/pf-provision.log 2>&1
echo "=== provision $(date -u '+%F %T UTC') ==="

# --- 1. Hostname: Frame-XXXXXX from the Wi-Fi MAC (last 3 bytes). ---
#       Fallback order: wifi iface -> any non-loopback iface -> ABCDEF.
skip_ifaces() { case "$1" in lo|veth*|docker*|virbr*|vmbr*|apu*) return 0;; *) return 1;; esac; }
last6() { echo "$1" | cut -d: -f4-6 | tr a-f A-F; }
pick_wifi_mac() {
  for d in /sys/class/net/*; do n=${d##*/}
    [ -f "$d/address" ] || continue
    skip_ifaces "$n" && continue
    case "$n" in wl*|w*) echo "$(cat "$d/address")"; return;; esac
  done
}
pick_any_mac() {
  for d in /sys/class/net/*; do n=${d##*/}
    [ -f "$d/address" ] || continue
    skip_ifaces "$n" && continue
    echo "$(cat "$d/address")"; return
  done
}
mac=$(pick_wifi_mac); [ -n "${mac:-}" ] || mac=$(pick_any_mac)
hex=$(last6 "$mac"); [ ${#hex} -eq 6 ] || hex=ABCDEF
hn="Frame-$hex"
hostnamectl set-hostname "$hn" 2>/dev/null || echo "$hn" >/etc/hostname
grep -qF "$hn" /etc/hosts || printf '127.0.0.1\tlocalhost %s\n' "$hn" >>/etc/hosts
echo "hostname=$hn mac=${mac:-none}"

# --- 2. GDM autologin for dpf (no password prompt at all) and silence every
#        welcome banner, so the frame goes straight from power-on to the UI. ---
if command -v gdm3 >/dev/null 2>&1 || [ -x /usr/sbin/gdm3 ]; then
  u=/var/lib/AccountsService/users/dpf
  mkdir -p "$(dirname "$u")"
  printf '[User]\nXSession=gnome\nSystemAccount=false\n' >"$u"
  chown root:root "$u"; chmod 644 "$u"
  # Modern GDM (since ~3.32) only reads /etc/gdm3/custom.conf; daemon.conf is
  # legacy and no longer parsed. Strip all AutomaticLogin* lines first -
  # duplicate keys make GDM refuse to start.
  conf=/etc/gdm3/custom.conf
  mkdir -p /etc/gdm3; [ -f "$conf" ] || : >"$conf"
  sed -i '/AutomaticLogin/d' "$conf"
  grep -q '^\[daemon\]' "$conf" || printf '\n[daemon]\n' >>"$conf"
  sed -i '/^\[daemon\]/a AutomaticLoginEnable=True' "$conf"
  sed -i '/^\[daemon\]/a AutomaticLogin=dpf' "$conf"
fi
# No motd / welcome text anywhere (login tty, ssh, session banners):
#  - pam_motd regenerates a banner on every login -> comment it out
#  - ssh additionally honours ~/.hushlogin -> create it for root and dpf
if [ -f /etc/pam.d/common-session ]; then
  sed -i '/pam_motd/s/^\([^#]\)/#\1/' /etc/pam.d/common-session
fi
touch /root/.hushlogin
[ -d /home/dpf ] && touch /home/dpf/.hushlogin && chown dpf:dpf /home/dpf/.hushlogin 2>/dev/null || true
# Silence the first-login welcome wizard ("Welcome to Ubuntu"). On 22.04+ the
# real trigger is a systemd USER service (X-GNOME-HiddenUnderSystemd=true
# overrides the XDG autostart entry), so fixing the .desktop alone does nothing;
# marker files + masking the service is the proven fix.
mkdir -p /home/dpf/.config/gnome-initial-setup /etc/skel/.config/gnome-initial-setup 2>/dev/null || true
echo yes >/home/dpf/.config/gnome-initial-setup-done 2>/dev/null || true
touch /home/dpf/.config/gnome-initial-setup/upgrade-26.04-done /etc/skel/.config/gnome-initial-setup/upgrade-26.04-done 2>/dev/null || true
echo yes >/etc/skel/.config/gnome-initial-setup-done 2>/dev/null || true
if [ -e /usr/lib/systemd/user/gnome-initial-setup-first-login.service ]; then
  ln -sf /dev/null /etc/systemd/user/gnome-initial-setup-first-login.service 2>/dev/null || true
fi
# Harmless extra layer if an XDG autostart entry does ship: neuter its Exec=
for d in /etc/xdg/autostart/gnome-initial-setup*; do
  [ -f "$d" ] && sed -i 's|^Exec=.*|/bin/false|' "$d"
done

# --- 3. Install the app once any network is up. The frame broadcasts its own
#        OPEN fallback hotspot until WiFi is configured, so the owner can reach
#        the Settings UI from a phone/laptop on first boot; as soon as network
#        exists this unit clones and runs install-photo-frame.sh --beta
#        (--beta keeps local input enabled for testing and adds Samba). The ISO
#        no longer passes --tailscale; add it manually on a frame if wanted:
#        sudo apt-get install curl && curl -fsSL https://tailscale.com/install.sh | sh ---
cat >/usr/local/sbin/photo-frame-auto-install.sh <<'AUTOSH'
#!/bin/bash
# Photo Frame auto-install wrapper: loops run-installer.sh until success.
set -u
LOG=/var/log/pf-first-boot-install.log
exec >>"$LOG" 2>&1
echo "=== auto-install service started $(date -u '+%F %T UTC') ==="
if [ -e /var/lib/pf-installed.done ]; then
  echo "already installed - nothing to do"
  exit 0
fi
TRIE=0
while :; do
  TRIE=$((TRIE+1))
  if /usr/local/sbin/run-installer.sh && [ -e /var/lib/pf-installed.done ]; then
    echo "install succeeded on attempt $TRIE"
    break
  fi
  # Fast retries at first (fresh boot, network still settling), then a calm
  # once-a-minute pace. Never give up - the frame just needs Wi-Fi eventually.
  [ "$TRIE" -le 10 ] && sleep 15 || sleep 60
done
exit 0
AUTOSH
chmod 755 /usr/local/sbin/photo-frame-auto-install.sh

cat >/etc/systemd/system/photo-frame-install.service <<'INSTALLUNIT'
[Unit]
Description=Photo Frame auto-install (runs the installer until success)

[Service]
Type=simple
ExecStart=/usr/local/sbin/photo-frame-auto-install.sh
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
INSTALLUNIT
# Keep a copy of this script on the installed system as a manual repair entry
# point. The provisioning medium is mounted at /cdrom on a booted system (never
# at a bare /provision path); probe for it - the copy only matters while media
# is attached.
MEDIA=""
for d in /cdrom /run/media/*/* /media/*; do [ -d "$d/provision" ] && MEDIA="$d" && break; done
cp "$MEDIA/provision/pf-provision.sh" /usr/local/sbin/pf-provision.sh 2>/dev/null || true
# Bundle the patched installer on-disk so run-installer can use it offline.
cp "$MEDIA/provision/install-photo-frame.sh" /usr/local/sbin/photo-frame-offline-install.sh 2>/dev/null || true

cat >/usr/local/sbin/run-installer.sh <<'RUNSH'
#!/bin/bash
set -u
exec >>/var/log/pf-first-boot-install.log 2>&1
echo "=== install attempt $(date -u '+%F %T UTC') ==="
touch /var/lib/pf-running
# Ensure dpf has a usable home directory: late-commands wrote into it during
# install; if user creation hadn't finished by then (or the dir was left
# root-owned), login/profile breaks. Self-heal at boot.
if id -u dpf >/dev/null 2>&1; then
  [ -d /home/dpf ] || mkdir -p /home/dpf
  chown -R dpf:dpf /home/dpf 2>/dev/null || true
  chmod 755 /home/dpf 2>/dev/null || true
fi
# Connectivity probe: ICMP ping fails on some routers even when TCP/DNS work
# fine (field-observed: "network: DOWN" logged while apt fetched packages
# seconds later). Check DNS+TCP resolution too before declaring DOWN.
net_ok(){
  ping -c1 -W2 8.8.8.4 >/dev/null 2>&1 && return 0
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import socket;socket.create_connection('us.archive.ubuntu.com',80,timeout=4).close()" 2>/dev/null && return 0
  fi
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 4 -o /dev/null "http://us.archive.ubuntu.com/ubuntu/" 2>/dev/null && return 0
  fi
  return 1
}
net_ok && echo "network: up" || echo "network: DOWN (no Wi-Fi yet - auto-install keeps retrying)"
# Success is the marker, not the directory: an interrupted first attempt can
# leave /opt/photo-frame half-built; install-photo-frame.sh re-runs are
# idempotent and preserve existing data, so retry freely until it completes.
[ -e /var/lib/pf-installed.done ] && exit 0

# The desktop seed ships neither curl nor git; upstream scripts occasionally
# call curl. Pre-install it up front so a fresh frame never trips over
# "curl: command not found" again.
if command -v apt-get >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1; then
  apt-get install -y curl >/dev/null 2>&1 || true
fi

# Install the app. PREFERRED SOURCE: the bundled offline copy of
# install-photo-frame.sh staged at /provision/ by build.sh and copied to
# /usr/local/sbin/photo-frame-offline-install.sh - it carries every fix shipped in
# tools/ and needs no network at all. GitHub main is only a fallback (offline copy
# missing or corrupt). install-photo-frame.sh clones the repo itself (REPO_URL
# default), so running it is all that is needed.
# Fetch via ANY available downloader: curl -> wget -> python3 urllib. A field
# test on a real 26.04 frame found NO curl installed - every attempt died at
# "curl: command not found" (the desktop seed ships neither curl nor git!) -
# so never hard-depend on one fetch tool.
# Exit NON-ZERO when an attempt fails: photo-frame-install.service runs this
# script in a loop and only stops retrying once it exits 0.
STATUS=0
OFFLINE=/usr/local/sbin/photo-frame-offline-install.sh
URL=https://raw.githubusercontent.com/xhacks37/DigitalPhotoFrame/main/install-photo-frame.sh
OUT=/tmp/pf-install.sh
rm -f "$OUT"
# Offline first: syntax-check the bundled copy before trusting it.
if [ -s "$OFFLINE" ] && bash -n "$OFFLINE" 2>/dev/null; then
  cp "$OFFLINE" "$OUT" 2>/dev/null || true
  echo "using bundled offline installer: $OFFLINE"
fi
fetch(){
  if command -v curl >/dev/null 2>&1; then curl -fsSL "$URL" -o "$OUT"; return $?; fi
  if command -v wget >/dev/null 2>&1; then wget -qO "$OUT" "$URL"; return $?; fi
  if command -v python3 >/dev/null 2>&1; then python3 -c "import urllib.request as u; u.urlretrieve('$URL','$OUT')"; return $?; fi
  echo "ERROR: no downloader available (no curl, wget or python3)"; return 1
}
if [ ! -s "$OUT" ]; then fetch || true; fi
if [ -s "$OUT" ] && chmod +x "$OUT" && bash "$OUT" --beta; then
  touch /var/lib/pf-installed.done
else
  STATUS=1
  echo "ERROR: install failed (offline copy or GitHub) - auto-install keeps retrying"
fi
exit $STATUS
RUNSH
chmod 755 /usr/local/sbin/run-installer.sh

# --- 4. Show the install log live in a console window on first desktop login,
#        so the frame software installation output is visible on screen as it
#        runs (once only - later logins see nothing; marker-guarded). Falls back
#        through available terminal emulators. ---
cat >/usr/local/sbin/pf-show-install-log.sh <<'SHOWSH'
#!/bin/bash
set -u
LOG=/var/log/pf-first-boot-install.log
MARKER=/var/lib/pf-console-shown.done
[ -e "$MARKER" ] && exit 0
touch "$MARKER"
sleep 2                                    # let the kiosk/autostart settle first
if command -v gnome-console >/dev/null 2>&1; then
  exec gnome-console -- bash -c "echo '== PhotoFrame first-boot install ==' >&2; tail -n +1 -F '$LOG'" || true
elif command -v gnome-terminal >/dev/null 2>&1; then
  exec gnome-terminal -- bash -c "tail -n +1 -F '$LOG'; sleep -1"
elif command -v xterm >/dev/null 2>&1; then
  exec xterm -title PhotoFrame-install -geometry 90x28 -e "bash -c 'tail -n +1 -F \"\$LOG\"'"
fi
exit 0
SHOWSH
chmod 755 /usr/local/sbin/pf-show-install-log.sh
cat >/etc/xdg/autostart/pf-show-install-log.desktop <<'DESK'
[Desktop Entry]
Type=Application
Name=PhotoFrame install log
Exec=/usr/local/sbin/pf-show-install-log.sh
NoDisplay=true
X-GNOME-Autostart-enabled=true
DESK

systemctl daemon-reload || true
systemctl enable photo-frame-install.service 2>/dev/null || true
# systemctl may be unusable in a chroot (late-commands path): link the unit in
# manually so it is guaranteed to run on multi-user boot either way.
ln -sf /etc/systemd/system/photo-frame-install.service \
  /etc/systemd/system/multi-user.target.wants/photo-frame-install.service 2>/dev/null || true

echo "provision done - installer auto-runs at boot and keeps retrying until installed; first login shows its log on screen (log: /var/log/pf-provision.log)"