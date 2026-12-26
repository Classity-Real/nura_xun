#!/bin/sh
# Runs inside the arm64 rootfs chroot (trixie only). Trixie has no libssc, and
# its iio-sensor-proxy cannot talk to the ADSP sensor core:
#   - libssc2 and iio-sensor-proxy 3.9 are taken as binaries from forky
#     (their dependencies are all satisfiable from trixie);
#   - hexagonrpcd is rebuilt from forky's source with the port's
#     sns_reg_version patch (build/sensors/hexagonrpcd/0001-*.patch).
# The temporary forky source is removed again.
set -eu
MIRROR=$1
PATCH=$2
export DEBIAN_FRONTEND=noninteractive
work=/var/tmp/sensors
mkdir -p "$work" && cd "$work"

cat >/etc/apt/sources.list.d/xun-forky-tmp.sources <<SRC
Types: deb deb-src
URIs: $MIRROR
Suites: forky
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SRC
printf 'Package: *\nPin: release n=forky\nPin-Priority: -1\n' >/etc/apt/preferences.d/zz-forky-tmp
printf 'Package: libssc2 libssc-bin iio-sensor-proxy\nPin: release n=forky\nPin-Priority: 990\n' \
	>/etc/apt/preferences.d/aa-forky-sensors
apt-get update

apt-get install -y --no-install-recommends libssc2 iio-sensor-proxy

# build hexagonrpcd, then remove everything that was only needed to build it
apt-mark showmanual >manual.before
dpkg-query -W -f '${Package}\n' | sort >pkgs.before
apt-get install -y --no-install-recommends build-essential dpkg-dev debhelper \
	dh-sequence-installsysusers meson
apt-get source hexagonrpc/forky
cd hexagonrpc-*/
cp "$PATCH" debian/patches.xun-sns-reg-version.patch
mkdir -p debian/patches
mv debian/patches.xun-sns-reg-version.patch debian/patches/0001-xun-sns-reg-version.patch
echo 0001-xun-sns-reg-version.patch >>debian/patches/series
patch -p1 <debian/patches/0001-xun-sns-reg-version.patch
mkdir -p .pc && echo 2 >.pc/.version && echo 0001-xun-sns-reg-version.patch >.pc/applied-patches
sed -i '1s/(\([^)]*\))/(\1+xun1)/' debian/changelog
DEB_BUILD_OPTIONS=nocheck dpkg-buildpackage -b -uc -us
cd "$work"
apt-get install -y --no-install-recommends ./hexagonrpcd_*.deb ./libhexagonrpc0.4_*.deb
apt-mark hold hexagonrpcd libhexagonrpc0.4

dpkg-query -W -f '${Package}\n' | sort >pkgs.after
comm -13 pkgs.before pkgs.after | grep -vE '^(hexagonrpcd|libhexagonrpc0\.4)$' >build-only || true
# shellcheck disable=SC2046
[ ! -s build-only ] || apt-get purge -y $(cat build-only)

rm /etc/apt/sources.list.d/xun-forky-tmp.sources /etc/apt/preferences.d/zz-forky-tmp \
	/etc/apt/preferences.d/aa-forky-sensors
apt-get update
cd / && rm -rf "$work"
