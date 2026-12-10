#!/usr/bin/env bash
# ============================================================================
# uninstall-photo-frame.sh — removes everything install-photo-frame.sh created,
# but keeps your photos.
#
# What it undoes (in reverse of the installer):
#   - stops + disables photo-frame.service (config server) and removes the unit
#   - stops photo-frame-kiosk.service for the kiosk user, removes the unit file
#     and its graphical-session.target.wants symlink (auto-start on login), plus
#     the kiosk's dedicated Firefox profile
#   - removes legacy photo-frame-display.service (Xorg+feh), if present
#   - deletes the code + node_modules from /opt/photo-frame — photos/ (and,
#     with --keep-config, the JSON config files) stay in place, so a later
#     reinstall picks them up again exactly like an upgrade
#   - removes the self-signed cert from the system trust store and refreshes
#     update-ca-certificates
#   - deletes /etc/sudoers.d/50-photo-frame-wifi (the full passwordless-sudo rule)
#   - removes /etc/systemd/logind.conf.d/photo-frame.conf (IdleAction=ignore;
#     effective on next boot — the installer avoided restarting logind so it
#     wouldn't drop your session, and this script honors the same caution)
#   - resets the GNOME power-idle / screen-blanking / keyboard tweaks it set
#   - strips the Samba share block from smb.conf (validated with testparm,
#     restored on failure) and deletes the Samba password for the share user
#
# Deliberately left alone:
#   - apt packages (nodejs, npm, firefox, git, rsync, samba): shared system
#     software; remove manually if you want them gone (apt list --installed)
#   - the system user itself (e.g. dpf): its home dir may serve other things;
#     delete it by hand only if nothing else of yours used it
#   - firewall rule 'ufw allow smb': not share-specific; remove manually with
#     `sudo ufw delete allow smb` if no other shares use SMB
#
# Options:
#   --yes / -y                 skip the confirmation prompt (unattended)
#   --remove-photos            ALSO delete photos/ — irreversibly destructive;
#                             always requires typing "DELETE PHOTOS", even with --yes
#   --keep-config              also keep settings.json, current.json,
#                             displays.json, albums.json and wifi.json next to the photos
#   SERVER_USER / KIOSK_USER / SMB_USER / SMB_SHARE  override if you installed
#                                with non-defaults (same names as the installer)
#
# Usage: sudo bash uninstall-photo-frame.sh [--yes] [--remove-photos] ...
# ============================================================================
set -euo pipefail

APP_DIR="${APP_DIR:-/opt/photo-frame}"   # test override: APP_DIR=/tmp/x bash uninstall-...
SERVER_USER="${SERVER_USER:-dpf}"
KIOSK_USER="${KIOSK_USER:-$SERVER_USER}"
SMB_USER="${SMB_USER:-$SERVER_USER}"
SMB_SHARE="${SMB_SHARE:-photos}"
REMOVE_PHOTOS=0
KEEP_CONFIG=0
YES=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y) YES=1 ;;
    --remove-photos) REMOVE_PHOTOS=1 ;;
    --keep-config) KEEP_CONFIG=1 ;;
    -h|--help) sed -n '2,37p' "$0"; exit 0 ;;
    *) printf '\033[1;31mUnknown option: %s\033[0m\n' "$arg"; exit 2 ;;
  esac
done

if [[ "$(id -u)" != "0" ]]; then
  exec sudo bash "$0" "$@"
fi

LOG()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
WARN() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }

printf '\033[1mDigital Photo Frame uninstall\033[0m\n'
printf '  server user: %s   kiosk user: %s   app dir: %s   share: "%s"\n' \
       "$SERVER_USER" "$KIOSK_USER" "$APP_DIR" "$SMB_SHARE"

if [[ ! -d "$APP_DIR" ]]; then
  WARN "$APP_DIR does not exist — continuing with system-level cleanup only"
fi

# ---------------------------------------------------- confirmation
if [[ "$REMOVE_PHOTOS" -eq 1 ]]; then
  printf '\033[1;31mWARNING: photos/ will be PERMANENTLY deleted.\033[0m\n'
  read -rp "Type DELETE PHOTOS to continue: " typed </dev/tty || true
  [[ "$typed" == "DELETE PHOTOS" ]] || { echo aborted; exit 1; }
elif [[ "$YES" -eq 0 ]]; then
  read -rp "Remove everything installed by the installer (photos kept)? [y/N] " answer </dev/tty || true
  [[ "$answer" =~ ^[Yy]([Ee][Ss])? ]] || { echo aborted; exit 1; }
fi

# ---------------------------------------------------- 1. services off, units gone
LOG "Stopping and removing photo-frame.service (config server)"
systemctl disable --now photo-frame.service 2>/dev/null || true
rm -f /etc/systemd/system/photo-frame.service
systemctl daemon-reload

LOG "Removing legacy photo-frame-display.service (Xorg+feh), if present"
systemctl disable --now photo-frame-display.service 2>/dev/null || true
rm -f /etc/systemd/system/photo-frame-display.service

HOME_DIR="$(getent passwd "$KIOSK_USER" | cut -d: -f6)"
if [[ -n "$HOME_DIR" && -d "$HOME_DIR" ]]; then
  LOG "Stopping kiosk unit for $KIOSK_USER and removing login autostart"
  su - "$KIOSK_USER" -c "systemctl --user stop photo-frame-kiosk.service" >/dev/null 2>&1 || true
  rm -f "$HOME_DIR/.config/systemd/user/photo-frame-kiosk.service"
  rm -f "$HOME_DIR/.config/systemd/user/graphical-session.target.wants/photo-frame-kiosk.service"
  rm -rf "$HOME_DIR/.config/photo-frame"  # kiosk Firefox profile (cache only — user's own profile untouched)
  su - "$KIOSK_USER" -c "systemctl --user daemon-reload" >/dev/null 2>&1 || true
else
  WARN "Could not resolve home for $KIOSK_USER — kiosk unit left in place; remove it by hand if found"
fi

# ---------------------------------------------------- 2. browser trust store
if [[ -f /usr/local/share/ca-certificates/photo-frame-ca.crt || -f /usr/local/share/ca-certificates/photo-frame-selfsigned.crt ]]; then
  LOG "Removing photo-frame CA from the system trust store"
  rm -f /usr/local/share/ca-certificates/photo-frame-ca.crt
  rm -f /usr/local/share/ca-certificates/photo-frame-selfsigned.crt   # legacy name
  command -v update-ca-certificates >/dev/null 2>&1 && update-ca-certificates --fresh >/dev/null || true
fi

# ---------------------------------------------------- 3. nmcli sudo rule
if [[ -f /etc/sudoers.d/50-photo-frame-wifi ]]; then
  LOG "Removing sudoers rule 50-photo-frame-wifi"
  rm -f /etc/sudoers.d/50-photo-frame-wifi
fi

# ---------------------------------------------------- 4. logind drop-in
if [[ -f /etc/systemd/logind.conf.d/photo-frame.conf ]]; then
  LOG "Removing logind drop-in photo-frame.conf (effective on next boot)"
  rm -f /etc/systemd/logind.conf.d/photo-frame.conf
fi

# ---------------------------------------------------- 5. GNOME tweaks, best-effort
if [[ -n "$HOME_DIR" && -d "$HOME_DIR" ]]; then
  LOG "Resetting GNOME power/idle/keyboard tweaks (best-effort)"
  su - "$KIOSK_USER" -c '
    gsettings reset org.gnome.settings-daemon.plugins.power sleep-timeout-ac;
    gsettings reset org.gnome.settings-daemon.plugins.power sleep-inactive-ac-timeout;
    gsettings reset org.gnome.settings-daemon.plugins.power sleep-inactive-battery-timeout;
    gsettings reset org.gnome.desktop.a11y.applications screen-keyboard-enabled;
  ' >/dev/null 2>&1 || WARN "GNOME settings not reset (no active desktop session — harmless)"
fi

# ---------------------------------------------------- 6. samba share
SMB_CONF=/etc/samba/smb.conf
if [[ -f "$SMB_CONF" ]] && grep -qiE "^[[:space:]]*\[.*${SMB_SHARE}.*\]" "$SMB_CONF"; then
  LOG "Stripping Samba share "$SMB_SHARE" from $SMB_CONF"
  SMB_TMP="$(mktemp)"
  # No dynamic regex here: parse each section header line directly and compare
  # the name (exact match), so share names with special characters can't break it.
  awk -v name="$SMB_SHARE" '
    /^[[:space:]]*\[/ {
      h=$0; sub(/^[[:space:]]*/, "", h); sub(/\].*$/, "", h); sub(/^\[/, "", h)
      skip = (h == name)
    }
    !skip { print $0 }
  ' "$SMB_CONF" > "$SMB_TMP"
  if testparm -s "$SMB_TMP" >/dev/null 2>&1; then
    cp "$SMB_CONF" /etc/samba/smb.conf.bak-uninstall
    cat "$SMB_TMP" > "$SMB_CONF"
    systemctl restart smbd 2>/dev/null || true
  else
    WARN "testparm rejected the modified smb.conf — leaving it untouched (remove the share by hand)"
  fi
  rm -f "$SMB_TMP"
fi
# Forget the Samba password for the share user (the system account itself stays)
smbpasswd -x "$SMB_USER" >/dev/null 2>&1 || true

# ---------------------------------------------------- 7. app files (photos last)
if [[ -d "$APP_DIR" ]]; then
  keep_note=""
  [[ "$KEEP_CONFIG" -eq 1 ]] && keep_note=", config JSON files"
  LOG "Deleting everything from $APP_DIR except photos/$keep_note"
  excl=(-name photos)
  if [[ "$KEEP_CONFIG" -eq 1 ]]; then
    excl+=(-name settings.json -name current.json -name displays.json -name albums.json -name wifi.json)
  fi
  find "$APP_DIR" -mindepth 1 -maxdepth 1 ! "${excl[@]}" -exec rm -rf {} +
fi

if [[ "$REMOVE_PHOTOS" -eq 1 && -d "$APP_DIR/photos" ]]; then
  LOG "Deleting photos/ (irreversible)"
  rm -rf "$APP_DIR/photos"
fi

# ---------------------------------------------------- summary
PHOTO_LINE="Photos kept in: $APP_DIR/photos — a reinstall will pick them up automatically"
[[ "$REMOVE_PHOTOS" -eq 1 ]] && PHOTO_LINE="Photos deleted."
cat << EOF

$(printf '\033[1;32m')Photo Frame uninstalled.$(printf '\033[0m')
  $PHOTO_LINE

Left in place on purpose:
  - system packages (nodejs, npm, firefox, git, rsync, samba): apt list --installed to check,
    apt remove --purge <pkg> if you really want them gone
  - user '$SERVER_USER' — delete by hand only if nothing else of yours used it
  - firewall rule 'ufw allow smb' (if ufw is active) — not share-specific; remove manually
  - logind drop-in removal takes effect on the next boot (as with the install)
  - a pre-edit backup of /etc/samba/smb.conf, if one was made, stays at
    /etc/samba/smb.conf.bak-uninstall

To put the frame back:
  git clone https://github.com/xhacks37/DigitalPhotoFrame.git && cd DigitalPhotoFrame
  sudo bash install-photo-frame.sh    # photos/ is preserved automatically
EOF
