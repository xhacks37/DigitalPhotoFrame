#!/bin/bash
# Boot-test the provisioning ISO. Headless QEMU/KVM if available (captures the
# serial log and reports what Subiquity actually did); otherwise prints
# VirtualBox guidance - a GUI VM is the definitive observation, since the
# desktop installer's frontend is graphical.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ISO="${1:-$HERE/build/photo-frame-provision-26.04.1-amd64.iso}"
[ -f "$ISO" ] || { echo "ISO not found: $ISO (run build.sh first)"; exit 1; }
LOG="$HERE/vmtest-serial.log"

scan_log() {
  [ -s "$LOG" ] || return 0
  if grep -q 'Continue with autoinstall' "$LOG"; then
    echo "!! SAFEGUARD PROMPT seen - the ISO-root autoinstall.yaml was NOT accepted silently."
    echo "   build.sh should have appended 'autoinstall' to the kernel cmdline; check that."
    return 1
  fi
  if grep -qiE 'subiquity|curtin|installation complete' "$LOG"; then
    echo "== Subiquity activity found in serial log =="
    grep -iE 'autoinstall|continue with|complete|error|warn' "$LOG" | tail -25
    return 0
  fi
  echo "No installer text on serial (expected for the desktop frontend's graphical UI)."
  echo "Run it in a GUI VM instead and watch: install should start with NO questions."
  return 0
}

if command -v qemu-system-x86_64 >/dev/null 2>&1; then
  rm -f "$LOG"
  # QEMU 10.x dropped -no-acpi. On this WSL build, -cpu host ALSO needs an
  # explicit -accel kvm (auto-detection silently fails and errors out); if KVM
  # is unusable at all, fall back to software emulation (slow but bootable).
  if [ -w /dev/kvm ]; then
    CPUOPT=(-accel kvm -cpu host)
  else
    CPUOPT=(-cpu qemu64)
  fi
  timeout 1800 qemu-system-x86_64 -cdrom "$ISO" -boot d -m 4096 "${CPUOPT[@]}" \
    -nographic -serial "file:$LOG" -display none || true
  scan_log; exit 0
fi

echo "QEMU not installed. Easiest: VirtualBox GUI VM -"
echo "  create 1 VM, 4 GB RAM, attach this ISO as the boot DVD (IDE/SATA),"
echo "  then watch from the first byte: NO questions should appear at any point;"
echo "  install finishes unattended (~15 min). Prompt 'Continue with autoinstall?' = FAIL."