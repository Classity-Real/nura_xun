#!/bin/bash
# Download everything the xun port needs but does not keep in the repository:
# the kernel tarball, the SM6225 patches, the tapas bring-up tree and its boot
# image, the Alpine tooling for the rootfs, and the tools used to regenerate
# the panel driver and the audio topology.
#
# Everything lands where build-xun.sh and the scripts expect it, and existing
# files are kept, so re-running only fetches what is missing.
#
# Firmware is not here: it is pulled from the tablet itself, see docs/BUILD.md.
set -eu
ROOT=$(cd "$(dirname "$0")" && pwd)
SRC=$ROOT/src
DL=$ROOT/downloads
mkdir -p "$SRC/patches" "$DL" "$ROOT/tools/bin" "$ROOT/tapas-images" \
	"$ROOT/rootfs-work"

KERNEL=7.2.1
# Os espelhos podem ser trocados por variáveis de ambiente (o GitHub Actions
# usa os oficiais, mais rápidos fora da China).
KERNEL_URL=${KERNEL_URL:-"https://mirrors.tuna.tsinghua.edu.cn/kernel/v7.x/linux-$KERNEL.tar.xz"}
SM6225_URL="https://gitlab.postmarketos.org/sm6225-mainline/kernels/linux-v.$KERNEL"
ALPINE_URL=${ALPINE_URL:-"https://mirrors.tuna.tsinghua.edu.cn/alpine/latest-stable"}

# Commits of the sm6225-mainline stable-sm6225 branch that the plain kernel
# tarball needs to support xun, applied in this order. They are SM6225 SoC
# support (DPU/DSI/DSC, GPU, remoteprocs, GENI, WCN3990, PMIC). Patches for
# later kernels (ae725a2c, b8463e4b) do not apply to 7.2.1.
SM6225_COMMITS="
650f459de5b9eb6f4f73728fd935d34677074965
8b6545f79b5ff3e589436c0746fc3014739dc12c
f5a976a8334c7563137352eaafe8d49a2a3b8c6a
e127de2a6297931b1abce1fb5b13a415163c325e
"

# Bring-up tree for the Redmi Note 12 4G (tapas): its initramfs init, v4 boot
# shim and kernel base config are the starting point of this port.
TAPAS_REPO=https://github.com/Sype0/pmos-tapas.git
TAPAS_REV=5dee84cc5d7939a1042cf9daf2a21e67ab5c3579
TAPAS_IMAGE_URL=https://github.com/Sype0/pmos-tapas/releases/download/latest/boot-tapas-safe.img

# Generates a mainline DRM panel driver from a stock DSI panel node; used once
# to produce kernel-panel/*.c.
PANELGEN_REPO=https://github.com/msm8916-mainline/linux-mdss-dsi-panel-driver-generator.git
PANELGEN_REV=28c4df25628f6241ce925af15637a443ea2b3bb5

# AudioReach m4 macros; mktplg.sh builds the sound card topology from them.
AUDIOREACH_REPO=https://github.com/linux-msm/audioreach-topology.git
AUDIOREACH_REV=d6bb205aca5f4b8fa6b2f44cf8b5f6a081cbf037

# FT8203 over GENI SPI, the reference the touch driver started from.
FTP8203_REPO=https://github.com/RigoLigoRLC/unixnu-nativefocaltechtouch.git

fetch() { # fetch <url> <file>
	[ -s "$2" ] && return 0
	echo "fetching $2"
	curl -L --fail --retry 3 --progress-bar -o "$2.part" "$1"
	mv "$2.part" "$2"
}

# --- kernel and SM6225 support -------------------------------------------
fetch "$KERNEL_URL" "$SRC/linux-$KERNEL.tar.xz"
if [ ! -d "$SRC/linux-$KERNEL" ]; then
	echo "extracting linux-$KERNEL"
	tar -xJf "$SRC/linux-$KERNEL.tar.xz" -C "$SRC"
fi
for sha in $SM6225_COMMITS; do
	fetch "$SM6225_URL/-/commit/$sha.patch" "$SRC/patches/${sha:0:8}.patch"
done

# --- tapas bring-up tree and its boot image (source of the shim) ---------
if [ ! -d "$ROOT/tapas-bringup" ]; then
	git clone "$TAPAS_REPO" "$ROOT/tapas-bringup"
	git -C "$ROOT/tapas-bringup" checkout -q "$TAPAS_REV"
fi
fetch "$TAPAS_IMAGE_URL" "$ROOT/tapas-images/boot-tapas-safe.img"

# --- tools ----------------------------------------------------------------
[ -d "$DL/panel-generator" ] ||
	git clone "$PANELGEN_REPO" "$DL/panel-generator"
git -C "$DL/panel-generator" checkout -q "$PANELGEN_REV"
[ -d "$DL/audioreach-topology" ] ||
	git clone "$AUDIOREACH_REPO" "$DL/audioreach-topology"
git -C "$DL/audioreach-topology" checkout -q "$AUDIOREACH_REV"
[ -d "$DL/ft8203-reference" ] ||
	git clone "$FTP8203_REPO" "$DL/ft8203-reference"

# --- Alpine bits the rootfs needs ----------------------------------------
# busybox-static goes into the kernel initramfs and must be aarch64 (the
# tablet is SM6225). An x86_64 busybox here produces "No working init found"
# on device because the kernel cannot exec the shebang interpreter.
# apk-tools-static runs on the build host and stays x86_64.
alpine_pkg() { # alpine_pkg <arch> <name>  -> the .apk file name on the mirror
	curl -s "$ALPINE_URL/main/$1/" | grep -o "$2-[0-9][^\"]*\.apk" | head -n1
}

need_busybox=1
if [ -x "$ROOT/tools/bin/busybox.static" ]; then
	# Reject a previously cached host-arch binary so the next build actually
	# picks up the aarch64 one after this fix lands.
	if file "$ROOT/tools/bin/busybox.static" 2>/dev/null | grep -Eq 'ARM aarch64|ARM64|AArch64'; then
		need_busybox=0
	else
		echo "replacing non-aarch64 busybox.static (wrong arch for initramfs)"
		rm -f "$ROOT/tools/bin/busybox.static" "$ROOT/tools/busybox-static.apk"
	fi
fi
if [ "$need_busybox" = 1 ]; then
	pkg=$(alpine_pkg aarch64 busybox-static)
	[ -n "$pkg" ] || { echo "could not find aarch64 busybox-static on $ALPINE_URL" >&2; exit 1; }
	fetch "$ALPINE_URL/main/aarch64/$pkg" "$ROOT/tools/busybox-static.apk"
	tar -xzf "$ROOT/tools/busybox-static.apk" -C "$ROOT/tools" bin/busybox.static
	chmod 755 "$ROOT/tools/bin/busybox.static"
	file "$ROOT/tools/bin/busybox.static" | grep -Eq 'ARM aarch64|ARM64|AArch64' || {
		echo "busybox.static is not aarch64 after extract" >&2
		file "$ROOT/tools/bin/busybox.static" >&2
		exit 1
	}
fi
# The initramfs needs telnetd before the Linux root partition is mounted.
# Alpine ships telnetd in busybox-extras (aarch64, dynamically linked), so
# include that binary and its musl loader/runtime alongside busybox-static.
TELNETD_ROOT=$ROOT/tools/telnetd-root
mkdir -p "$TELNETD_ROOT"
if [ ! -x "$TELNETD_ROOT/bin/busybox-extras" ] ||
   [ ! -e "$TELNETD_ROOT/lib/ld-musl-aarch64.so.1" ] ||
   [ ! -e "$TELNETD_ROOT/lib/libc.musl-aarch64.so.1" ]; then
	pkg=$(alpine_pkg aarch64 busybox-extras)
	[ -n "$pkg" ] || { echo "could not find aarch64 busybox-extras on $ALPINE_URL" >&2; exit 1; }
	fetch "$ALPINE_URL/main/aarch64/$pkg" "$ROOT/tools/busybox-extras.apk"
	pkg=$(alpine_pkg aarch64 musl)
	[ -n "$pkg" ] || { echo "could not find aarch64 musl on $ALPINE_URL" >&2; exit 1; }
	fetch "$ALPINE_URL/main/aarch64/$pkg" "$ROOT/tools/musl.apk"
	tar -xzf "$ROOT/tools/busybox-extras.apk" -C "$TELNETD_ROOT" bin/busybox-extras
	tar -xzf "$ROOT/tools/musl.apk" -C "$TELNETD_ROOT" \
		lib/ld-musl-aarch64.so.1 lib/libc.musl-aarch64.so.1
	chmod 755 "$TELNETD_ROOT/bin/busybox-extras"
fi
file "$TELNETD_ROOT/bin/busybox-extras" | grep -Eq 'ARM aarch64|ARM64|AArch64' || {
	echo "busybox-extras is not an aarch64 binary" >&2
	file "$TELNETD_ROOT/bin/busybox-extras" >&2
	exit 1
}
test -e "$TELNETD_ROOT/lib/ld-musl-aarch64.so.1"
test -e "$TELNETD_ROOT/lib/libc.musl-aarch64.so.1"

# Full ext4 repair utility for the initramfs. e2fsck is dynamically linked;
# stage its runtime libraries so repair is available before Linux is mounted.
E2FS_ROOT=$ROOT/tools/e2fsck-root
mkdir -p "$E2FS_ROOT"
# e2fsck is dynamically linked. Stage every runtime package it needs,
# including util-linux's split libuuid/libblkid packages and libeconf.
# Extract on every run so cached partial staging trees are repaired.
for name in e2fsprogs e2fsprogs-libs libcom_err libuuid libblkid libeconf; do
	pkg=$(alpine_pkg aarch64 "$name")
	[ -n "$pkg" ] || { echo "could not find aarch64 $name on $ALPINE_URL" >&2; exit 1; }
	fetch "$ALPINE_URL/main/aarch64/$pkg" "$ROOT/tools/$name.apk"
	tar -xzf "$ROOT/tools/$name.apk" -C "$E2FS_ROOT"
done
[ -x "$E2FS_ROOT/sbin/e2fsck" ] || { echo "e2fsck missing from initramfs staging tree" >&2; exit 1; }
file "$E2FS_ROOT/sbin/e2fsck" | grep -Eq 'ARM aarch64|ARM64|AArch64' || {
	echo "e2fsck is not an aarch64 binary" >&2
	file "$E2FS_ROOT/sbin/e2fsck" >&2
	exit 1
}
for soname in libcom_err.so.2 libuuid.so.1 libblkid.so.1 libeconf.so.0 libext2fs.so.2 libe2p.so.2; do
	find "$E2FS_ROOT/lib" "$E2FS_ROOT/usr/lib" -name "$soname" -print -quit 2>/dev/null | grep -q . || {
		echo "missing e2fsck runtime library $soname after staging" >&2
		exit 1
	}
done

fetch "$ALPINE_URL/main/x86_64/$(alpine_pkg x86_64 apk-tools-static)" \
	"$ROOT/rootfs-work/apk-tools.apk"
if [ ! -s "$ROOT/rootfs-work/mini.tar.gz" ]; then
	mini=$(curl -s "$ALPINE_URL/releases/aarch64/latest-releases.yaml" |
		grep -o 'alpine-minirootfs-[0-9.]*-aarch64\.tar\.gz' | head -n1)
	fetch "$ALPINE_URL/releases/aarch64/$mini" "$ROOT/rootfs-work/mini.tar.gz"
fi

echo "sources are in place"
