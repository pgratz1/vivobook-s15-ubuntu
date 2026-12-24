#!/bin/bash
# Fn hotkeys, keyboard backlight and Fn-lock for the ASUS Vivobook S 15
# (S5507QA): builds and installs the hid-asus-ec driver as a DKMS module so it
# is rebuilt for every new kernel, loads it, and lets it take the keyboard
# (I2C HID 0B05:4543) over from hid-generic.
#
#   sudo ./install.sh              # install for the running kernel
#   sudo ./install.sh --uninstall  # remove everything again
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0 $*" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
NAME=hid-asus-ec
VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$HERE/hid-asus-ec/dkms.conf")
KVER=$(uname -r)
HIDDEV=$(basename /sys/bus/hid/devices/0018:0B05:4543.* 2>/dev/null || true)

driver_of() { basename "$(readlink /sys/bus/hid/devices/$1/driver 2>/dev/null || echo none)"; }

if [ "${1:-}" = "--uninstall" ]; then
    if [ -n "$HIDDEV" ] && [ "$(driver_of "$HIDDEV")" = "$NAME" ]; then
        echo "$HIDDEV" > /sys/bus/hid/drivers/$NAME/unbind
    fi
    modprobe -r "$NAME" 2>/dev/null || true
    dkms remove "$NAME/$VER" --all 2>/dev/null || true
    rm -rf "/usr/src/$NAME-$VER" /etc/modules-load.d/$NAME.conf \
           /etc/udev/rules.d/70-vivobook-s15-kbd-hidraw.rules
    udevadm control --reload
    [ -n "$HIDDEV" ] && echo "$HIDDEV" > /sys/bus/hid/drivers/hid-generic/bind 2>/dev/null || true
    echo "hid-asus-ec removed; keyboard back on $(driver_of "$HIDDEV")"
    exit 0
fi

# 1. build tools and headers
need=()
dpkg -s dkms >/dev/null 2>&1 || need+=(dkms)
dpkg -s build-essential >/dev/null 2>&1 || need+=(build-essential)
[ -e "/lib/modules/$KVER/build/Makefile" ] || need+=("linux-headers-$KVER")
if [ ${#need[@]} -gt 0 ]; then
    echo "installing: ${need[*]}"
    apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${need[@]}"
fi

# 2. DKMS source tree (drop any older installed version first)
for old in $(dkms status "$NAME" 2>/dev/null | sed -n 's|^'"$NAME"'/\([^,]*\),.*|\1|p' | sort -u); do
    dkms remove "$NAME/$old" --all
    rm -rf "/usr/src/$NAME-$old"
done
rm -rf "/usr/src/$NAME-$VER"
mkdir -p "/usr/src/$NAME-$VER"
cp "$HERE"/hid-asus-ec/hid-asus-ec.c "$HERE"/hid-asus-ec/Makefile "$HERE"/hid-asus-ec/dkms.conf "/usr/src/$NAME-$VER/"
dkms add "$NAME/$VER"
dkms install "$NAME/$VER" -k "$KVER"

# 3. load at boot (udev also autoloads it from the HID modalias) + hidraw access
echo "$NAME" > /etc/modules-load.d/$NAME.conf
install -m 0644 "$HERE/70-vivobook-s15-kbd-hidraw.rules" /etc/udev/rules.d/
udevadm control --reload
udevadm trigger --subsystem-match=hidraw

# 4. (re)load now and make sure it owns the keyboard
modprobe -r "$NAME" 2>/dev/null || true
modprobe "$NAME"
if [ -n "$HIDDEV" ]; then
    cur=$(driver_of "$HIDDEV")
    if [ "$cur" != "$NAME" ]; then
        [ "$cur" != none ] && echo "$HIDDEV" > "/sys/bus/hid/drivers/$cur/unbind"
        echo "$HIDDEV" > "/sys/bus/hid/drivers/$NAME/bind"
    fi
fi

echo
echo "=== result ==="
echo "keyboard $HIDDEV driver: $(driver_of "$HIDDEV")"
echo "LED: $(ls -d /sys/class/leds/asus::kbd_backlight 2>/dev/null || echo MISSING)"
echo "fn_lock: $(cat /sys/bus/hid/devices/$HIDDEV/fn_lock 2>/dev/null || echo MISSING)"
grep -B1 -A4 'ASUS EC hotkeys' /proc/bus/input/devices | grep -E 'Name|Handlers' || echo "hotkey input device MISSING"
echo "--- kernel log ---"
dmesg | grep -iE 'asus|0B05:4543' | tail -8
