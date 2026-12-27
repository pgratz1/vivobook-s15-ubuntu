#!/bin/bash
# Rebuild Ubuntu's sddm package with the upstream greeter fix (see README,
# "Display manager: SDDM login race").
#
#   sudo sddm/build-sddm.sh deps      # install build dependencies (root)
#        sddm/build-sddm.sh build     # fetch source, add patch, build .deb (user)
#   sudo sddm/build-sddm.sh install   # dpkg -i the resulting sddm .deb (root)
#
# The local version is <ubuntu version>+local1: newer than what is installed,
# older than any future Ubuntu upload, so a normal apt upgrade replaces it.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
WORK=$REPO/build/sddm
PATCH=$HERE/greeter-dont-quit-on-last-window-closed.patch
POOL=http://archive.ubuntu.com/ubuntu/pool/universe/s/sddm
LOCAL_SUFFIX=+local1
JOBS=${JOBS:-4}          # keep the build modest on memory

die() { echo "error: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run this step with sudo"; }
need_user() { [ "$(id -u)" != 0 ] || die "run the build step as your normal user, not root"; }

# Installed sddm version, e.g. 0.21.0+git20250502.4fe234b-2ubuntu3
installed_version() { dpkg-query -W -f='${Version}' sddm 2>/dev/null; }

do_deps() {
	need_root
	apt-get install --no-install-recommends -y \
		build-essential fakeroot dpkg-dev debhelper pkg-kde-tools cmake pkgconf \
		libpam0g-dev libsystemd-dev systemd-dev libxau-dev libxcb-xkb-dev libxcb1-dev \
		libxkbcommon-dev python3-docutils qt6-base-dev qt6-declarative-dev qt6-tools-dev \
		qml6-module-qtqml-workerscript qml6-module-qtquick-window
}

do_build() {
	need_user
	local ver base rel upstream dsc orig debtar src
	ver=$(installed_version); [ -n "$ver" ] || die "sddm is not installed"
	case $ver in *"$LOCAL_SUFFIX") die "installed sddm is already the local build ($ver)";; esac
	upstream=${ver%-*}; rel=${ver##*-}
	dsc=sddm_${ver}.dsc; orig=sddm_${upstream}.orig.tar.gz; debtar=sddm_${ver}.debian.tar.xz

	mkdir -p "$WORK/dl"; cd "$WORK/dl"
	for f in $dsc $orig $debtar; do
		[ -s "$f" ] || { echo "fetching $f"; curl -sfL --max-time 300 -O "$POOL/$f" || die "download failed: $POOL/$f (version no longer in the pool? try https://launchpad.net/ubuntu/+source/sddm)"; }
	done
	echo "verifying checksums"
	grep -A3 '^Checksums-Sha256:' "$dsc" | tail -n +2 | awk 'NF==3 {print $1"  "$3}' | sha256sum -c --quiet

	cd "$WORK"; rm -rf src; dpkg-source -x --no-check "dl/$dsc" src >/dev/null
	src=$WORK/src; cd "$src"
	dpkg-checkbuilddeps || die "missing build dependencies: run  sudo $0 deps"

	echo "adding patch"
	cp "$PATCH" debian/patches/
	echo "$(basename "$PATCH")" >> debian/patches/series
	dpkg-source --before-build . >/dev/null   # applies the new patch, fails loudly if it does not fit

	local name email
	name=$(git -C "$REPO" config user.name 2>/dev/null || true);  name=${DEBFULLNAME:-${name:-Local build}}
	email=$(git -C "$REPO" config user.email 2>/dev/null || true); email=${DEBEMAIL:-${email:-root@localhost}}
	{
		printf 'sddm (%s%s) %s; urgency=medium\n\n' "$ver" "$LOCAL_SUFFIX" "$(lsb_release -sc 2>/dev/null || echo unstable)"
		printf '  * Local rebuild: add greeter-dont-quit-on-last-window-closed.patch\n'
		printf '    (upstream commit da0b64d). Keeps the greeter alive until the daemon\n'
		printf '    stops it, so its compositor teardown cannot race the user session'"'"'s\n'
		printf '    VT switch (30 s login stall, then kicked back to a new greeter).\n\n'
		printf ' -- %s <%s>  %s\n\n' "$name" "$email" "$(date -R)"
		cat debian/changelog
	} > debian/changelog.new && mv debian/changelog.new debian/changelog

	echo "building (this takes a few minutes)"
	DEB_BUILD_OPTIONS="nocheck parallel=$JOBS" dpkg-buildpackage -B -uc -us -j"$JOBS" 2>&1 | tail -15
	ls -la "$WORK"/sddm_*"$LOCAL_SUFFIX"_*.deb
	echo; echo "built. install with:  sudo $0 install"
}

do_install() {
	need_root
	local deb
	deb=$(ls -t "$WORK"/sddm_*"$LOCAL_SUFFIX"_*.deb 2>/dev/null | head -1)
	[ -n "$deb" ] || die "no built package in $WORK; run the build step first"
	dpkg -i "$deb"
	echo
	echo "installed $(installed_version). Takes effect at the next SDDM start (reboot, or"
	echo "'systemctl restart sddm' from a text console when nobody is logged in)."
	echo "A future Ubuntu sddm upload replaces this automatically; to go back now:"
	echo "  sudo apt-get install --reinstall sddm=$(apt-cache policy sddm | awk '/Candidate:/ {print $2}')"
}

case ${1:-} in
	deps) do_deps ;;
	build) do_build ;;
	install) do_install ;;
	*) sed -n '2,10p' "$0"; exit 1 ;;
esac
