#!/bin/sh
# Recover the Plasma desktop shell if it did not start with the Wayland session.
# XDG autostart inherits the live session's D-Bus and Wayland environment.
set -eu

LOG=/tmp/plasmashell-startup.log
sleep 8

if pgrep -u "$(id -u)" -x plasmashell >/dev/null 2>&1; then
	exit 0
fi

if [ ! -x /usr/bin/plasmashell ]; then
	echo "plasmashell is not installed" >>"$LOG"
	exit 0
fi

{
	echo "Starting plasmashell from KDE autostart at $(date)"
	echo "XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-unset}"
	echo "WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset}"
	echo "DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-unset}"
} >>"$LOG"

nohup /usr/bin/plasmashell --replace </dev/null >>"$LOG" 2>&1 &
