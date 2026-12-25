# tty1 is configured for passwordless autologin by /etc/inittab.
# Start the desktop installed in this image; other TTYs remain normal shells.
if [ -z "${WAYLAND_DISPLAY:-}" ] && [ "$(tty 2>/dev/null || true)" = "/dev/tty1" ]; then
	case "$(cat /etc/xun/desktop 2>/dev/null || true)" in
		XFCE)
			# Labwc single-config mode: uses ~/.config/xfce4/labwc/rc.xml
			# and --session xfce4-session. tty1's busybox login never
			# registers a logind session, so force libseat straight to
			# seatd rather than letting it fail the logind backend first.
			export LIBSEAT_BACKEND=seatd
			export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
			export XDG_SESSION_TYPE=wayland
			export XDG_CURRENT_DESKTOP=XFCE
			if [ ! -d "$XDG_RUNTIME_DIR" ]; then
				echo "Missing XDG_RUNTIME_DIR ($XDG_RUNTIME_DIR); falling back to shell." >&2
			elif [ ! -S /run/seatd.sock ]; then
				echo "Missing /run/seatd.sock; seatd is not running. Falling back to shell." >&2
			elif [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-run-session >/dev/null 2>&1; then
				exec dbus-run-session -- startxfce4 --wayland
			else
				exec startxfce4 --wayland
			fi
			;;
		"KDE Plasma Desktop")
			exec /usr/local/bin/xun-start-plasma
			;;
	esac
fi
