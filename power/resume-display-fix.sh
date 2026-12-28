#!/bin/bash
# resume-display-fix.sh - after s2idle resume on the Vivobook S 15 (X1E80100) the panel
# shows wrong colours on gradients (display-controller state not restored); a mode set
# repairs it.  Flip every enabled output to another mode and back, inside the active
# Wayland session.  Run by x1e-resume-display-fix.service after suspend.target; can be
# run by hand as the desktop user with no arguments.
set -u
DELAY=${DELAY:-3}

flip() {   # runs as the desktop user
	local out; out=$(kscreen-doctor -o 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g') || exit 0
	local name="" cur="" other=""
	while IFS= read -r line; do
		case $line in
			Output:*) name=$(awk '{print $3}' <<<"$line"); cur=""; other="" ;;
			*Modes:*)
				[ -n "$name" ] || continue
				cur=$(grep -oE '[0-9]+:[0-9x@.]+\*' <<<"$line" | head -1 | cut -d: -f1)
				other=$(grep -oE '[0-9]+:[0-9x@.]+' <<<"$line" | cut -d: -f1 | grep -vx "$cur" | head -1)
				if [ -n "$cur" ] && [ -n "$other" ]; then
					kscreen-doctor "output.$name.mode.$other" >/dev/null 2>&1
					sleep 2
					kscreen-doctor "output.$name.mode.$cur" >/dev/null 2>&1
					echo "$name: mode $other -> $cur"
				fi ;;
		esac
	done <<<"$out"
}

if [ "$(id -u)" != 0 ]; then flip; exit 0; fi

sleep "$DELAY"
# find the active graphical session and run the flip inside it
for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
	type=$(loginctl show-session "$s" -p Type --value); active=$(loginctl show-session "$s" -p Active --value)
	[ "$type" = wayland ] && [ "$active" = yes ] || continue
	uid=$(loginctl show-session "$s" -p User --value); user=$(loginctl show-session "$s" -p Name --value)
	wl=$(ls /run/user/"$uid"/ 2>/dev/null | grep -m1 '^wayland-[0-9]*$')
	[ -n "$wl" ] || continue
	runuser -u "$user" -- env XDG_RUNTIME_DIR=/run/user/"$uid" WAYLAND_DISPLAY="$wl" \
		DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/"$uid"/bus bash "$0"
done
exit 0
