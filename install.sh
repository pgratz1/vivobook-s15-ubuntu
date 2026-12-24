#!/bin/bash
# Install the Vivobook S 15 audio + camera enablement for one kernel:
#   1. write build/x1e80100-asus-vivobook-s15-<KVER>.dtb into the .dtbauto
#      section of /boot/vmlinuz-<KVER> (backup in /var/backups/x1e/)
#   2. install the ALSA UCM profile and fix the DMI dispatcher
# Must run as root:  sudo ./install.sh [KVER]
# Re-runnable: does nothing for parts that are already in place.
#   sudo ./install.sh --hook     also install /etc/kernel/postinst.d hook so a
#                                kernel upgrade gets the DTB automatically
#   sudo ./install.sh --restore  restore pristine vmlinuz + UCM dispatcher
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
OWNER="${SUDO_USER:-$(stat -c %U "$HERE")}"
UCM=/usr/share/alsa/ucm2/Qualcomm/x1e80100
DISP="$UCM/x1e80100.conf"

restore() {
	python3 "$HERE/patch-vmlinuz-dtb.py" --vmlinuz "/boot/vmlinuz-$KVER" --restore --yes || true
	latest=$(ls -1t "$DISP".orig-* 2>/dev/null | head -1 || true)
	if [ -n "$latest" ]; then cp -a "$latest" "$DISP"; rm -f "$UCM"/ASUS-Vivobook-S15*.conf; echo "UCM dispatcher restored from $latest"; fi
	rm -f /etc/kernel/postinst.d/zz-x1e-vivobook-dtb
	echo "restored; reboot to run the stock device tree"
}

install_hook() {
	cat > /etc/kernel/postinst.d/zz-x1e-vivobook-dtb <<HOOK
#!/bin/sh
# Re-apply the Vivobook S 15 DTB (audio + camera) after a kernel install.
KVER="\$1"
case "\$KVER" in *qcom-x1e) ;; *) exit 0 ;; esac
[ -f "/boot/vmlinuz-\$KVER" ] || exit 0
su -s /bin/bash "$OWNER" -c "$HERE/build-dtb.sh \$KVER" || { echo "x1e-vivobook: DTB build failed for \$KVER" >&2; exit 0; }
"$HERE/install.sh" "\$KVER" || echo "x1e-vivobook: install failed for \$KVER" >&2
HOOK
	chmod +x /etc/kernel/postinst.d/zz-x1e-vivobook-dtb
	echo "hook installed: /etc/kernel/postinst.d/zz-x1e-vivobook-dtb"
}

KVER="$(uname -r)"; HOOK=0; RESTORE=0
for a in "$@"; do case "$a" in --hook) HOOK=1 ;; --restore) RESTORE=1 ;; *) KVER="$a" ;; esac; done
[ "$RESTORE" = 1 ] && { restore; exit 0; }

DTB="$HERE/build/x1e80100-asus-vivobook-s15-$KVER.dtb"
IMG="/boot/vmlinuz-$KVER"
[ -f "$DTB" ] || { echo "no built DTB for $KVER: run ./build-dtb.sh $KVER first (as the normal user)" >&2; exit 1; }
[ -f "$IMG" ] || { echo "no kernel image $IMG" >&2; exit 1; }

# 1. kernel image: patch only if the section does not already hold this DTB
if python3 - "$IMG" "$DTB" "$HERE/patch-vmlinuz-dtb.py" <<'PY'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("pvd", sys.argv[3]); pvd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pvd)
img = open(sys.argv[1], "rb").read(); dtb = open(sys.argv[2], "rb").read()
t = pvd.find_targets(img)
sys.exit(0 if t and all(img[s["rawptr"]:s["rawptr"]+len(dtb)] == dtb for s, _, _ in t) else 1)
PY
then echo "$IMG: already carries the current DTB"
else python3 "$HERE/patch-vmlinuz-dtb.py" --vmlinuz "$IMG" --dtb "$DTB" --yes
fi

# 2. UCM profile + dispatcher
[ -f "$DISP" ] || { echo "UCM dispatcher not found: $DISP" >&2; exit 1; }
changed=0
for f in ASUS-Vivobook-S15.conf ASUS-Vivobook-S15-Speaker.conf ASUS-Vivobook-S15-Headphones.conf; do
	cmp -s "$HERE/ucm/$f" "$UCM/$f" || { install -m 0644 "$HERE/ucm/$f" "$UCM/$f"; changed=1; }
done
if ! grep -q 'ASUS-Vivobook-S15.conf' "$DISP" || grep -q 'Zenbook A14|Vivobook S 15' "$DISP"; then
	cp -a "$DISP" "$DISP.orig-$(date +%Y%m%d-%H%M%S)"
	if ! grep -q 'ASUS-Vivobook-S15.conf' "$DISP"; then
		awk '/^If\.LENOVOT14s \{/ && !done { print "If.ASUSVivobookS15 {"; print "\tCondition {"; print "\t\tType RegexMatch"; print "\t\tString \"${var:DMI_info}\""; print "\t\tRegex \"ASUSTeK COMPUTER.*ASUS Vivobook S 15\""; print "\t}"; print "\tTrue.Include.vivobook.File \"/Qualcomm/x1e80100/ASUS-Vivobook-S15.conf\""; print "}"; print ""; done=1 } { print }' "$DISP" > "$DISP.new" && mv "$DISP.new" "$DISP"
	fi
	# only one If branch may match: drop the Vivobook from the T14s regex
	sed -i 's/(Zenbook A14|Vivobook S 15)/(Zenbook A14)/' "$DISP"
	changed=1
fi
[ "$changed" = 1 ] && echo "UCM profile installed/updated in $UCM" || echo "UCM profile already in place"

[ "$HOOK" = 1 ] && install_hook
echo
echo "done for $KVER. Reboot, then run ./verify.sh"
