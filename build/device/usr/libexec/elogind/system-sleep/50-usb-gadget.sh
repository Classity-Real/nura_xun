#!/bin/sh
# The dwc3 controller does not re-enumerate the configfs gadget after resume;
# xun-usb-mode tears the gadget down before suspend (locking any MTP storage),
# resets the controller and rebuilds the default profile on resume. It also
# rebinds xHCI when a HID device was connected directly over OTG, because the
# xHCI resume path does not recover the port on this controller.
USB_MODE=/usr/local/bin/xun-usb-mode
log=/var/log/xun-sleep.log

case "$1" in
pre)
	if [ -x "$USB_MODE" ]; then
		"$USB_MODE" suspend >>"$log" 2>&1
	fi
	exit 0
	;;
post)
	if [ -x "$USB_MODE" ]; then
		"$USB_MODE" resume >>"$log" 2>&1
		exit 0
	fi
	;;
*)
	exit 0
	;;
esac

# Fallback for images without xun-usb-mode: rebind the ECM+ACM gadget.
G=/sys/kernel/config/usb_gadget/g1
echo "resume hook: $(date)" >>"$log"
[ -d "$G" ] || exit 0

bind_udc()
{
	echo "" >"$G/UDC" 2>/dev/null
	if [ -e /sys/bus/platform/drivers/dwc3/unbind ]; then
		echo 4e00000.usb >/sys/bus/platform/drivers/dwc3/unbind 2>>"$log"
		sleep 0.3
		echo 4e00000.usb >/sys/bus/platform/drivers/dwc3/bind 2>>"$log"
		sleep 0.5
	fi
	udc=$(ls /sys/class/udc 2>/dev/null | head -n1)
	if [ -n "$udc" ]; then
		echo "$udc" >"$G/UDC" 2>>"$log"
		echo "bound $udc" >>"$log"
	else
		echo "no UDC" >>"$log"
	fi
}

bind_udc
for _ in 1 2 3 4 5 6 7 8 9 10; do
	[ -e /sys/class/net/usb0 ] && break
	sleep 0.2
done
# The first bind can race with the controller reset; try once more.
if [ ! -e /sys/class/net/usb0 ]; then
	echo "usb0 missing, retrying" >>"$log"
	bind_udc
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		[ -e /sys/class/net/usb0 ] && break
		sleep 0.2
	done
fi
ip link set usb0 up 2>/dev/null
ip addr replace 172.16.42.1/24 dev usb0 2>/dev/null
pkill -x dnsmasq 2>/dev/null
/usr/sbin/dnsmasq --conf-file=/etc/dnsmasq-xun.conf 2>/dev/null
