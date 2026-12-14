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
#        --tailscale (--beta keeps local input enabled for testing and adds
#        Samba; --tailscale installs it and brings Tailscale up every boot). ---
cat >/etc/systemd/system/photo-frame-first-boot.service <<'UNIT'
[Unit]
Description=PhotoFrame first-boot install (runs at boot, retries every minute until installed)

[Service]
Type=oneshot
ExecCondition=/usr/bin/test ! -e /var/lib/pf-installed.done
ExecStart=/usr/local/sbin/run-installer.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
# Keep a copy of this script on the installed system as a manual repair entry
# point. The provisioning medium is mounted at /cdrom on a booted system (never
# at a bare /provision path); probe for it - the copy only matters while media
# is attached.
MEDIA=""
for d in /cdrom /run/media/*/* /media/*; do [ -d "$d/provision" ] && MEDIA="$d" && break; done
cp "$MEDIA/provision/pf-provision.sh" /usr/local/sbin/pf-provision.sh 2>/dev/null || true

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
net_ok && echo "network: up" || echo "network: DOWN (no Wi-Fi yet - retry timer will keep trying)"
[ -d /opt/photo-frame ] && exit 0

# Install the app straight from GitHub - the offline source-ZIP path was removed
# for now. install-photo-frame.sh clones the repo itself (REPO_URL default), so
# fetching and running it is all that is needed.
# Fetch via ANY available downloader: curl -> wget -> python3 urllib. A field
# test on a real 26.04 frame found NO curl installed - every retry died at
# "curl: command not found" - so never hard-depend on one fetch tool.
# Exit NON-ZERO when an attempt fails: a oneshot unit that exits 0 stays
# ACTIVE, and `systemctl start` on an active unit is a no-op - the retry timer
# would then never re-run. Failed units DO get re-started by start.
STATUS=0
URL=https://raw.githubusercontent.com/xhacks37/DigitalPhotoFrame/main/install-photo-frame.sh
OUT=/tmp/pf-install.sh
rm -f "$OUT"
fetch(){
  if command -v curl >/dev/null 2>&1; then curl -fsSL "$URL" -o "$OUT"; return $?; fi
  if command -v wget >/dev/null 2>&1; then wget -qO "$OUT" "$URL"; return $?; fi
  if command -v python3 >/dev/null 2>&1; then python3 -c "import urllib.request as u; u.urlretrieve('$URL','$OUT')"; return $?; fi
  echo "ERROR: no downloader available (no curl, wget or python3)"; return 1
}
if fetch && [ -s "$OUT" ] && chmod +x "$OUT" && bash "$OUT" --beta --tailscale; then
  touch /var/lib/pf-installed.done
else
  STATUS=1
  echo "ERROR: GitHub install failed - retry timer will keep trying"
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
systemctl enable photo-frame-first-boot.service 2>/dev/null || true
# systemctl may be unusable in a chroot (late-commands path): link the unit in
# manually so it is guaranteed to run on multi-user boot either way.
ln -sf /etc/systemd/system/photo-frame-first-boot.service \
  /etc/systemd/system/multi-user.target.wants/photo-frame-first-boot.service 2>/dev/null || true

# --- 3b. Installer retry: every minute until install succeeds. The frame may not
#         have WiFi at first boot (owner joins the rescue hotspot PhotoFrame-Setup
#         - password ChangeMe - and configures WiFi in the Settings UI afterwards);
#         a plain network-online unit would give up and never fire again. ---
cat >/etc/systemd/system/photo-frame-retry.service <<'RETRYUNIT'
[Unit]
Description=Retry PhotoFrame first-boot installer until it succeeds

[Service]
Type=oneshot
ExecCondition=/usr/bin/test ! -e /var/lib/pf-installed.done
ExecStart=/usr/bin/systemctl start photo-frame-first-boot.service

[Install]
WantedBy=multi-user.target
RETRYUNIT
cat >/etc/systemd/system/photo-frame-retry.timer <<'RETRYTIMER'
[Unit]
Description=Every-minute retry for the PhotoFrame installer

[Timer]
OnCalendar=*-*-* *:*:00
Unit=photo-frame-retry.service

[Install]
WantedBy=timers.target
RETRYTIMER
systemctl daemon-reload 2>/dev/null || true
systemctl enable photo-frame-retry.timer 2>/dev/null || true
# systemctl may be unusable in a chroot (late-commands path): link the units in
# manually so they are guaranteed to fire either way.
mkdir -p /etc/systemd/system/timers.target.wants 2>/dev/null || true
ln -sf /etc/systemd/system/photo-frame-retry.service \
  /etc/systemd/system/multi-user.target.wants/photo-frame-retry.service 2>/dev/null || true
ln -sf /etc/systemd/system/photo-frame-retry.timer \
  /etc/systemd/system/timers.target.wants/photo-frame-retry.timer 2>/dev/null || true

echo "provision done - installer runs at boot and retries every minute until installed; first login shows its log on screen (log: /var/log/pf-provision.log)"