#!/bin/sh
# Install the on-device files of the port on the tablet and apply the settings
# that live outside them (account, display manager, dconf). Run it as root on
# the tablet, from this directory:
#
#   cd /path/to/build && ./deploy-rootfs.sh
#
# It is safe to run again: files are copied over, the user is only created
# when missing, and the dconf database is recompiled.
set -eu
ROOT=$(cd "$(dirname "$0")" && pwd)

# Account for SDDM autologin and the XFCE/labwc Wayland session (see docs/SESSION.md).
if ! id xun >/dev/null 2>&1; then
	adduser -D -u 1000 -s /bin/bash xun
	echo 'xun:xun' | chpasswd
	for g in wheel audio video input netdev plugdev; do
		addgroup xun "$g" 2>/dev/null || true
	done
fi

# Allow local SDDM login and KDE lock-screen unlock without a password.
# Keep xun's actual password unchanged for SSH and recovery access.
addgroup -S nopasswdlogin 2>/dev/null || true
addgroup xun nopasswdlogin 2>/dev/null || true

# XFCE/labwc uses SDDM (started from local.d/50-xfce.start). Drop leftover DMs.
rc-update del greetd default 2>/dev/null || true
rc-update del gdm default 2>/dev/null || true

cp -a "$ROOT/device/." /
cp -a "$ROOT/ucm2/." /usr/share/alsa/ucm2/ 2>/dev/null || true
chmod +x /etc/local.d/*.start /home/xun/.config/labwc/autostart 2>/dev/null || true
# Remove stale desktop startup hooks from earlier GNOME/Plasma images.
rm -f /etc/local.d/50-gnome.start /etc/local.d/50-plasma.start
rm -f /home/xun/.local/bin/start-plasmashell.sh
rm -f /home/xun/.config/autostart/plasmashell-recovery.desktop

# System dconf defaults (harmless if GNOME is not installed).
if command -v dconf >/dev/null 2>&1; then
	dconf update
fi

# /sbin/init is deployed by the rootfs image, not by this script: replacing
# the running system's init with a copy that may not match is not useful.
echo "session files installed; reboot to start XFCE on labwc Wayland"
