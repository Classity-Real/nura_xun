#!/bin/sh
PATH=/sbin:/usr/sbin:/bin:/usr/bin
export PATH
# /sbin/init of the Alpine rootfs installed on the tablet.
#
# The init in the kernel initramfs unbinds the USB gadget before it switches
# root and starts no userspace at all, so this script mounts what the desktop
# needs, brings up udev (without it logind has no seat and mutter does not
# start), puts the USB gadget back (serial console plus the ECM link the host
# reaches 172.16.42.1 over) and then hands over to busybox init, which runs
# /etc/inittab and the /etc/local.d/*.start scripts.
mountpoint -q /proc || mount -t proc proc /proc
mountpoint -q /sys || mount -t sysfs sysfs /sys
mountpoint -q /dev || mount -t devtmpfs devtmpfs /dev
mkdir -p /sys/kernel/config /dev/pts /var/log /var/lib/misc /run
mountpoint -q /sys/kernel/config || mount -t configfs configfs /sys/kernel/config
mountpoint -q /dev/pts || mount -t devpts devpts /dev/pts
# wlroots/Labwc stores the compositor keymap in a POSIX shared-memory file.
# devtmpfs does not mount /dev/shm; without this tmpfs, keyboard setup fails
# with "Failed to allocate shm file for keymap" and Wayland startup is degraded.
mkdir -p /dev/shm
mountpoint -q /dev/shm || mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /dev/shm
# elogind, GDM and dbus want a writable /run
mountpoint -q /run || mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /run
mkdir -p /run/systemd/seats /run/user

# udev: devtmpfs only creates the nodes, the seat devices have to be coldplugged.
# Bound the worker count: the default scales with CPUs and can starve the
# initramfs switch-root on this SoC, leaving GDM without a seat. Validate the
# coldplug and retry if udevd died or only a partial database was built.
udev_running()
{
	if command -v pidof >/dev/null 2>&1; then
		pidof udevd >/dev/null 2>&1
	elif command -v pgrep >/dev/null 2>&1; then
		pgrep -x udevd >/dev/null 2>&1
	else
		return 0
	fi
}

start_udevd()
{
	udevd --daemon --children-max=4 2>/dev/null || udevd --daemon 2>/dev/null
}

if command -v udevd >/dev/null 2>&1; then
	start_udevd
	n=0
	while [ "$n" -lt 3 ]; do
		udevadm trigger --action=add 2>/dev/null || true
		settle=1
		udevadm settle --timeout=60 2>/dev/null && settle=0
		if ! udev_running; then
			start_udevd
			settle=1
		fi
		if [ "$settle" = 0 ] && [ -c /dev/null ] &&
			[ -n "$(ls /run/udev/data 2>/dev/null | head -n1)" ]; then
			break
		fi
		n=$((n + 1))
		sleep 1
	done
fi
# Keep the desktop from ever starting without a usable /dev/null.
if [ ! -c /dev/null ]; then
	mknod -m 666 /dev/null c 1 3 2>/dev/null || true
fi
chmod 666 /dev/null 2>/dev/null || true

# The flashed image is smaller than the userdata partition. Grow the
# filesystem once udev has created the by-label links; an already full
# filesystem is left alone.
if command -v resize2fs >/dev/null 2>&1; then
	rootdev=$(awk '$2 == "/" { print $1; exit }' /proc/mounts)
	case "$rootdev" in
	/dev/root|"") rootdev=/dev/disk/by-label/tapas_root ;;
	esac
	resize2fs "$rootdev" >/dev/null 2>&1 || true
fi

# USB gadget: MTP + NCM + ACM by default, with the serial console on ttyGS0
# and the network link on usb0.
USB_MODE=/usr/local/bin/xun-usb-mode
if [ -x "$USB_MODE" ]; then
	"$USB_MODE" default >>/var/log/xun-usb-mode.log 2>&1 || true
else
	G=/sys/kernel/config/usb_gadget/g1
	if [ -d "$G" ]; then
		udc=$(ls /sys/class/udc 2>/dev/null | head -n1)
		if [ -n "$udc" ]; then
			echo "" >"$G/UDC" 2>/dev/null
			sleep 0.2
			echo "$udc" >"$G/UDC"
		fi
		sleep 1
	fi
	if [ -e /sys/class/net/usb0 ]; then
		ip link set usb0 up 2>/dev/null
		ip addr replace 172.16.42.1/24 dev usb0 2>/dev/null
		/usr/sbin/dnsmasq --conf-file=/etc/dnsmasq-xun.conf
	fi
fi
if [ -x /usr/sbin/sshd ]; then
	ssh-keygen -A 2>/dev/null
	mkdir -p /run/sshd
	/usr/sbin/sshd 2>/dev/null
fi

exec /bin/busybox init
