# tty1 is configured for passwordless autologin by /etc/inittab.
# Start the native Wayland session directly; other TTYs remain normal shells.
if [ -z "${WAYLAND_DISPLAY:-}" ] && [ "$(tty 2>/dev/null || true)" = "/dev/tty1" ]; then
	exec startxfce4 --wayland labwc
fi
