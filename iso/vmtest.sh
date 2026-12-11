#!/bin/bash
# Boot-test the provisioning ISO headlessly (QEMU/KVM), or use VirtualBox/Hyper-V.
ISO="${1:-$(cd "$(dirname "$0")" && pwd)/build/photo-frame-provision-26.04.1-amd64.iso}"
[ -f "$ISO" ] || { echo "ISO not found: $ISO (run build.sh first)"; exit 1; }
if command -v qemu-system-x86_64 >/dev/null; then
  exec qemu-system-x86_64 -cdrom "$ISO" -boot d -m 4096 -cpu host \
    -nographic -serial stdio -display none -no-acpi
fi
echo "QEMU not installed. Easier: VirtualBox - 1 VM, 4 GB RAM, attach ISO as IDE controller."
