#!/bin/sh
# Build a Debian install image for the xun tablet. Separate from, and leaves
# untouched, the Alpine path (make-install-image.sh).
#
#   ./build/debian/make-debian-image.sh
#   DESKTOP=XFCE ./build/debian/make-debian-image.sh
#
# Variables: DESKTOP ("KDE Plasma Desktop" (default), XFCE, GNOME,
# "GNOME (Debloated)"), SUITE (trixie, forky), SENSORS (1, 0), SIZE (64G),
# MIRROR, LOCALE, TZ_NAME, KB_LAYOUT.
# Needs Docker; registers qemu-aarch64 binfmt if the host is not arm64.
set -eu
BUILD=$(cd "$(dirname "$0")/.." && pwd)
OUT=$BUILD/out
SUITE=${SUITE:-trixie}
mkdir -p "$OUT"

if ! docker run --rm --platform linux/arm64 "debian:$SUITE" uname -m 2>/dev/null |
	grep -q aarch64; then
	echo "registering aarch64 binfmt handlers..."
	docker run --rm --privileged multiarch/qemu-user-static --reset -p yes
fi

# build/ is mounted read-only; only build/out is written.
docker run --rm --privileged --platform linux/arm64 \
	-v "$BUILD:/src:ro" -v "$OUT:/out" \
	-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
	-e SUITE="$SUITE" -e DESKTOP="${DESKTOP:-KDE Plasma Desktop}" \
	-e SENSORS="${SENSORS:-1}" -e SIZE="${SIZE:-64G}" \
	${MIRROR:+-e MIRROR="$MIRROR"} ${LOCALE:+-e LOCALE="$LOCALE"} \
	${TZ_NAME:+-e TZ_NAME="$TZ_NAME"} ${KB_LAYOUT:+-e KB_LAYOUT="$KB_LAYOUT"} \
	"debian:$SUITE" bash /src/debian/image-inner.sh
