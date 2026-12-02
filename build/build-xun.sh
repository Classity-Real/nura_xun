#!/bin/bash
# Build the xun bring-up kernel: mainline v7.2.1 + the SM6225 support
# patches from stable-sm6225, our DTS and the M84 panel drivers.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
SRC=$ROOT/src/linux-7.2.1
WORK=$ROOT/work
OUT=$ROOT/out
KO=$WORK/kernel-out
DTS_DIR=arch/arm64/boot/dts/qcom
PATCHES=$ROOT/src/patches

mkdir -p "$WORK" "$OUT"

# fetch-sources.sh downloads the upstream kernel tarball but does not unpack
# it. Materialize the source tree here before checking for it.
KERNEL_ARCHIVE=$ROOT/src/linux-7.2.1.tar.xz
if [ ! -d "$SRC" ]; then
	[ -s "$KERNEL_ARCHIVE" ] || {
		echo "kernel archive $KERNEL_ARCHIVE missing: run ./fetch-sources.sh first" >&2
		exit 1
	}
	tar -tJf "$KERNEL_ARCHIVE" >/dev/null
	tar -xJf "$KERNEL_ARCHIVE" -C "$ROOT/src"
fi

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

# tapas-bringup's find_root() only accepts a partition whose ext4 superblock
# is labelled "tapas_root", found by scanning every block device. On xun the
# install image always lands on the "userdata" partition instead (it's not
# A/B-slotted, so it's the natural place for it), and relying purely on the
# mke2fs -L label surviving img2simg/fastboot/flashing intact is one more
# thing that can silently go wrong. Add a fallback: if nothing is found by
# label, accept the partition whose PARTNAME is literally "userdata" (the
# same uevent field the block-device listing just above this already reads)
# as long as it's actually ext4-formatted, regardless of its label.
INIT=$ROOT/tapas-bringup/initramfs/init
if ! grep -q 'PARTNAME.*userdata' "$INIT" 2>/dev/null; then
	python3 - "$INIT" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
	text = f.read()
old = '''find_root() {
	for b in /sys/class/block/*; do
		[ -b "/dev/${b##*/}" ] && [ "$(ext4_label "/dev/${b##*/}")" = tapas_root ] &&
			root=/dev/${b##*/} && return 0
	done
	return 1
}'''
new = '''find_root() {
	for b in /sys/class/block/*; do
		[ -b "/dev/${b##*/}" ] && [ "$(ext4_label "/dev/${b##*/}")" = tapas_root ] &&
			root=/dev/${b##*/} && return 0
	done
	# xun: the install image always lands on the "userdata" partition --
	# fall back to it directly by PARTNAME if nothing was found by label.
	for b in /sys/class/block/*; do
		dev=/dev/${b##*/}
		[ -b "$dev" ] || continue
		[ "$(sed -n 's/^PARTNAME=//p' "$b/uevent" 2>/dev/null)" = userdata ] || continue
		ext4_label "$dev" >/dev/null 2>&1 && root=$dev && return 0
	done
	return 1
}'''
if text.count(old) != 1:
	sys.exit("find_root() body not found exactly once in " + path)
text = text.replace(old, new, 1)
with open(path, "w") as f:
	f.write(text)
PYEOF
	grep -q 'PARTNAME.*userdata' "$INIT" || {
		echo "failed to patch find_root() for userdata fallback in $INIT" >&2
		exit 1
	}
fi

# Mount userdata directly as the persistent read-write root filesystem.
# Keep NCM/Telnet alive across switch_root; only release the initramfs serial
# shell so ttyGS0 getty in the new root can own the ACM console.
#
# V2: on a failed mount, run dumpe2fs -h and e2fsck -n against $root (both
# read-only, no writes) and push their output through log() line by line,
# so it lands straight on the console -- the one channel that's always
# available even when the USB NCM/Telnet gadget itself isn't working at
# this point in boot (seen as dwc3 "request ... was not queued to epNin"
# failures right alongside the mount failure). No network/serial session
# needed to get this diagnostic: it's captured in the same photo of the
# console the mount failure itself was found in.
python3 - "$INIT" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
    text = f.read()
marker = "# XUN_PERSISTENT_USERDATA_V2"
if marker not in text:
    # The pinned upstream init may already have been locally modified in a
    # cached Actions workspace. Match the final root-switch block by its
    # surrounding control-flow anchors rather than one exact mount line.
    end_marker = '\nlog "staying in the bring-up shell"'
    end = text.rfind(end_marker)
    begin = text.rfind('\nif [ -n "$root" ]', 0, end)
    if begin < 0 or end < 0 or begin >= end:
        sys.exit("could not locate the root mount/switch block using its stable anchors in " + path)
    begin += 1
    replacement = r'''# XUN_PERSISTENT_USERDATA_V2
if [ -n "$root" ]; then
    mkdir -p /newroot
    if mount -t ext4 -o rw,noatime "$root" /newroot; then
        init=
        for i in /sbin/init /usr/lib/systemd/systemd; do
            if [ -x "/newroot$i" ] || [ -L "/newroot$i" ]; then
                init=$i
                break
            fi
        done
        if [ -n "$init" ]; then
            log "root filesystem on $root is mounted read-write for persistent system and user data; /tmp and /run will use RAM; starting $init in 10 s (run 'stay' on USB serial to stop)"
            sleep 10
            if [ ! -e /tmp/stay ]; then
                mkdir -p /newroot/tmp /newroot/dev /newroot/proc /newroot/sys
                moves_ok=1
                if [ -n "$sd" ]; then
                    mkdir -p /newroot/mnt/sdcard
                    mount --move /sd /newroot/mnt/sdcard || moves_ok=0
                fi
                # Preserve initramfs services and hand their mounts to the new root.
                mount --move /tmp /newroot/tmp || moves_ok=0
                mount --move /proc /newroot/proc || moves_ok=0
                mount --move /sys /newroot/sys || moves_ok=0
                if [ -n "$shell_loop" ]; then
                    pkill -P "$shell_loop"
                    kill "$shell_loop"
                fi
                mount --move /dev /newroot/dev || moves_ok=0
                if [ "$moves_ok" -eq 1 ]; then
                    exec switch_root /newroot "$init"
                fi
                log "could not move all initramfs mounts; staying in recovery shell"
            fi
        else
            log "$root has no init"
        fi
    else
        log "could not mount $root read-write"
        if command -v e2fsck >/dev/null 2>&1 && command -v dumpe2fs >/dev/null 2>&1; then
            log "running dumpe2fs -h and e2fsck -n on $root (read-only, no writes) for diagnostics"
            dumpe2fs -h "$root" 2>&1 | while IFS= read -r dline; do
                log "dumpe2fs: $dline"
            done
            e2fsck -n "$root" 2>&1 | head -n 100 | while IFS= read -r eline; do
                log "e2fsck: $eline"
            done
        else
            log "e2fsck/dumpe2fs not available in this initramfs; no on-console diagnostics"
        fi
    fi
fi
'''
    text = text[:begin] + replacement + text[end:]
    with open(path, "w") as f:
        f.write(text)
PYEOF

# Harden the initramfs telnetd: plain `telnetd -l /bin/sh` can report success
# and still never actually bind/listen on :23 (seen as "telnetd started" with
# no :0017 entry in /proc/net/tcp) when /dev/ptmx or devpts isn't ready yet
# for pty allocation. This showed up while debugging the exact mount-failure
# bring-up shell this device kept landing in: the recovery shell's telnet
# access can't be assumed to work just because telnetd didn't error.
# Verified fix pattern (mknod /dev/ptmx if missing, telnetd -F backgrounded,
# explicit /proc/net/tcp listen check, log either way) worked on a separate
# recovery-only initramfs built specifically to debug this; port the same
# fix into the real bring-up init's setup_net() rather than duplicating a
# whole second init script.
python3 - "$INIT" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
    text = f.read()
marker = "# XUN_TELNETD_HARDEN_V1"
if marker not in text:
    old = '''	touch /tmp/udhcpd.leases
	udhcpd /etc/udhcpd.conf
	telnetd -l /bin/sh
	log "network on $ifname: telnet 172.16.42.1"
}'''
    new = '''	touch /tmp/udhcpd.leases
	pkill udhcpd 2>/dev/null
	udhcpd /etc/udhcpd.conf
	# XUN_TELNETD_HARDEN_V1: telnetd needs a pty to allocate for the shell it
	# spawns. Without /dev/ptmx (devpts is already mounted earlier in this
	# init) it can exit, or in some busybox builds report started without
	# ever actually binding, leaving nothing listening on :23 despite no
	# error. Run it backgrounded with -F, then verify via /proc/net/tcp{,6}
	# (0017 hex = port 23) instead of trusting the exit status.
	[ -c /dev/ptmx ] || mknod -m 666 /dev/ptmx c 5 2
	pkill telnetd 2>/dev/null
	( exec telnetd -F -p 23 -b 0.0.0.0 -l /bin/sh ) >/tmp/telnetd.log 2>&1 &
	sleep 0.4
	if grep -qE ':0017 ' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
		log "network on $ifname: telnet 172.16.42.1 (telnetd listening on :23)"
	else
		log "network on $ifname: telnetd NOT listening: $(cat /tmp/telnetd.log 2>/dev/null)"
	fi
}'''
    if text.count(old) != 1:
        sys.exit("setup_net() telnetd tail not found exactly once in " + path)
    text = text.replace(old, new, 1)
    with open(path, "w") as f:
        f.write(text)
PYEOF
grep -q "XUN_TELNETD_HARDEN_V1" "$INIT" || {
	echo "failed to patch setup_net() telnetd hardening in $INIT" >&2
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

# The e127de2a CCI patch adds the camera I2C sub-buses but leaves them
# unlabeled; our camera nodes reference them by label.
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
# The actual chip on this board (2-006a, PN=4, REG14=0x64) is a Southchip
# SC89890H, not a genuine TI BQ25890. Two consequences for OTG boost:
#  - the SC89890H will not assert the boost rail while CHG_CFG (REG03[4])
#    is still set, so CHG_CFG must be cleared before OTG_CFG is set, and
#    restored only after OTG_CFG is cleared again;
#  - its VBOOST field (REG0A[7:4]) is 3.9 V + val*100 mV, not the TI
#    4.55 V + val*64 mV TBL_BOOSTV mapping the driver assumes, so TI's
#    idx 0x7 only yields ~4.6 V here; idx 0xb (REG0A=0xb3) gives 5.0 V.
BQ_CHG=$SRC/drivers/power/supply/bq25890_charger.c
if ! grep -q 'SC89890H' "$BQ_CHG"; then
	python3 - "$BQ_CHG" <<'PYEOF'
import sys
path = sys.argv[1]
s = open(path).read()

old_fn = '''static int bq25890_set_otg_cfg(struct bq25890_device *bq, u8 val)
{
	int ret;

	ret = bq25890_field_write(bq, F_OTG_CFG, val);
	if (ret < 0)
		dev_err(bq->dev, "Error switching to boost/charger mode: %d\\n", ret);

	return ret;
}'''
new_fn = '''static int bq25890_set_otg_cfg(struct bq25890_device *bq, u8 val)
{
	int ret;

	/*
	 * SC89890H quirk: the chip blocks the OTG boost converter while
	 * CHG_CONFIG (F_CHG_CFG) is still set, unlike a real BQ25890.
	 * Drop it before enabling boost and put it back once boost is off.
	 */
	if (bq->is_bq2589x && val) {
		ret = bq25890_field_write(bq, F_CHG_CFG, 0);
		if (ret < 0)
			dev_err(bq->dev, "Error clearing CHG_CFG for OTG: %d\\n", ret);
	}

	ret = bq25890_field_write(bq, F_OTG_CFG, val);
	if (ret < 0)
		dev_err(bq->dev, "Error switching to boost/charger mode: %d\\n", ret);

	if (bq->is_bq2589x && !val) {
		int ret2 = bq25890_field_write(bq, F_CHG_CFG, 1);
		if (ret2 < 0)
			dev_err(bq->dev, "Error restoring CHG_CFG after OTG: %d\\n", ret2);
	}

	return ret;
}'''
assert s.count(old_fn) == 1, "bq25890_set_otg_cfg anchor not found or not unique"
s = s.replace(old_fn, new_fn)

old_anchor = '''	/* initialize currents/voltages and other parameters */
	ret = bq25890_rw_init_data(bq);'''
new_anchor = '''	/*
	 * SC89890H quirk: its VBOOST encoding (REG0A[7:4] = 3.9 V + idx *
	 * 100 mV) does not match the TI TBL_BOOSTV table (4.55 V + idx *
	 * 64 mV) this driver uses to turn a requested boost voltage into a
	 * register index, so the computed index undershoots the real
	 * voltage. Force idx 0xb (REG0A = 0xb3) directly for a real 5.0 V
	 * OTG rail, overriding whatever "ti,boost-voltage" resolved to.
	 */
	if (bq->is_bq2589x)
		bq->init_data.boostv = 0xb;

	/* initialize currents/voltages and other parameters */
	ret = bq25890_rw_init_data(bq);'''
assert s.count(old_anchor) == 1, "bq25890_rw_init_data anchor not found or not unique"
s = s.replace(old_anchor, new_anchor)

open(path, "w").write(s)
PYEOF
	grep -q 'SC89890H' "$BQ_CHG" || {
		echo "failed to apply SC89890H OTG boost quirk to $BQ_CHG" >&2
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

# --- board files ---------------------------------------------------------
cp "$ROOT/kernel-dts/sm6225-xiaomi-xun.dts" "$SRC/$DTS_DIR/"

# Optional FT8203 "mouse simulation" touch-reporting mode (relative
# REL_X/REL_Y + BTN_LEFT instead of absolute touchscreen coordinates).
# Selected via the workflow_dispatch "Touch mode" input; the driver also
# exposes this as a runtime-switchable module param
# (/sys/module/ft8203_spi/parameters/mouse_mode), so this just sets the
# boot-time default.
if [ "${TOUCH_MODE:-absolute}" = "mouse" ]; then
	echo "Enabling ft8203_spi.mouse_mode=1 in bootargs (TOUCH_MODE=mouse)"
	sed -i 's/\(bootargs = "[^"]*\)"/\1 ft8203_spi.mouse_mode=1"/' \
		"$SRC/$DTS_DIR/sm6225-xiaomi-xun.dts"
fi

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
grep -q 'ft8203-spi' "$TS/Makefile" ||
	echo 'obj-$(CONFIG_TOUCHSCREEN_FT8203)	+= ft8203-spi.o' >>"$TS/Makefile"

grep -q 'sm6225-xiaomi-xun.dtb' "$SRC/$DTS_DIR/Makefile" ||
	echo 'dtb-$(CONFIG_ARCH_QCOM) += sm6225-xiaomi-xun.dtb' >>"$SRC/$DTS_DIR/Makefile"

# --- initramfs ------------------------------------------------------------
BUSYBOX=$ROOT/tools/bin/busybox.static
# Filesystem recovery must be possible before switch_root: apk and the Alpine
# rootfs do not exist yet in this BusyBox initramfs. Bundle static AArch64
# e2fsprogs so e2fsck/dumpe2fs/tune2fs/debugfs are available at the recovery
# shell even when userdata itself cannot be mounted.
bash "$ROOT/build-e2fsprogs-initramfs.sh"
E2FS_TOOLS=$ROOT/tools/e2fsprogs-initramfs
[ -x "$E2FS_TOOLS/e2fsck" ] && [ -x "$E2FS_TOOLS/dumpe2fs" ] || {
	echo "static e2fsprogs tools were not built" >&2
	exit 1
}
cat >"$WORK/initramfs.list" <<EOF
dir /bin 755 0 0
file /bin/busybox $BUSYBOX 755 0 0
file /init $ROOT/tapas-bringup/initramfs/init 755 0 0
dir /dev 755 0 0
dir /sbin 755 0 0
dir /etc 755 0 0
nod /dev/console 600 0 0 c 5 1
EOF
# Copy all static e2fsprogs executables and their mkfs/fsck aliases into the
# early userspace. Keep mke2fs.conf beside them for correct ext4 defaults.
for f in "$E2FS_TOOLS"/*; do
	[ -e "$f" ] || [ -L "$f" ] || continue
	name=${f##*/}
	if [ -L "$f" ]; then
		echo "slink /sbin/$name $(readlink "$f") 777 0 0" >>"$WORK/initramfs.list"
	elif [ -f "$f" ]; then
		echo "file /sbin/$name $f 755 0 0" >>"$WORK/initramfs.list"
	fi
done
echo "file /etc/mke2fs.conf $E2FS_TOOLS/mke2fs.conf 644 0 0" >>"$WORK/initramfs.list"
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
make -C "$SRC" O="$KO" ARCH=arm64 LLVM=1 -j"$(nproc)" Image qcom/sm6225-xiaomi-xun.dtb 2>&1 | tee "$ROOT/build.log"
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
