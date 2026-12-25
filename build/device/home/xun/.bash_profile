# tty1 is configured for passwordless autologin by /etc/inittab.
# Start the desktop installed in this image; other TTYs remain normal shells.
if [ -z "${WAYLAND_DISPLAY:-}" ] && [ "$(tty 2>/dev/null || true)" = "/dev/tty1" ]; then
	case "$(cat /etc/xun/desktop 2>/dev/null || true)" in
		XFCE)
			# Labwc single-config mode: uses ~/.config/xfce4/labwc/rc.xml
			# and --session xfce4-session.
			exec startxfce4 --wayland
			;;
		"KDE Plasma Desktop")
			exec /usr/local/bin/xun-start-plasma
			;;
	esac
fi
