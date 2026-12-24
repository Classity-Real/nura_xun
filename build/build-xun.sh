#!/bin/bash
# Build the xun bring-up kernel: mainline v7.2.1 + the SM6225 support
# patches from stable-sm6225, our DTS and the M84 panel drivers.
set -eu
ROOT=$(cd "$(dirname "$0")" && pwd)
SRC=$ROOT/src/linux-7.2.1
WORK=$ROOT/work
OUT=$ROOT/out
KO=$WORK/kernel-out
DTS_DIR=arch/arm64/boot/dts/qcom
PATCHES=$ROOT/src/patches

mkdir -p "$WORK" "$OUT"

[ -d "$SRC" ] || {
	echo "kernel tree $SRC missing: run ./fetch-sources.sh first" >&2
	exit 1
}
[ -d "$ROOT/tapas-bringup" ] || {
	echo "tapas bring-up tree missing: run ./fetch-sources.sh first" >&2
	exit 1
}
[ -f "$ROOT/tapas-images/boot-tapas-safe.img" ] || {
	echo "boot-tapas-safe.img missing: run ./fetch-sources.sh first" >&2
	exit 1
}

# --- patches -------------------------------------------------------------
if [ ! -e "$WORK/.patched" ]; then
	for c in 650f459d 8b6545f7 f5a976a8 e127de2a; do
		p=$PATCHES/$c.patch
		[ -f "$p" ] || { echo "missing patch $c" >&2; exit 1; }
		echo "applying $c"
		patch -d "$SRC" -p1 -s -N <"$p" || {
			echo "patch $c did not apply cleanly" >&2
			exit 1
		}
	done
	touch "$WORK/.patched"
fi

# The e127de2a CCI patch adds the camera I2C sub-buses but leaves them
# unlabeled; our camera nodes (and the cci_i2c0/cci_i2c1 references in
# kernel-dts/sm6225-xiaomi-xun.dts) need those labels to exist, or the DTB
# build fails with "Label or path cci_i2c0 not found" / "cci_i2c1 not found".
CCI_DTSI=$SRC/arch/arm64/boot/dts/qcom/sm6225.dtsi
if ! grep -q 'cci_i2c0:' "$CCI_DTSI"; then
	sed -i \
		-e 's/^\([[:blank:]]*\)i2c-bus@0 {/\1cci_i2c0: i2c-bus@0 {/' \
		-e 's/^\([[:blank:]]*\)i2c-bus@1 {/\1cci_i2c1: i2c-bus@1 {/' \
		"$CCI_DTSI"
	grep -q 'cci_i2c0:' "$CCI_DTSI" && grep -q 'cci_i2c1:' "$CCI_DTSI" || {
		echo "failed to label CCI I2C buses in $CCI_DTSI" >&2
		exit 1
	}
fi

# disp_cc_sleep_clk/disp_cc_xo_clk are declared BRANCH_HALT (poll CLK_OFF to
# confirm the branch actually turned off/on), but on this SoC that poll never
# completes, so disp_cc never finishes probing and nothing downstream of it
# (DSI, the M84 panel, Adreno) comes up -- the display stays on the bootloader
# splash / grey screen. BRANCH_HALT_DELAY enables the branch with a fixed
# delay instead of polling, which is what actually probes cleanly here.
DISPCC=$SRC/drivers/clk/qcom/dispcc-sm6375.c
[ -f "$DISPCC" ] || {
	echo "missing $DISPCC (expected dispcc-sm6375.c in this kernel tree)" >&2
	exit 1
}
if ! grep -A3 'disp_cc_sleep_clk = {' "$DISPCC" | grep -q 'BRANCH_HALT_DELAY'; then
	sed -i \
		-e '/static struct clk_branch disp_cc_sleep_clk = {/,/^};/ s/\.halt_check = BRANCH_HALT,/.halt_check = BRANCH_HALT_DELAY,/' \
		-e '/static struct clk_branch disp_cc_xo_clk = {/,/^};/ s/\.halt_check = BRANCH_HALT,/.halt_check = BRANCH_HALT_DELAY,/' \
		"$DISPCC"
	grep -A3 'disp_cc_sleep_clk = {' "$DISPCC" | grep -q 'BRANCH_HALT_DELAY' &&
		grep -A3 'disp_cc_xo_clk = {' "$DISPCC" | grep -q 'BRANCH_HALT_DELAY' || {
		echo "failed to apply dispcc halt_check fix in $DISPCC" >&2
		exit 1
	}
fi

# Powering off has to tell the PMIC PON to shut down; otherwise releasing
# PS_HOLD resets the SoC and a shutdown comes back up as a reboot.
if ! grep -q qcom_pon_power_off_prepare "$SRC/drivers/power/reset/qcom-pon.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/qcom-pon-poweroff.patch" || {
		echo "qcom-pon poweroff patch did not apply cleanly" >&2
		exit 1
	}
fi
# The TCSR PS_HOLD register is write protected; the secure monitor has to
# release it, so ask it to before falling back to the direct write.
if ! grep -q qcom_deassert_ps_hold "$SRC/drivers/power/reset/msm-poweroff.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/msm-poweroff-scm.patch" || {
		echo "msm-poweroff SCM patch did not apply cleanly" >&2
		exit 1
	}
fi
# The QCA Bluetooth controller does not answer the HCI init commands once the
# in-band sleep protocol is enabled, so keep it off.
if ! grep -q 'in-band sleep protocol off' "$SRC/drivers/bluetooth/hci_qca.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/qca-no-ibs.patch" || {
		echo "QCA no-IBS patch did not apply cleanly" >&2
		exit 1
	}
fi
# The HI556 is only matched through ACPI upstream; the xun front camera is
# described in the device tree, and the driver has to identify it at probe.
if ! grep -q hi556_of_match "$SRC/drivers/media/i2c/hi556.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/hi556-dt.patch" || {
		echo "HI556 DT patch did not apply cleanly" >&2
		exit 1
	}
fi

# The BQ2589X is a BQ25890-compatible charger with part number 4.
if ! grep -q 'BQ2589X reports part number 4' "$SRC/drivers/power/supply/bq25890_charger.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/bq2589x-id.patch" || {
		echo "BQ2589X patch did not apply cleanly" >&2
		exit 1
	}
fi
# The BQ2589X needs the Quick Charge handshake enabled explicitly and the
# input limit raised for the 9 V fast-charge source.
if ! grep -q 'BQ2589X_FAST_CHARGE_IINLIM_UA' "$SRC/drivers/power/supply/bq25890_charger.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/bq2589x-quickcharge.patch" || {
		echo "BQ2589X fast-charge patch did not apply cleanly" >&2
		exit 1
	}
fi
# The WUSB3801 driver publishes the CC current so the charger can use 5 V/3 A
# with a PD-only supply, and its VBUS regulator is optional on this board.
if ! grep -q 'wusb3801_psy' "$SRC/drivers/usb/typec/wusb3801.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/wusb3801-typec-psy.patch" || {
		echo "WUSB3801 Type-C patch did not apply cleanly" >&2
		exit 1
	}
fi
# SC89890H boost encoding (5 V / 1.2 A) and charging/boost mutual exclusion.
if ! grep -q 'SC89890H_BOOSTV_5V' "$SRC/drivers/power/supply/bq25890_charger.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/bq2589x-sc89890h-otg.patch" || {
		echo "SC89890H OTG patch did not apply cleanly" >&2
		exit 1
	}
fi
# WUSB3801 drives the DWC3 role switch from the detected Type-C partner.
if ! grep -q 'wusb3801_detect_role' "$SRC/drivers/usb/typec/wusb3801.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/wusb3801-typec-role-switch.patch" || {
		echo "WUSB3801 role-switch patch did not apply cleanly" >&2
		exit 1
	}
fi

# Removing acm.usb0 with an open ttyGS port must not wait forever when the
# gadget was never enumerated: acm_disable() is then skipped, so nothing
# hangs the tty up before gserial_free_port() waits for it to close.
if ! grep -q 'unblock ttyGS holders' "$SRC/drivers/usb/gadget/function/u_serial.c"; then
	patch -d "$SRC" -p1 -s -N <"$ROOT/patches/u-serial-release-hangup.patch" || {
		echo "u_serial release hangup patch did not apply cleanly" >&2
		exit 1
	}
fi

# --- board files ---------------------------------------------------------
cp "$ROOT/kernel-dts/sm6225-xiaomi-xun.dts" "$SRC/$DTS_DIR/"
cp "$ROOT"/kernel-panel/panel-xiaomi-m84-*.c "$SRC/drivers/gpu/drm/panel/"

PANEL=$SRC/drivers/gpu/drm/panel
if ! grep -q 'PANEL_XIAOMI_M84_35_03_0B' "$PANEL/Kconfig"; then
	cat >"$WORK/panel-kconfig" <<'EOF'

config DRM_PANEL_XIAOMI_M84_35_03_0B
	tristate "Xiaomi M84 35 03 0b (1200x1920) panel"
	depends on DRM && DRM_MIPI_DSI
	depends on BACKLIGHT_CLASS_DEVICE
	help
	  Say Y here if you want to enable support for the Xiaomi M84 35 03 0b
	  panel found in the Redmi Pad SE (xun).

config DRM_PANEL_XIAOMI_M84_36_02_0A
	tristate "Xiaomi M84 36 02 0a (1200x1920) panel"
	depends on DRM && DRM_MIPI_DSI
	depends on BACKLIGHT_CLASS_DEVICE
	help
	  Say Y here if you want to enable support for the Xiaomi M84 36 02 0a
	  panel found in the Redmi Pad SE (xun).

config DRM_PANEL_XIAOMI_M84_42_03_0C
	tristate "Xiaomi M84 42 03 0c (1200x1920) panel"
	depends on DRM && DRM_MIPI_DSI
	depends on BACKLIGHT_CLASS_DEVICE
	help
	  Say Y here if you want to enable support for the Xiaomi M84 42 03 0c
	  panel found in the Redmi Pad SE (xun).
EOF
	python3 - "$PANEL/Kconfig" "$WORK/panel-kconfig" <<'PY'
import sys
kconfig, extra = sys.argv[1], open(sys.argv[2]).read()
text = open(kconfig).read()
idx = text.rfind("endmenu")
open(kconfig, "w").write(text[:idx] + extra + text[idx:])
PY
fi
for p in 35-03-0b 36-02-0a 42-03-0c; do
	sym=$(echo "$p" | tr 'a-z-' 'A-Z_')
	grep -q "panel-xiaomi-m84-$p" "$PANEL/Makefile" ||
		echo "obj-\$(CONFIG_DRM_PANEL_XIAOMI_M84_$sym) += panel-xiaomi-m84-$p.o" >>"$PANEL/Makefile"
done

# --- SH366101 fuel gauge ---------------------------------------------------
cp "$ROOT"/kernel-battery/*.c "$SRC/drivers/power/supply/"
PS=$SRC/drivers/power/supply
if ! grep -q 'SH366101' "$PS/Kconfig"; then
	cat >"$WORK/sh366101-kconfig" <<'EOF2'

config SH366101
	tristate "SinoWealth SH366101 battery fuel gauge"
	depends on I2C
	help
	  Say Y here to enable the SH366101 SBS battery fuel gauge used in the
	  Redmi Pad SE.

EOF2
	python3 - "$PS/Kconfig" "$WORK/sh366101-kconfig" <<'PY'
import sys
kconfig, extra = sys.argv[1], open(sys.argv[2]).read()
text = open(kconfig).read()
idx = text.rfind("endif")
open(kconfig, "w").write(text[:idx] + extra + text[idx:])
PY
fi
grep -q 'sh366101' "$PS/Makefile" ||
	echo 'obj-$(CONFIG_SH366101)	+= sh366101.o' >>"$PS/Makefile"

# --- FS1815 speaker amplifiers --------------------------------------------
cp "$ROOT"/kernel-audio/*.c "$SRC/sound/soc/codecs/"
SC=$SRC/sound/soc/codecs
if ! grep -q 'SND_SOC_FS1815' "$SC/Kconfig"; then
	cat >"$WORK/fs1815-kconfig" <<'EOF2'

config SND_SOC_FS1815
	tristate "Foursemi FS1815 speaker amplifier"
	depends on I2C
	help
	  Say Y here to enable the Foursemi FS1815 speaker amplifier of the
	  Redmi Pad SE. The driver initialises the amplifier from the board
	  preset and leaves it running behind the WCD937x AUX output.

EOF2
	python3 - "$SC/Kconfig" "$WORK/fs1815-kconfig" <<'PY'
import sys
kconfig, extra = sys.argv[1], open(sys.argv[2]).read()
text = open(kconfig).read()
idx = text.rfind("endif")
open(kconfig, "w").write(text[:idx] + extra + text[idx:])
PY
fi
grep -q 'snd-soc-fs1815' "$SC/Makefile" ||
	printf 'snd-soc-fs1815-objs := fs1815.o\nobj-$(CONFIG_SND_SOC_FS1815) += snd-soc-fs1815.o\n' >>"$SC/Makefile"

# --- FT8203 SPI touchscreen ----------------------------------------------
# Two driver sources live side by side in kernel-touch/: ft8203-spi.c (the
# long-running reference implementation) and ft8203_touch.c (an independent
# rewrite against the chip's own protocol). Only one is ever wired into the
# kernel Makefile, chosen by TOUCH_DRIVER ("reference", the default, or
# "own"); both get copied in either way so a toggle never needs a re-fetch.
TOUCH_DRIVER="${TOUCH_DRIVER:-reference}"
case "$TOUCH_DRIVER" in
reference) TOUCH_OBJ=ft8203-spi.o ;;
own) TOUCH_OBJ=ft8203_touch.o ;;
*)
	echo "unknown TOUCH_DRIVER '$TOUCH_DRIVER' (expected: reference, own)" >&2
	exit 1
	;;
esac

cp "$ROOT"/kernel-touch/*.c "$SRC/drivers/input/touchscreen/"
TS=$SRC/drivers/input/touchscreen
if ! grep -q 'TOUCHSCREEN_FT8203' "$TS/Kconfig"; then
	cat >"$WORK/ft8203-kconfig" <<'EOF2'

config TOUCHSCREEN_FT8203
	tristate "FocalTech FT8203 SPI touchscreen"
	depends on SPI
	help
	  Say Y here if you want to enable support for the FocalTech FT8203
	  touchscreen controller connected over SPI (Redmi Pad SE).

EOF2
	python3 - "$TS/Kconfig" "$WORK/ft8203-kconfig" <<'PY'
import sys
kconfig, extra = sys.argv[1], open(sys.argv[2]).read()
text = open(kconfig).read()
idx = text.rfind("endif")
open(kconfig, "w").write(text[:idx] + extra + text[idx:])
PY
fi
# Drop any object-file line left by a previous build.sh run before adding
# the one TOUCH_DRIVER asks for, so switching driver on a reused checkout
# doesn't try to link both into the same module.
sed -i '/CONFIG_TOUCHSCREEN_FT8203.*ft8203[-_]/d' "$TS/Makefile"
echo "obj-\$(CONFIG_TOUCHSCREEN_FT8203)	+= $TOUCH_OBJ" >>"$TS/Makefile"
echo "touch driver: $TOUCH_DRIVER ($TOUCH_OBJ)"

grep -q 'sm6225-xiaomi-xun.dtb' "$SRC/$DTS_DIR/Makefile" ||
	echo 'dtb-$(CONFIG_ARCH_QCOM) += sm6225-xiaomi-xun.dtb' >>"$SRC/$DTS_DIR/Makefile"

# --- initramfs ------------------------------------------------------------
# The upstream Tapas init locates root by the ext4 filesystem label
# "tapas_root". xun uses a dedicated GPT partition name instead, so generate
# an xun-specific init that selects the partition whose GPT PARTLABEL is
# "Linux". Keep the upstream USB recovery shell and SD-image fallback intact.
BUSYBOX=$ROOT/tools/bin/busybox.static
TELNETD_ROOT=$ROOT/tools/telnetd-root
TELNETD=$TELNETD_ROOT/bin/busybox-extras
MUSL_LOADER=$TELNETD_ROOT/lib/ld-musl-aarch64.so.1
MUSL_LIBC=$TELNETD_ROOT/lib/libc.musl-aarch64.so.1
E2FS_ROOT=$ROOT/tools/e2fsck-root
E2FSCK=$E2FS_ROOT/sbin/e2fsck
INIT_XUN=$WORK/init-xun
for f in "$TELNETD" "$MUSL_LOADER" "$MUSL_LIBC"; do
	[ -e "$f" ] || { echo "missing initramfs telnetd dependency: $f (run fetch-sources.sh)" >&2; exit 1; }
done
[ -x "$E2FSCK" ] || { echo "missing initramfs e2fsck: $E2FSCK (run fetch-sources.sh)" >&2; exit 1; }
python3 - "$ROOT/tapas-bringup/initramfs/init" "$INIT_XUN" <<'PYINIT'
import re
import sys

source, output = sys.argv[1:]
text = open(source, encoding="utf-8").read()
# BusyBox in this initramfs lacks cttyhack. Launch the serial shell
# directly on CDC ACM, tracking its pid so switch_root can kill it: with no
# host configuration acm_disable() never hangs the tty up, and an open
# ttyGS0 makes the next rootfs teardown stall in gserial_free_port().
if "setsid cttyhack sh -l" not in text:
    raise SystemExit("upstream serial shell launcher changed; review before patching")
old_loop = (
    "\t(\n"
    "\t\twhile :; do\n"
    "\t\t\t[ -c /dev/ttyGS0 ] && setsid cttyhack sh -l \\\n"
    "\t\t\t\t</dev/ttyGS0 >/dev/ttyGS0 2>&1\n"
    "\t\t\tsleep 1\n"
    "\t\tdone\n"
    "\t) &\n"
    "\tshell_loop=$!\n"
)
new_loop = (
    "\ttouch /tmp/shell.pid\n"
    "\t(\n"
    "\t\twhile :; do\n"
    "\t\t\tif [ -c /dev/ttyGS0 ]; then\n"
    "\t\t\t\tsh -c 'echo $$ >/tmp/shell.pid; exec sh -l' \\\n"
    "\t\t\t\t\t</dev/ttyGS0 >/dev/ttyGS0 2>&1\n"
    "\t\t\tfi\n"
    "\t\t\tsleep 1\n"
    "\t\tdone\n"
    "\t) &\n"
    "\tshell_loop=$!\n"
)
if text.count(old_loop) != 1:
    raise SystemExit("could not locate upstream serial shell loop")
text = text.replace(old_loop, new_loop, 1)
old_stop = (
    "\t\t\tif [ -n \"$shell_loop\" ]; then\n"
    "\t\t\t\tpkill -P \"$shell_loop\"\n"
    "\t\t\t\tkill \"$shell_loop\"\n"
    "\t\t\tfi\n"
)
new_stop = (
    "\t\t\t# interactive ash ignores SIGTERM; SIGKILL the shell and its loop\n"
    "\t\t\t# so ttyGS0 is closed before switch_root\n"
    "\t\t\tif [ -n \"$shell_loop\" ]; then\n"
    "\t\t\t\tif [ -s /tmp/shell.pid ]; then\n"
    "\t\t\t\t\tkill -9 \"$(cat /tmp/shell.pid)\" 2>/dev/null\n"
    "\t\t\t\tfi\n"
    "\t\t\t\tpkill -9 -P \"$shell_loop\" 2>/dev/null\n"
    "\t\t\t\tkill -9 \"$shell_loop\" 2>/dev/null\n"
    "\t\t\t\twait \"$shell_loop\" 2>/dev/null\n"
    "\t\t\t\tsleep 0.2\n"
    "\t\t\tfi\n"
    "\t\t\trm -f /tmp/shell.pid\n"
)
if text.count(old_stop) != 1:
    raise SystemExit("could not locate upstream serial shell stop block")
text = text.replace(old_stop, new_stop, 1)
marker = "# xun: select root by GPT PARTLABEL=Linux"
if marker not in text:
    pattern = r"(?ms)^find_root\(\) \{\n.*?^\}\n"
    replacement = """# xun: select root by GPT PARTLABEL=Linux
find_root() {
\tfor b in /sys/class/block/*; do
\t\t[ -b "/dev/${b##*/}" ] || continue
\t\tpart=$(sed -n 's/^PARTNAME=//p' "$b/uevent")
\t\t[ "$part" = Linux ] || continue
\t\troot=/dev/${b##*/}
\t\treturn 0
\tdone
\treturn 1
}
"""
    text, count = re.subn(pattern, replacement, text, count=1)
    if count != 1:
        raise SystemExit("could not locate the upstream find_root() function")
text = text.replace(
    'log "no filesystem labelled tapas_root"',
    'log "no usable root partition with GPT PARTLABEL=Linux or SD root image"'
)

# Run a one-time offline repair only on the GPT partition named Linux. The
# marker is stored inside that filesystem; a read-only no-journal mount checks
# it without replaying a possibly dirty journal.
repair = r"""
# xun: one-time automatic ext4 repair
if [ -n "$root" ]; then
	root_name=${root##*/}
	root_part=$(sed -n 's/^PARTNAME=//p' "/sys/class/block/$root_name/uevent" 2>/dev/null)
	if [ "$root_part" = Linux ]; then
		repair_marker=/newroot/.xun-initfs-repair-complete
		repaired=0
		if mount -t ext4 -o ro,noload "$root" /newroot 2>/dev/null; then
			[ -e "$repair_marker" ] && repaired=1
			umount /newroot
		fi
		if [ "$repaired" -eq 0 ]; then
			log "Linux filesystem first-boot check starts in 5 seconds"
			sleep 5
			# Check first, without touching anything (-fn): a freshly
			# flashed image built with the lazy_itable_init/metadata_csum
			# mke2fs fix should already be clean, and an e2fsck -f -y
			# pass changes things even on a healthy filesystem (rebuilds
			# tables, relocates inodes it considers suspicious) -- real
			# work on a filesystem that didn't need it, with a bundled
			# e2fsck binary nobody has verified bit-for-bit against a
			# real device. Only escalate to an actual -f -y repair when
			# the dry run itself finds something wrong.
			/sbin/e2fsck -fn "$root"
			fsck_rc=$?
			if [ "$fsck_rc" -eq 0 ]; then
				log "filesystem already clean, no repair needed"
			else
				log "e2fsck -fn found issues (exit $fsck_rc), repairing"
				/sbin/e2fsck -f -y "$root"
				fsck_rc=$?
			fi
			case "$fsck_rc" in
				0|1|2|3) ;;
				*)
					log "e2fsck failed (exit $fsck_rc); staying in recovery shell"
					root=
					;;
			esac
			if [ -n "$root" ]; then
				if ! mount -t ext4 -o rw,noatime "$root" /newroot; then
					log "could not mount repaired Linux filesystem to save marker"
					root=
				else
					touch "$repair_marker"
					sync
					umount /newroot
					log "one-time repair complete; rebooting"
					sleep 1
					reboot -f
					while :; do sleep 3600; done
				fi
			fi
		else
			log "one-time Linux filesystem repair already completed; skipping"
		fi
	fi
fi
"""
needle = 'if [ -n "$root" ] && mount -t ext4 -o rw,noatime "$root" /newroot; then'
if text.count(needle) != 1:
    raise SystemExit("could not find exactly one final root-mount point; refusing to omit automatic repair")
text = text.replace(needle, repair + '\n' + needle, 1)
if "Linux filesystem first-boot check starts in 5 seconds" not in text:
    raise SystemExit("automatic repair block was not inserted")
open(output, "w", encoding="utf-8").write(text)
PYINIT
grep -q 'xun: select root by GPT PARTLABEL=Linux' "$INIT_XUN" || {
	echo "xun initramfs root selector was not generated" >&2
	exit 1
}
grep -q 'Linux filesystem first-boot check starts in 5 seconds' "$INIT_XUN" || {
	echo "xun one-time filesystem repair was not generated" >&2
	exit 1
}
if grep -q 'cttyhack' "$INIT_XUN"; then
	echo "xun initramfs still depends on cttyhack" >&2
	exit 1
fi
grep -q '/tmp/shell.pid' "$INIT_XUN" || {
	echo "xun initramfs serial shell pid tracking was not generated" >&2
	exit 1
}
cat >"$WORK/initramfs.list" <<EOF
dir /bin 755 0 0
file /bin/busybox $BUSYBOX 755 0 0
file /bin/busybox-extras $TELNETD 755 0 0
dir /lib 755 0 0
file /lib/ld-musl-aarch64.so.1 $MUSL_LOADER 755 0 0
file /lib/libc.musl-aarch64.so.1 $MUSL_LIBC 755 0 0
dir /sbin 755 0 0
slink /sbin/telnetd /bin/busybox-extras 777 0 0
file /sbin/e2fsck $E2FSCK 755 0 0
EOF
# Include the shared libraries extracted with e2fsprogs and util-linux.
echo 'dir /usr 755 0 0' >>"$WORK/initramfs.list"
while IFS= read -r d; do
	rel=${d#"$E2FS_ROOT"}
	[ "$rel" = "$d" ] && continue
	[ "$rel" = /lib ] && continue
	echo "dir $rel 755 0 0" >>"$WORK/initramfs.list"
done < <(find "$E2FS_ROOT/lib" "$E2FS_ROOT/usr/lib" -type d 2>/dev/null | sort)
while IFS= read -r f; do
	rel=${f#"$E2FS_ROOT"}
	[ "$rel" = "$f" ] && continue
	if [ -L "$f" ]; then
		echo "slink $rel $(readlink "$f") 777 0 0" >>"$WORK/initramfs.list"
	else
		echo "file $rel $f 755 0 0" >>"$WORK/initramfs.list"
	fi
done < <(find "$E2FS_ROOT/lib" "$E2FS_ROOT/usr/lib" \( -type f -o -type l \) 2>/dev/null | sort)
cat >>"$WORK/initramfs.list" <<EOF
file /init $INIT_XUN 755 0 0
dir /dev 755 0 0
nod /dev/console 600 0 0 c 5 1
EOF
# The ADSP probes before the rootfs is mounted, so its firmware has to travel
# in the initramfs (compressed inside the kernel image).
FWROOT=$ROOT/firmware/qcom/sm6225/xiaomi/xun
if [ -d "$FWROOT" ]; then
	cat >>"$WORK/initramfs.list" <<'EOF3'
dir /lib 755 0 0
dir /lib/firmware 755 0 0
dir /lib/firmware/qcom 755 0 0
dir /lib/firmware/qcom/sm6225 755 0 0
dir /lib/firmware/qcom/sm6225/xiaomi 755 0 0
dir /lib/firmware/qcom/sm6225/xiaomi/xun 755 0 0
EOF3
	for f in "$FWROOT"/adsp.*; do
		[ -f "$f" ] || continue
		echo "file /lib/firmware/qcom/sm6225/xiaomi/xun/${f##*/} $f 644 0 0" >>"$WORK/initramfs.list"
	done
	# the AudioReach topology is loaded when the card probes, also early
	if [ -f "$ROOT/firmware/qcom/sm4250/SM6225-Xun-tplg.bin" ]; then
		echo 'dir /lib/firmware/qcom/sm4250 755 0 0' >>"$WORK/initramfs.list"
		echo "file /lib/firmware/qcom/sm4250/SM6225-Xun-tplg.bin $ROOT/firmware/qcom/sm4250/SM6225-Xun-tplg.bin 644 0 0" >>"$WORK/initramfs.list"
	fi
fi

# --- config --------------------------------------------------------------
mkdir -p "$KO"
[ -f "$KO/.config" ] || cp "$ROOT"/tapas-bringup/config/base.config "$KO/.config"
# The fragment is merged on every build so edits to it take effect; the
# fragment names the firmware directory of this checkout.
sed "s|@BUILD_DIR@|$ROOT|" "$ROOT"/config/xun.config >"$WORK/xun-fragment.config"
cat "$ROOT"/tapas-bringup/config/tapas.config "$WORK/xun-fragment.config" >"$WORK/xun.config"
echo "CONFIG_INITRAMFS_SOURCE=\"$WORK/initramfs.list\"" >>"$WORK/xun.config"
"$SRC/scripts/kconfig/merge_config.sh" -m -O "$KO" "$KO/.config" "$WORK/xun.config"
make -C "$SRC" O="$KO" ARCH=arm64 LLVM=1 olddefconfig
grep -v '^#' "$WORK/xun.config" | grep . | while IFS= read -r opt; do
	grep -qxF "$opt" "$KO/.config" || echo "warning: not applied: $opt" >&2
done

# --- build ---------------------------------------------------------------
make -C "$SRC" O="$KO" ARCH=arm64 LLVM=1 -j"$(nproc)" Image qcom/sm6225-xiaomi-xun.dtb
ls -l "$KO/arch/arm64/boot/Image" "$KO/$DTS_DIR/sm6225-xiaomi-xun.dtb"

# --- boot image v4 -------------------------------------------------------
if [ ! -f "$WORK/shim.bin" ]; then
	python3 - "$ROOT/tapas-images/boot-tapas-safe.img" "$WORK/shim.bin" <<'EOF'
import struct, sys
img = open(sys.argv[1], "rb").read()
ksize = struct.unpack_from("<I", img, 8)[0]
payload = img[4096:4096 + ksize]
open(sys.argv[2], "wb").write(payload[:0x1000])
EOF
fi
: >"$WORK/empty-list"
(cd "$WORK" && find empty -type f >/dev/null 2>&1 || true)
mkdir -p "$WORK/empty"
(cd "$WORK/empty" && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9n) >"$WORK/empty.cpio.gz"
python3 "$ROOT/tapas-bringup/scripts/pack-shim.py" "$WORK/shim.bin" \
	"$KO/$DTS_DIR/sm6225-xiaomi-xun.dtb" "$KO/arch/arm64/boot/Image" "$WORK/shim-xun.bin"
python3 "$ROOT/tapas-bringup/scripts/mkbootimg.py" --header_version 4 \
	--kernel "$WORK/shim-xun.bin" --ramdisk "$WORK/empty.cpio.gz" \
	--os_version 13.0.0 --os_patch_level 2026-10 \
	--cmdline "" --output "$OUT/boot-xun.img" | tail -1
ls -l "$OUT/boot-xun.img"
