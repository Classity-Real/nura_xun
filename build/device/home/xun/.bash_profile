# Launch the desktop selected at image-build time only on the tablet's local tty1.
if [ "$(id -un 2>/dev/null)" = xun ] && [ "$(tty 2>/dev/null)" = /dev/tty1 ]; then
	case "$(cat /etc/xun/desktop 2>/dev/null)" in
		"KDE Plasma Desktop") exec /usr/local/bin/xun-start-plasma ;;
		*) exec /usr/local/bin/xun-start-gnome ;;
	esac
fi
