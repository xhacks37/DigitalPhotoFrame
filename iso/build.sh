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
rm -rf "$STAGE"; mkdir -p "$STAGE/provision" "$STAGE/boot/grub"
cp "$HERE/autoinstall.yaml"        "$STAGE/autoinstall.yaml"
cp "$HERE/user-data"               "$STAGE/user-data"
cp "$HERE/payload/pf-provision.sh" "$STAGE/provision/pf-provision.sh"
# App source bundle: staged verbatim (binary - never sed it) so first-boot can
# install the app OFFLINE from the ISO itself, with GitHub only as fallback.
[ -f "$HERE/payload/digitalphotoframe-src.zip" ] || { echo "FAIL: payload/digitalphotoframe-src.zip missing (git archive HEAD --format=zip -o iso/payload/digitalphotoframe-src.zip)"; exit 1; }
cp "$HERE/payload/digitalphotoframe-src.zip" "$STAGE/provision/digitalphotoframe-src.zip"
# Force LF line endings into the ISO regardless of the checkout's state:
# CRLF scripts can't execute on Linux (shebang gets a trailing CR) and CRLF
# breaks Subiquity's late-commands sh parsing. Guard proves it afterward.
sed -i 's/\r$//' "$STAGE/autoinstall.yaml" "$STAGE/user-data" "$STAGE/provision/pf-provision.sh"
for f in "$STAGE/autoinstall.yaml" "$STAGE/user-data" "$STAGE/provision/pf-provision.sh"; do
  if grep -q $'\r' "$f"; then echo "FAIL: CR contamination in $f"; exit 1; fi
done

# Bypass the "Continue with autoinstall?" safeguard prompt. Subiquity shows it
# before touching any disk whenever it finds autoinstall.yaml on the medium;
# Canonical's only documented bypass is the bare word `autoinstall` on the kernel
# command line (doc/explanation/zero-touch-autoinstall.rst). grub.cfg is a plain
# ISO9660 file - not a signed EFI binary - so editing it does not affect Secure
# Boot. Append the word to every menu entry's linux line, stage the patched copy
# so the final -add replaces /boot/grub/grub.cfg in the new image.
GRUB_TMP="$HERE/build/.grub-extract"
rm -rf "$GRUB_TMP"; mkdir -p "$GRUB_TMP"
xorriso -osirrox on -indev "$STOCK" -extract /boot/grub/grub.cfg "$GRUB_TMP/grub.cfg" >/dev/null 2>&1
[ -s "$GRUB_TMP/grub.cfg" ] || { echo "FAIL: could not extract /boot/grub/grub.cfg"; exit 1; }
sed -i '/^[[:space:]]*linux[[:space:]]\{1,\}/ { /autoinstall/! s/$/ autoinstall/; }' "$GRUB_TMP/grub.cfg"
grep -q ' autoinstall' "$GRUB_TMP/grub.cfg" || { echo "FAIL: grub patch produced no change"; exit 1; }
cp "$GRUB_TMP/grub.cfg" "$STAGE/boot/grub/grub.cfg"
rm -rf "$GRUB_TMP"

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
# Self-verify the patched kernel line made it into the image (replaces any doubt
# about how xorriso resolves /boot/grub/grub.cfg collisions between stock and stage).
VERIFY="$HERE/build/.grub-verify"
rm -f "$VERIFY"
xorriso -osirrox on -indev "$OUT" -extract /boot/grub/grub.cfg "$VERIFY" >/dev/null 2>&1 \
  || { echo "FAIL: grub.cfg missing from ISO"; exit 1; }
grep -q ' autoinstall' "$VERIFY" && echo "OK: kernel cmdline carries 'autoinstall'" \
  || { echo "FAIL: autoinstall arg not in grub.cfg"; rm -f "$VERIFY"; exit 1; }
rm -f "$VERIFY"