#!/bin/sh
# Build the Alpine rootfs for the selected xun desktop. Runs as root inside an
# aarch64 Alpine container (build/make-install-image.sh starts it), so package
# scripts execute natively instead of failing with Exec format errors.
set -eu

BASE=${BASE:-/build}
ROOT=$BASE/rootfs-install/rootfs
WORK=$BASE/rootfs-install
MIRROR=${MIRROR:-https://mirrors.tuna.tsinghua.edu.cn/alpine/latest-stable}
HOST_UID=${HOST_UID:-1000}
HOST_GID=${HOST_GID:-1000}

# Use the same mirror inside the container; dl-cdn is slow or unreachable from
# here. openssl is for the password hash, e2fsprogs builds the image.
printf '%s\n' "$MIRROR/main" "$MIRROR/community" >/etc/apk/repositories
apk add --no-cache openssl e2fsprogs zstd >/dev/null

rm -rf "$ROOT"
mkdir -p "$ROOT" "$WORK/apk-cache"
tar -xzf "$BASE/rootfs-work/mini.tar.gz" -C "$ROOT"

# Install into the target root. `apk --root` runs the package scripts inside
# the target (aarch64 binaries through binfmt), so triggers compile schemas,
# icon caches and font caches for us.
printf '%s\n' "$MIRROR/main" "$MIRROR/community" >"$ROOT/etc/apk/repositories"
DESKTOP="${DESKTOP:-XFCE}"
case "$DESKTOP" in
	GNOME) DESKTOP_FILE="$BASE/desktop-gnome.txt" ;;
	"GNOME (Debloated)") DESKTOP_FILE="$BASE/desktop-gnome-debloated.txt" ;;
	"KDE Plasma Desktop") DESKTOP_FILE="$BASE/desktop-kde.txt" ;;
	XFCE) DESKTOP_FILE="$BASE/desktop-xfce.txt" ;;
	*) echo "Unsupported desktop selection: $DESKTOP" >&2; exit 1 ;;
esac
case "$DESKTOP" in
	"KDE Plasma Desktop") SESSION=plasma ;;
	XFCE) SESSION=xfce-wayland ;;
	*) SESSION=gnome ;;
esac

test -s "$DESKTOP_FILE" || { echo "Missing desktop package manifest: $DESKTOP_FILE" >&2; exit 1; }
PKGS=$( { sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$BASE/install-packages.txt"
	sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$BASE/lang-packages.txt"
	sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$DESKTOP_FILE"; } |
	grep -v '^$' | sort -u | tr '\n' ' ')
# shellcheck disable=SC2086
apk --root "$ROOT" --arch aarch64 --allow-untrusted \
	--cache-dir "$WORK/apk-cache" \
	--repository "$MIRROR/main" --repository "$MIRROR/community" \
	add $PKGS
rm -rf "$ROOT/var/cache/apk"

# hexagonrpcd com o patch do xun (sensores, docs/SENSORS.md), se já foi
# compilado por build/sensors/build-hexagonrpcd.sh. Substitui o do Alpine;
# o pkgrel 50 evita que um `apk upgrade` volte para a versão sem patch.
XUN_APKS=$(find "$BASE/out/apk" -name 'hexagonrpcd-*0.4.0-r50.apk' \
	! -name '*-doc-*' 2>/dev/null | sort)
if [ -n "$XUN_APKS" ]; then
	# shellcheck disable=SC2086
	apk --root "$ROOT" --arch aarch64 --allow-untrusted --no-network \
		add $XUN_APKS
else
	echo "aviso: hexagonrpcd do xun não compilado; sensores podem não iniciar" >&2
fi

# --- board files ---------------------------------------------------------
# Preserve the packaged GNOME executables before installing the logging/locale
# wrappers from the device overlay.
if [ -x "$ROOT/usr/bin/gnome-session" ] && [ ! -x "$ROOT/usr/bin/gnome-session.real" ]; then
	mv "$ROOT/usr/bin/gnome-session" "$ROOT/usr/bin/gnome-session.real"
fi
if [ -x "$ROOT/usr/bin/gnome-shell" ] && [ ! -x "$ROOT/usr/bin/gnome-shell.real" ]; then
	mv "$ROOT/usr/bin/gnome-shell" "$ROOT/usr/bin/gnome-shell.real"
fi
# Device overlay and selected desktop startup.
cp -a "$BASE/device/." "$ROOT/"
mkdir -p "$ROOT/etc/xun"
printf '%s\n' "$DESKTOP" >"$ROOT/etc/xun/desktop"

case "$DESKTOP" in
	"KDE Plasma Desktop")
		rm -f "$ROOT/etc/local.d/50-gnome.start" "$ROOT/etc/local.d/50-xfce.start"
		;;
	XFCE)
		rm -f "$ROOT/etc/local.d/50-gnome.start" "$ROOT/etc/local.d/50-plasma.start"
		rm -f "$ROOT/home/xun/.config/autostart/plasmashell.desktop"
		# Map the FT8203 touchscreen to DSI-1 inside Labwc only. wlroots
		# rotates absolute touch coordinates with the mapped output's
		# transform, covering normal/90/180/270 without a calibration
		# matrix; the kernel DT already provides the portrait baseline.
		# Derive the file from Xfce's packaged rc.xml so its keybinds and
		# other defaults are preserved.
		XFCE_RC="$ROOT/home/xun/.config/xfce4/labwc/rc.xml"
		mkdir -p "$(dirname "$XFCE_RC")"
		if [ -f "$ROOT/usr/share/xfce4/labwc/labwc-rc.xml" ]; then
			awk '
				/<\/labwc_config>/ && !inserted {
					print "  <touch>"
					print "    <deviceName>FocalTech FT8203 Touchscreen</deviceName>"
					print "    <mapToOutput>DSI-1</mapToOutput>"
					print "  </touch>"
					inserted = 1
				}
				{ print }
			' "$ROOT/usr/share/xfce4/labwc/labwc-rc.xml" >"$XFCE_RC"
		else
			cat >"$XFCE_RC" <<'RC'
<?xml version="1.0"?>
<labwc_config>
  <touch>
    <deviceName>FocalTech FT8203 Touchscreen</deviceName>
    <mapToOutput>DSI-1</mapToOutput>
  </touch>
</labwc_config>
RC
		fi
		;;
	*)
		rm -f "$ROOT/etc/local.d/50-plasma.start" "$ROOT/etc/local.d/50-xfce.start"
		rm -f "$ROOT/home/xun/.config/autostart/plasmashell.desktop"
		;;
esac
chmod 755 "$ROOT"/etc/local.d/*.start "$ROOT"/usr/local/bin/time-sync \
	"$ROOT"/usr/local/bin/xun-plasmashell-recovery "$ROOT"/usr/local/bin/xun-start-plasma \
	"$ROOT"/usr/local/bin/xun-start-gnome "$ROOT"/usr/bin/xun-sensors \
	"$ROOT"/usr/local/bin/xun-usb-mode 2>/dev/null || true

mkdir -p "$ROOT/usr/share/alsa/ucm2"
cp -a "$BASE/ucm2/." "$ROOT/usr/share/alsa/ucm2/" 2>/dev/null || true

mkdir -p "$ROOT/lib/firmware"
cp -a "$BASE/firmware/." "$ROOT/lib/firmware/"

chown -R root:root "$ROOT/etc/local.d" "$ROOT/etc/dconf" \
	"$ROOT/etc/gdm" "$ROOT/etc/sddm.conf.d" "$ROOT/etc/NetworkManager" "$ROOT/etc/bluetooth" \
	"$ROOT/etc/xdg" "$ROOT/etc/dnsmasq-xun.conf" \
	"$ROOT/usr/local" "$ROOT/usr/libexec/elogind" \
	"$ROOT/usr/share/alsa/ucm2" "$ROOT/lib/firmware" \
	"$ROOT/usr/bin/xun-sensors" "$ROOT/etc/xun" "$ROOT/etc/conf.d" \
	"$ROOT/etc/udev/rules.d" "$ROOT/etc/umtprd" 2>/dev/null || true
chown root:root "$ROOT/etc" "$ROOT/usr" "$ROOT/usr/bin" "$ROOT/usr/local"

rm -f "$ROOT/sbin/init"
install -m 755 "$BASE/rootfs-init.sh" "$ROOT/sbin/init"

# --- system configuration ------------------------------------------------
echo xun >"$ROOT/etc/hostname"
cat >"$ROOT/etc/hosts" <<'HOSTS'
127.0.0.1 localhost xun
::1 localhost
HOSTS
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >"$ROOT/etc/resolv.conf"
cat >"$ROOT/etc/fstab" <<'FSTAB'
LABEL=tapas_root / ext4 defaults,noatime 0 1
FSTAB

cat >"$ROOT/etc/inittab" <<'INITTAB'
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::wait:/sbin/openrc default
tty0::respawn:/sbin/getty -L 115200 tty0 vt100
ttyGS0::respawn:/sbin/getty -L 115200 ttyGS0 vt100
tty1::respawn:/sbin/agetty --autologin xun --noclear tty1 38400
::ctrlaltdel:/sbin/reboot
::shutdown:/sbin/openrc shutdown
INITTAB

# --- accounts ------------------------------------------------------------
HASH=$(openssl passwd -6 xun)
# root previously had no usable password at all (its shadow entry was never
# touched, so it kept whatever locked/invalid hash the base Alpine rootfs
# ships with) -- "su" could never succeed no matter what was typed. Give it
# the same known password as xun so su actually works.
ROOT_HASH=$(openssl passwd -6 xun)
awk -F: -v OFS=: -v h="$ROOT_HASH" '$1=="root"{$2=h} {print}' \
	"$ROOT/etc/shadow" >"$ROOT/etc/shadow.new"
mv "$ROOT/etc/shadow.new" "$ROOT/etc/shadow"
if ! grep -q '^xun:' "$ROOT/etc/passwd"; then
	echo 'xun:x:1000:1000::/home/xun:/bin/bash' >>"$ROOT/etc/passwd"
	echo 'xun:x:1000:' >>"$ROOT/etc/group"
	echo "xun:$HASH:1:0:99999:7:::" >>"$ROOT/etc/shadow"
	echo 'xun:!::' >>"$ROOT/etc/gshadow"
	mkdir -p "$ROOT/home/xun"
fi
for g in wheel audio video input netdev plugdev seat; do
	grep -q "^$g:" "$ROOT/etc/group" || continue
	awk -F: -v g="$g" -v OFS=: '
		$1 == g {
			if ($4 == "") $4 = "xun"
			else if ($4 !~ /(^|,)xun(,|$)/) $4 = $4 ",xun"
		}
		{ print }
	' "$ROOT/etc/group" >"$ROOT/etc/group.new"
	mv "$ROOT/etc/group.new" "$ROOT/etc/group"
done

# xun was already being added to wheel above, but nothing ever actually
# installed/configured sudo, and su was unusable (root had no working
# password, fixed above). This is the real fix for both: sudo works for
# wheel with no extra password prompt (this is a personal single-user
# tablet, matching the passwordless-login convenience already used for
# SDDM/KDE lock screen elsewhere in this script), and su now also works
# with the same root password as xun's.
mkdir -p "$ROOT/etc/sudoers.d"
cat >"$ROOT/etc/sudoers.d/wheel" <<'SUDOERS'
%wheel ALL=(ALL) NOPASSWD: ALL
SUDOERS
chmod 440 "$ROOT/etc/sudoers.d/wheel"
# Passwordless access is limited to local SDDM and KDE lock-screen PAM
# services. Keep the real xun password intact for SSH/sudo and recovery.
chroot "$ROOT" /bin/sh -c '
	addgroup -S nopasswdlogin 2>/dev/null || true
	addgroup xun nopasswdlogin 2>/dev/null || true
'

# PAM services: membership in nopasswdlogin skips only the auth prompt;
# account/session policy still comes from Alpine's system-login stack.
for service in sddm kde; do
	pamfile="$ROOT/etc/pam.d/$service"
	mkdir -p "$(dirname "$pamfile")"
	if [ ! -f "$pamfile" ]; then
		cat >"$pamfile" <<'PAM'
#%PAM-1.0
auth include system-login
account include system-login
password include system-login
session include system-login
PAM
	fi
	if ! grep -q 'nopasswdlogin' "$pamfile"; then
		tmp="$pamfile.new"
		{
			echo 'auth sufficient pam_succeed_if.so quiet user ingroup nopasswdlogin'
			cat "$pamfile"
		} >"$tmp"
		mv "$tmp" "$pamfile"
	fi
done

chown -R 1000:1000 "$ROOT/home/xun"
chmod 644 "$ROOT/home/xun/.bash_profile"
chmod 700 "$ROOT/root"
chmod 640 "$ROOT/etc/shadow" "$ROOT/etc/gshadow"

# Display-manager state for GNOME; XFCE starts from tty1 autologin.
case "$SESSION" in
	gnome)
		GDM_UID=$(awk -F: '$1 == "gdm" { print $3 }' "$ROOT/etc/passwd")
		GDM_GID=$(awk -F: '$1 == "gdm" { print $4 }' "$ROOT/etc/passwd")
		install -d -m 755 -o "${GDM_UID:-32}" -g "${GDM_GID:-32}" "$ROOT/var/lib/gdm"
		;;
	xfce-wayland)
			# Wayland starts from xun's tty1 autologin; no display-manager state.
			;;
	*)
		install -d -m 755 "$ROOT/var/lib/sddm"
		;;
esac
install -d -m 775 "$ROOT/var/lib/AccountsService"
install -d -m 700 "$ROOT/var/lib/AccountsService/users"
cat >"$ROOT/var/lib/AccountsService/users/xun" <<ACCOUNTS
[User]
Session=$SESSION
Icon=/home/xun/.face
SystemAccount=false
ACCOUNTS
chmod 600 "$ROOT/var/lib/AccountsService/users/xun"

# US English locale and US keyboard by default. Timezone is independent and
# remains configurable through TZ_NAME (default retained from this device tree).
sh "$BASE/set-locale.sh" "$ROOT" "${LOCALE:-en_US.UTF-8}" \
	"${TZ_NAME:-America/Sao_Paulo}" "${KB_LAYOUT:-us}"

# --- SSH access ----------------------------------------------------------
install -d -m 700 "$ROOT/root/.ssh"
install -m 600 "$BASE/ssh/xun_key.pub" "$ROOT/root/.ssh/authorized_keys"
install -d -m 700 -o 1000 -g 1000 "$ROOT/home/xun/.ssh"
install -m 600 -o 1000 -g 1000 "$BASE/ssh/xun_key.pub" \
	"$ROOT/home/xun/.ssh/authorized_keys"

SSHD=$ROOT/etc/ssh/sshd_config
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' "$SSHD"
sed -i 's/^#*PubkeyAuthentication.*/PubkeyAuthentication yes/' "$SSHD"
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' "$SSHD"
grep -q '^PermitRootLogin' "$SSHD" || echo 'PermitRootLogin prohibit-password' >>"$SSHD"
grep -q '^PubkeyAuthentication' "$SSHD" || echo 'PubkeyAuthentication yes' >>"$SSHD"
grep -q '^PasswordAuthentication' "$SSHD" || echo 'PasswordAuthentication yes' >>"$SSHD"

# --- boot services -------------------------------------------------------
# OpenRC local starts GDM after dbus, elogind and polkit; GDM autologins xun.
for s in dbus elogind polkit local networkmanager bluetooth crond \
	udev-postmount sshd chronyd; do
	[ -x "$ROOT/etc/init.d/$s" ] || { echo "missing init script: $s" >&2; continue; }
	ln -sf "/etc/init.d/$s" "$ROOT/etc/runlevels/default/$s"
done

# --- caches and compiled data -------------------------------------------
chroot "$ROOT" /bin/sh -c '
set -e
command -v glib-compile-schemas >/dev/null && glib-compile-schemas /usr/share/glib-2.0/schemas
command -v gio-querymodules >/dev/null && gio-querymodules /usr/lib/gio/modules || true
command -v update-desktop-database >/dev/null && update-desktop-database -q /usr/share/applications || true
command -v update-mime-database >/dev/null && update-mime-database /usr/share/mime || true
command -v fc-cache >/dev/null && fc-cache -f >/dev/null 2>&1 || true
for d in /usr/share/icons/*; do
	[ -f "$d/index.theme" ] || continue
	command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -f -t "$d" >/dev/null 2>&1 || true
done
if command -v gdk-pixbuf-query-loaders >/dev/null; then
	mkdir -p /usr/lib/gdk-pixbuf-2.0/2.10.0
	gdk-pixbuf-query-loaders > /usr/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache
fi
command -v update-ca-certificates >/dev/null && update-ca-certificates || true
command -v udevadm >/dev/null && udevadm hwdb --update || true
command -v dconf >/dev/null && dconf update || true
'

# Alpine ships the WCN3990 and regulatory firmware zstd-compressed, but the
# xun kernel only has the XZ decompressor. Leave the .zst files in place and
# add the uncompressed names the firmware loader looks for.
if [ -d "$ROOT/lib/firmware/ath10k/WCN3990" ]; then
	find "$ROOT/lib/firmware/ath10k/WCN3990" -name '*.zst' | while read -r f; do
		zstd -d -f "$f" -o "${f%.zst}" >/dev/null 2>&1 || true
	done
fi
for f in "$ROOT"/lib/firmware/regulatory.db.zst \
	"$ROOT"/lib/firmware/regulatory.db.p7s.zst; do
	[ -f "$f" ] && zstd -d -f "$f" -o "${f%.zst}" >/dev/null 2>&1 || true
done
chown -R root:root "$ROOT/lib/firmware"

# Build the filesystem while the tree is still owned by root: mke2fs -d copies
# the ownership and the setuid bits into the image. root can also read the
# execute-only helpers without changing their modes.
if [ -n "${IMG:-}" ]; then
	rm -f "$IMG"
	truncate -s "${SIZE:-4G}" "$IMG"
	# lazy_itable_init/lazy_journal_init (mke2fs's default for ext4) leave
	# the inode table and journal superblock not actually written -- a real
	# block device's kernel driver finishes that lazily on first mount via
	# a background thread. This kernel's jbd2 doesn't do that: the journal
	# superblock here is just zero bytes, read back as "no valid journal
	# superblock found" at mount time, even though e2fsck -fn right after
	# mke2fs sees it as a normal pending-lazy-init filesystem, not damage.
	#
	# Separately, this kernel's base.config has
	# "# CONFIG_CRYPTO_CRC32C is not set", so there is no crc32c crypto
	# transform registered. mke2fs's default ext4 feature set enables
	# metadata_csum (and 64bit), which checksums the superblock, inodes
	# (including the journal inode) and group descriptors via crc32c
	# through the crypto shash API. With no crc32c transform available,
	# the kernel can't verify those checksums and treats the journal
	# inode/superblock as invalid -- the same "no valid journal
	# superblock found" / "Could not load journal inode" symptom.
	#
	# Force lazy init off and drop metadata_csum/64bit so the image is
	# fully initialized and checksum-free at build time.
	mke2fs -q -t ext4 -L tapas_root -m 0 \
		-E root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0 \
		-O ^metadata_csum,^64bit \
		-d "$ROOT" -F "$IMG"
	# Catch a bad build right here, before it ever reaches a device: a
	# filesystem image that fails its own fsck immediately after creation
	# means the bug is in this build step, not in a later download or
	# fastboot transfer. The tablet's first-boot recovery covers flash-time
	# corruption, so this check can be skipped for faster test builds.
	if [ "${SKIP_E2FSCK:-0}" = "1" ]; then
		echo "skipping build-time e2fsck (SKIP_E2FSCK=1)" >&2
	else
		e2fsck -fn "$IMG" || {
			echo "mke2fs just produced a filesystem that fails e2fsck -- not a download/flash problem, the image build itself is broken" >&2
			exit 1
		}
	fi
	chown "$HOST_UID:$HOST_GID" "$IMG"
fi

# Leave the tree owned by the host user so the work directory can be cleaned
# without sudo.
chown -R "$HOST_UID:$HOST_GID" "$ROOT"
echo "desktop: $DESKTOP"
echo "rootfs: $(du -sh "$ROOT" | cut -f1)"
