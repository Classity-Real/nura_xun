#!/bin/bash
# Static checks on the finished tree. They catch packaging mistakes, not
# hardware behaviour: passing them does not mean the tablet boots.
set -u
R=$1
fails=0
ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fails=$((fails + 1)); }
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
in_root() { chroot "$R" /bin/sh -c "$1"; }

echo "verifying $R ($DESKTOP)"
check "/sbin/init is systemd (what the initramfs execs)" in_root '[ "$(readlink -f /sbin/init)" = /usr/lib/systemd/systemd ]'
check "/bin, /sbin, /lib still merged-usr symlinks" test -L "$R/bin" -a -L "$R/sbin" -a -L "$R/lib"
check "fstab uses PARTLABEL=Linux" grep -q '^PARTLABEL=Linux / ' "$R/etc/fstab"
check "tty1 autologin drop-in" grep -q 'autologin xun' "$R/etc/systemd/system/getty@tty1.service.d/autologin.conf"
check "pam_systemd in the login stack" grep -rq pam_systemd "$R/etc/pam.d/common-session"
check "no SDDM" test ! -e "$R/usr/bin/sddm"
check "no Alpine leftovers (rc-service in xun files)" sh -c "! grep -rlE '^[^#]*rc-service' '$R/usr/local' '$R/etc/systemd/system' ${SENSORS:+'$R/usr/bin/xun-sensors'} 2>/dev/null | grep -vE '(15-stability|80-usb)'"
for bin in umtprd setpriv flock nsenter unshare dbus-send loginctl dnsmasq qbootctl alsaucm hwclock curl ip resize2fs ssh-keygen; do
	check "command $bin" in_root "PATH=/usr/sbin:/usr/bin command -v $bin"
done
for u in umtp-responder qrtr-ns; do
	check "$u masked" test "$(readlink "$R/etc/systemd/system/$u.service")" = /dev/null
done
# image-inner.sh runs `systemctl enable` for these at build time; nothing
# previously checked that it actually stuck, which is exactly how an
# enablement regression would go unnoticed until someone rebooted a tablet.
check "NetworkManager enabled" in_root "systemctl is-enabled --quiet NetworkManager.service"
check "xun-modem (Wi-Fi/modem bring-up) enabled" in_root "systemctl is-enabled --quiet xun-modem.service"
check "NetworkManager not globally unmanaged" sh -c "
	for f in '$R/etc/NetworkManager/NetworkManager.conf' '$R'/etc/NetworkManager/conf.d/*.conf; do
		[ -f \"\$f\" ] || continue
		if awk '/^\[main\]/{s=1;next} /^\[/{s=0} s && /^managed=false/{exit 1}' \"\$f\"; then :; else exit 1; fi
	done
"
check "no competing systemd-networkd" sh -c "! chroot '$R' /bin/sh -c 'systemctl is-enabled --quiet systemd-networkd.service' 2>/dev/null"
# Keep systemd-analyze diagnostics visible. Its exit status is authoritative;
# do not hide the actual unit/parser error behind grep or check() redirection.
if in_root 'cd /etc/systemd/system && systemd-analyze verify --man=no --generators=no xun-*.service'; then
	ok "systemd units parse"
else
	bad "systemd units parse (see systemd-analyze output above)"
fi
for f in qcom/a630_sqe.fw qcom/a610_zap.mdt qcom/sm6225/xiaomi/xun/adsp.mdt qcom/sm6225/xiaomi/xun/modem.mdt focaltech_ts_fw_boe_ft8203.bin qca/crnv13.bin ath10k/WCN3990/hw1.0/xiaomi-xun/board-2.bin; do
	check "firmware $f" test -s "$R/usr/lib/firmware/$f"
done
# the kernel has no zstd firmware decompressor
check "no zstd-only firmware for WCN3990/qca" sh -c "[ -z \"\$(find '$R/usr/lib/firmware/ath10k/WCN3990' '$R/usr/lib/firmware/qca' -name '*.zst' 2>/dev/null)\" ]"
check "UCM profile" test -s "$R/usr/share/alsa/ucm2/conf.d/sm4250/SM6225-Xun.conf"
case "$DESKTOP" in
"KDE Plasma Desktop")
	check "startplasma-wayland" test -x "$R/usr/bin/startplasma-wayland"
	check "plasma-dbus-run-session-if-needed" test -x "$R/usr/lib/aarch64-linux-gnu/libexec/plasma-dbus-run-session-if-needed"
	check "plasmashell restarts on failure" grep -q '^Restart=on-failure' "$R/usr/lib/systemd/user/plasma-plasmashell.service"
	check "no extra plasmashell autostart" sh -c "! grep -rl 'plasmashell --replace' '$R/etc/xdg/autostart' '$R/home/xun' 2>/dev/null | grep ."
	kbd=$(sed -n 's/^InputMethod=//p' "$R/etc/xdg/kwinrc")
	check "on-screen keyboard file $kbd" test -s "$R$kbd"
	check "KDE lock-screen PAM rule" grep -q nopasswdlogin "$R/etc/pam.d/kde"
	;;
XFCE)
	check "startxfce4 and labwc" test -x "$R/usr/bin/startxfce4" -a -x "$R/usr/bin/labwc"
	check "labwc touch mapping" grep -q 'FocalTech FT8203' "$R/home/xun/.config/xfce4/labwc/rc.xml"
	;;
*)
	check "gdm autologin" grep -q AutomaticLogin=xun "$R/etc/gdm3/daemon.conf"
	check "gnome-shell" test -x "$R/usr/bin/gnome-shell"
	;;
esac
if [ "${SENSORS:-1}" = 1 ]; then
	check "libssc" sh -c "ls '$R'/usr/lib/aarch64-linux-gnu/libssc.so.*"
	check "hexagonrpcd" test -x "$R/usr/bin/hexagonrpcd"
fi
echo "verification: $fails failure(s)"
[ "$fails" = 0 ]
