#!/usr/bin/env python3
# Watch the ASUS Vivobook S 15 keyboard (I2C HID 0B05:4543) for a few seconds:
# prints every raw HID report from its hidraw node and every key event from
# its input node, so Fn-key presses can be identified. Run as root.
# Usage: sudo python3 watch-kbd.py [seconds]   (default 25 s)
import glob, os, select, struct, sys, time

SECS = float(sys.argv[1]) if len(sys.argv) > 1 else 25
HID = "0018:0B05:4543"

def find_nodes():
    nodes = []
    for p in glob.glob("/sys/class/hidraw/hidraw*"):
        if HID in os.path.realpath(p + "/device"):
            nodes.append("/dev/" + os.path.basename(p))
    for p in sorted(glob.glob("/sys/bus/hid/devices/%s.*/input/input*/event*" % HID)):
        nodes.append("/dev/input/" + os.path.basename(p))
    return nodes

nodes = find_nodes()
print("driver:", os.path.basename(os.path.realpath(glob.glob("/sys/bus/hid/devices/%s.*/driver" % HID)[0])))
fds = {}
for path in nodes:
    name = path
    if path.startswith("/dev/input/"):
        try: name += " (%s)" % open("/sys/class/input/%s/device/name" % os.path.basename(path)).read().strip()
        except OSError: pass
    print("watching", name)
    fds[os.open(path, os.O_RDONLY | os.O_NONBLOCK)] = path
EV = struct.Struct("qqHHi")
print("Press Fn+F1 .. Fn+F12 and Fn+Esc now (%.0f s) ..." % SECS, flush=True)
end = time.time() + SECS
while time.time() < end:
    r, _, _ = select.select(list(fds), [], [], 0.2)
    for fd in r:
        data = os.read(fd, 4096)
        path = fds[fd]
        if path.startswith("/dev/hidraw"):
            print("%6.2f RAW  %s" % (end - time.time(), data.hex(" ")), flush=True)
        else:
            for off in range(0, len(data) - EV.size + 1, EV.size):
                s, us, typ, code, val = EV.unpack_from(data, off)
                if typ == 1:  # EV_KEY
                    print("%6.2f KEY  code=%d (0x%x) %s" % (end - time.time(), code, code,
                          {0: "release", 1: "press", 2: "repeat"}.get(val, val)), flush=True)
                elif typ == 4:  # EV_MSC scancode
                    print("%6.2f MSC  scancode=0x%x" % (end - time.time(), val), flush=True)
print("done")
