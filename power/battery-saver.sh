#!/bin/bash
# Battery saver for the ASUS Vivobook S 15 (X1E80100) on Ubuntu linux-qcom-x1e.
# Pushes CPU, GPU, PCIe, USB, display and radios toward their lowest usable
# power state, the way `powertop --auto-tune` + a cpufreq cap would on x86,
# but using only knobs this SoC actually exposes. Everything it changes is
# recorded in /run/x1e-battery-saver/state so `off` restores it exactly
# (a reboot also resets everything).
#
#   sudo power/battery-saver.sh on             # desktop stays snappy
#   sudo power/battery-saver.sh on --extreme   # longest runtime: 8 cores,
#                                              #  1.44 GHz, USB suspend, BT off
#   sudo power/battery-saver.sh off            # put every setting back
#   sudo power/battery-saver.sh status         # settings + current draw
#   power/battery-saver.sh measure [SECONDS]   # average draw, est. runtime (no root)
#   sudo power/battery-saver.sh install-udev   # on/off automatically on unplug/plug
#   sudo power/battery-saver.sh uninstall-udev
#
# Override any tunable on the command line, e.g.:
#   sudo CPU_MAX_KHZ=1920000 GPU_MAX_HZ=800000000 power/battery-saver.sh on
# Panel brightness is deliberately left alone: set it by hand for the room.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SELF="$HERE/$(basename "$0")"
STATE_DIR=/run/x1e-battery-saver
STATE=$STATE_DIR/state
BAT=/sys/class/power_supply/qcom-battmgr-bat
UDEV_RULE=/etc/udev/rules.d/90-x1e-battery-saver.rules

CMD="${1:-status}"; shift || true
EXTREME=0
for a in "$@"; do case "$a" in --extreme|-x) EXTREME=1 ;; esac; done

# ---- tunables (env overrides win; the second value is the --extreme one) ----
pick() { if [ "$EXTREME" = 1 ]; then echo "$2"; else echo "$1"; fi; }
CPU_MAX_KHZ=${CPU_MAX_KHZ:-$(pick 2188800 1440000)}   # cap for all 3 clusters (table: 710400..3417600)
CPU_GOVERNOR=${CPU_GOVERNOR:-schedutil}                # scmi-cpufreq has no EPP; schedutil + EAS is the saver here
OFFLINE_CPUS=${OFFLINE_CPUS:-$(pick "" "8 9 10 11")}   # whole cluster off lets firmware power-collapse it
IDLE_GOVERNOR=${IDLE_GOVERNOR:-teo}                    # teo picks the deeper cpu-sleep state more often than menu
GPU_MAX_HZ=${GPU_MAX_HZ:-$(pick 687000000 390000000)}  # Adreno devfreq cap (table: 300 MHz..1.25 GHz)
KBD_BACKLIGHT=${KBD_BACKLIGHT:-0}
REFRESH_MIN=${REFRESH_MIN:-1}                          # 1 = switch panel to its lowest refresh rate (120 -> 60 Hz)
ASPM_POLICY=${ASPM_POLICY:-powersupersave}
USB_RPM=${USB_RPM:-$(pick 0 1)}                        # runtime-suspend dwc3/xHCI/PHYs + autosuspend USB devices
BT_OFF=${BT_OFF:-$(pick 0 1)}                          # rfkill-block Bluetooth
LAPTOP_MODE=${LAPTOP_MODE:-5}
WRITEBACK_CS=${WRITEBACK_CS:-6000}                     # dirty page writeback interval, centiseconds (60 s)

# ---- helpers ----------------------------------------------------------------
ok()   { printf '  ok   %s\n' "$*"; }
skip() { printf '  --   %s\n' "$*"; }
need_root() { [ "$(id -u)" -eq 0 ] || { echo "run as root: sudo $SELF $CMD $*" >&2; exit 1; }; }

# save_set PATH VALUE: record PATH's current value once, then write VALUE.
save_set() {
	local p="$1" v="$2" old
	[ -w "$p" ] || { skip "$p (absent or read-only)"; return 1; }
	old=$(cat "$p" 2>/dev/null) || return 1
	case "$old" in *\[*\]*) old=$(sed 's/.*\[\(.*\)\].*/\1/' <<<"$old") ;; esac   # e.g. "[default] performance ..." -> default
	[ "$old" = "$v" ] && { skip "$p already $v"; return 0; }
	grep -qF "$(printf '%s\t' "$p")" "$STATE" 2>/dev/null || printf '%s\t%s\n' "$p" "$old" >> "$STATE"
	if echo "$v" > "$p" 2>/dev/null; then ok "$p: $old -> $v"; else skip "$p: write of $v refused"; return 1; fi
}
# record KEY VALUE for non-sysfs things (restored by `off` through a case below)
record() { grep -qF "$(printf '%s\t' "$1")" "$STATE" 2>/dev/null || printf '%s\t%s\n' "$1" "$2" >> "$STATE"; }

draw_uw() { # battery draw in microwatts (positive), or empty
	local p; p=$(cat $BAT/power_now 2>/dev/null) || return 1
	[ "$p" = 0 ] && p=$(( $(cat $BAT/current_now 2>/dev/null || echo 0) * $(cat $BAT/voltage_now 2>/dev/null || echo 0) / 1000000 ))
	echo "${p#-}"
}
fmt_w() { awk -v uw="$1" 'BEGIN{printf "%.2f W", uw/1e6}'; }

session_user() {
	local u="${SUDO_USER:-}"
	[ -n "$u" ] && [ "$u" != root ] || u=$(loginctl list-sessions --no-legend 2>/dev/null | awk '$3!="root" && $4=="seat0"{print $3; exit}')
	[ -n "$u" ] && echo "$u"
}
run_as_user() { # run inside the logged-in user's Wayland session (kscreen-doctor needs it)
	local u uid wl; u=$(session_user) || return 1; uid=$(id -u "$u")
	wl=$(ls "/run/user/$uid" 2>/dev/null | grep -m1 '^wayland-[0-9]*$') || return 1
	if [ "$(id -u)" = "$uid" ]; then env XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY="$wl" "$@"
	else runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY="$wl" "$@"; fi
}
kscreen_plain() { run_as_user kscreen-doctor -o 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'; }

# ---- on ---------------------------------------------------------------------
do_on() {
	need_root
	mkdir -p $STATE_DIR; touch $STATE
	local before; before=$(draw_uw)
	echo "== battery saver $( [ $EXTREME = 1 ] && echo extreme || echo normal ) ; draw before: $( [ -n "$before" ] && fmt_w "$before" || echo n/a)"

	echo "-- platform profile"
	if command -v powerprofilesctl >/dev/null; then
		local cur; cur=$(powerprofilesctl get 2>/dev/null)
		if [ -n "$cur" ] && [ "$cur" != power-saver ]; then record ppd "$cur"; powerprofilesctl set power-saver && ok "power-profiles-daemon: $cur -> power-saver"; else skip "power-profiles-daemon already power-saver"; fi
	fi

	echo "-- CPU"
	[ -d /sys/devices/system/cpu/cpufreq/policy0 ] || echo "  !!   no cpufreq: load scmi-cpufreq first (see README, power/scmi-cpufreq.conf)"
	for p in /sys/devices/system/cpu/cpufreq/policy*; do
		[ -d "$p" ] || continue
		save_set "$p/scaling_governor" "$CPU_GOVERNOR"
		save_set "$p/scaling_max_freq" "$CPU_MAX_KHZ"
	done
	[ -e /sys/devices/system/cpu/cpufreq/boost ] && save_set /sys/devices/system/cpu/cpufreq/boost 0
	save_set /sys/devices/system/cpu/cpuidle/current_governor "$IDLE_GOVERNOR"
	for c in $OFFLINE_CPUS; do save_set "/sys/devices/system/cpu/cpu$c/online" 0; done

	echo "-- GPU"
	for d in /sys/class/devfreq/*.gpu; do
		[ -d "$d" ] || continue
		# sysfs max_freq includes transient PM QoS caps (thermal throttling); record the table maximum instead
		cur=$(cat "$d/max_freq"); tr ' ' '\n' < "$d/available_frequencies" | grep -qx "$cur" || record "$d/max_freq" "$(tr ' ' '\n' < "$d/available_frequencies" | sort -n | tail -1)"
		save_set "$d/max_freq" "$GPU_MAX_HZ"
	done

	echo "-- PCIe / NVMe / Wi-Fi"
	save_set /sys/module/pcie_aspm/parameters/policy "$ASPM_POLICY"
	for d in /sys/bus/pci/devices/*/power/control; do save_set "$d" auto; done
	for w in /sys/class/net/wl*; do
		[ -d "$w" ] || continue
		iw dev "$(basename "$w")" set power_save on 2>/dev/null && ok "$(basename "$w"): power_save on"
	done
	if [ "$BT_OFF" = 1 ] && command -v rfkill >/dev/null; then
		if rfkill list bluetooth 2>/dev/null | grep -q 'Soft blocked: no'; then record rfkill:bluetooth unblocked; rfkill block bluetooth && ok "bluetooth: rfkill blocked"; else skip "bluetooth already blocked or absent"; fi
	fi

	if [ "$USB_RPM" = 1 ]; then
		echo "-- USB controllers / PHYs / devices (runtime PM)"
		for d in /sys/bus/platform/devices/*.usb/power/control /sys/bus/platform/devices/xhci-hcd.*/power/control /sys/bus/platform/devices/*.phy/power/control; do
			[ -e "$d" ] && save_set "$d" auto
		done
		for d in /sys/bus/usb/devices/*/power; do
			[ -e "$d/control" ] || continue
			[ -e "$d/autosuspend_delay_ms" ] && save_set "$d/autosuspend_delay_ms" 2000
			save_set "$d/control" auto
		done
	fi

	echo "-- storage writeback"
	save_set /proc/sys/vm/laptop_mode "$LAPTOP_MODE"
	save_set /proc/sys/vm/dirty_writeback_centisecs "$WRITEBACK_CS"
	save_set /proc/sys/vm/dirty_expire_centisecs "$WRITEBACK_CS"

	echo "-- display"
	for l in /sys/class/leds/*kbd_backlight*; do [ -e "$l/brightness" ] && save_set "$l/brightness" "$KBD_BACKLIGHT"; done
	if [ "$REFRESH_MIN" = 1 ]; then
		local plain; plain=$(kscreen_plain)
		if [ -z "$plain" ]; then skip "refresh rate: no user Wayland session reachable (run 'kscreen-doctor output.eDP-1.mode.2880x1620@60' yourself)"; else
			echo "$plain" | awk '
				/^Output:/ {name=$3; en=0}
				/^\tenabled/ {en=1}
				/Modes:/ && en { cur=""; for(i=1;i<=NF;i++) if($i ~ /\*/) cur=$i
					sub(/^[0-9]+:/,"",cur); gsub(/[*!]/,"",cur); n=split(cur,a,"@"); if(n<2) next
					best=a[2]+0
					for(i=1;i<=NF;i++){ m=$i; if(m !~ /@/) continue; sub(/^[0-9]+:/,"",m); gsub(/[*!]/,"",m); split(m,b,"@"); if(b[1]==a[1] && b[2]+0<best) best=b[2]+0 }
					if (best < a[2]+0) printf "%s %s %s %d\n", name, a[1], a[2], best; else printf "%s %s %s same\n", name, a[1], a[2] }' |
			while read -r name res oldr best; do
				if [ "$best" = same ]; then skip "$name already at its lowest refresh rate ($oldr Hz)"; continue; fi
				record "kscreen:$name" "$res@$oldr"
				run_as_user kscreen-doctor "output.$name.mode.$res@$best" >/dev/null 2>&1 && ok "$name: $res@$oldr -> $best Hz" || skip "$name: kscreen-doctor refused mode $res@$best"
			done
		fi
	fi
	echo
	echo "Applied. Check the effect with:  $SELF measure 30"
	echo "Undo with:                       sudo $SELF off"
}

# ---- off --------------------------------------------------------------------
do_off() {
	need_root
	[ -s "$STATE" ] || { echo "nothing recorded in $STATE; battery saver is not active"; exit 0; }
	echo "== restoring $(wc -l < "$STATE") settings"
	tac "$STATE" | while IFS=$'\t' read -r key old; do
		case "$key" in
			ppd) powerprofilesctl set "$old" 2>/dev/null && ok "power-profiles-daemon -> $old" ;;
			rfkill:bluetooth) rfkill unblock bluetooth && ok "bluetooth unblocked" ;;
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
	for w in /sys/class/net/wl*; do [ -d "$w" ] && iw dev "$(basename "$w")" set power_save on 2>/dev/null; done  # Ubuntu default anyway
	echo "done; draw now: $(fmt_w "$(draw_uw)")"
}

# ---- status / measure -------------------------------------------------------
do_status() {
	echo "== battery saver: $( [ -s "$STATE" ] && echo "ACTIVE ($(wc -l < "$STATE") settings recorded)" || echo "off")"
	echo "   AC: $(cat /sys/class/power_supply/qcom-battmgr-ac/online 2>/dev/null | sed 's/1/plugged in/;s/0/on battery/')   battery: $(cat $BAT/capacity 2>/dev/null || awk -v n="$(cat $BAT/energy_now)" -v f="$(cat $BAT/energy_full)" 'BEGIN{printf "%d", n*100/f}')%  $(cat $BAT/status)   draw: $(fmt_w "$(draw_uw)")"
	echo "-- CPU: online $(cat /sys/devices/system/cpu/online); idle governor $(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null)"
	for p in /sys/devices/system/cpu/cpufreq/policy*; do [ -d "$p" ] && printf '   %s cpus %-11s %-10s max %4d MHz  now %4d MHz\n' "$(basename "$p")" "$(cat "$p/related_cpus" | tr ' ' ,)" "$(cat "$p/scaling_governor")" $(( $(cat "$p/scaling_max_freq") / 1000 )) $(( $(cat "$p/scaling_cur_freq") / 1000 )); done
	for d in /sys/class/devfreq/*.gpu; do [ -d "$d" ] && echo "-- GPU: $(cat "$d/governor"), max $(( $(cat "$d/max_freq")/1000000 )) MHz, now $(( $(cat "$d/cur_freq")/1000000 )) MHz, runtime $(cat "$d/device/power/runtime_status")"; done
	echo "-- PCIe ASPM: $(sed 's/.*\[\(.*\)\].*/\1/' /sys/module/pcie_aspm/parameters/policy)"
	for d in /sys/bus/pci/devices/*; do printf '   %s %-18s control=%s %s\n' "$(basename "$d")" "$(basename "$(readlink "$d/driver" 2>/dev/null || echo -)")" "$(cat "$d/power/control")" "$(cat "$d/power/runtime_status")"; done
	echo "-- USB controllers: $(for d in /sys/bus/platform/devices/*.usb/power/control; do printf '%s=%s ' "$(basename "$(dirname "$(dirname "$d")")")" "$(cat "$d")"; done)"
	echo "-- vm: laptop_mode $(cat /proc/sys/vm/laptop_mode), writeback $(cat /proc/sys/vm/dirty_writeback_centisecs) cs"
	for b in /sys/class/backlight/*; do echo "-- backlight $(basename "$b"): $(( $(cat "$b/brightness")*100/$(cat "$b/max_brightness") ))%"; done
	for l in /sys/class/leds/*kbd_backlight*; do echo "-- keyboard backlight: $(cat "$l/brightness")/$(cat "$l/max_brightness")"; done
	echo "-- radios: $(rfkill list 2>/dev/null | awk '/^[0-9]+:/{n=$3} /Soft blocked/{printf "%s soft-blocked=%s  ", n, $3}')  wifi power_save: $(for w in /sys/class/net/wl*; do iw dev "$(basename "$w")" get power_save 2>/dev/null | awk '{print $NF}'; done)"
	local plain; plain=$(kscreen_plain 2>/dev/null)
	[ -n "$plain" ] && echo "-- panel: $(echo "$plain" | awk '/Modes:/{for(i=1;i<=NF;i++) if($i ~ /\*/){sub(/^[0-9]+:/,"",$i); gsub(/[*!]/,"",$i); print $i}}' | tr '\n' ' ')" || echo "-- panel: (no Wayland session reachable)"
}

do_measure() {
	local secs="${1:-20}" n=0 sum=0 p
	case "$secs" in ''|*[!0-9]*) secs=20 ;; esac
	[ "$(cat /sys/class/power_supply/qcom-battmgr-ac/online 2>/dev/null)" = 1 ] && echo "note: AC is plugged in, the battery reading will not reflect system draw"
	printf 'sampling battery draw for %ss: ' "$secs"
	for ((i=0; i<secs; i++)); do p=$(draw_uw) && { sum=$((sum+p)); n=$((n+1)); printf '.'; }; sleep 1; done; echo
	[ "$n" -gt 0 ] || { echo "no readings"; exit 1; }
	local avg=$((sum/n)) e; e=$(cat $BAT/energy_now 2>/dev/null || echo 0)
	echo "average draw: $(fmt_w "$avg")   battery left: $(awk -v e="$e" 'BEGIN{printf "%.1f Wh", e/1e6}')   estimated runtime at this draw: $(awk -v e="$e" -v a="$avg" 'BEGIN{ if(a>0) printf "%.1f h", e/a; else print "n/a"}')"
}

# ---- udev automation --------------------------------------------------------
do_install_udev() {
	need_root
	local extra=""; [ "$EXTREME" = 1 ] && extra=" --extreme"
	cat > "$UDEV_RULE" <<RULE
# x1e-battery-saver: apply on unplug, restore on plug-in (also replayed at boot).
SUBSYSTEM=="power_supply", KERNEL=="qcom-battmgr-ac", ATTR{online}=="0", RUN+="/usr/bin/systemd-run --no-block --unit=x1e-battery-saver-on --collect $SELF on$extra"
SUBSYSTEM=="power_supply", KERNEL=="qcom-battmgr-ac", ATTR{online}=="1", RUN+="/usr/bin/systemd-run --no-block --unit=x1e-battery-saver-off --collect $SELF off"
RULE
	udevadm control --reload && udevadm trigger --subsystem-match=power_supply --action=change
	echo "installed $UDEV_RULE (mode: $( [ $EXTREME = 1 ] && echo extreme || echo normal )); log: journalctl -u x1e-battery-saver-on -u x1e-battery-saver-off"
}
do_uninstall_udev() { need_root; rm -f "$UDEV_RULE"; udevadm control --reload; echo "removed $UDEV_RULE"; }

case "$CMD" in
	on) do_on ;;
	off) do_off ;;
	status) do_status ;;
	measure) do_measure "${1:-}" ;;
	install-udev) do_install_udev ;;
	uninstall-udev) do_uninstall_udev ;;
	*) sed -n '2,20p' "$0"; exit 1 ;;
esac
