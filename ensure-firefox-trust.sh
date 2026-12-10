#!/usr/bin/env bash
# ensure-firefox-trust.sh — import the photo-frame root CA into the Firefox
# profile that the kiosk service uses, so the display never shows a certificate
# warning. Snap's Firefox keeps its own NSS database inside the profile
# (cert9.db) and does not consult /usr/local/share/ca-certificates, so the
# system-store import alone is not enough for it.
#
# Idempotent: skips the import when the nickname is already in that DB, and
# never fails hard (a missing certutil or profile just logs a warning).
set -u

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
CA="$APP_DIR/certs/ca.crt"

[[ -f "$CA" ]] || exit 0            # no root CA yet; server will generate it on next start
command -v certutil >/dev/null 2>&1 || { echo "ensure-firefox-trust: certutil (libnss3-tools) not found — skipping"; exit 0; }

# Locate the kiosk's Firefox profile from its user unit, with fallbacks.
PROFILE=""
if command -v systemctl >/dev/null 2>&1 && [[ -n "${XDG_RUNTIME_DIR:-}" ]]; then
  PROFILE="$(systemctl --user show-unit photo-frame-kiosk.service --property=ExecStart --value 2>/dev/null \
    | grep -oE '(--profile|-profile)[= ]\S+' | head -1 | sed 's/^[^=]*[=]//; s/^-profile //')"
fi
[[ -n "$PROFILE" && ! -d "$PROFILE" ]] || PROFILE=""
if [[ -z "$PROFILE" ]]; then
  for cand in "$HOME/snap/firefox/common/photo-frame-profile" "$HOME/.config/photo-frame/kiosk-profile"; do
    [[ -d "$cand" ]] && { PROFILE="$cand"; break; }
  done
fi
[[ -n "$PROFILE" ]] || exit 0

# Import only if the nickname is not already trusted in that profile.
if certutil -L -d "$PROFILE" 2>/dev/null | awk 'NR > 1 { print $1 }' | grep -qxF "Photo Frame CA"; then
  exit 0
fi

if certutil -A -d "$PROFILE" -n "Photo Frame CA" -t "CT,," "$CA" >/dev/null 2>&1; then
  echo "ensure-firefox-trust: imported root CA into $PROFILE"
else
  echo "ensure-firefox-trust: import failed (kiosk will show a cert warning until fixed)" >&2
fi
exit 0