# Automatically start the KDE Plasma Wayland session on the tablet console.
# Other shells (SSH, picocom, recovery) remain normal interactive shells.
if [ "$(id -un 2>/dev/null)" = xun ] && [ "$(tty 2>/dev/null)" = /dev/tty1 ]; then
	exec /usr/local/bin/xun-start-plasma
fi
