#!/bin/bash
# Build the PhotoFrame provisioning ISO from stock Ubuntu Desktop 26.04.1.
# Run under Linux or WSL (needs xorriso). Output: iso/build/...-amd64.iso
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CACHE="$HERE/cache"
STOCK="${1:-$CACHE/ubuntu-26.04.1-desktop-amd64.iso}"
OUT="$HERE/build/photo-frame-provision-26.04.1-amd64.iso"

if [ ! -f "$STOCK" ]; then echo "stock ISO not found: $STOCK"; exit 1; fi
sha=$(sha256sum "$STOCK" | cut -d' ' -f1)
if [ -f "$CACHE/SHA256SUMS.txt" ] && grep -q "$sha" "$CACHE/SHA256SUMS.txt"; then
  echo "sha256 OK ($sha)"
else
  echo "WARN: sha256 not verified (expected 601e30fb... for 26.04.1 desktop-amd64)"
fi
command -v xorriso >/dev/null || { echo "xorriso required: apt-get install xorriso"; exit 1; }

mkdir -p "$(dirname "$OUT")"; rm -f "$OUT"
# Stage our files, then -add the stage dir from INSIDE it so contents map to ISO
# root (autoinstall.yaml, user-data at /, provision/pf-provision.sh at /provision/).
# Multi-session grow keeps the original El Torito/EFI boot catalog intact.
STAGE="$HERE/build/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE/provision"
cp "$HERE/autoinstall.yaml"        "$STAGE/autoinstall.yaml"
cp "$HERE/user-data"               "$STAGE/user-data"
cp "$HERE/payload/pf-provision.sh" "$STAGE/provision/pf-provision.sh"
# Force LF line endings into the ISO regardless of the checkout's state:
# CRLF scripts can't execute on Linux (shebang gets a trailing CR) and CRLF
# breaks Subiquity's late-commands sh parsing. Guard proves it afterward.
sed -i 's/\r$//' "$STAGE/autoinstall.yaml" "$STAGE/user-data" "$STAGE/provision/pf-provision.sh"
for f in "$STAGE/autoinstall.yaml" "$STAGE/user-data" "$STAGE/provision/pf-provision.sh"; do
  if grep -q $'\r' "$f"; then echo "FAIL: CR contamination in $f"; exit 1; fi
done

# `-boot_image any replay` carries the stock El Torito/EFI boot catalog into
# the new image (without it VirtualBox can't boot); `-add .` from inside the
# stage dir maps its contents to ISO root.
cd "$STAGE"
xorriso -indev "$STOCK" -outdev "$OUT" -boot_image any replay -add . 2>&1 | tail -3
cd "$HERE"
rm -rf "$STAGE"
ls -lh "$OUT"
xorriso -indev "$OUT" -ls 2>/dev/null | grep -qiE "boot.catalog" || { echo "FAIL: boot catalog lost"; exit 1; }
xorriso -indev "$OUT" -ls 2>/dev/null | grep -qiE "autoinstall|user-data|provision" \
  && echo "OK: boot catalog + provisioning files present" || { echo "FAIL: files not in ISO"; exit 1; }
