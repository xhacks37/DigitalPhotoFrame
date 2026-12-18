#!/bin/bash
# DPF photo-frame kiosk display launcher. Re-opens the slideshow browser after
# a session restart or reboot (via the GNOME autostart desktop entry). Resolves
# the current firefox snap revision so it survives snap updates; falls back to
# the /snap/bin wrapper if the versioned path is gone.
PROFILE="$HOME/snap/firefox/common/photo-frame-profile"
URL="http://127.0.0.1:3737/display?d=1"
FX="$(readlink -f /snap/firefox/current 2>/dev/null)"
if [ -n "$FX" ] && [ -x "$FX/usr/lib/firefox/firefox" ]; then
  exec "$FX/usr/lib/firefox/firefox" --no-remote --kiosk --profile="$PROFILE" "$URL"
fi
exec /snap/bin/firefox --no-remote --kiosk --profile="$PROFILE" "$URL"
