#!/bin/bash
# Build the PhotoFrame provisioning ISO from stock Ubuntu Desktop 26.04.1.
# Run under Linux or WSL (needs xorriso). Output: iso/build/...-amd64.iso
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CACHE="$HERE/cache"
STOCK="$CACHE/ubuntu-26.04.1-desktop-amd64.iso"
OUT="$HERE/build/photo-frame-provision-26.04.1-amd64.iso"
URL="https://releases.ubuntu.com/26.04/ubuntu-26.04.1-desktop-amd64.iso"

if [ ! -f "$STOCK" ]; then
  echo "downloading stock ISO (~3 GB)..."
  curl -sL --fail --retry 3 "$URL" -o "$STOCK.part" && mv "$STOCK.part" "$STOCK"
fi
sha=$(sha256sum "$STOCK" | cut -d' ' -f1)
if [ -f "$CACHE/SHA256SUMS.txt" ] && grep -q "$sha" "$CACHE/SHA256SUMS.txt"; then
  echo "sha256 OK ($sha)"
else
  echo "WARN: sha256 not verified (put releases.ubuntu.com/26.04/SHA256SUMS in iso/cache/)"
fi
command -v xorriso >/dev/null || { echo "xorriso required: apt-get install xorriso"; exit 1; }

mkdir -p "$(dirname "$OUT")"; rm -f "$OUT"
# Append our files to the stock ISO as a second data session (multi-session
# ISOs keep the original boot catalog, so El Torito/EFI boot survives).
xorriso -in_dev "$STOCK" -out_dev "$OUT" \
  -append "autoinstall.yaml=$HERE/autoinstall.yaml" \
  -append "user-data=$HERE/user-data" \
  -append "provision/pf-provision.sh=$HERE/payload/pf-provision.sh" \
  -reporting /dev/null
ls -lh "$OUT"
xorriso -in_dev "$OUT" -list >/dev/null && echo "iso9660 tree OK" || echo "WARN: could not list ISO"
