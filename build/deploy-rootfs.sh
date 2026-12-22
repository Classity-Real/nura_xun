#!/bin/sh
# Deploy device files and restore the original GDM-managed GNOME desktop.
set -eu
ROOT=$(cd "$(dirname "$0")" && pwd)

if ! id xun >/dev/null 2>&1; then
	adduser -D -u 1000 -s /bin/bash xun
	echo 'xun:xun' | chpasswd
	for g in wheel audio video input netdev plugdev; do
		addgroup xun "$g" 2>/dev/null || true
	done
fi

cp -a "$ROOT/device/." /
cp -a "$ROOT/ucm2/." /usr/share/alsa/ucm2/ 2>/dev/null || true
chmod +x /etc/local.d/*.start 2>/dev/null || true
chown -R xun:xun /home/xun

# Restore the known-working GDM architecture. GDM handles automatic login;
# do not launch GNOME from .profile or disable the display manager.
rc-update del sddm default 2>/dev/null || true
rc-update del greetd default 2>/dev/null || true
rc-update del gdm default 2>/dev/null || true
rc-update add local default
rc-service dbus start
rc-service elogind start
rc-service polkit start
mkdir -p /run/systemd/seats
rc-service local restart 2>/dev/null || true

if command -v dconf >/dev/null 2>&1; then
	dconf update
fi

echo "GDM-managed GNOME restored; AutomaticLogin=xun; reboot to apply."
