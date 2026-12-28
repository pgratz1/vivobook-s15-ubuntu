# ASUS Vivobook S 15 (S5507QA, Snapdragon X Elite X1E80100) on Ubuntu 26.04

Scripts, device-tree overlay, kernel module and notes that make the remaining
hardware of this laptop work on Ubuntu 26.04 with the `linux-qcom-x1e` kernel
from the ubuntu-concept/x1e PPA (tested on 7.2.0-18-qcom-x1e, KDE Plasma on
Wayland). Covered: speakers, headset jack and microphones, the front camera,
CPU frequency scaling, battery-saver and performance modes, suspend diagnostics,
the keyboard's Fn hotkeys, backlight and Fn-lock, and the SDDM login race.
Each section below explains what was broken, why, and what the fix does.
Everything is re-runnable and reversible.

**Warning:** `install.sh` rewrites the device tree *inside* `/boot/vmlinuz-<kver>`
(a backup goes to `/var/backups/x1e/`). A bad DTB means the kernel does not
boot. Keep the stock `-generic` kernel installed and read "If it does not
boot" below before running it.

Community projects this builds on are listed in `SOURCES.txt`; licenses in
`LICENSE`.

## Audio + camera

## Why nothing works out of the box

1. The upstream device tree for this laptop has no `sound` node and leaves the
   camera blocks (CCI, CAMSS) disabled. The ADSP firmware, kernel drivers and
   audio topology file are all present; the hardware is simply not described.
2. Ubuntu's `linux-qcom-x1e` kernel is a stubble UKI: all board DTBs live in
   `.dtbauto` PE sections inside `/boot/vmlinuz-<kver>` and the EFI stub picks
   one by SMBIOS. `/boot/dtb`, `/lib/firmware/<kver>/device-tree/` and GRUB's
   `devicetree` are not used. The DTB has to be replaced inside the image.
3. alsa-ucm-conf sends this laptop's DMI string to the Lenovo T14s profile,
   which fails to open, so WirePlumber falls back to "Dummy Output".

## What is here

| File | Purpose |
|---|---|
| `overlay/10-audio.dtsi` | sound card, 2x WSA8845 speakers, WCD9385 headset codec, internal DMIC pair (from BurninChrome/vivobook-s15-fedora, mics verified there) |
| `overlay/20-camera.dtsi` | OV02C10 front camera on CCI1/CSIPHY4, its rails and pins, in this kernel's CAMSS binding |
| `build-dtb.sh [KVER]` | stock DTB + overlay -> `build/x1e80100-asus-vivobook-s15-<KVER>.dtb` (no root) |
| `install.sh [KVER]` | writes that DTB into `/boot/vmlinuz-<KVER>` (backup in `/var/backups/x1e/`) and installs the UCM profile (root) |
| `install.sh --hook` | also installs `/etc/kernel/postinst.d/zz-x1e-vivobook-dtb` so a kernel upgrade re-applies the DTB |
| `install.sh --restore` | puts the pristine vmlinuz and UCM dispatcher back |
| `verify.sh` | post-reboot checks |
| `patch-vmlinuz-dtb.py` | the section patcher (from bingo1991/qcom-x1e-vivobook-s15) |
| `50-qcom-camss-hide-v4l2.conf` | WirePlumber rule hiding the raw CAMSS nodes; installed to `~/.config/wireplumber/wireplumber.conf.d/` |

## Steps

```bash
./build-dtb.sh                      # as the normal user
sudo ./install.sh --hook            # patch vmlinuz, install UCM, add kernel hook
sudo reboot
./verify.sh
```

Expected after the reboot: `aplay -l` shows card `X1E80100-ASUS-Vivobook-S15`,
`wpctl status` lists Speaker (default), and a `/dev/media0` plus an `ov02c10`
v4l-subdev exist. Headphones are a separate card profile (switch in the KDE
audio settings or `pavucontrol`); plug detection does not auto-switch.

Start with the volume low: the speaker amplifiers run without the Windows DSP
speaker-protection tuning.

## If it does not boot

Hold Esc (or Shift) at power-on to get the GRUB menu, boot the
`7.0.0-56-generic` kernel, then:

```bash
sudo python3 ~/x1e-vivobook-setup/patch-vmlinuz-dtb.py --vmlinuz /boot/vmlinuz-7.2.0-18-qcom-x1e --restore --yes
```

## After a kernel or alsa-ucm-conf upgrade

The kernel hook handles new `linux-image-*-qcom-x1e` installs. An
`alsa-ucm-conf` upgrade overwrites the dispatcher: run `sudo ./install.sh` again.

## Known limits (from the community reports)

- Camera: works through libcamera (software ISP); picture is dark/noisy without
  a tuning file; browsers need the PipeWire camera flag
  (`chrome://flags/#enable-webrtc-pipewire-camera`). If the CCI probe fails with
  `-110`, the kernel needs the "i2c-qcom-cci: power on GDSC before hw init"
  patch (not in mainline as of Oct 2026).
- Headset mic on the 3.5 mm jack and jack auto-switching: unverified.
- IR camera (HM1092): no mainline driver.

See `SOURCES.txt` for the upstream community projects.

## Power: CPU frequency scaling (added 2026-12-23)

`scmi-cpufreq` is built as a module in Ubuntu's `linux-qcom-x1e` and nothing
auto-loads it, so the kernel runs with no cpufreq driver. Test with
`sudo modprobe scmi_perf_domain && sudo modprobe scmi-cpufreq` (two separate modprobe calls; one call treats the second name as a parameter) and check that
`/sys/devices/system/cpu/cpu0/cpufreq/` appears; if it does, make it permanent
with `sudo cp power/scmi-cpufreq.conf /etc/modules-load.d/`.

Governor: the kernel defaults to `ondemand`, which spikes idle clusters to
3.4 GHz. `power/x1e-cpufreq-governor.service` sets `schedutil` at boot:
`sudo cp power/x1e-cpufreq-governor.service /etc/systemd/system/ && sudo systemctl enable --now x1e-cpufreq-governor.service`.
Result on 2026-12-23: idle draw fell from about 10.2 W to about 8.5 W just
from loading scmi-cpufreq (ondemand, 120 Hz panel, Maestral still syncing).

## Power: battery saver script (added 2026-12-25)

`power/battery-saver.sh` is the X1E equivalent of `powertop --auto-tune` plus
a cpufreq cap: one root script that pushes everything with a power knob toward
its lowest usable state, records each old value in
`/run/x1e-battery-saver/state`, and puts it all back on `off` (a reboot also
resets everything). Nothing is installed unless you ask for the udev rule.

```bash
sudo power/battery-saver.sh on             # desktop stays responsive
sudo power/battery-saver.sh on --extreme   # longest runtime, noticeably slower
sudo power/battery-saver.sh off            # restore every recorded setting
sudo power/battery-saver.sh status         # settings + instantaneous draw
power/battery-saver.sh measure 30          # 30 s average draw and estimated runtime (no root)
sudo power/battery-saver.sh install-udev [--extreme]   # auto: on at unplug, off at plug-in, replayed at boot
sudo power/battery-saver.sh uninstall-udev
```

What it changes (normal / extreme):

| Area | Setting | normal | extreme |
|---|---|---|---|
| CPU | `scaling_max_freq` on all three clusters (table 710 MHz..3.42 GHz) | 2.19 GHz | 1.44 GHz |
| CPU | governor `schedutil`, `boost` 0, cpuidle governor `menu` -> `teo` | yes | yes |
| CPU | cores offline (lets firmware power-collapse the whole cluster) | none | 8-11 |
| GPU | Adreno devfreq `max_freq` (table 300 MHz..1.25 GHz) | 687 MHz | 390 MHz |
| PCIe | ASPM policy `default` -> `powersupersave`; runtime PM `auto` on root ports, Wi-Fi, NVMe | yes | yes |
| USB | runtime PM `auto` on the four dwc3 controllers, xHCI, PHYs; 2 s autosuspend for USB devices | no | yes |
| Radios | Wi-Fi power save on; Bluetooth rfkill-blocked | wifi only | both |
| Storage | `laptop_mode` 5, dirty writeback/expire 5 s -> 60 s | yes | yes |
| Display | keyboard backlight off (panel brightness is left alone: set it by hand for the room) | yes | yes |
| Display | panel refresh to the lowest mode at the current resolution (120 -> 60 Hz) via `kscreen-doctor` in the user's Wayland session | yes | yes |
| Platform | `powerprofilesctl set power-saver` (placeholder driver on this kernel; mostly informs KDE) | yes | yes |

Every value is a variable at the top of the script and can be overridden on
the command line, e.g. `sudo CPU_MAX_KHZ=1920000 GPU_MAX_HZ=800000000 power/battery-saver.sh on`
or `sudo OFFLINE_CPUS="4 5 6 7 8 9 10 11" power/battery-saver.sh on --extreme`
for a four-core machine.

Why these knobs and not others: `scmi-cpufreq` has no energy-performance
preference, so the cap on `scaling_max_freq` is the lever (the top of the
voltage/frequency table is where efficiency collapses); the GPU already drops
to 300 MHz and runtime-suspends when idle, so only its ceiling is capped; NVMe
APST is already active with the kernel default 100 ms latency; the audio DSP
manages its own power; `nmi_watchdog` is already 0. The X1E80100 cpuidle
driver exposes only WFI and `cpu-sleep-0`, so cluster power collapse is up to
firmware, which is why taking a whole cluster offline is the extreme option.

Measured 2026-12-27, idle desktop at 60 Hz: 5.5 W before, 4.7 to 4.9 W after
`on` (that run also capped the then-100 % brightness; the cap has since been
removed, so expect less at idle). The non-display knobs matter mostly under
load, where the 2.19 GHz cap keeps a compile or a heavy web page near 12 to
15 W instead of 25 to 30 W. On this OLED panel, brightness and how much white
is on screen are the biggest idle levers; a dark theme costs nothing. Use
`measure` before and after each change to see what a knob is worth on your
workload; the USB runtime PM step is the one to drop first if a USB-C dock or
hot-plugged device stops being detected.

## Power: performance mode (added 2026-12-28)

KDE's power-mode switch offers only "balanced" and "power saver" on this
laptop because power-profiles-daemon finds nothing to drive: no ACPI
`platform_profile` (device-tree boot, no ACPI), and `scmi-cpufreq` has no
energy-performance preference. It falls back to its "placeholder" driver,
which publishes the setting on D-Bus and changes nothing in hardware.
`power/performance.sh` does by hand what the missing button does elsewhere,
with the same record-and-restore design as the battery saver (state in
`/run/x1e-performance/state`; the two scripts are exclusive and `on` turns
the other off first).

```bash
sudo power/performance.sh on          # max ceilings, GPU floor 687 MHz, 120 Hz, no PCIe/Wi-Fi power states
sudo power/performance.sh on --pin    # also pin the CPU (performance governor) and GPU (1.25 GHz)
sudo power/performance.sh off
sudo power/performance.sh status
```

What `on` changes (normal / `--pin`):

| Area | Setting | normal | pin |
|---|---|---|---|
| CPU | all cores online, `scaling_max_freq` = hardware max (3.42 GHz) | yes | yes |
| CPU | governor | `schedutil` (ramps in 45 us) | `performance` (3.42 GHz always) |
| CPU | cpuidle governor `menu` (lower wake latency than `teo`) | yes | yes |
| GPU | `max_freq` 1.25 GHz, `min_freq` 687 MHz (no 300 MHz dips while active) | yes | yes |
| GPU | devfreq governor | `simple_ondemand` | `performance` |
| PCIe | ASPM policy `performance`, runtime PM `on` for NVMe, Wi-Fi, root ports | yes | yes |
| Radios | Wi-Fi power save off | yes | yes |
| Storage | `laptop_mode` 0, writeback 5 s / expire 30 s (kernel defaults) | yes | yes |
| Display | panel to its highest refresh rate (60 -> 120 Hz) via `kscreen-doctor` | yes | yes |

Before writing it, the GPU was checked for an actual limit: `devfreq`
`max_freq` was already 1.25 GHz, the trip that throttles the GPU is at 95 °C
(it idles at 35 °C), and `trans_stat` shows the clock does reach 1.25 GHz
under load. The 687 MHz plateau seen on light desktop work is the `msm`
driver's boost level, with a drop to 300 MHz whenever the GPU idles. Raising
`min_freq` to 687 MHz removes that dip; `--pin` removes the ramp entirely at
a real power cost. `cpufreq/boost` exists but this SKU (X1E-78-100) has no
boost frequencies, so it is left alone.

Plugged in or not makes no difference to what the script can set: the
firmware imposes no battery-only ceiling here (a 41 W compile ran on battery
at the full 3.42 GHz). It only changes what it costs. On battery, 120 Hz,
PCIe links held in L0 and Wi-Fi power save off add roughly 1 to 2 W at idle,
and the lifted CPU ceiling raises energy per unit of work (see the battery
saver section: the same compile at 2.19 GHz uses about 40 % less energy for
about 50 % more time).

### Is a clock ceiling even the limit? `power/load-probe.sh`

`power/load-probe.sh [SECONDS]` (no root) samples per-core CPU busy, per-cluster
and GPU clocks, GPU clock residency from `devfreq` `trans_stat`, draw, temperatures
and engaged cooling devices while a game or build runs, then states what the
numbers look like: one pegged core (single-thread bound), all cores busy
(CPU bound), GPU mostly at its top clock (GPU bound), GPU active but held
below its top clock (governor; try `--pin`), or nothing saturated (frame cap,
vsync, I/O, or software rendering). First use, on a game under development:
one core at 76 to 95 % with its cluster already at 3417 MHz, the GPU active
77 % of the time and at 1.25 GHz for half of it, no throttling. That game is
bound by its main thread, which is why `performance.sh on` changed neither
its frame rate nor its wattage.

## Power: suspend / resume (investigation started 2026-12-27)

Status: diagnosed and worked around. The firmware's `deep` state wakes the
machine by itself after exactly 10 minutes (a firmware/ADSP timer, no
Linux-visible IRQ) and saves no power over `s2idle`; `s2idle` holds but
leaves the panel colours wrong until a mode set. `sudo power/sleep-debug.sh
install` makes `s2idle` the default and adds a post-resume mode set. Symptom
reported: the laptop sleeps, wakes by itself after a few minutes, and does
not go back to sleep.

### What the journal shows (Dec 23 to 25, kernel 7.2.0-18, state `deep`)

Suspend itself works: `mem_sleep` defaults to `deep` (PSCI system suspend, the
firmware advertises it), every cycle gets through "Disabling non-boot CPUs",
and the one cycle done with the lid closed (Dec 24, 07:20) held for 18 minutes
and ended with "Lid opened". With the lid open the other six cycles lasted
6 s, 38 s, 68 s, 2 min 22 s, 2 min 34 s and 78 s. Three of those were followed
within seconds by a screen-unlock, so someone was at the machine; the other
three were not, which looks like a spurious wake. No cycle recorded a cause,
because `/sys/power/pm_debug_messages` was 0, so the kernel never logged
"Triggering wakeup from IRQ N".

Devices armed as wake sources on this board (DT `wakeup-source`): the lid
switch (`gpio-keys`), the power button, the keyboard EC at i2c `5-003a` and the
touchpad at i2c `2-0015` (both `hid-over-i2c`), the Wi-Fi MHI controller, the
four dwc3 USB controllers, the ADSP/CDSP remoteprocs and the thermal sensors.
There is no RTC alarm set and no systemd timer with `WakeSystem=` (and Linux
could not set one: the RTC node has `qcom,no-alarm`).

The prime suspect is the I2C HID keyboard/touchpad interrupt: two Launchpad
reports on sibling X1E laptops found exactly that. On a Yoga Slim 7x
([LP: #2120769](https://bugs.launchpad.net/bugs/2120769)) `pm_debug_messages`
showed "Triggering wakeup from IRQ 203", the `hid-over-i2c` line in
`/proc/interrupts`; on a Zenbook A14 ([LP: #2127013](https://bugs.launchpad.net/bugs/2127013))
the wakes were the `hid-over-i2c` IRQ and, when charging, `pmic_glink.ucsi`.
The same interrupt would also explain "never goes back to sleep": if the
touchpad or EC keeps sending reports, Plasma sees user activity and its idle
timer never expires. Alternatives still open: the ASUS EC sending a periodic
report on the keyboard HID link, the ADSP battery manager (glink IRQs fire
about 3 to 4 times a second even at idle), and the Wi-Fi MHI wake.

Plasma side: `~/.config/powerdevilrc` has `AutoSuspendAction=0` on AC (never
auto-suspend while plugged in) and the Plasma default on battery. That is not
a bug, but it means a spurious wake while plugged in stays awake by design.

### First logged test (2026-12-27, lid open, hands off)

`test` with `pm_debug_messages` on: `deep` held for exactly
"Timekeeping suspended for 599.236 seconds", then the machine woke by itself.
The kernel's "Checking wakeup interrupts" pass found no armed IRQ pending,
`/sys/power/pm_wakeup_irq` reports no data, and the only wakeup-source
counters that moved were the keyboard EC (one event) and
`qcom-battmgr-bat` (one event, 82 ms after resume, the battery status push
that follows every resume). So no device Linux knows about woke it; with
`deep` being PSCI SYSTEM_SUSPEND, the wake came from firmware or the PMIC.
Ten minutes to the second is a timer, and the RTC node's `qcom,no-alarm`
says the firmware, not Linux, owns the PMIC alarm. Working theory: the ASUS
firmware arms a 10-minute alarm whenever it enters system suspend (the kind of
periodic wake Windows modern standby relies on), so `deep` can never hold
longer than that on this firmware. The keyboard/touchpad theory above is
not what woke it this time, but the hands-off counter check after resume did
show the touchpad streaming interrupts (about 37 a second with nobody
touching it), which is still the best explanation for Plasma never idling
back to sleep afterwards.

Two ways out, to be settled by the next two tests: `s2idle` (the AP stays
under Linux control; a firmware alarm cannot pull it out, but the X1E cpuidle
driver only exposes `cpu-sleep-0`, so the drain may be a lot higher), or
stay on `deep` and re-suspend automatically after a wake that no Linux IRQ
caused. `test` now reads the PMIC RTC alarm registers before and after
(through the SPMI regmap in debugfs) to confirm or refute the firmware-alarm
theory, prints the battery energy used while asleep, and takes `--state`.

Second `deep` run (14:48): again 599.2 s, again no Linux-visible IRQ. The
PMIC RTC alarm registers (read through the SPMI regmap) showed no alarm armed
before suspend and no alarm status latched after, so the 10-minute timer is
not the PMIC RTC: it is in the SoC firmware (AOP/TZ) or the ADSP. Battery
energy dropped 420 mWh in those 10 minutes, about 2.5 W, so `deep` on this
firmware is barely a sleep state at all (roughly a day on a full battery).
The touchpad again raised 38 interrupts a second with nobody touching it.

Hands-off input check (`input 10`): the touchpad raised 0 interrupts and 0
events in 10 s, so it does not stream on its own; the earlier post-resume
counts were the pointer being moved. That theory is dropped. `status`
showed no PMIC RTC alarm at any time.

`s2idle` run (15:04): held 12 minutes and was ended by IRQ 207, the keyboard,
when a key was tapped on purpose. Battery energy dropped 560 mWh in those
12 minutes, about 2.8 W, the same as `deep`. The kernel log shows the
10-minute event is real in `s2idle` too: timekeeping was stopped for 595.9 s,
then came a burst of 27 zero-length wakeups, then 121 s more of idle. In
`s2idle` that event is just an interrupt the kernel services and goes back
to sleep on; in `deep` the same event is a full firmware wake. After this
resume the desktop colours looked slightly off (kwin logged "The main
thread was hanging temporarily" right after resume); whether that is a
one-off or an `s2idle` display-resume bug is still open.

**Conclusion so far:** `s2idle` is the usable sleep state on this firmware.
`deep` cannot hold longer than 10 minutes with the lid open and saves
nothing over `s2idle`. Both cost about 2.5 W asleep (roughly 20 hours on a
full battery), which is the platform's current state on Linux rather than
something this repo can fix: the X1E cpuidle driver exposes only
`cpu-sleep-0`, so clusters and the SoC never power-collapse. (The one
lid-closed `deep` cycle on Dec 24 held 18 minutes, so the firmware timer
may depend on lid or AC state; not re-tested.)

**s2idle colour glitch.** After the `s2idle` resume the wallpaper's purple
and blue gradients looked wrong while text and flat colours looked normal.
A Spectacle screenshot compared pixel by pixel against the wallpaper file
(`Next`, dark variant, scaled to 2880x1620) matched to within 1/255 on
average, so kwin's composited frame is correct and the fault is downstream
of the compositor: display-controller colour state (dither/gamma/CSC) or
the eDP link not fully restored by the `msm` driver's s2idle resume. A
forced mode set repairs it: `kscreen-doctor output.eDP-1.mode.1` (120 Hz),
then back to `mode.2` (60 Hz), confirmed by eye. A DPMS off/on was not
needed. `power/resume-display-fix.sh` does that flip for every enabled
output inside the active Wayland session (found through `loginctl`), and
`power/x1e-resume-display-fix.service` runs it 3 s after every resume.

`install` therefore makes `s2idle` the default through a systemd
`sleep.conf` drop-in (`MemorySleepMode=s2idle`, systemd 259 here), installs
the resume display fix, keeps `pm_debug_messages` on, and only adds the
keyboard/touchpad udev rule if asked (`--no-input-wake`). `test` also lists
every IRQ that fired while asleep, which is how the 10-minute event gets a
name on a later run.

Confirmation run after `install` (15:29 to 16:59): `s2idle` held 90 minutes
and ended on IRQ 207, a deliberate key press; the panel colours were right
on resume with no manual step. Battery energy fell 4130 mWh in 5415 s,
2.75 W, a figure long enough to trust. The interrupt counts over the nap
name the 10-minute event: `glink-smem`/`ipcc_0` fired about 1450 times and
`qcom-battmgr-bat` logged seven status pushes, one every 13 minutes or so.
That is the ADSP battery manager talking to the kernel. In `s2idle` the
kernel services it and goes back to idle; in `deep` the ADSP's message is a
firmware-level wake of the whole SoC. The other steady sources were the
arch timer (3.6 ticks a second, 189 separate idle segments), the GPU and
the display controller IRQs, and Wi-Fi MSIs. The drain itself is a platform
limit for now: with only `cpu-sleep-0` exposed and no cluster or system
idle state in Ubuntu's device tree, the SoC never power-collapses. Enabling
those domain idle states in the DTB overlay is the next lever if 2.75 W
matters, and it is a separate, riskier project.

### Tool: `power/sleep-debug.sh`

```bash
sudo power/sleep-debug.sh status                 # sleep state, armed wake sources and IRQs, PMIC alarm
sudo power/sleep-debug.sh input 10               # hands-off: do keyboard/touchpad interrupts become input events?
sudo power/sleep-debug.sh test                   # log the wake cause (wake it yourself with the power button if it holds)
sudo power/sleep-debug.sh test --state s2idle    # same, but in s2idle instead of the firmware's deep state
sudo power/sleep-debug.sh test --no-input-wake   # same with keyboard+touchpad wake off
sudo power/sleep-debug.sh report                 # analyse the most recent suspend in the journal
sudo power/sleep-debug.sh install [--no-input-wake]   # s2idle default + resume display fix (+ optional keyboard/touchpad wake off)
power/resume-display-fix.sh                      # by hand, as the desktop user: panel mode flip if colours look wrong
sudo power/sleep-debug.sh uninstall
```

`test` turns on `pm_debug_messages`, snapshots `/sys/kernel/debug/wakeup_sources`,
suspends, and on resume prints the wake IRQ and its `/proc/interrupts` line,
"Timekeeping suspended for N seconds", every wakeup source whose counters
moved, and the first user-space activity after resume. `--alarm MIN` would arm
the RTC as a control, but on this board the PMIC RTC node carries
`qcom,no-alarm` (the firmware owns the alarm; `rtcwake` fails with EINVAL and
`/sys/class/rtc/rtc0` has no `wakealarm`), so the script skips it with a note.
Instead, if the machine holds for about 10 minutes, wake it with the power
button or the lid; both are logged, so the report tells a self-wake from a
manual one. `--no-input-wake` disables the keyboard and touchpad as wake
sources for that one test only (restored afterwards), for a direct A/B.
Everything is sysfs and udev; nothing touches the DTB or the kernel.

Protocol used here, lid open, hands off the machine: `test` (deep) twice,
`status`, `input 10`, then `test --state s2idle`; results above. To apply the
conclusion: `sudo power/sleep-debug.sh install`, then any later suspend
(lid, menu, idle timer) uses `s2idle`; `report` shows what woke it, since
`pm_debug_messages` stays on. `uninstall` puts the kernel default (`deep`)
back.

## Keyboard: Fn hotkeys, keyboard backlight, Fn-lock (added 2026-12-23)

Status: working. Install with `sudo keyboard/install.sh`; details below.

### Diagnosis

The keyboard is an I2C HID device (0B05:4543, driver `hid-generic`). F1 to F3
(mute, volume down/up) are ordinary HID consumer keys and always worked. The
rest of the top row and Fn+Esc are sent as ASUS vendor report 0x5A (usage page
0xFF31), and the embedded controller only starts sending that report after a
handshake. `hid-generic` neither sends the handshake nor maps the report, so
those keys did nothing. The stock `hid-asus` module is no use either: its
device table lacks 0x4543, it never sends the EC enable command `5A D0 8F 01`,
and its keyboard-backlight LED goes through the x86-only `asus-wmi`. Upstream
Linux (checked against master on 2026-12-23) still has no support for this
keyboard.

### Fix: `hid-asus-ec` as a DKMS module

`keyboard/` carries the community `hid-asus-ec` driver (BurninChrome patch
0300, based on Alexandru Marc Serdeliuc's Zenbook A14 driver posted to
linux-input in Dec 2025, not upstream), packaged for DKMS so every new kernel
gets it rebuilt automatically (needs the `linux-headers-qcom-x1e` meta package,
which is installed).

| File | Purpose |
|---|---|
| `keyboard/hid-asus-ec/hid-asus-ec.c` | the driver (local keymap change, see below) |
| `keyboard/hid-asus-ec/Makefile`, `dkms.conf` | out-of-tree build, DKMS metadata (version 0.3) |
| `keyboard/install.sh` | installs build-essential + dkms if missing, removes any older version, builds, signs and installs the module for the running kernel, adds `/etc/modules-load.d/hid-asus-ec.conf`, installs the udev rule, loads the module and binds it to the keyboard right away |
| `keyboard/install.sh --uninstall` | removes all of it; keyboard goes back to `hid-generic` |
| `keyboard/70-vivobook-s15-kbd-hidraw.rules` | hidraw access for the logged-in user, for userspace EC tools |
| `keyboard/watch-kbd.py` | diagnostic: `sudo python3 keyboard/watch-kbd.py [seconds]` prints raw 0x5A reports and key events for the keyboard and the hotkey device while you press keys |

The module does not need to be in the initramfs: udev autoloads it from the
HID modalias when the keyboard appears, `hid-generic` refuses a device another
driver claims, and hid-core reprobes a device already bound to `hid-generic`
when a matching driver registers. Secure Boot is off, so the "module
verification failed ... tainting kernel" lines in dmesg are expected and
harmless.

What the driver does: sends the EC init (`5A 05 20 31 00 08`, `5A D0 8F 01`),
creates a second input device "ASUS EC hotkeys", the LED
`/sys/class/leds/asus::kbd_backlight` (0..3, with hardware-change
notification so KDE shows the OSD), the Fn-lock sysfs file
`/sys/bus/hid/devices/0018:0B05:4543.*/fn_lock`, turns the backlight off
during suspend and re-runs the init and restores state on resume.

### Key map (EC code -> Linux key -> what it does on KDE)

| Key | EC code | Linux key | Result |
|---|---|---|---|
| Fn+F4 | 0xC7 | handled in driver | cycles keyboard backlight 0..3, OSD via UPower |
| Fn+F5 / F6 | 0x10 / 0x20 | KEY_BRIGHTNESSDOWN / UP | screen brightness (`dp_aux_backlight`) |
| Fn+F7 | 0x7C (per community report) | KEY_MICMUTE | mic mute, KDE OSD |
| Fn+F8 (smiley) | 0x7E | KEY_F14 = XF86Launch5 | KDE Emoji Selector (bound, see below) |
| Fn+F9 | 0x85 (per community report) | KEY_CAMERA = XF86WebCam | nothing by default; bindable |
| Fn+F10 | 0xCB | KEY_PROG2 = XF86Launch2 | "mic mode" (AI noise cancelling on Windows); nothing by default; bindable |
| Fn+F11 | none | plain F11 | verified: no EC hotkey behind it |
| Fn+F12 (MyASUS logo) | 0x86 | KEY_PROG1 = XF86Launch1 | nothing by default; bindable (System Settings would be the Linux analogue) |
| Fn+Esc | 0x4E | handled in driver | toggles Fn-lock |
| (not located) | 0x9D, 0x6B | KEY_PROG3, KEY_TOUCHPAD_TOGGLE | fan profile, touchpad toggle |

Codes marked "verified" or without a note were seen with `watch-kbd.py`
(F8 = 0x7E, F10 = 0xCB, F11 = F11). F7/F9 keycap-to-code assignment is from the
Omarchy report and was not re-checked here; all of them did something when
pressed.

Local change to the driver keymap: the original maps the emoji, camera and
fan-profile codes to KEY_EMOJI_PICKER (585), KEY_CAMERA_ACCESS_TOGGLE (592)
and KEY_PERFORMANCE (577). Keycodes above 255 have no keysym in XKB keymaps,
so X11 and Wayland compositors (KWin included) never see them and cannot bind
them. They are remapped to KEY_F14, KEY_CAMERA and KEY_PROG3. KEY_F13 was tried
first and rejected: it is XF86Tools, which KDE binds to System Settings by
default, so kglobalaccel silently dropped the conflicting binding.

Fn-lock: the driver starts with Fn-lock off, which means the top row acts as
hotkeys and Fn+F-key gives F1..F12 (the Windows default). Fn+Esc flips it. To
start with F-keys first instead, set `ec->fn_lock = true;` next to
`ec->brightness = 1;` in `asus_ec_probe()` and run `sudo keyboard/install.sh`
again.

### KDE bindings

Plasma 6.6 runs the global-shortcut service inside `kwin_wayland`, so bindings
can be added live over D-Bus without restarting anything. Fn+F8 was bound to
the Emoji Selector (keeping its defaults Meta+. and Meta+Ctrl+Alt+Shift+Space)
with:

```bash
gdbus call --session --dest org.kde.kglobalaccel --object-path /kglobalaccel \
  --method org.kde.KGlobalAccel.setForeignShortcutKeys \
  "['org.kde.plasma.emojier.desktop','_launch','Emoji Selector','Emoji Selector']" \
  "[([268435502,0,0,0],),([503316512,0,0,0],),([16777383,0,0,0],)]"
```

The ints are Qt key values (Meta+. = 0x1000002E, Launch5 = 0x010000A7). The
result lands in `~/.config/kglobalshortcutsrc` as
`[services][org.kde.plasma.emojier.desktop] _launch=...\tLaunch (5)`. The
`setShortcutKeys` variant with default flags does not change an existing
action; use `setForeignShortcutKeys` (what the Shortcuts KCM uses) or flags 6.
Check who owns a key with `org.kde.KGlobalAccel.actionList "([<qtkey>,0,0,0],)"`.
The other unbound keys (Fn+F9, F10, F12) can be set the same way or in System
Settings > Keyboard > Shortcuts by pressing the key.

After the first install, restart UPower once (`sudo systemctl restart upower`)
so KDE sees the keyboard backlight LED; on later boots the module loads before
UPower starts.

### Sources

See `SOURCES.txt`. Community references used: BurninChrome/vivobook-s15-fedora
(driver, udev rule), omacom/omarchy issue 17473 (hotkey codes), Icecream95's
udev-hid-bpf (HID-BPF alternative, not used here).

## Display manager: SDDM login race (added 2026-12-27)

Symptom: after typing the password at SDDM the screen stays blank for 30 s
before Plasma appears, and exactly 60 s after that you are thrown back to a
fresh SDDM login screen on tty1. The desktop is still running on tty2
(Ctrl+Alt+F2 gets it back). Logging in again at that second greeter starts a
second Plasma inside the same user session and the machine locks up.

Journal signature (`journalctl -b -o short-monotonic`):

```
sddm-helper[N]: Jumping to VT 2              <- a few ms BEFORE ...
systemd-logind[..]: Session 1 logged out.    <- ... the greeter session is gone
sddm[..]: Session started false              <- +30 s
sddm-helper[..]: [PAM] Closing session       <- +90 s
sddm[..]: Auth: sddm-helper exited with 2
sddm[..]: Greeter starting...
```

Cause: SDDM 0.21.0 race, upstream issue #2129 / #2211. On login the greeter
closes its only window and Qt's quit-on-last-window-closed exits it; the helper
then SIGTERMs the greeter's kwin_wayland right away. If the user session's
`VT_ACTIVATE(2)`+`VT_WAITACTIVE` lands while logind is still resetting tty1
from VT_PROCESS to VT_AUTO, the kernel drops the pending switch and
`VT_WAITACTIVE` blocks for ever. The helper's 30 s `waitForStarted` expires,
SDDM treats the session as failed, SIGTERMs the child (which ironically
unblocks it, so Plasma starts), waits 60 s, SIGKILLs `startplasma-wayland`
and respawns the greeter. In good boots the greeter session is removed before
the jump; the race is a matter of milliseconds and started showing up here
on 2026-12-27 without any package change.

Fix: upstream commit da0b64d (`greeter: Don't quit when the last window
closes`, on the develop branch, not released). Ubuntu's
`0.21.0+git20250502.4fe234b-2ubuntu3` does not carry it, so rebuild the
Ubuntu package with it:

```
sudo sddm/build-sddm.sh deps      # build dependencies
     sddm/build-sddm.sh build     # fetch the Ubuntu source, add the patch, build
sudo sddm/build-sddm.sh install   # dpkg -i, no sddm restart; effective next boot
```

The patch is `sddm/greeter-dont-quit-on-last-window-closed.patch`; the build
happens in `build/sddm/` (gitignored). The local package is versioned
`...-2ubuntu3+local1`: newer than the installed one, older than any future
`2ubuntu4` or new upstream snapshot, so the next Ubuntu sddm upload replaces it
through a normal `apt upgrade`, nothing to unpin. To revert earlier:
`sudo apt-get install --reinstall sddm=<candidate version>`.

Not related, despite looking scary in the same log: the
`gen70500_sqe.fw failed with error -2` lines at 1.6 s are the initrd probing
before the root fs is mounted (the GMU firmware loads at ~7 s and freedreno
works), `Failed to open /dev/dri/renderD128 (No such device)` is KWin reacting
to the extra greeter grabbing the seat, and `Pageflip timed out` is a separate
msm driver quirk present in healthy boots too.
