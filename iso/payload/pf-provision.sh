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

# --- 2. GDM autologin for dpf so the kiosk GUI starts without console login. ---
if command -v gdm3 >/dev/null 2>&1 || [ -x /usr/sbin/gdm3 ]; then
  u=/var/lib/AccountsService/users/dpf
  mkdir -p "$(dirname "$u")"
  printf '[User]\nXSession=gnome\nSystemAccount=false\n' >"$u"
  chown root:root "$u"; chmod 644 "$u"
  conf=/etc/gdm3/daemon.conf
  [ -f "$conf" ] && sed -i 's/^#\?Autologin=.*/Autologin=true/' "$conf"
fi

# --- 3. Install the app once any network is up. The frame broadcasts its own
#        OPEN fallback hotspot until WiFi is configured, so the owner can reach
#        the Settings UI from a phone/laptop on first boot; as soon as network
#        exists this unit clones and runs install-photo-frame.sh --tailscale. ---
cat >/etc/systemd/system/photo-frame-first-boot.service <<'UNIT'
[Unit]
Description=PhotoFrame first-boot install (runs when network arrives)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecCondition=/usr/bin/test ! -e /var/lib/pf-installed.done
ExecStart=/usr/local/sbin/run-installer.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
cat >/usr/local/sbin/run-installer.sh <<'RUNSH'
#!/bin/bash
set -u
exec >>/var/log/pf-first-boot-install.log 2>&1
echo "=== install $(date -u '+%F %T UTC') ==="
touch /var/lib/pf-running
if [ ! -d /opt/photo-frame ]; then
  curl -fsSL https://raw.githubusercontent.com/xhacks37/DigitalPhotoFrame/main/install-photo-frame.sh -o /tmp/pf-install.sh && \
    chmod +x /tmp/pf-install.sh && bash /tmp/pf-install.sh --tailscale && \
    touch /var/lib/pf-installed.done
fi
RUNSH
chmod 755 /usr/local/sbin/run-installer.sh
systemctl daemon-reload
systemctl enable photo-frame-first-boot.service
echo "provision done - installer runs on network-online (log: /var/log/pf-provision.log)"
