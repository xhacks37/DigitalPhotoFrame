#!/bin/bash
# PhotoFrame kiosk launcher — bypasses `snap run`, which fails to map X windows
# in this Wayland/Xwayland session (verified 2026-12-09: snap-run launches leave
# Firefox running with no window; the direct binary maps reliably).
REV=$(snap info firefox 2>/dev/null | awk '/^revision:/ {print $2}')
BIN="/snap/firefox/${REV:-8763}/usr/lib/firefox/firefox"
if [ ! -x "$BIN" ]; then BIN=/snap/firefox/8763/usr/lib/firefox/firefox; fi
export GDK_BACKEND=x11
exec "$BIN" --no-remote --no-sandbox --kiosk --profile=/home/dpf/snap/firefox/common/photo-frame-profile "http://127.0.0.1:3737/display?d=1"
