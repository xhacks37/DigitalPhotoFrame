# PhotoFrame provisioning ISO

A stock Ubuntu Desktop 26.04.1 ISO, appended with an unattended-install config
and first-boot provisioning, so a frame can be built from scratch with no clicks:

```
boot from this USB -> autoinstall (no questions) -> hostname Frame-XXXXXX
   -> installer runs automatically once any network is up
      (no WiFi yet? the frame broadcasts its own OPEN fallback hotspot - connect
       a phone/laptop to it, configure WiFi in the Settings UI)
   -> install-photo-frame.sh --beta --tailscale runs on network-online, and
      retries every minute until installed (WiFi can even be set AFTER first
      boot via the rescue-hotspot panel - password defaults to `ChangeMe`)
   -> scan the Tailscale login QR from the Settings UI to join the tailnet
```

## Layout
| file | role |
|---|---|
| `autoinstall.yaml` | appended to ISO root; Subiquity reads it there. Pins source `ubuntu-desktop` (the ISO defaults to `ubuntu-desktop-minimal`!), user `dpf`/`ChangeMe`, plain ext4 (`direct` layout), no interactive screens. |
| `user-data` | cloud-config fallback: if the USB is still in at first boot, this re-runs provisioning from the media itself (marker-guarded). |
| `payload/pf-provision.sh` | copied onto the installed system; sets hostname, GDM autologin for `dpf` via `/etc/gdm3/custom.conf`, and enables a `network-online`-triggered installer unit. |
| `build.sh` | downloads stock ISO (sha256-checked), patches its `grub.cfg` to carry `autoinstall` on the kernel cmdline, appends the files above as a second data session. Run under Linux/WSL. |
| `vmtest.sh` | boot-test: headless QEMU with serial-log capture + verdict scan, or VirtualBox guidance. |

## Build & write
```sh
bash iso/build.sh        # ~3 GB download if iso/cache is empty; needs xorriso (WSL fine)
dd of=/dev/sdX bs=4M status=progress oflag=sync   # or write with Rufus/balenaEtcher
```

The grub.cfg patch only edits a config file inside the ISO - never a signed EFI
binary - so Secure Boot is unaffected.

## Verify on a VM first (gate before factory use)
`bash iso/vmtest.sh` — boot it and confirm: no installer questions, hostname became
`Frame-XXXXXX`, user `dpf` exists, and after giving the VM any network (bridged NAT
is enough) the install unit fires.

## Known open items
1. **Desktop frontend acceptance of ISO-root autoinstall**: build.sh now bypasses
   the safeguard prompt via kernel cmdline (`autoinstall`), but whether 26.04
   Desktop's installer consumes it is only confirmable by a VM/boot test
   (`iso/vmtest.sh`, or watch any GUI VM). Worst case: click through manually, keep
   the USB in until first boot - `user-data` still covers provisioning.
2. **Hostname** can't be MAC-derived inside the YAML (one disk fits all frames), so it
   is set at first boot by provisioning — before any login happens.
3. **GDM autologin + welcome suppression**: now targets `/etc/gdm3/custom.conf`
   (daemon.conf is legacy) and kills the welcome wizard via marker files plus a
   user-service mask - confirm on a frame.

## Manual escape hatches
- Autoinstall ignored by this ISO build? Click through the installer manually; keep the
  USB in until first boot and provisioning still runs via `user-data`.
- Re-run provisioning by hand: `sudo bash /usr/local/sbin/pf-provision.sh` (idempotent),
  or just run `install-photo-frame.sh --tailscale` on the frame.