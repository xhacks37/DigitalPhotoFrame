#!/bin/bash
# ============================================================================
# photo-frame-input-lock.sh — lock built-in input device nodes at boot.
#
# What it does: chmod 600 (root-only) every /dev/input/event* node EXCEPT
# audio jacks (sysfs path contains /sound/) and external USB devices
# (path contains /usb/). Because Linux checks permissions at open(), a
# desktop session (mutter/gdm/kiosk) can never get a handle on the built-in
# touch, trackpad or keyboard — not even after a session restart. The frame
# is administered remotely through the config UI and SSH; external USB /
# Bluetooth mice and keyboards still work when plugged in.
#
# Runs at boot from photo-frame-input-lock.service (Before=graphical.target).
# A companion udev rule (72-photo-frame-input-lock.rules) re-locks nodes that
# udevd may re-permission after the service has run.
#
# Undo: sudo systemctl disable --now photo-frame-input-lock.service &&
#       sudo rm /etc/systemd/system/photo-frame-input-lock.service \
#               /usr/local/bin/photo-frame-input-lock.sh \
#               /etc/udev/rules.d/72-photo-frame-input-lock.rules
# ============================================================================
for node in /dev/input/event*; do
    [ -e "$node" ] || continue
    syspath=$(readlink -f "/sys/class/input/$(basename "$node")/device" 2>/dev/null)
    case "$syspath" in
        */sound/* | */usb/*) continue ;;
    esac
    chmod 600 "$node" 2>/dev/null || true
    # A leftover named-user ACL trumps the mode bits — strip every ACL entry
    # so nothing (an earlier unlock, or logind at login) can reopen via it.
    setfacl -b "$node" 2>/dev/null || true
done