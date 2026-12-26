# tty1 logs xun in without a password (getty@tty1 drop-in); start the desktop
# named in /etc/xun/desktop. GNOME is started by gdm3, not from here.
# To get a plain shell instead: touch ~/.no-desktop
[ -r ~/.profile ] && . ~/.profile
if [ -z "${WAYLAND_DISPLAY:-}" ] && [ "$(tty 2>/dev/null)" = /dev/tty1 ] &&
	[ ! -e ~/.no-desktop ]; then
	case "$(cat /etc/xun/desktop 2>/dev/null)" in
	"KDE Plasma Desktop" | XFCE) exec /usr/local/bin/xun-start-session ;;
	esac
fi
