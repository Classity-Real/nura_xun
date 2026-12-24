#!/bin/bash
# Build an Alpine install image with the selected desktop for the xun tablet.
#
#   ./build/make-install-image.sh [out/xun-install.img] [size]
#
# The rootfs is installed inside an aarch64 Alpine container so package
# scripts run natively (the host needs Docker and a registered qemu-aarch64
# binfmt entry), then wrapped in a sparse ext4 image labelled tapas_root.
# Default size is 90 GiB so the flashed ext4 filesystem already fits the xun Linux partition.
# The backing file is sparse; only populated filesystem blocks consume build storage.
set -eu
cd "$(dirname "$0")"
BASE=$PWD
IMG=${1:-$BASE/out/xun-install.img}
# Accept paths written from either the repository root (build/out/...) or
# this script's directory (out/...), and always resolve them under build/.
case "$IMG" in
	/*) ;;
	build/*) IMG="$BASE/${IMG#build/}" ;;
	*) IMG="$BASE/$IMG" ;;
esac
SIZE=${2:-90G}

if ! docker run --rm --platform linux/arm64 alpine:3.24 uname -m 2>/dev/null |
	grep -q aarch64; then
	echo "registering aarch64 binfmt handlers..."
	docker run --rm --privileged multiarch/qemu-user-static --reset -p yes
fi

mkdir -p "$(dirname "$IMG")"
rm -f "$IMG" "$IMG.sparse"
IMG_REL=${IMG#"$BASE"/}
docker run --rm --platform linux/arm64 \
	-v "$BASE:/build" -w /build \
	-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
	-e DESKTOP="${DESKTOP:-XFCE}" \
	-e SKIP_E2FSCK="${SKIP_E2FSCK:-0}" \
	-e IMG="/build/$IMG_REL" -e SIZE="$SIZE" \
	${MIRROR:+-e MIRROR="$MIRROR"} \
	alpine:3.24 /bin/sh /build/install-image-inner.sh

echo "converting to Android sparse image..."
img2simg "$IMG" "$IMG.sparse"
chown "$(id -u):$(id -g)" "$IMG.sparse"
echo "image: $IMG ($(du -h "$IMG" | cut -f1) on disk, sparse $IMG.sparse $(du -h "$IMG.sparse" | cut -f1))"
