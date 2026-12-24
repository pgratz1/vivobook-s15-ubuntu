#!/bin/bash
# Post-reboot checks for the Vivobook S 15 audio + camera enablement (no root).
echo "== device tree live"; test -d /proc/device-tree/sound && echo "ok   sound node present" || echo "FAIL no /sound node: the patched DTB is not what booted"
grep -q okay /proc/device-tree/soc@0/isp@acb7000/status 2>/dev/null && echo "ok   camss enabled" || echo "FAIL camss not enabled"
echo "== sound card"; aplay -l 2>/dev/null | grep -q 'X1E80100-ASUS-Vivobook-S15' && { echo "ok   card registered"; aplay -l | grep '^card'; } || echo "FAIL no X1E80100-ASUS-Vivobook-S15 card (journalctl -k | grep -iE 'sndcard|wsa|wcd|soundwire')"
echo "== UCM"; alsaucm -c X1E80100-ASUS-Vivobook-S15 list _verbs 2>&1 | sed 's/^/     /'
echo "== PipeWire"; wpctl status 2>/dev/null | sed -n '/Audio/,/Video/p' | grep -E 'Sinks|Sources|Speaker|Headphone|Mic|auto_null|Dummy|\*' | sed 's/^/     /'
echo "== camera"; ls /dev/media* /dev/v4l-subdev* 2>/dev/null | tr '\n' ' '; echo; for s in /sys/class/video4linux/v4l-subdev*; do [ -e "$s/name" ] && echo "     $(basename $s): $(cat $s/name)"; done 2>/dev/null; grep -c ov02c10 /sys/class/video4linux/*/name 2>/dev/null | grep -q ':1' && echo "ok   ov02c10 subdev present" || echo "FAIL no ov02c10 subdev (journalctl -k | grep -iE 'cci|camss|ov02c10|csiphy')"
command -v cam >/dev/null && cam -l 2>/dev/null | sed 's/^/     /' || echo "     (install libcamera-tools for 'cam -l')"
echo "== kernel log (audio/camera)"; journalctl -k -b --no-pager 2>/dev/null | grep -iE 'sndcard|wsa884|wcd938|soundwire|camss|cci|ov02c10|csiphy|va_macro' | grep -iE 'error|fail|timeout|-[0-9]+\b|probe' | head -20 | sed 's/^/     /'
