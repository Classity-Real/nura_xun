#!/bin/bash
# Build a Debian arm64 root filesystem image for the Redmi Pad SE (xun).
# Runs as root in a privileged debian arm64 container started by
# make-debian-image.sh. /src is build/ (read-only), /out receives the image.
set -euo pipefail

SRC=${SRC:-/src}
OUT=${OUT:-/out}
R=${ROOTFS:-/rootfs}
D=$SRC/debian
SUITE=${SUITE:-trixie}
DESKTOP=${DESKTOP:-KDE Plasma Desktop}
SENSORS=${SENSORS:-1}
SIZE=${SIZE:-64G}
MIRROR=${MIRROR:-http://deb.debian.org/debian}
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8

case "$DESKTOP" in
"KDE Plasma Desktop") list=kde slug=kde ;;
XFCE) list=xfce slug=xfce ;;
GNOME) list=gnome slug=gnome ;;
"GNOME (Debloated)") list=gnome-debloated slug=gnome-debloated ;;
*) echo "Unsupported desktop selection: $DESKTOP" >&2; exit 1 ;;
esac
case "$SUITE" in
trixie) keyboard=maliit-keyboard
	kbd_desktop=/usr/share/applications/com.github.maliit.keyboard.desktop ;;
forky) keyboard=plasma-keyboard
	kbd_desktop=/usr/share/applications/org.kde.plasma.keyboard.desktop ;;
*) echo "SUITE must be trixie or forky" >&2; exit 1 ;;
esac
IMG=$OUT/xun-debian-$SUITE-$slug.img

apt-get update -qq
apt-get install -y -qq --no-install-recommends debootstrap e2fsprogs openssl \
	ca-certificates debian-archive-keyring android-sdk-libsparse-utils >/dev/null

rm -rf "$R"
debootstrap --arch=arm64 --variant=minbase --components=main,non-free-firmware \
	--include=ca-certificates,debian-archive-keyring "$SUITE" "$R" "$MIRROR"

# --- apt -------------------------------------------------------------------
rm -f "$R/etc/apt/sources.list"
{
	printf 'Types: deb\nURIs: %s\nSuites: %s' "$MIRROR" "$SUITE"
	[ "$SUITE" != trixie ] || printf ' trixie-updates trixie-backports'
	printf '\nComponents: main non-free-firmware\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n'
	printf '\nTypes: deb\nURIs: http://security.debian.org/debian-security\nSuites: %s-security\n' "$SUITE"
	printf 'Components: main non-free-firmware\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n'
} >"$R/etc/apt/sources.list.d/debian.sources"
if [ "$SUITE" = trixie ]; then
	# Mesa from backports matches what Alpine 3.24 ships (26.x); newer
	# Wi-Fi/Qualcomm firmware too. Everything else stays on stable.
	cat >"$R/etc/apt/preferences.d/xun-backports" <<'PIN'
Package: src:mesa src:libdrm src:firmware-nonfree
Pin: release n=trixie-backports
Pin-Priority: 600
PIN
fi

# Package scripts must not start services in the chroot.
printf '#!/bin/sh\nexit 101\n' >"$R/usr/sbin/policy-rc.d"
chmod 755 "$R/usr/sbin/policy-rc.d"
cp /etc/resolv.conf "$R/etc/resolv.conf"
mount -t proc proc "$R/proc"
mount --rbind /sys "$R/sys"; mount --make-rslave "$R/sys"
mount --rbind /dev "$R/dev"; mount --make-rslave "$R/dev"
cleanup() { umount -R "$R/proc" "$R/sys" "$R/dev" 2>/dev/null || true; }
trap cleanup EXIT

run() { chroot "$R" /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@"; }

run apt-get update
pkgs=$(cat "$D/packages/base.txt" "$D/packages/$list.txt" |
	sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e "s/^@KEYBOARD@\$/$keyboard/" |
	grep -v '^$' | sort -u | tr '\n' ' ')
# shellcheck disable=SC2086
run apt-get install -y --no-install-recommends $pkgs

if [ "$SENSORS" = 1 ]; then
	if [ "$SUITE" = trixie ]; then
		cp "$D/build-sensors.sh" "$SRC/sensors/hexagonrpcd/0001-"*.patch "$R/var/tmp/"
		run sh /var/tmp/build-sensors.sh "$MIRROR" \
			"/var/tmp/$(basename "$SRC"/sensors/hexagonrpcd/0001-*.patch)"
		rm -f "$R/var/tmp/build-sensors.sh" "$R"/var/tmp/0001-*.patch
	else
		# forky has libssc and iio-sensor-proxy 3.9; its hexagonrpcd lacks
		# the sns_reg_version patch.
		run apt-get install -y --no-install-recommends hexagonrpcd iio-sensor-proxy libssc2
		echo "WARNING: forky hexagonrpcd is unpatched (sns_reg_version)" >&2
	fi
fi

# --- files shared with the Alpine build (single source of truth) ------------
dev=$SRC/device
put() { # put <mode> <path below device/> [destination]
	install -D -m "$1" "$dev/$2" "$R/${3:-$2}"
}
put 644 etc/NetworkManager/conf.d/99-wifi-mac.conf
put 644 etc/NetworkManager/conf.d/90-xun-wifi-powersave.conf
put 755 etc/NetworkManager/dispatcher.d/90-time-sync
put 644 etc/bluetooth/main.conf
put 644 etc/dnsmasq-xun.conf
put 644 etc/sysctl.conf etc/sysctl.d/90-xun.conf
put 644 etc/umtprd/umtprd.conf
put 644 etc/udev/rules.d/81-libssc-xiaomi-xun.rules
put 644 etc/xun/sensors.conf
put 755 usr/local/bin/xun-usb-mode
put 755 usr/local/bin/time-sync
put 755 usr/local/bin/ft8203-cal
for s in 15-stability 20-gpu-perf 45-audio 75-usb-dpdm 80-usb-reconnect; do
	put 755 "etc/local.d/$s.start" "usr/local/lib/xun/$s.start"
done
# systemd runs sleep hooks from here, not from /usr/libexec/elogind
put 755 usr/libexec/elogind/system-sleep/50-usb-gadget.sh usr/lib/systemd/system-sleep/50-usb-gadget.sh

if [ "$SENSORS" = 1 ]; then
	put 755 usr/bin/xun-sensors
	put 755 usr/libexec/elogind/system-sleep/60-sensors.sh usr/lib/systemd/system-sleep/60-sensors.sh
	run_patch=$(command -v patch || true)
	[ -n "$run_patch" ] || apt-get install -y -qq patch >/dev/null
	patch -d "$R" -p1 --no-backup-if-mismatch <"$D/patches/xun-sensors-systemd.patch"
fi

# Debian-only files. /sbin, /bin and /lib are symlinks into /usr, so nothing
# may be copied as a directory over them.
cp -r --no-preserve=ownership "$D/overlay/etc/." "$R/etc/"
cp -r --no-preserve=ownership "$D/overlay/usr/." "$R/usr/"
# The overlay contains the sensor unit for sensor-enabled images. Remove it
# from sensor-disabled builds as well as omitting the executable and enablement;
# verify-rootfs checks every xun-*.service, including disabled units.
if [ "$SENSORS" != 1 ]; then
\trm -f "$R/etc/systemd/system/xun-sensors.service"
fi
chmod 755 "$R"/usr/local/bin/xun-start-session "$R"/usr/local/bin/lpunpack \
	"$R"/usr/local/lib/xun/*
chmod 440 "$R/etc/sudoers.d/xun"
mkdir -p "$R/etc/xun"
printf '%s\n' "$DESKTOP" >"$R/etc/xun/desktop"

mkdir -p "$R/usr/share/alsa/ucm2" "$R/usr/lib/firmware"
cp -r --no-preserve=ownership "$SRC/ucm2/." "$R/usr/share/alsa/ucm2/"
# after apt, so the port's firmware wins over the packaged files (as on Alpine)
cp -r --no-preserve=ownership "$SRC/firmware/." "$R/usr/lib/firmware/"

# --- desktop --------------------------------------------------------------
case "$list" in
kde)
	install -D -m 644 "$dev/etc/xdg/kwinrc" "$R/etc/xdg/kwinrc"
	sed -i "s|^InputMethod=.*|InputMethod=$kbd_desktop|" "$R/etc/xdg/kwinrc"
	mkdir -p "$R/etc/environment.d"
	echo 'QSG_USE_SIMPLE_ANIMATION_DRIVER=1' >"$R/etc/environment.d/90-xun.conf"
	# Same lock-screen convenience as Alpine, on top of Debian's PAM stack
	# (Alpine's /etc/pam.d/kde includes base-auth, which Debian lacks).
	sed '/^@include common-auth/i auth    sufficient      pam_succeed_if.so quiet user ingroup nopasswdlogin' \
		"$R/usr/lib/pam.d/kde" >"$R/etc/pam.d/kde"
	;;
xfce)
	install -D -m 644 "$dev/etc/xdg/autostart/xun-onboard.desktop" \
		"$R/etc/xdg/autostart/xun-onboard.desktop"
	rc=$R/home/xun/.config/xfce4/labwc/rc.xml
	mkdir -p "$(dirname "$rc")"
	awk '/<\/labwc_config>/ && !done {
		print "  <touch>"
		print "    <deviceName>FocalTech FT8203 Touchscreen</deviceName>"
		print "    <mapToOutput>DSI-1</mapToOutput>"
		print "  </touch>"
		done = 1 }
		{ print }' "$R/usr/share/xfce4/labwc/labwc-rc.xml" >"$rc"
	;;
gnome*)
	install -D -m 644 "$dev/etc/dconf/db/local.d/00-xun" "$R/etc/dconf/db/local.d/00-xun"
	install -D -m 644 "$dev/etc/dconf/profile/user" "$R/etc/dconf/profile/user"
	;;
esac

# --- system configuration -------------------------------------------------
echo xun >"$R/etc/hostname"
printf '127.0.0.1 localhost xun\n::1 localhost\n' >"$R/etc/hosts"
cat >"$R/etc/fstab" <<'FSTAB'
# The initramfs already mounted / read-write; systemd grows it to the partition.
PARTLABEL=Linux / ext4 defaults,noatime,errors=remount-ro,x-systemd.growfs 0 1
FSTAB

sh "$SRC/set-locale.sh" "$R" "${LOCALE:-en_US.UTF-8}" "${TZ_NAME:-America/Sao_Paulo}" "${KB_LAYOUT:-us}"
sed -i "s/^# *\(${LOCALE:-en_US.UTF-8} UTF-8\)/\1/" "$R/etc/locale.gen"
run locale-gen
printf 'LANG=%s\n' "${LOCALE:-en_US.UTF-8}" >"$R/etc/default/locale"
sed -i "s/^XKBLAYOUT=.*/XKBLAYOUT=\"${KB_LAYOUT:-us}\"/" "$R/etc/default/keyboard"
[ "$list" != gnome ] && [ "$list" != gnome-debloated ] || run dconf update

# --- accounts (same names, uid and passwords as the Alpine image) ----------
run useradd -m -u 1000 -U -s /bin/bash xun
run groupadd -r nopasswdlogin
for g in sudo audio video render input netdev plugdev nopasswdlogin; do
	run sh -c "getent group $g >/dev/null || groupadd -r $g; usermod -aG $g xun"
done
printf 'xun:xun\nroot:xun\n' | run chpasswd
cp -r --no-preserve=ownership "$D/overlay/home/xun/." "$R/home/xun/"
if [ -s "$SRC/ssh/xun_key.pub" ]; then
	install -d -m 700 "$R/root/.ssh" "$R/home/xun/.ssh"
	install -m 600 "$SRC/ssh/xun_key.pub" "$R/root/.ssh/authorized_keys"
	install -m 600 "$SRC/ssh/xun_key.pub" "$R/home/xun/.ssh/authorized_keys"
fi
run chown -R xun:xun /home/xun
# Parity with Alpine: key-only root, password logins allowed for xun.
printf 'PermitRootLogin prohibit-password\nPubkeyAuthentication yes\nPasswordAuthentication yes\n' \
	>"$R/etc/ssh/sshd_config.d/10-xun.conf"

# --- services --------------------------------------------------------------
# Debian enables these on install. umtp-responder would fight xun-usb-mode for
# the gadget; the kernel already provides the QRTR name service and pd-mapper.
for u in umtp-responder.service qrtr-ns.service; do
	run systemctl mask "$u"
done
if [ "$SENSORS" = 1 ]; then
	# started by xun-sensors once the Android firmware tree is extracted
	run systemctl disable hexagonrpcd.service
fi
units="ssh NetworkManager bluetooth chrony rmtfs tqftpserv qbootctl \
	xun-usb xun-usb-dpdm xun-usb-reconnect xun-stability xun-zram \
	xun-gpu-perf xun-audio xun-modem xun-time-sync serial-getty@ttyGS0"
[ "$SENSORS" != 1 ] || units="$units xun-sensors"
[ "$list" != xfce ] || units="$units xun-touch-xfce"
# shellcheck disable=SC2086
run systemctl enable $units
case "$list" in
gnome*) run systemctl set-default graphical.target; run systemctl enable gdm3 || true ;;
*) run systemctl set-default multi-user.target ;;
esac

# --- clean up --------------------------------------------------------------
run apt-get clean
rm -f "$R/usr/sbin/policy-rc.d" "$R"/etc/ssh/ssh_host_* "$R/var/lib/dbus/machine-id"
: >"$R/etc/machine-id"
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >"$R/etc/resolv.conf"
run dpkg-query -W -f '${Package} ${Version}\n' >"$OUT/xun-debian-$SUITE-$slug.packages.txt"
cleanup
trap - EXIT

SRC="$SRC" DESKTOP="$DESKTOP" SENSORS="$SENSORS" bash "$D/verify-rootfs.sh" "$R"

# --- image ------------------------------------------------------------------
# Same ext4 feature restrictions and label as the proven Alpine image.
rm -f "$IMG"
truncate -s "$SIZE" "$IMG"
mke2fs -q -t ext4 -L tapas_root -m 0 \
	-E root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0 \
	-O '^metadata_csum,^64bit,^metadata_csum_seed' -d "$R" -F "$IMG"
e2fsck -fn "$IMG"
img2simg "$IMG" "$IMG.sparse"
echo "rootfs: $(du -sh "$R" | cut -f1)  image: $IMG.sparse ($(du -h "$IMG.sparse" | cut -f1))"
[ -z "${HOST_UID:-}" ] || chown "$HOST_UID:$HOST_GID" "$IMG" "$IMG.sparse" "$OUT/xun-debian-$SUITE-$slug.packages.txt"
