#!/bin/bash
# Performance mode for the ASUS Vivobook S 15 (X1E80100) on Ubuntu linux-qcom-x1e.
# power-profiles-daemon has no "performance" here (no ACPI platform profile, no
# EPP on scmi-cpufreq), so this does by hand what that button does elsewhere:
# every ceiling to its maximum, latency-saving power states off, GPU floor up,
# panel at its highest refresh rate. Everything it changes is recorded in
# /run/x1e-performance/state so `off` restores it exactly (a reboot also resets).
#
#   sudo power/performance.sh on          # max ceilings, schedutil, GPU floor 687 MHz, 120 Hz
#   sudo power/performance.sh on --pin    # also pin CPU (performance governor) and GPU (1.25 GHz)
#   sudo power/performance.sh off         # put every setting back
#   sudo power/performance.sh status
#
# Override any tunable on the command line, e.g. sudo GPU_MIN_HZ=925000000 power/performance.sh on
# `on` first runs battery-saver.sh off if that is active; the two are exclusive.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SELF="$HERE/$(basename "$0")"
STATE_DIR=/run/x1e-performance
STATE=$STATE_DIR/state
SAVER_STATE=/run/x1e-battery-saver/state
BAT=/sys/class/power_supply/qcom-battmgr-bat

CMD="${1:-status}"; shift || true
PIN=0
for a in "$@"; do case "$a" in --pin|-p) PIN=1 ;; esac; done
pick() { if [ "$PIN" = 1 ]; then echo "$2"; else echo "$1"; fi; }

# ---- tunables (env overrides win; second value is the --pin one) -------------
CPU_GOVERNOR=${CPU_GOVERNOR:-$(pick schedutil performance)}   # schedutil already ramps in 45 us; performance pins 3.4 GHz
CPU_MIN_KHZ=${CPU_MIN_KHZ:-}                                   # e.g. 1440000 to raise the floor under schedutil (empty = leave)
IDLE_GOVERNOR=${IDLE_GOVERNOR:-menu}                           # menu: lower wake latency than teo
GPU_GOVERNOR=${GPU_GOVERNOR:-$(pick simple_ondemand performance)}
GPU_MIN_HZ=${GPU_MIN_HZ:-687000000}                            # no 300 MHz dips while active (table 300 MHz..1.25 GHz)
ASPM_POLICY=${ASPM_POLICY:-performance}                        # PCIe links stay in L0: NVMe and Wi-Fi latency
PCI_RPM_ON=${PCI_RPM_ON:-1}                                    # no runtime suspend of NVMe / Wi-Fi / root ports
WIFI_PS_OFF=${WIFI_PS_OFF:-1}
REFRESH_MAX=${REFRESH_MAX:-1}                                  # panel to its highest refresh rate at the current resolution
LAPTOP_MODE=${LAPTOP_MODE:-0}
WRITEBACK_CS=${WRITEBACK_CS:-500}                              # kernel default dirty_writeback_centisecs
EXPIRE_CS=${EXPIRE_CS:-3000}                                   # kernel default dirty_expire_centisecs

# ---- helpers (same shape as battery-saver.sh) --------------------------------
ok()   { printf '  ok   %s\n' "$*"; }
skip() { printf '  --   %s\n' "$*"; }
need_root() { [ "$(id -u)" -eq 0 ] || { echo "run as root: sudo $SELF $CMD $*" >&2; exit 1; }; }
save_set() {
	local p="$1" v="$2" old
	[ -w "$p" ] || { skip "$p (absent or read-only)"; return 1; }
	old=$(cat "$p" 2>/dev/null) || return 1
	case "$old" in *\[*\]*) old=$(sed 's/.*\[\(.*\)\].*/\1/' <<<"$old") ;; esac
	[ "$old" = "$v" ] && { skip "$p already $v"; return 0; }
	grep -qF "$(printf '%s\t' "$p")" "$STATE" 2>/dev/null || printf '%s\t%s\n' "$p" "$old" >> "$STATE"
	if echo "$v" > "$p" 2>/dev/null; then ok "$p: $old -> $v"; else skip "$p: write of $v refused"; return 1; fi
}
record() { grep -qF "$(printf '%s\t' "$1")" "$STATE" 2>/dev/null || printf '%s\t%s\n' "$1" "$2" >> "$STATE"; }
devfreq_norm_min() {   # pre-record DEV/min_freq as the table minimum if the live value is not a table entry
	local d="$1" cur; cur=$(cat "$d/min_freq" 2>/dev/null) || return 0
	tr ' ' '\n' < "$d/available_frequencies" | grep -qx "$cur" && return 0
	record "$d/min_freq" "$(tr ' ' '\n' < "$d/available_frequencies" | sort -n | head -1)"
	skip "$d/min_freq: live value $cur is a transient QoS floor; will restore the table minimum"
}
draw_uw() { local p; p=$(cat $BAT/power_now 2>/dev/null) || return 1; echo "${p#-}"; }
fmt_w() { awk -v uw="$1" 'BEGIN{printf "%.2f W", uw/1e6}'; }
session_user() {
	local u="${SUDO_USER:-}"
	[ -n "$u" ] && [ "$u" != root ] || u=$(loginctl list-sessions --no-legend 2>/dev/null | awk '$3!="root" && $4=="seat0"{print $3; exit}')
	[ -n "$u" ] && echo "$u"
}
run_as_user() {
	local u uid wl; u=$(session_user) || return 1; uid=$(id -u "$u")
	wl=$(ls "/run/user/$uid" 2>/dev/null | grep -m1 '^wayland-[0-9]*$') || return 1
	if [ "$(id -u)" = "$uid" ]; then env XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY="$wl" "$@"
	else runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY="$wl" "$@"; fi
}
kscreen_plain() { run_as_user kscreen-doctor -o 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'; }

# ---- on ----------------------------------------------------------------------
do_on() {
	need_root
	if [ -s "$SAVER_STATE" ]; then echo "== battery saver is active; turning it off first"; "$HERE/battery-saver.sh" off; echo; fi
	mkdir -p $STATE_DIR; touch $STATE
	local before; before=$(draw_uw)
	echo "== performance $( [ $PIN = 1 ] && echo '(pinned)' || echo '(normal)' ) ; draw before: $( [ -n "$before" ] && fmt_w "$before" || echo n/a)"

	echo "-- platform profile"
	if command -v powerprofilesctl >/dev/null; then
		local cur; cur=$(powerprofilesctl get 2>/dev/null)
		local want=performance; powerprofilesctl list 2>/dev/null | grep -q '^\*\? *performance:' || want=balanced
		if [ -n "$cur" ] && [ "$cur" != "$want" ]; then record ppd "$cur"; powerprofilesctl set "$want" && ok "power-profiles-daemon: $cur -> $want"; else skip "power-profiles-daemon already $cur"; fi
	fi

	echo "-- CPU"
	[ -d /sys/devices/system/cpu/cpufreq/policy0 ] || echo "  !!   no cpufreq: load scmi-cpufreq first (see README, power/scmi-cpufreq.conf)"
	for c in /sys/devices/system/cpu/cpu[0-9]*/online; do [ "$(cat "$c")" = 1 ] || save_set "$c" 1; done
	for p in /sys/devices/system/cpu/cpufreq/policy*; do
		[ -d "$p" ] || continue
		save_set "$p/scaling_max_freq" "$(cat "$p/cpuinfo_max_freq")"
		[ -n "$CPU_MIN_KHZ" ] && save_set "$p/scaling_min_freq" "$CPU_MIN_KHZ"
		save_set "$p/scaling_governor" "$CPU_GOVERNOR"
	done
	if [ -e /sys/devices/system/cpu/cpufreq/boost ]; then
		if [ -n "$(tr -d '[:space:]' < /sys/devices/system/cpu/cpufreq/policy0/scaling_boost_frequencies 2>/dev/null)" ]; then save_set /sys/devices/system/cpu/cpufreq/boost 1; else skip "cpufreq boost: this SKU has no boost frequencies (X1E-78-100 tops out at 3.42 GHz)"; fi
	fi
	save_set /sys/devices/system/cpu/cpuidle/current_governor "$IDLE_GOVERNOR"

	echo "-- GPU"
	for d in /sys/class/devfreq/*.gpu; do
		[ -d "$d" ] || continue
		save_set "$d/max_freq" "$(tr ' ' '\n' < "$d/available_frequencies" | sort -n | tail -1)"
		# min_freq/max_freq in sysfs include transient PM QoS requests (the msm driver's boost, thermal
		# throttling); record the user default (table minimum) instead of a transient, or `off` keeps it
		devfreq_norm_min "$d"
		save_set "$d/min_freq" "$GPU_MIN_HZ"
		save_set "$d/governor" "$GPU_GOVERNOR"
	done

	echo "-- PCIe / NVMe / Wi-Fi"
	save_set /sys/module/pcie_aspm/parameters/policy "$ASPM_POLICY"
	[ "$PCI_RPM_ON" = 1 ] && for d in /sys/bus/pci/devices/*/power/control; do save_set "$d" on; done
	[ "$WIFI_PS_OFF" = 1 ] && for w in /sys/class/net/wl*; do
		[ -d "$w" ] || continue
		record "wifips:$(basename "$w")" "$(iw dev "$(basename "$w")" get power_save 2>/dev/null | awk '{print $NF}')"
		iw dev "$(basename "$w")" set power_save off 2>/dev/null && ok "$(basename "$w"): power_save off"
	done

	echo "-- storage writeback"
	save_set /proc/sys/vm/laptop_mode "$LAPTOP_MODE"
	save_set /proc/sys/vm/dirty_writeback_centisecs "$WRITEBACK_CS"
	save_set /proc/sys/vm/dirty_expire_centisecs "$EXPIRE_CS"

	echo "-- display"
	if [ "$REFRESH_MAX" = 1 ]; then
		local plain; plain=$(kscreen_plain)
		if [ -z "$plain" ]; then skip "refresh rate: no user Wayland session reachable (run 'kscreen-doctor output.eDP-1.mode.2880x1620@120' yourself)"; else
			echo "$plain" | awk '
				/^Output:/ {name=$3; en=0}
				/^\tenabled/ {en=1}
				/Modes:/ && en { cur=""; for(i=1;i<=NF;i++) if($i ~ /\*/) cur=$i
					sub(/^[0-9]+:/,"",cur); gsub(/[*!]/,"",cur); n=split(cur,a,"@"); if(n<2) next
					best=a[2]+0
					for(i=1;i<=NF;i++){ m=$i; if(m !~ /@/) continue; sub(/^[0-9]+:/,"",m); gsub(/[*!]/,"",m); split(m,b,"@"); if(b[1]==a[1] && b[2]+0>best) best=b[2]+0 }
					if (best > a[2]+0) printf "%s %s %s %d\n", name, a[1], a[2], best; else printf "%s %s %s same\n", name, a[1], a[2] }' |
			while read -r name res oldr best; do
				if [ "$best" = same ]; then skip "$name already at its highest refresh rate ($oldr Hz)"; continue; fi
				record "kscreen:$name" "$res@$oldr"
				run_as_user kscreen-doctor "output.$name.mode.$res@$best" >/dev/null 2>&1 && ok "$name: $res@$oldr -> $best Hz" || skip "$name: kscreen-doctor refused mode $res@$best"
			done
		fi
	fi
	echo
	echo "Applied. Draw now: $(fmt_w "$(draw_uw)").  Undo with: sudo $SELF off"
	[ "$(cat /sys/class/power_supply/qcom-battmgr-ac/online 2>/dev/null)" = 0 ] && echo "note: on battery. Lifted ceilings cost energy per unit of work (see README); plug in for long jobs."
}

# ---- off ---------------------------------------------------------------------
do_off() {
	need_root
	[ -s "$STATE" ] || { echo "nothing recorded in $STATE; performance mode is not active"; exit 0; }
	echo "== restoring $(wc -l < "$STATE") settings"
	tac "$STATE" | while IFS=$'\t' read -r key old; do
		case "$key" in
			ppd) powerprofilesctl set "$old" 2>/dev/null && ok "power-profiles-daemon -> $old" ;;
			wifips:*) iw dev "${key#wifips:}" set power_save "$old" 2>/dev/null && ok "${key#wifips:} power_save -> $old" ;;
			kscreen:*) run_as_user kscreen-doctor "output.${key#kscreen:}.mode.$old" >/dev/null 2>&1 && ok "${key#kscreen:} -> $old" || skip "${key#kscreen:}: could not restore $old" ;;
			*/devfreq/*/min_freq|*/devfreq/*/max_freq)   # a recorded transient QoS value is replaced by the table's min/max
				tbl="${key%/*}/available_frequencies"
				if [ -r "$tbl" ] && ! tr ' ' '\n' < "$tbl" | grep -qx "$old"; then
					case "$key" in *min_freq) old=$(tr ' ' '\n' < "$tbl" | sort -n | head -1) ;; *) old=$(tr ' ' '\n' < "$tbl" | sort -n | tail -1) ;; esac
				fi
				if echo "$old" > "$key" 2>/dev/null; then ok "$key -> $old"; else skip "$key: write of $old refused"; fi ;;
			*) if echo "$old" > "$key" 2>/dev/null; then ok "$key -> $old"; else skip "$key: write of $old refused"; fi ;;
		esac
	done
	rm -f "$STATE"
	echo "done; draw now: $(fmt_w "$(draw_uw)")"
}

# ---- status ------------------------------------------------------------------
do_status() {
	echo "== performance mode: $( [ -s "$STATE" ] && echo "ACTIVE ($(wc -l < "$STATE") settings recorded)" || echo "off")   battery saver: $( [ -s "$SAVER_STATE" ] && echo ACTIVE || echo off)"
	echo "   AC: $(cat /sys/class/power_supply/qcom-battmgr-ac/online 2>/dev/null | sed 's/1/plugged in/;s/0/on battery/')   draw: $(fmt_w "$(draw_uw)")"
	echo "-- CPU: online $(cat /sys/devices/system/cpu/online); idle governor $(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null); boost $(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"
	for p in /sys/devices/system/cpu/cpufreq/policy*; do [ -d "$p" ] && printf '   %s cpus %-11s %-11s %4d..%4d MHz  now %4d MHz\n' "$(basename "$p")" "$(cat "$p/related_cpus" | tr ' ' ,)" "$(cat "$p/scaling_governor")" $(( $(cat "$p/scaling_min_freq") / 1000 )) $(( $(cat "$p/scaling_max_freq") / 1000 )) $(( $(cat "$p/scaling_cur_freq") / 1000 )); done
	for d in /sys/class/devfreq/*.gpu; do [ -d "$d" ] && echo "-- GPU: $(cat "$d/governor"), $(( $(cat "$d/min_freq")/1000000 ))..$(( $(cat "$d/max_freq")/1000000 )) MHz, now $(( $(cat "$d/cur_freq")/1000000 )) MHz, runtime $(cat "$d/device/power/runtime_status")"; done
	for t in /sys/class/thermal/thermal_zone*; do case $(cat "$t/type") in gpuss-0-thermal|cpuss0-top-thermal|cpuss1-top-thermal|cpuss2-top-thermal) printf '   %s %d C' "$(cat "$t/type")" $(( $(cat "$t/temp")/1000 ));; esac; done; echo
	echo "-- PCIe ASPM: $(sed 's/.*\[\(.*\)\].*/\1/' /sys/module/pcie_aspm/parameters/policy); PCI runtime PM: $(for d in /sys/bus/pci/devices/*; do printf '%s ' "$(cat "$d/power/control")"; done)"
	echo "-- wifi power_save: $(for w in /sys/class/net/wl*; do iw dev "$(basename "$w")" get power_save 2>/dev/null | awk '{print $NF}'; done); vm: laptop_mode $(cat /proc/sys/vm/laptop_mode), writeback $(cat /proc/sys/vm/dirty_writeback_centisecs) cs"
	local plain; plain=$(kscreen_plain 2>/dev/null)
	[ -n "$plain" ] && echo "-- panel: $(echo "$plain" | awk '/Modes:/{for(i=1;i<=NF;i++) if($i ~ /\*/){sub(/^[0-9]+:/,"",$i); gsub(/[*!]/,"",$i); print $i}}' | tr '\n' ' ')" || echo "-- panel: (no Wayland session reachable)"
}

case "$CMD" in
	on) do_on ;;
	off) do_off ;;
	status) do_status ;;
	*) sed -n '2,16p' "$0"; exit 1 ;;
esac
