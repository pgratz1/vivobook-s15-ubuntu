#!/bin/bash
# load-probe.sh [SECONDS] - where is the time going? Run it while a game or build
# runs (no root). Samples per-core CPU busy %, per-cluster frequency, GPU clock
# residency and busy estimate, draw and temperatures, then says what looks like
# the bottleneck: one pegged core (single-thread bound), all cores busy (CPU
# bound), GPU at its top clock most of the time (GPU bound), or none of those
# (frame cap, vsync, I/O, or the work is elsewhere).
set -u
SECS=${1:-10}
GPU=$(ls -d /sys/class/devfreq/*.gpu 2>/dev/null | head -1)
BAT=/sys/class/power_supply/qcom-battmgr-bat

cpu_snap() { awk '/^cpu[0-9]+ /{idle=$5+$6; tot=0; for(i=2;i<=NF;i++) tot+=$i; print $1, tot, idle}' /proc/stat; }
# trans_stat rows: "  300000000: n n ... time(ms)"; the current state's row starts with "* ". Print "freq time".
gpu_snap() { [ -n "$GPU" ] && awk '{ f=$1; if (f=="*") f=$2; if (f ~ /^[0-9]+:$/ && $NF ~ /^[0-9]+$/) { sub(/:/,"",f); print f, $NF } }' "$GPU/trans_stat" | sort; }
draw_uw() { local p; p=$(cat $BAT/power_now 2>/dev/null) || echo 0; echo "${p#-}"; }

c0=$(cpu_snap); g0=$(gpu_snap); d0=$(draw_uw); t0=$(date +%s.%N)
freqs=""; n=0
for ((i=0; i<SECS; i++)); do
	sleep 1
	f=$(for p in /sys/devices/system/cpu/cpufreq/policy*; do echo -n "$(( $(cat "$p/scaling_cur_freq")/1000 )) "; done)
	g=$([ -n "$GPU" ] && echo $(( $(cat "$GPU/cur_freq")/1000000 )))
	freqs="$freqs
$f| $g"
	n=$((n+1))
	printf '.'
done; echo
c1=$(cpu_snap); g1=$(gpu_snap); d1=$(draw_uw); t1=$(date +%s.%N)

echo "== CPU busy % per core over ${SECS}s (clusters: 0-3, 4-7, 8-11)"
paste <(echo "$c0") <(echo "$c1") | awk '{busy=100*(1-($6-$3)/($5-$2)); printf "%s %3.0f%%  ", $1, busy; if(busy>mx){mx=busy; mxc=$1}; sum+=busy; k++; if ((NR%4)==0) printf "\n"} END{printf "max core %s %.0f%%, mean %.0f%%\n", mxc, mx, sum/k; print mx, sum/k > "/dev/stderr"}' 2>"${TMPDIR:-/tmp}/x1e-probe-$$" 
read -r MAXCORE MEAN < "${TMPDIR:-/tmp}/x1e-probe-$$"; rm -f "${TMPDIR:-/tmp}/x1e-probe-$$"
echo "== CPU MHz per cluster (and GPU MHz) each second:"; echo "$freqs" | sed '/^$/d' | awk '{printf "   %s\n", $0}' | head -${SECS}
if [ -n "$GPU" ]; then
	echo "== GPU clock residency over the window (ms at each MHz):"
	join <(echo "$g0") <(echo "$g1") | sort -n | awk '{d=$3-$2; if(d>0){printf "   %5d MHz %6d ms\n", $1/1000000, d; tot+=d; top=$1; toptime=d}} END{printf "   active total %d ms of %d; at top clock %.0f%%\n", tot, '"$SECS"'*1000, (tot>0?100*toptime/tot:0); print (tot>0?100*toptime/tot:0), tot > "/dev/stderr"}' 2>"${TMPDIR:-/tmp}/x1e-probe-$$"
	read -r GPUTOP GPUACT < "${TMPDIR:-/tmp}/x1e-probe-$$"; rm -f "${TMPDIR:-/tmp}/x1e-probe-$$"
	echo "   GPU runtime status now: $(cat "$GPU/device/power/runtime_status" 2>/dev/null)   governor $(cat "$GPU/governor")   range $(( $(cat "$GPU/min_freq")/1000000 ))..$(( $(cat "$GPU/max_freq")/1000000 )) MHz"
else GPUTOP=0; GPUACT=0; fi
echo "== draw: $(awk -v a="$d0" -v b="$d1" 'BEGIN{printf "%.1f -> %.1f W", a/1e6, b/1e6}')   temps: $(for t in /sys/class/thermal/thermal_zone*; do case $(cat "$t/type") in cpuss0-top-thermal|cpuss1-top-thermal|cpuss2-top-thermal|gpuss-0-thermal) printf '%s=%d ' "$(cat "$t/type" | sed 's/-thermal//')" $(( $(cat "$t/temp")/1000 ));; esac; done)"
echo "== cooling engaged: $(for c in /sys/class/thermal/cooling_device*; do s=$(cat "$c/cur_state"); [ "$s" != 0 ] && printf '%s=%s ' "$(cat "$c/type")" "$s"; done)(none listed = no throttling)"
echo
echo "== reading"
awk -v mx="$MAXCORE" -v mean="$MEAN" -v gtop="$GPUTOP" -v gact="$GPUACT" -v secs="$SECS" 'BEGIN{
	gbusy = gact/(secs*1000)*100
	if (mx > 85 && mean < 40) print "   one core is pegged (" int(mx) "%) while the rest idle: SINGLE-THREAD bound. Clock ceiling is the only lever and it is already at max."
	else if (mx > 65 && mean < 30) print "   one core carries most of the load (" int(mx) "%, mean " int(mean) "%): largely single-thread bound, with some waiting (vsync/frame cap or GPU sync). Clocks are not the limit."
	else if (mean > 70) print "   most cores busy (" int(mean) "% mean): CPU bound across threads."
	else if (gbusy > 80 && gtop > 70) print "   GPU active " int(gbusy) "% of the time, " int(gtop) "% of it at the top clock: GPU bound. Nothing to raise; only rendering less helps."
	else if (gbusy > 80) print "   GPU active " int(gbusy) "% of the time but mostly below its top clock: the governor is holding it down -> try performance.sh on --pin."
	else print "   neither CPU nor GPU saturated (max core " int(mx) "%, mean " int(mean) "%, GPU active " int(gbusy) "%): frame cap / vsync, waiting on I/O, or software rendering. Check the renderer: glxinfo -B | grep -i renderer ; vulkaninfo --summary | grep -i devicename"
}'
