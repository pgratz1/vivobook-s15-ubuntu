#!/bin/bash
# sleep-debug.sh - find out what wakes the Vivobook S 15 (X1E80100) from suspend,
# and optionally stop the keyboard/touchpad from being wake sources.
#
#   sudo power/sleep-debug.sh test [--state s2idle|deep] [--alarm MIN] [--no-input-wake] [--no-touchpad-wake] [--no-keyboard-wake]
#       Turn on the kernel's wakeup logging, snapshot the wakeup sources, suspend,
#       and when the machine comes back print what woke it (IRQ, device,
#       wakeup-source counters, time asleep).  --alarm MIN arms the PMIC RTC so the
#       machine wakes by itself after MIN minutes: if it comes back earlier, the
#       report names the real culprit; if it comes back on the alarm, sleep held.
#       (On this Vivobook the RTC alarm is owned by firmware, DT "qcom,no-alarm", so
#       --alarm is skipped with a note: wake it yourself with the power button or lid
#       if it does not come back on its own; both are logged.)
#       The --no-*-wake flags disable that device as a wake source for this one
#       test (restored afterwards) so you can A/B it.  --state picks the sleep state
#       for this one test (default: whatever /sys/power/mem_sleep selects, "deep" on
#       this firmware).  The report also shows battery drain while asleep and the
#       PMIC RTC alarm registers before and after, to catch an alarm armed by firmware.
#   sudo power/sleep-debug.sh report
#       Re-analyse the most recent suspend cycle in the journal (works for any
#       suspend, not only ones started by this script; the IRQ line is only there
#       when pm_debug_messages was on at the time).
#   sudo power/sleep-debug.sh status
#       Current sleep state, wakeup-enabled devices and their counters, PMIC alarm.
#   sudo power/sleep-debug.sh input [SECONDS]
#       Hands-off count of interrupts and of evdev events from the keyboard and
#       touchpad (default 10 s): tells whether the touchpad's constant interrupts
#       turn into input events that Plasma counts as user activity.
#   sudo power/sleep-debug.sh install [--no-input-wake]
#   sudo power/sleep-debug.sh uninstall
#       Make s2idle the default sleep state (systemd sleep.conf drop-in; the
#       firmware's "deep" wakes itself every 10 minutes on this laptop), install
#       x1e-resume-display-fix.service (a panel mode set after every resume, which
#       repairs the wrong colours s2idle leaves behind) and keep pm_debug_messages
#       on so every wake gets logged.  --no-input-wake adds a
#       udev rule that also stops the keyboard and touchpad from being wake sources
#       (lid switch and power button still wake the machine).
#
# Everything here is sysfs/udev; nothing touches the DTB or the kernel.
set -u

RULE=/etc/udev/rules.d/90-x1e-vivobook-no-input-wake.rules
TMPFILES=/etc/tmpfiles.d/x1e-vivobook-pm-debug.conf
SLEEPCONF=/etc/systemd/sleep.conf.d/x1e-vivobook-s2idle.conf
FIXDIR=/usr/local/libexec/x1e-vivobook
FIXUNIT=x1e-resume-display-fix.service
HERE=$(cd "$(dirname "$0")" && pwd)
WS=/sys/kernel/debug/wakeup_sources
SNAP=/run/x1e-sleep-debug

die() { echo "error: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run with sudo"; }

# i2c devices described in the DT as keyboard / touchpad (OF_NAME), whatever bus number they land on
i2c_dev_by_ofname() {
	local d
	for d in /sys/bus/i2c/devices/*; do
		[ -r "$d/of_node/name" ] || continue
		[ "$(tr -d '\0' < "$d/of_node/name")" = "$1" ] && { echo "$d"; return 0; }
	done
	return 1
}
KBD=$(i2c_dev_by_ofname keyboard || true)
TP=$(i2c_dev_by_ofname touchpad || true)

BAT=/sys/class/power_supply/qcom-battmgr-bat
energy_uwh() { cat $BAT/energy_now 2>/dev/null || echo 0; }

# PMIC RTC (pmk8350 at SPMI 0-00): RTC counter at 0x6148..4b, alarm time at 0x6240..43,
# alarm ctrl at 0x6246 (bit7 = enabled), alarm status 0x6208.  Read through regmap debugfs.
PMIC_REGMAP=$(ls -d /sys/kernel/debug/regmap/0-00*/registers 2>/dev/null | head -1)
pmic_alarm() {
	[ -n "$PMIC_REGMAP" ] && [ -r "$PMIC_REGMAP" ] || { echo "  (PMIC regmap not readable)"; return; }
	local regs rtc alarm ctrl stat
	regs=$(timeout 60 grep -m10 -E "^(614[89a-b]|624[0-3]|6246|6208):" "$PMIC_REGMAP" 2>/dev/null)
	[ -n "$regs" ] || { echo "  (could not read PMIC RTC registers)"; return; }
	rtc=$((  0x$(awk '$1=="614b:"{print $2}' <<<"$regs")<<24 | 0x$(awk '$1=="614a:"{print $2}' <<<"$regs")<<16 | 0x$(awk '$1=="6149:"{print $2}' <<<"$regs")<<8 | 0x$(awk '$1=="6148:"{print $2}' <<<"$regs") ))
	alarm=$(( 0x$(awk '$1=="6243:"{print $2}' <<<"$regs")<<24 | 0x$(awk '$1=="6242:"{print $2}' <<<"$regs")<<16 | 0x$(awk '$1=="6241:"{print $2}' <<<"$regs")<<8 | 0x$(awk '$1=="6240:"{print $2}' <<<"$regs") ))
	ctrl=$(awk '$1=="6246:"{print $2}' <<<"$regs"); stat=$(awk '$1=="6208:"{print $2}' <<<"$regs")
	local en=no; [ -n "$ctrl" ] && [ $((0x$ctrl & 0x80)) -ne 0 ] && en=YES
	printf '  rtc counter=%u  alarm=%u (%+d s from now)  alarm_ctrl=0x%s enabled=%s  alarm_status=0x%s\n' "$rtc" "$alarm" "$((alarm-rtc))" "$ctrl" "$en" "$stat"
}

# --- status -----------------------------------------------------------------
cmd_status() {
	echo "mem_sleep: $(cat /sys/power/mem_sleep)   pm_debug_messages: $(cat /sys/power/pm_debug_messages)"
	echo "keyboard  ${KBD:-?}: wakeup=$(cat "$KBD/power/wakeup" 2>/dev/null) irq-events=$(cat "$KBD/power/wakeup_active_count" 2>/dev/null)"
	echo "touchpad  ${TP:-?}: wakeup=$(cat "$TP/power/wakeup" 2>/dev/null) irq-events=$(cat "$TP/power/wakeup_active_count" 2>/dev/null)"
	echo "installed: s2idle default $([ -e $SLEEPCONF ] && echo yes || echo no), resume display fix $([ -e /etc/systemd/system/$FIXUNIT ] && echo yes || echo no), no-input-wake rule $([ -e $RULE ] && echo yes || echo no)"
	echo
	echo "devices with wakeup enabled:"
	local f
	for f in /sys/bus/*/devices/*/power/wakeup; do
		[ "$(cat "$f" 2>/dev/null)" = enabled ] && printf '  %s\n' "${f%/power/wakeup}"
	done | sort -u
	if [ -r $WS ]; then
		echo
		echo "wakeup sources with events (name active_count event_count wakeup_count last_change_ms):"
		awk 'NR>1 && $2>0 {printf "  %-40s %8s %8s %8s %12s\n", $1,$2,$3,$4,$8}' $WS
		echo
		echo "PMIC RTC alarm:"; pmic_alarm
	fi
}

# --- analysis of one cycle (journal between two cursors or the last cycle) ---
report_cycle() {   # $1 = journalctl args selecting the window
	# shellcheck disable=SC2086
	local log; log=$(journalctl -o short-precise --no-pager $1 2>/dev/null)
	local entry exit
	entry=$(grep -m1 "PM: suspend entry" <<<"$log" | awk '{print $1" "$2" "$3}')
	exit=$(grep "PM: suspend exit" <<<"$log" | tail -1 | awk '{print $1" "$2" "$3}')
	[ -n "$entry" ] || { echo "no suspend cycle found in that window"; return 1; }
	echo "suspend entry : $entry"
	echo "suspend exit  : ${exit:-<none yet>}"
	grep -E "Timekeeping suspended for" <<<"$log" | tail -1 | sed 's/.*kernel: /time asleep    : /'
	echo
	echo "wake cause (kernel):"
	grep -E "Triggering wakeup from IRQ|Resume caused by IRQ|Wakeup: device|wakeup_source:|pm_wakeup_irq|Wakeup from|Lid opened|Power key pressed|rtc.*alarm|wakealarm" <<<"$log" \
		| sed 's/^.*\(kernel\|systemd-logind\)\[*[0-9]*\]*: /  /' | sort -u | head -20
	local irq
	irq=$(grep -oE "Triggering wakeup from IRQ [0-9]+|Resume caused by IRQ [0-9]+" <<<"$log" | tail -1 | grep -oE "[0-9]+$")
	[ -z "$irq" ] && [ -r /sys/power/pm_wakeup_irq ] && irq=$(cat /sys/power/pm_wakeup_irq 2>/dev/null)
	if [ -n "$irq" ]; then
		echo "  IRQ $irq is: $(awk -v i="$irq:" '$1==i {$1=""; sub(/^ +/,""); print}' /proc/interrupts | sed -E 's/^([0-9]+ +)+//')"
	else
		echo "  (no IRQ recorded: pm_debug_messages was 0 during this cycle, or the wake came from firmware/PMIC)"
	fi
	echo
	echo "errors/warnings during the cycle:"
	grep -iE "fail|error|timed out|timeout|should not be sleeping|Transfer while suspended|abort" <<<"$log" \
		| grep -vE "set affinity failed|grub|portal|kded|audit|dhcp4|mdns|IPv4 forwarding|Failed to delay sleep|send_event_marker" \
		| sed -E 's/^[A-Z][a-z]{2} [0-9]+ [0-9:.]+ [^ ]+ /  /' | sort -u | head -15
	echo
	echo "first user-space activity after resume (was someone at the keyboard?):"
	grep -E "pam_sm_authenticate|Lid opened|Power key|Unlocked|unlock" <<<"$log" | head -3 \
		| sed -E 's/^([A-Z][a-z]{2} [0-9]+ [0-9:.]+) [^ ]+ /  \1 /' | cut -c1-110
}

cmd_report() {
	local cur
	# the cursor of the last "suspend entry" line, minus a few seconds, to the end of the journal
	cur=$(journalctl _TRANSPORT=kernel -g "PM: suspend entry" --no-pager -o json 2>/dev/null | tail -1 | sed -n 's/.*"__CURSOR":"\([^"]*\)".*/\1/p')
	[ -n "$cur" ] || die "no 'PM: suspend entry' in the journal"
	local ts; ts=$(journalctl -c "$cur" -n1 -o short-iso --no-pager | tail -1 | awk '{print $1}')
	report_cycle "--since=$(date -d "$ts - 5 seconds" '+%Y-%m-%dT%H:%M:%S')"
}

# --- /proc/interrupts snapshot/diff (which IRQs fired while "asleep") ----------
snap_irq() { awk '$1 ~ /^[0-9]+:$/ {s=0; for(i=2;i<=NF;i++) if($i ~ /^[0-9]+$/) s+=$i; else break; name=""; for(j=i;j<=NF;j++) name=name" "$j; print $1, s, name}' /proc/interrupts | sort > "$1"; }
diff_irq() {
	[ -r "$1" ] && [ -r "$2" ] || return 0
	echo "interrupts that fired between suspend entry and now (IRQ count name; excludes the resume path's own activity only roughly):"
	paste -d' ' "$1" "$2" | awk '{ nb=$2; half=int(NF/2); na=$(half+2); if (na>nb) { name=""; for(i=3;i<=half;i++) name=name" "$i; printf "  %-6s %6d %s\n", $1, na-nb, name } }' | sort -k2 -nr | head -25
}

# --- wakeup_sources snapshot/diff ---------------------------------------------
snap_ws() { [ -r $WS ] && awk 'NR>1 {print $1, $3, $4, $8}' $WS | sort > "$1"; }
diff_ws() {
	[ -r "$1" ] && [ -r "$2" ] || return 0
	echo "wakeup sources whose counters moved during the test (name event_count wakeup_count last_change_ms):"
	join -j1 "$1" "$2" | awk '$2!=$5 || $3!=$6 || $4!=$7 {printf "  %-40s %6s->%-6s %6s->%-6s %s\n", $1,$2,$5,$3,$6,$7}'
}

# --- test -------------------------------------------------------------------
cmd_test() {
	need_root
	local alarm=0 nokbd=0 notp=0 state=""
	while [ $# -gt 0 ]; do
		case $1 in
			--state) state=$2; shift ;;
			--alarm) alarm=$2; shift ;;
			--no-input-wake) nokbd=1; notp=1 ;;
			--no-keyboard-wake) nokbd=1 ;;
			--no-touchpad-wake) notp=1 ;;
			*) die "unknown option $1" ;;
		esac; shift
	done
	mkdir -p $SNAP
	local old_dbg; old_dbg=$(cat /sys/power/pm_debug_messages)
	echo 1 > /sys/power/pm_debug_messages
	local old_state; old_state=$(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/power/mem_sleep)
	if [ -n "$state" ]; then
		grep -qw "$state" /sys/power/mem_sleep || die "state '$state' not in $(cat /sys/power/mem_sleep)"
		echo "$state" > /sys/power/mem_sleep || die "cannot select $state"
	fi
	echo "PMIC RTC alarm before suspend:"; pmic_alarm
	local e0; e0=$(energy_uwh)
	local old_kbd="" old_tp=""
	if [ $nokbd = 1 ] && [ -n "$KBD" ]; then old_kbd=$(cat "$KBD/power/wakeup"); echo disabled > "$KBD/power/wakeup"; echo "keyboard wake: disabled for this test"; fi
	if [ $notp = 1 ] && [ -n "$TP" ]; then old_tp=$(cat "$TP/power/wakeup"); echo disabled > "$TP/power/wakeup"; echo "touchpad wake: disabled for this test"; fi
	snap_ws $SNAP/before
	snap_irq $SNAP/irq-before
	if [ "$alarm" != 0 ]; then
		if [ ! -e /sys/class/rtc/rtc0/wakealarm ]; then
			echo "note: this board's PMIC RTC has no alarm for Linux (DT 'qcom,no-alarm'); running without the --alarm control."
			echo "      If it does not wake by itself, wake it after ~10 min with the power button or the lid; both are logged and the report names them."
			alarm=0
		elif ! rtcwake -m no -s $((alarm*60)) >/dev/null; then
			die "rtcwake failed"
		else
			echo "RTC alarm armed for $alarm min from now ($(date -d "+$alarm min" '+%H:%M:%S'))"
		fi
	fi
	local cursor; cursor=$(journalctl -n0 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p')
	echo "suspending at $(date '+%H:%M:%S') (state: $(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/power/mem_sleep)). Do not touch the machine unless you mean to wake it."
	sleep 2
	systemctl suspend
	# wait for the cycle to finish
	local i
	for ((i=0; i<7200; i++)); do
		sleep 2
		journalctl _TRANSPORT=kernel --after-cursor="$cursor" --no-pager 2>/dev/null | grep -q "PM: suspend exit" && break
	done
	sleep 1
	echo; echo "================ back at $(date '+%H:%M:%S') ================"
	snap_ws $SNAP/after
	snap_irq $SNAP/irq-after
	local e1; e1=$(energy_uwh)
	report_cycle "--after-cursor=$cursor"
	echo
	echo "PMIC RTC alarm after resume:"; pmic_alarm
	echo
	# wall time between "suspend entry" and "suspend exit" (in s2idle "Timekeeping suspended" is only the last idle segment)
	local t_in t_out secs=""
	t_in=$(journalctl _TRANSPORT=kernel --after-cursor="$cursor" -o short-unix --no-pager 2>/dev/null | grep -m1 "PM: suspend entry" | awk '{print $1}')
	t_out=$(journalctl _TRANSPORT=kernel --after-cursor="$cursor" -o short-unix --no-pager 2>/dev/null | grep "PM: suspend exit" | tail -1 | awk '{print $1}')
	[ -n "$t_in" ] && [ -n "$t_out" ] && secs=$(awk -v a="$t_in" -v b="$t_out" 'BEGIN{printf "%.0f", b-a}')
	if [ -n "$secs" ] && [ "$secs" -gt 0 ] && [ "$e0" -gt 0 ] && [ "$e1" -gt 0 ]; then
		awk -v e0="$e0" -v e1="$e1" -v s="$secs" 'BEGIN{printf "battery while asleep: %.0f mWh used in %.0f s wall time -> about %.2f W average draw\n", (e0-e1)/1000, s, (e0-e1)/1000/1000/(s/3600)}'
		echo "  (energy_now is reported in coarse steps by the ADSP battery manager; trust this only over 10+ minutes)"
		local segs; segs=$(journalctl _TRANSPORT=kernel --after-cursor="$cursor" --no-pager 2>/dev/null | grep -c "Timekeeping suspended for")
		[ "$segs" -gt 1 ] && echo "  s2idle: timekeeping was stopped in $segs separate segments (internal wakeups for timers/IRQs in between)"
	fi
	if journalctl _TRANSPORT=kernel --after-cursor="$cursor" --no-pager 2>/dev/null | grep -q "Checking wakeup interrupts" \
	   && ! journalctl _TRANSPORT=kernel --after-cursor="$cursor" --no-pager 2>/dev/null | grep -qE "Triggering wakeup from IRQ|Resume caused by IRQ"; then
		echo
		echo "VERDICT: no Linux-visible interrupt caused this wake. In '$old_state' that means firmware/PMIC"
		echo "         (an alarm or timer armed by the firmware, or the EC/PMIC via PON). Compare with --state s2idle."
	fi
	echo
	diff_ws $SNAP/before $SNAP/after
	echo
	diff_irq $SNAP/irq-before $SNAP/irq-after
	if [ "$alarm" != 0 ]; then
		echo
		if grep -qE "rtc|alarm" <<<"$(journalctl _TRANSPORT=kernel --after-cursor="$cursor" -g 'Triggering wakeup|Resume caused' --no-pager 2>/dev/null)"; then
			echo "RESULT: woken by the RTC alarm -> sleep held for the full $alarm min."
		else
			echo "RESULT: woke BEFORE the RTC alarm -> the IRQ/device above is the culprit."
		fi
		echo 0 > /sys/class/rtc/rtc0/wakealarm 2>/dev/null
	fi
	echo
	echo "30 s hands-off check: unsolicited keyboard/touchpad interrupts (only meaningful if you have not touched anything since resume)"
	local k0 t0 k1 t1
	k0=$(cat "$KBD/power/wakeup_active_count" 2>/dev/null || echo 0); t0=$(cat "$TP/power/wakeup_active_count" 2>/dev/null || echo 0)
	sleep 30
	k1=$(cat "$KBD/power/wakeup_active_count" 2>/dev/null || echo 0); t1=$(cat "$TP/power/wakeup_active_count" 2>/dev/null || echo 0)
	echo "  keyboard: $((k1-k0))   touchpad: $((t1-t0))"
	# restore
	[ -n "$old_kbd" ] && echo "$old_kbd" > "$KBD/power/wakeup"
	[ -n "$old_tp" ] && echo "$old_tp" > "$TP/power/wakeup"
	[ -n "$state" ] && echo "$old_state" > /sys/power/mem_sleep
	[ -e $TMPFILES ] || echo "$old_dbg" > /sys/power/pm_debug_messages
	echo "done (wake settings restored; pm_debug_messages=$(cat /sys/power/pm_debug_messages))"
}

# --- input: do the HID interrupts become input events? -------------------------
cmd_input() {
	need_root
	local secs=${1:-10}
	echo "keep your hands off the keyboard and touchpad for $secs s ..."
	local k0 t0; k0=$(cat "$KBD/power/wakeup_active_count" 2>/dev/null || echo 0); t0=$(cat "$TP/power/wakeup_active_count" 2>/dev/null || echo 0)
	python3 - "$secs" <<'PY'
import glob, os, select, struct, sys, time
secs = float(sys.argv[1])
devs = {}
for n in glob.glob('/sys/class/input/input*/name'):
    name = open(n).read().strip()
    if 'hid-over-i2c' in name or 'ASUS EC' in name or name == 'gpio-keys':
        ev = glob.glob(os.path.dirname(n) + '/event*')
        if ev:
            devs['/dev/input/' + os.path.basename(ev[0])] = name
fds = {}
for path, name in devs.items():
    try:
        fds[os.open(path, os.O_RDONLY | os.O_NONBLOCK)] = (path, name)
    except OSError as e:
        print(f'  {path} ({name}): cannot open: {e}')
counts = {fd: {} for fd in fds}
fmt = 'llHHi'; sz = struct.calcsize(fmt)
types = {0: 'SYN', 1: 'KEY', 2: 'REL', 3: 'ABS', 4: 'MSC', 5: 'SW'}
end = time.time() + secs
while time.time() < end:
    r, _, _ = select.select(list(fds), [], [], 0.5)
    for fd in r:
        try:
            data = os.read(fd, sz * 64)
        except BlockingIOError:
            continue
        for i in range(0, len(data) - sz + 1, sz):
            _, _, t, c, v = struct.unpack(fmt, data[i:i+sz])
            counts[fd][types.get(t, str(t))] = counts[fd].get(types.get(t, str(t)), 0) + 1
for fd, (path, name) in fds.items():
    c = counts[fd]
    total = sum(v for k, v in c.items() if k != 'SYN')
    print(f'  {path} {name!r}: {total} input events' + (f'  {c}' if c else ''))
PY
	local k1 t1; k1=$(cat "$KBD/power/wakeup_active_count" 2>/dev/null || echo 0); t1=$(cat "$TP/power/wakeup_active_count" 2>/dev/null || echo 0)
	echo "  interrupts in that time: keyboard $((k1-k0)), touchpad $((t1-t0))"
	echo "Interrupts with zero events = the device raises its line but the report is empty (driver-level noise,"
	echo "costs a little power, invisible to Plasma). Events with nobody touching = Plasma sees activity and never idles."
}

# --- install / uninstall ------------------------------------------------------
cmd_install() {
	need_root
	local noinput=0
	case ${1:-} in
		--no-input-wake) noinput=1 ;;
		"") ;;
		*) die "unknown option $1" ;;
	esac
	grep -qw s2idle /sys/power/mem_sleep || die "kernel offers no s2idle: $(cat /sys/power/mem_sleep)"
	mkdir -p "$(dirname $SLEEPCONF)"
	{
		echo "# ASUS Vivobook S 15 (X1E80100): the firmware's 'deep' state wakes itself after exactly 10 minutes"
		echo "# and draws about the same as s2idle (~2.5 W), so sleep in s2idle.  x1e-vivobook-setup/power/sleep-debug.sh"
		echo "[Sleep]"
		echo "MemorySleepMode=s2idle"
	} > $SLEEPCONF
	echo s2idle > /sys/power/mem_sleep
	echo "w /sys/power/pm_debug_messages - - - - 1" > $TMPFILES
	echo 1 > /sys/power/pm_debug_messages
	# s2idle resume leaves the panel with wrong colours until a mode set: do one after every resume
	install -d $FIXDIR
	install -m755 "$HERE/resume-display-fix.sh" $FIXDIR/resume-display-fix.sh
	install -m644 "$HERE/$FIXUNIT" /etc/systemd/system/$FIXUNIT
	systemctl daemon-reload
	systemctl enable $FIXUNIT >/dev/null 2>&1
	if [ $noinput = 1 ]; then
		{
			echo "# ASUS Vivobook S 15 (X1E80100): keyboard/touchpad are not wake sources; lid switch and power button remain."
			echo 'ACTION=="add|bind", SUBSYSTEM=="i2c", ENV{OF_NAME}=="keyboard", ENV{OF_COMPATIBLE_0}=="hid-over-i2c", ATTR{power/wakeup}="disabled"'
			echo 'ACTION=="add|bind", SUBSYSTEM=="i2c", ENV{OF_NAME}=="touchpad", ENV{OF_COMPATIBLE_0}=="hid-over-i2c", ATTR{power/wakeup}="disabled"'
		} > $RULE
		udevadm control --reload
		[ -n "$KBD" ] && echo disabled > "$KBD/power/wakeup"
		[ -n "$TP" ] && echo disabled > "$TP/power/wakeup"
	fi
	echo "installed $SLEEPCONF, $TMPFILES, $FIXUNIT$([ $noinput = 1 ] && echo " and $RULE"); applied now:"
	cmd_status | head -4
}

cmd_uninstall() {
	need_root
	rm -f $SLEEPCONF $TMPFILES
	systemctl disable $FIXUNIT >/dev/null 2>&1; rm -f /etc/systemd/system/$FIXUNIT $FIXDIR/resume-display-fix.sh; rmdir $FIXDIR 2>/dev/null; systemctl daemon-reload
	if [ -e $RULE ]; then
		rm -f $RULE; udevadm control --reload
		[ -n "$KBD" ] && echo enabled > "$KBD/power/wakeup"
		[ -n "$TP" ] && echo enabled > "$TP/power/wakeup"
	fi
	echo deep > /sys/power/mem_sleep 2>/dev/null
	echo 0 > /sys/power/pm_debug_messages
	echo "removed; sleep state back to the kernel default ($(cat /sys/power/mem_sleep)), wake logging off"
}

case ${1:-} in
	test) shift; cmd_test "$@" ;;
	report) need_root; cmd_report ;;
	status) cmd_status ;;
	input) shift; cmd_input "$@" ;;
	install) shift; cmd_install "$@" ;;
	uninstall) cmd_uninstall ;;
	*) sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
