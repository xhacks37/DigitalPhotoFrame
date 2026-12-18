#!/bin/bash
# ============================================================================
# install-photo-frame.sh — Install the Photo Frame app on a full desktop
# Ubuntu 26.04 (with the built-in Firefox as the screen display).
#
# Usage:
#   sudo bash install-photo-frame.sh [--beta] [--tailscale] [--disable-inputs] [branch-or-tag]
#
# What it does:
#   1. Installs OS dependencies (nodejs, npm, firefox, git, rsync, iw — iw lists
#      stations associated with the fallback hotspot so the display can tell when
#      someone has joined the AP) plus
#      openssh-server, enabled at boot so the frame stays remotely administrable
#      over LAN (Tailscale keeps working too).
#   2. Clones the app from GitHub into /opt/photo-frame. Existing data is
#      preserved: photos/, settings.json, current.json, displays.json,
#      albums.json and wifi.json are NOT overwritten — re-runs refresh code while keeping
#      your setup intact. The repository must contain the src files:
#      package.json (required), package-lock.json, server.js, public/, ...
#   3. Installs npm packages (npm ci when a lockfile is present)
#   4. Installs the config server as photo-frame.service (user: dpf / default SERVER_USER)
#   5. Installs the Firefox kiosk service for the desktop user, pointed at
#      https://127.0.0.1/display?d=1 (HTTPS on port 443 by default), and sets it to start with the
#      graphical session. The kiosk runs from a dedicated Firefox profile that
#      never restores a previous or crashed session.
#   6. Disables/removes the legacy Xorg+feh display service
#   7. Keeps the screen always on and never locks it (logind
#      IdleAction=ignore + HandleLidSwitch*=ignore so a closed lid never
#      suspends + GNOME session/screensaver/power settings for "never idle-lock,
#      never suspend" + xset keep-awake in the kiosk unit)
#   8. Only with --beta: installs Samba if missing and exposes
#      /opt/photo-frame/photos as the "photos" network share (user: dpf;
#      the AP is open by design - no password at all. A normal
#      install never touches SMB — manage an existing share manually or re-run
#      with --beta.
#   9. Writes default rescue-hotspot settings (wifi.json - the AP is open by
#      design, no password) plus a sudoers drop-in giving $SERVER_USER full passwordless
#      sudo (Wi-Fi panel, fallback-hotspot watchdog,
#      service management and admin over SSH). If
#      this machine ever loses its Wi-Fi connection it starts broadcasting a
#      fallback hotspot automatically, so you can still reach the panel and fix
#      the network from any phone or laptop. See WIFI.md.
#  10. Disables all local input (built-in keyboard, trackpad/touchpad and
#      touchscreen, plus any external mouse/keyboard) via a libinput udev rule
#      so nothing can interrupt the slideshow; the frame is administered
#      remotely through the config UI / SSH. Pass --beta to skip this —
#      local input stays fully working for beta testing. For a stronger,
#      reboot-proof lock that leaves external USB/Bluetooth devices working,
#      pass --disable-inputs: it installs input-lock/ (device-node permissions
#      + boot service + udev re-lock rule) instead of the libinput rule.
#      Pass --tailscale to
#      additionally install Tailscale and enable it at boot, so the daemon is
#      ready when you sign the frame into your tailnet from the Settings UI
#      (no login step here — signing in is on-demand now).

#
# Optional env overrides:
#   SERVER_USER  user running the config server (default: dpf)
#   KIOSK_USER   user running the kiosk          (default: SERVER_USER)
#   PORT         config server port              (default: 443, HTTPS)
#   KIOSK_URL    URL opened by the kiosk          (default: https://127.0.0.1:<PORT>/display?d=1)
#   SMB_USER     Samba user for the photos share  (default: SERVER_USER)
#   SMB_PASSWORD Samba share password             (default: ChangeMe, synced to the account password; preset to override)
#   SMB_SHARE    Samba share name                 (default: photos)


#   REPO_URL     Git repository to clone          (default: https://github.com/xhacks37/Frame.git)
#   REPO_REF     Branch or tag to install         (default: main; the first argument wins)
#
# The script re-execs through sudo if needed; it exits with a clear error
# instead of hanging silently when no terminal exists to type a password into.
# ============================================================================
set -euo pipefail

APP_DIR=/opt/photo-frame
REPO_URL="${REPO_URL:-https://github.com/xhacks37/Frame.git}"
REPO_REF="${REPO_REF:-main}"

# Argument parsing: --beta (anywhere) installs from the beta branch and keeps
# local input devices enabled for beta testing; --tailscale (anywhere) installs
# Tailscale and enables it at boot; --disable-inputs (anywhere) replaces the
# libinput lockout with the stronger device-node lock from input-lock/
# (external USB/Bluetooth stays working); the first non-flag argument is the
# branch or tag to install.
BETA_MODE=0
TAILSCALE_MODE=0
DISABLE_INPUTS=0
BRANCH_ARG=""
for arg in "$@"; do
  case "$arg" in
    --beta) BETA_MODE=1 ;;
    --tailscale) TAILSCALE_MODE=1 ;; # before the generic -*) branch
    --disable-inputs) DISABLE_INPUTS=1 ;;
    -*)     ;; # other flags: ignored
    *)      [[ -z "$BRANCH_ARG" ]] && BRANCH_ARG="$arg" ;;
  esac
done
[[ -n "$BRANCH_ARG" ]] && REPO_REF="$BRANCH_ARG"
# --beta installs from the beta branch — unless a ref was given explicitly
# (CLI argument or REPO_REF environment variable always wins).
if [[ "$BETA_MODE" == "1" && "$REPO_REF" == "main" ]]; then
  REPO_REF="beta"
fi

if [[ "$(id -u)" != "0" ]]; then
  # Root is required below (apt, /opt writes, systemd units). Fail fast with a
  # clear error instead of hanging on an invisible sudo password prompt when
  # stdout/stderr are not terminals (piped output, detached session, redirect).
  if [[ ! -t 1 || ! -t 2 ]]; then
    echo "ERROR: this installer needs root and the shell has no terminal"
    echo "for a sudo password prompt. Re-run from an interactive terminal:"
    echo "  sudo bash \"$0\" $*"
    exit 1
  fi
  exec sudo bash "$0" "$@"
fi

SERVER_USER="${SERVER_USER:-dpf}"
KIOSK_USER="${KIOSK_USER:-$SERVER_USER}"
PORT="${PORT:-443}"
KIOSK_URL="${KIOSK_URL:-http://127.0.0.1:3737/display?d=1}"
SMB_USER="${SMB_USER:-$SERVER_USER}"
# The Samba share password defaults to "ChangeMe" so an install never blocks on
# prompts; the config UI then forces a real one before the frame trusts it.
# Preset it in the environment (e.g. SMB_PASSWORD=... bash install-...) to keep
# your own value instead of the default.
SMB_PASSWORD="${SMB_PASSWORD:-ChangeMe}"
SMB_SHARE="${SMB_SHARE:-photos}"

LOG()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
WARN()  { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

# ----------------------------------------------------- preflight
STAGE="$(mktemp -d /tmp/photo-frame-src.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT

# ----------------------------------------------------- users
for u in "$SERVER_USER" "$KIOSK_USER"; do
  if ! id "$u" >/dev/null 2>&1; then
    LOG "User '$u' does not exist — creating with a home directory"
    useradd -m -s /bin/bash "$u"
  fi
done

# Account password default flag: if $SERVER_USER's shadow password is unset or
# locked, mark it so the config UI forces a real one through POST /api/account/password.
# The server deletes this marker on the first successful change (no hash comparison).
SHADOW_HASH="$(getent shadow "$SERVER_USER" 2>/dev/null | cut -d: -f2)"
if [[ -z "$SHADOW_HASH" || "$SHADOW_HASH" =~ ^[!*] ]]; then
  touch "$APP_DIR/.account-password-default"
  chown "$SERVER_USER:$SERVER_USER" "$APP_DIR/.account-password-default" 2>/dev/null || true
fi

# Beta builds get the designer status marks (green/amber/red section accents);
# plain installs stay clean. The Settings UI also previews them under ?admin=true
# on any frame, beta or not.
if [[ "$BETA_MODE" -eq 1 ]]; then
  # The beta flag persists in .env — the single source of truth for whether this
  # frame's UI shows designer status colors. The legacy .beta marker is written
  # too, as a fallback for installs that predate the .env convention.
  ENV_FILE="$APP_DIR/.env"
  if ! grep -q '^BETA_MODE=' "$ENV_FILE" 2>/dev/null; then
    printf 'BETA_MODE=1\n' >> "$ENV_FILE"
    chown "$SERVER_USER:$SERVER_USER" "$ENV_FILE" 2>/dev/null || true
  fi
  # Beta frames keep themselves up to date: tools/update-beta.sh checks
  # origin/beta once a day at 04:00 local time (photo-frame-update.timer,
  # installed below) and applies new pushes behind a syntax gate + backup/
  # rollback. This flag is the switch it looks for; delete it to stop
  # auto-updating on this frame. A value already present (e.g. deliberately
  # set to something else) is never touched.
  if ! grep -q '^AUTO_UPDATE=' "$ENV_FILE" 2>/dev/null; then
    printf 'AUTO_UPDATE=1\n' >> "$ENV_FILE"
    chown "$SERVER_USER:$SERVER_USER" "$ENV_FILE" 2>/dev/null || true
  fi
  touch "$APP_DIR/.beta"
  chown "$SERVER_USER:$SERVER_USER" "$APP_DIR/.beta" 2>/dev/null || true
fi

# ----------------------------------------------------- dependencies
# Samba is deliberately not in this list: the photos share is only configured
# when Samba is already installed (see item 8 above).
LOG "Installing system dependencies (nodejs, npm, firefox, git, rsync, openssh-server)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y rsync nodejs npm firefox x11-utils git openssh-server iw curl

# SSH for remote maintenance (LAN access; Tailscale keeps working too).
if systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1; then
  LOG "openssh-server enabled (port 22)"
else
  WARN "Could not enable ssh now — run 'systemctl enable --now ssh' manually"
fi
# Open the port if a firewall is active, like the Samba share below.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  (ufw allow openssh 2>/dev/null || ufw allow ssh 2>/dev/null || true) && LOG "ufw: allow ssh added"
fi

# The kiosk unit runs Firefox through 'snap run' (see photo-frame-kiosk.service
# below) — check that snap and the firefox snap exist before relying on it.
if [[ ! -x /usr/bin/snap ]] || ! snap list firefox >/dev/null 2>&1; then
  WARN "firefox snap not available — kiosk start may fail (install: sudo snap install firefox)"
fi

# ----------------------------------------------------- fetch source from GitHub
LOG "Cloning $REPO_URL (ref: $REPO_REF)"
command -v git >/dev/null 2>&1 || die "git is not installed — run: apt-get install -y git"
if ! git clone --depth 1 --branch "$REPO_REF" "$REPO_URL" "$STAGE"; then
  die "could not clone $REPO_URL at ref '$REPO_REF' — check the network, REPO_URL or REPO_REF"
fi
cd "$STAGE"

[[ -f package.json ]] || die "no package.json found in $REPO_URL @ $REPO_REF"

# ----------------------------------------------------- overlay
LOG "Copying files from the clone into $APP_DIR"
SRC_DIR="$(pwd)"

mkdir -p "$APP_DIR" "$APP_DIR/photos" "$APP_DIR/public"

# Data files are never overwritten; code comes from the GitHub clone.
# Data files are never overwritten; code comes from the GitHub clone.
# rsync preferred (preserves permissions/timestamps exactly as upstream); a tar
# fallback carries an identical exclude list because rsync is not guaranteed on
# a bare desktop seed and a missing tool must never abort the install.
OVERLAY_OK=0
if command -v rsync >/dev/null 2>&1; then
  if rsync -a --exclude '.git/' --exclude 'node_modules/' --exclude 'photos/' \
    --exclude 'settings.json' --exclude 'current.json' --exclude 'displays.json' \
    --exclude 'albums.json' \
    --exclude 'backup-*/' --exclude 'frame.log' --exclude 'test/' \
    "$SRC_DIR/" "$APP_DIR/"; then
    OVERLAY_OK=1
  else
    echo "WARN: rsync overlay failed - falling back to tar pipe"
  fi
fi
if [ "$OVERLAY_OK" != "1" ]; then
  tar -C "$SRC_DIR" --exclude='./.git' --exclude='./node_modules' --exclude='./photos' \
    --exclude='./settings.json' --exclude='./current.json' \
    --exclude='./displays.json' --exclude='./albums.json' \
    --exclude './backup-*' --exclude='./frame.log' --exclude='./test' \
    -cf - . | tar -xf - -C "$APP_DIR"
fi

[[ -f "$APP_DIR/package.json" ]] || die "package.json not present after overlay — check REPO_URL contents"
[[ -f "$APP_DIR/server.js" ]]  || WARN "server.js not found in repo — the app will likely not start"
[[ -d "$APP_DIR/public" ]]      || WARN "public/ not found in repo — the web UI will not be served"

chown -R "$SERVER_USER":"$SERVER_USER" "$APP_DIR"

# ----------------------------------------------------- npm install
LOG "Installing npm dependencies (as $SERVER_USER)"
su - "$SERVER_USER" -c "
  set -euo pipefail
  cd '$APP_DIR'
  rm -rf node_modules
  if [[ -f package-lock.json ]]; then
    npm ci --no-audit --no-fund
  else
    npm install --no-audit --no-fund
  fi
"

# ----------------------------------------------------- config server service
LOG "Installing photo-frame.service (user: $SERVER_USER, port: $PORT)"
cat > /etc/systemd/system/photo-frame.service << UNIT
[Unit]
Description=Photo Frame config server (Express)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SERVER_USER
Group=$SERVER_USER
# Let the unprivileged service bind a privileged port (443) without running as root.
# CAP_SETUID/CAP_SETGID/CAP_SETPCAP are needed by `sudo` spawned from the unit:
# with a narrow bounding set, sudo cannot drop privileges after its setuid exec
# and dies with EPERM ("could not restore to saved user id").
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_SETUID CAP_SETGID CAP_SETPCAP CAP_CHOWN CAP_DAC_OVERRIDE # CAP_CHOWN/CAP_DAC_OVERRIDE: sudo-spawned chpasswd/usermod need these to write /etc/shadow
Environment=PORT=$PORT
ExecStart=/usr/bin/node $APP_DIR/server.js
Restart=always
RestartSec=3
StartLimitBurst=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

# Remove the legacy Xorg+feh display unit (the kiosk replaces it).
if [[ -f /etc/systemd/system/photo-frame-display.service ]]; then
  LOG "Removing legacy photo-frame-display.service (Xorg+feh)"
  systemctl disable --now photo-frame-display.service 2>/dev/null || true
  rm -f /etc/systemd/system/photo-frame-display.service
fi

systemctl daemon-reload
systemctl enable photo-frame.service
systemctl restart photo-frame.service

# Beta frames auto-install new pushes from origin/beta. The updater script
# itself arrived via the overlay above (tools/update-beta.sh); all that's left
# is to schedule it and give it permission to restart the app service.
if [[ "$BETA_MODE" -eq 1 ]]; then
  chmod +x "$APP_DIR/tools/update-beta.sh" 2>/dev/null || true

  cat > /etc/systemd/system/photo-frame-update.service << UPDATES
[Unit]
Description=Photo Frame beta auto-update (check origin/beta for new pushes)
ConditionPathExists=$APP_DIR/tools/update-beta.sh
After=network-online.target photo-frame.service
Wants=network-online.target photo-frame.service

[Service]
Type=oneshot
User=$SERVER_USER
Group=$SERVER_USER
ExecStart=/bin/bash $APP_DIR/tools/update-beta.sh
StandardOutput=journal
StandardError=journal
UPDATES

  cat > /etc/systemd/system/photo-frame-update.timer << UPDATERT
[Unit]
Description=Check for new photo-frame beta pushes once a day (04:00 local time)

[Timer]
OnCalendar=*-*-* 04:00:00

[Install]
WantedBy=timers.target
UPDATERT

  # The updater runs as $SERVER_USER but needs to stop/restart the app service;
  # grant exactly those two commands, nothing else. An invalid drop-in is
  # removed instead of leaving a broken sudo setup behind.
  SYSTEMCTL_BIN="$(command -v systemctl)"
  cat > /etc/sudoers.d/50-photo-frame-update << SUDOERS
$SERVER_USER ALL=(ALL) NOPASSWD: $SYSTEMCTL_BIN stop photo-frame.service, $SYSTEMCTL_BIN restart photo-frame.service
SUDOERS
  chmod 440 /etc/sudoers.d/50-photo-frame-update
  visudo -cf /etc/sudoers.d/50-photo-frame-update \
    || { rm -f /etc/sudoers.d/50-photo-frame-update; WARN "sudoers drop-in failed validation"; }

  systemctl daemon-reload
  systemctl enable --now photo-frame-update.timer
fi

# Make browsers trust the photo-frame certificate chain. tls.js generates the
# root CA (certs/ca.crt) on first start, so wait a moment for it.
if command -v update-ca-certificates >/dev/null 2>&1; then
  for _ in $(seq 1 60); do
    [[ -f "$APP_DIR/certs/ca.crt" ]] && break
    sleep 1
  done
  if [[ -f "$APP_DIR/certs/ca.crt" ]]; then
    rm -f /usr/local/share/ca-certificates/photo-frame-selfsigned.crt   # legacy leaf-only name
    install -m 644 "$APP_DIR/certs/ca.crt" /usr/local/share/ca-certificates/photo-frame-ca.crt
    update-ca-certificates --fresh >/dev/null
    LOG "Installed the photo-frame root CA into the system trust store (curl/openssl + most browsers validate the chain)"
  else
    WARN "certs/ca.crt not generated yet — rerun this script once after the server has started"
  fi
fi

# ----------------------------------------------------- wifi (fallback hotspot)
LOG "Setting up WiFi management + rescue hotspot defaults"

# The config server runs as an ordinary user service, but admin tasks (Wi-Fi,
# service restarts, package installs) need root without a prompt — this frame is
# managed remotely over SSH/Tailscale. Give it full passwordless sudo.
SUDOERS_FILE=/etc/sudoers.d/50-photo-frame-wifi
cat > "$SUDOERS_FILE" << EOF
# Photo frame: full passwordless sudo for $SERVER_USER (the config server user
# and the SSH login). Needed by the WiFi panel, the fallback-hotspot watchdog,
# and general administration.
$SERVER_USER ALL=(ALL) NOPASSWD: ALL
EOF
chmod 440 "$SUDOERS_FILE"
visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1 || rm -f "$SUDOERS_FILE"

# Hotspot config (never clobber an existing wifi.json).
if [[ ! -f "$APP_DIR/wifi.json" ]]; then
  cat > "$APP_DIR/wifi.json" << EOF
{
  "enabled": true,
  "ssid": "PhotoFrame-Setup",
  "password": "",
  "ip": "192.168.42.1"
}
EOF
  chown "$SERVER_USER":"$SERVER_USER" "$APP_DIR/wifi.json"
fi

# ----------------------------------------------------- kiosk unit
LOG "Installing kiosk unit for $KIOSK_USER"
HOME_DIR="$(getent passwd "$KIOSK_USER" | cut -d: -f6)"
[[ -n "$HOME_DIR" && -d "$HOME_DIR" ]] || die "Cannot determine HOME for $KIOSK_USER"
KIOSK_HOME="$HOME_DIR/.config/systemd/user"

mkdir -p "$KIOSK_HOME"

# Dedicated kiosk profile: no session restore, so a crash or a killed browser
# can never reopen tabs from a previous run — only the display URL shows.
PROFILE_DIR="$HOME_DIR/snap/firefox/common/photo-frame-profile"
mkdir -p "$PROFILE_DIR"
chown -R "$KIOSK_USER":"$KIOSK_USER" "$PROFILE_DIR" 2>/dev/null || true
cat > "$PROFILE_DIR/user.js" << 'PREFS'
// Photo frame kiosk profile — session restore stays off, always.
user_pref("browser.startup.page", 1);                      // blank start (URL arg still opens the kiosk)
user_pref("browser.sessionstore.enabled", false);          // never write a session file
user_pref("browser.sessionstore.resume_from_crash", false); // nothing to resume after a crash
PREFS
# Field failure on Frame-ABCDEF: snapd couldn't create its sibling data dirs
# because parent snap dirs were root-owned; a leaf-only chown didn't help.
chown -R "$KIOSK_USER":"$KIOSK_USER" "$HOME_DIR/snap" 2>/dev/null || true

cat > "$KIOSK_HOME/photo-frame-kiosk.service" << UNIT
[Unit]
Description=Photo Frame - Firefox kiosk ($KIOSK_URL)
After=graphical-session.target
Requires=graphical-session.target

[Service]
Type=simple
ExecStartPre=/bin/sh -c "xset s off 2>/dev/null; xset s 0 0 0 2>/dev/null; xset -dpms 2>/dev/null; true"
# Import the root CA into Firefox's own profile cert DB (snap Firefox ignores
# the system trust store). Idempotent; never blocks the kiosk from starting.
ExecStartPre=-/bin/bash "$APP_DIR/ensure-firefox-trust.sh"
ExecStart=/usr/bin/snap run firefox --no-remote --kiosk --profile="$PROFILE_DIR" $KIOSK_URL
Restart=always
RestartSec=5

[Install]
WantedBy=graphical-session.target
UNIT

chown -R "$KIOSK_USER":"$KIOSK_USER" "$HOME_DIR/.config"

# Enable through the graphical session target (needs no running manager).
WANTS_DIR="$KIOSK_HOME/graphical-session.target.wants"
mkdir -p "$WANTS_DIR"
ln -sfn "$KIOSK_HOME/photo-frame-kiosk.service" "$WANTS_DIR/photo-frame-kiosk.service"
chown -R "$KIOSK_USER":"$KIOSK_USER" "$KIOSK_HOME"

# Start the kiosk now if a graphical session for KIOSK_USER is already active.
if su - "$KIOSK_USER" -c "systemctl --user is-active graphical-session.target" >/dev/null 2>&1; then
  if su - "$KIOSK_USER" -c "systemctl --user start photo-frame-kiosk.service" 2>/dev/null; then
    LOG "Kiosk service started"
  else
    WARN "Kiosk could not be started now; it will start with the next graphical session."
  fi
else
  LOG "No active graphical session for $KIOSK_USER; the kiosk will start when it logs in."
fi

# ----------------------------------------------------- keep screen on
LOG "Keeping the screen always on and never locking it"

# logind: never act on idle (no blanking/sleep/shutdown after idle). The
# drop-in takes effect on the next boot; restarting systemd-logind would
# drop active sessions, so it is left to the operator.
mkdir -p /etc/systemd/logind.conf.d
cat > /etc/systemd/logind.conf.d/photo-frame.conf << 'EOF'
[Login]
IdleAction=ignore
# HandleLidSwitch*: this is a 2-in-1 (Yoga) — closing the lid must never
# suspend. logind handles hinge events itself, independently of libinput,
# so these apply even after the input lockout below ignores every device.
# Power-key shutdown behaviour is untouched.
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF

# GNOME desktop settings: never idle-lock and never suspend. These are
# per-user dconf values that survive reboots, but they only stick if a
# graphical session is running when we set them; without one we log a hint
# (they take effect at the next login anyway, or can be re-applied manually).
# NB: org.gnome.settings-daemon.plugins.power no longer HAS sleep-timeout-ac /
# sleep-inactive-*-timeout on current GNOME — sleep-inactive-*-type 'nothing'
# is the authoritative switch; timeouts are belt-and-braces on older versions.
GNOME_KEEP_AWAKE_KEYS=(
  # Session idle: 0 = never turn idle into a lock-screen event.
  "org.gnome.desktop.session idle-delay 0"
  # Screensaver / lock screen off in every way we can reach.
  "org.gnome.desktop.screensaver lock-enabled false"
  "org.gnome.desktop.screensaver idle-activation-enabled false"
  "org.gnome.desktop.screensaver ubuntu-lock-on-suspend false"
  # Power: never suspend on AC or battery; timeout 0 where the key still exists.
  "org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type nothing"
  "org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type nothing"
  "org.gnome.settings-daemon.plugins.power sleep-inactive-ac-timeout 0"
  "org.gnome.settings-daemon.plugins.power sleep-inactive-battery-timeout 0"
)
for kv in "${GNOME_KEEP_AWAKE_KEYS[@]}"; do
  su - "$KIOSK_USER" -c "gsettings set $kv" >/dev/null 2>&1 \
    && LOG "set: $kv" \
    || WARN "could not set '$kv' now (no active session); it applies at next login or run manually: gsettings set $kv"
done

su - "$KIOSK_USER" -c 'gsettings set org.gnome.desktop.a11y.applications screen-keyboard-enabled false' >/dev/null 2>&1 \
  && LOG "GNOME on-screen keyboard disabled for $KIOSK_USER" \
  || WARN "Could not disable on-screen keyboard now (no active session)"

# The GNOME power plugin also reacts to lid close (this Yoga is a 2-in-1);
# keep it from ever suspending on closing the lid. Best-effort: silently no-op
# on builds where these keys do not exist — logind's HandleLidSwitch*=ignore
# above covers that case regardless.
su - "$KIOSK_USER" -c '
  gsettings set org.gnome.settings-daemon.plugins.power lid-close-ac-action nothing 2>/dev/null || true
  gsettings set org.gnome.settings-daemon.plugins.power lid-close-battery-action nothing 2>/dev/null || true
' >/dev/null 2>&1 && LOG "GNOME lid-close actions set to 'nothing' (never suspend on close)" \
  || WARN "Could not set GNOME lid-close actions now (no active session); logind ignore covers it"

# Kiosk unit also runs xset -s 0/-dpms keep-awake (see ExecStartPre above).

# ----------------------------------------------------- kiosk input lockout
if [[ "$BETA_MODE" -eq 1 ]]; then
  LOG "--beta: skipping input lockout — keyboard, trackpad and touchscreen stay enabled"
elif [[ "$DISABLE_INPUTS" -eq 1 ]]; then
  LOG "--disable-inputs: libinput lockout replaced by the device-node lock below (external USB/Bluetooth stays working)"
else
LOG "Disabling keyboard, trackpad and touchscreen input (kiosk mode)"

# The frame only ever shows the slideshow; it is administered remotely (config
# UI from a phone/laptop over Wi-Fi, SSH for maintenance). LIBINPUT_IGNORE_DEVICE
# is a udev property that libinput honours: once set on a device, libinput —
# the layer mutter/GNOME reads every pointer, touch and typing device through,
# on BOTH X11 and Wayland sessions — ignores it. One rule covers the built-in
# keyboard and trackpad, any touchscreen (pen/finger), external mice and
# keyboards, plus stray function buttons; nothing local can pop a context menu
# or interrupt the display.
cat > /etc/udev/rules.d/90-photo-frame-kiosk-input.rules << 'EOF'
# Photo Frame kiosk: ignore every local input device so no keystroke, touch or
# button press can interfere with the slideshow. The frame is administered
# remotely (config UI over Wi-Fi, SSH). To undo: delete this file, then run
#   udevadm control --reload-rules && udevadm trigger
# (devices already open by the session stay live until reboot regardless).
ACTION=="add|change", SUBSYSTEM=="input", ENV{ID_INPUT}=="1", ENV{LIBINPUT_IGNORE_DEVICE}="1"
EOF

udevadm control --reload-rules 2>/dev/null || true
# Re-apply the rule to devices already present; mutter keeps whatever handles
# it opened at session start, so full effect needs a reboot (or a new graphical session).
udevadm trigger --subsystem-match=input 2>/dev/null || true
WARN "Input lockout active for newly connected devices; already-open ones stay live until next reboot"
fi

# ----------------------------------------------------- built-in input lock (--disable-inputs)
# Stronger, reboot-proof alternative to the libinput rule above: locks the
# built-in input device nodes at the permission layer (chmod 600), so a
# desktop session can never open them — not even after a session restart.
# External USB/Bluetooth input and audio jacks are deliberately left working.
if [[ "$DISABLE_INPUTS" -eq 1 ]]; then
  LOG "Installing built-in input lock from $SRC_DIR/input-lock/"
  install -m 755 "$SRC_DIR/input-lock/photo-frame-input-lock.sh" /usr/local/bin/photo-frame-input-lock.sh
  install -m 644 "$SRC_DIR/input-lock/photo-frame-input-lock.service" /etc/systemd/system/photo-frame-input-lock.service
  install -m 644 "$SRC_DIR/input-lock/72-photo-frame-input-lock.rules" /etc/udev/rules.d/72-photo-frame-input-lock.rules
  systemctl daemon-reload
  systemctl enable photo-frame-input-lock.service >/dev/null 2>&1 \
    && LOG "photo-frame-input-lock.service enabled — locks built-ins at every boot before graphical.target" \
    || WARN "could not enable photo-frame-input-lock.service — run it manually if needed"
  udevadm control --reload-rules 2>/dev/null || true
  # Lock any built-in nodes that exist right now; the boot service re-locks
  # them every time, and the udev rule covers late add/change events.
  /usr/local/bin/photo-frame-input-lock.sh
  LOG "Built-ins locked at device-node level; external USB/Bluetooth input still works"
fi

# ----------------------------------------------------- samba share
# Only runs under --beta (item 8 in the header): installs Samba if the machine
# doesn't have it yet, then configures the /photos share. A normal install never
# touches SMB — any existing share is left exactly as it was.
if [[ "$BETA_MODE" -eq 1 ]] \
   && ! { command -v smbd >/dev/null 2>&1 \
           || dpkg-query -W -f='${Status}' samba 2>/dev/null | grep -q '^install ok installed'; }; then
  LOG "--beta: Samba not installed — attempting to install it"
  apt-get install -y samba >/dev/null 2>&1 \
    || WARN "apt-get could not install samba — the share may not work"
fi

if [[ "$BETA_MODE" -eq 1 ]] \
   && { command -v smbd >/dev/null 2>&1 \
         || dpkg-query -W -f='${Status}' samba 2>/dev/null | grep -q '^install ok installed'; }; then
  LOG "Configuring Samba share '$SMB_SHARE' → $APP_DIR/photos"

  # Remove any existing block for this share name, then append a clean one.
  TMP_CONF="$(mktemp)"
  awk -v share="$SMB_SHARE" '
    /^[[:space:]]*\[/ { in_block = (tolower($1) == "[" tolower(share) "]") }
    !in_block { print }
  ' /etc/samba/smb.conf > "$TMP_CONF"
  cp "$TMP_CONF" /etc/samba/smb.conf
  rm -f "$TMP_CONF"

  cat >> /etc/samba/smb.conf << EOF
[$SMB_SHARE]
   path = $APP_DIR/photos
   available = yes
   browsable = yes
   writable = yes
   valid users = $SMB_USER
   force user = $SMB_USER
   force create mode = 0644
   force directory mode = 0755
EOF

  if testparm -s >/dev/null 2>&1; then
    LOG "smb.conf validated"
  else
    WARN "Samba configuration check failed (testparm) — the share may not work"
  fi

  # Samba share password: ChangeMe unless preset in the environment. The marker
  # file below lets the server (and thus the config UI) flag a still-default
  # password and force its replacement through POST /api/smb/password.
  if [[ "$SMB_PASSWORD" == "ChangeMe" ]]; then
    WARN "Samba share password left at default 'ChangeMe' — replace it in the config UI"
    touch "$APP_DIR/.smb-password-default"
    chown "$SERVER_USER":"$SERVER_USER" "$APP_DIR/.smb-password-default"
  else
    rm -f "$APP_DIR/.smb-password-default" 2>/dev/null || true
  fi

  # Set the Samba password (add if the user does not exist yet)
  if pdbedit -L 2>/dev/null | awk '{print $1}' | grep -qx "$SMB_USER"; then
    LOG "Setting Samba password for existing user $SMB_USER"
    printf '%s\n%s\n' "$SMB_PASSWORD" "$SMB_PASSWORD" | smbpasswd "$SMB_USER" >/dev/null 2>&1 \
      && LOG "Samba password updated for $SMB_USER" \
      || WARN "Could not set Samba password for $SMB_USER (try: sudo smbpasswd $SMB_USER)"
  else
    LOG "Creating Samba user $SMB_USER"
    printf '%s\n%s\n' "$SMB_PASSWORD" "$SMB_PASSWORD" | smbpasswd -a "$SMB_USER" >/dev/null 2>&1 \
      && LOG "Samba user $SMB_USER created" \
      || WARN "Could not create Samba user $SMB_USER (try: sudo smbpasswd -a $SMB_USER)"
  fi

  # Open the firewall for Samba if ufw is active, and make sure smbd is running.
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    (ufw allow smb 2>/dev/null || ufw allow samba 2>/dev/null || true) && LOG "ufw: allow smb added"
  fi

  systemctl enable --now smbd.service 2>/dev/null \
    || { systemctl enable smbd && systemctl restart smbd; } \
    || WARN "Could not start smbd — the Samba share may not be served"
elif [[ "$BETA_MODE" -eq 1 ]]; then
  WARN "Could not install samba — skipping '$SMB_SHARE' share setup"
else
  LOG "Skipping Samba share setup (only done with --beta)"
fi

# ----------------------------------------------------- done
cat << EOF

$(printf '\033[1;32m')Photo Frame installed.$(printf '\033[0m')
  App files : $APP_DIR
  Data      : photos/, settings.json, current.json, displays.json and albums.json were preserved
  Server    : photo-frame.service (user: $SERVER_USER, port: $PORT)
  Kiosk     : photo-frame-kiosk.service (user: $KIOSK_USER, URL: $KIOSK_URL, session restore off)
  Screens   : screen always on (xset keep-awake + logind IdleAction=ignore)
  Samba     : share "$SMB_SHARE" → $APP_DIR/photos (user: $SMB_USER)
              (password set during install; to change: sudo smbpasswd $SMB_USER)

Useful commands (as $KIOSK_USER):
  journalctl --user -u photo-frame-kiosk.service -f
  systemctl --user status photo-frame-kiosk.service

The config server log:
  journalctl --unit photo-frame.service -f

Notes:
  - The kiosk requires $KIOSK_USER to have a graphical session (auto-login or
    a GUI login) — otherwise it starts on that login.
  - Samba share "$SMB_SHARE" exposes $APP_DIR/photos. Its password was set during
    install; to change it later: sudo smbpasswd $SMB_USER
  - The screen is kept on by the kiosk unit (xset) and a logind drop-in
    (/etc/systemd/logind.conf.d/photo-frame.conf). The logind drop-in takes
    effect on the next boot, or after systemd-logind is restarted (which may
    drop active sessions).
  - The GNOME power idle / screen-blanking / on-screen-keyboard settings only
    apply when $KIOSK_USER has a desktop session.
  - Firefox is the built-in browser Ubuntu provides (snap). If snapd is still
    finishing its initial setup, log in and verify.
  - photo-frame-display.service (Xorg/feh) is now removed; no feh/Xorg display
    will run on the frame.
EOF

# ----------------------------------------------------- tailscale (LAST step)
# Installs the package + enables tailscaled at boot only. No `tailscale up` here:
# a login approval can wait indefinitely, and signing in is on-demand from the
# Settings UI (/api/tailscale/login), which can also install Tailscale itself.
# Idempotent: on a machine that already has Tailscale this just refreshes state.

if [[ "$TAILSCALE_MODE" -eq 1 ]]; then
  if ! command -v tailscale >/dev/null 2>&1; then
    LOG "Installing Tailscale (--tailscale)…"
    # Official installer handles repo + package for the current Ubuntu; fall back
    # to the distro's own package if it can't (no network policy changes beyond that).
    if ! curl -fsSL https://tailscale.com/install.sh | sh >/dev/null 2>&1; then
      apt-get install -y tailscale || die "could not install Tailscale"
    fi
    command -v tailscale >/dev/null 2>&1 || die "Tailscale still not available after install"
    LOG "Tailscale installed ($(tailscale version 2>/dev/null | head -1))"
  else
    LOG "Tailscale already installed — skipping package step"
  fi

  # Daemon up at boot; `tailscale up` itself belongs to the Settings UI login flow.
  systemctl enable tailscaled >/dev/null 2>&1 || WARN "could not 'systemctl enable tailscaled' — run it manually"
  systemctl start tailscaled >/dev/null 2>&1 || true

  # Let Tailscale through an active firewall (UDP 41641 is its default port).
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 41641/udp >/dev/null 2>&1 || true
    LOG "ufw: Tailscale (41641/udp) allowed"
  fi
fi
