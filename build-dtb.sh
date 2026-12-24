#!/bin/bash
# Build the patched Vivobook S 15 DTB for one kernel version: stock DTB of
# that kernel + overlay/*.dtsi, symbols stripped so it fits the .dtbauto
# section of vmlinuz.  No root needed.  Needs: cpp, dtc, fdtoverlay, fdtput,
# linux-headers-<kver> (for dt-bindings headers).
#
#   ./build-dtb.sh [KVER]      -> build/x1e80100-asus-vivobook-s15-<KVER>.dtb
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
KVER="${1:-$(uname -r)}"
STOCK="/lib/firmware/$KVER/device-tree/qcom/x1e80100-asus-vivobook-s15.dtb"
INC="/usr/src/linux-headers-$KVER/include"
OUT="$HERE/build/x1e80100-asus-vivobook-s15-$KVER.dtb"
[ -f "$STOCK" ] || { echo "stock DTB not found: $STOCK" >&2; exit 1; }
[ -d "$INC/dt-bindings" ] || { echo "dt-bindings headers not found: $INC (install linux-headers-$KVER)" >&2; exit 1; }
for t in cpp dtc fdtoverlay fdtput; do command -v $t >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$HERE/build"
{
	echo '/dts-v1/;'
	echo '/plugin/;'
	for f in "$HERE"/overlay/[0-9][0-9]-*.dtsi; do echo "/* ===== $(basename "$f") ===== */"; cat "$f"; done
} > "$T/overlay.dts"
cpp -nostdinc -I "$INC" -undef -D__DTS__ -x assembler-with-cpp -P -o "$T/overlay.pp.dts" "$T/overlay.dts"
dtc -q -@ -I dts -O dtb -o "$T/overlay.dtbo" "$T/overlay.pp.dts"
fdtoverlay -i "$STOCK" -o "$T/merged.dtb" "$T/overlay.dtbo"
for n in /__symbols__ /__fixups__ /__local_fixups__; do fdtput -r "$T/merged.dtb" "$n" 2>/dev/null || true; done
dtc -q -I dtb -O dtb -o "$OUT" "$T/merged.dtb"
cp "$T/overlay.dtbo" "$HERE/build/vivobook-s15-$KVER.dtbo"

dtc -q -I dtb -O dts "$OUT" > "$T/final.dts"
ok=1
chk() { local n; n=$(grep -c -- "$2" "$T/final.dts" || true); printf '  %-34s %s\n' "$1" "$n"; [ "$n" -ge "$3" ] || ok=0; }
echo "built: $OUT ($(stat -c %s "$OUT") bytes; stock $(stat -c %s "$STOCK"))"
chk "sound card node" 'qcom,x1e80100-sndcard' 1
chk "WSA8845 speaker amps" 'sdw20217020400' 2
chk "WCD9385 codec" 'qcom,wcd9385-codec' 1
chk "OV02C10 sensor" 'ovti,ov02c10' 1
chk "pm8010 camera PMIC" 'qcom,pm8010-rpmh-regulators' 1
chk "symbols stripped (expect 0)" '__symbols__' 0
[ "$(grep -c '__symbols__' "$T/final.dts" || true)" -eq 0 ] || ok=0
[ "$ok" = 1 ] || { echo "verification FAILED" >&2; exit 1; }
echo "verification OK"
