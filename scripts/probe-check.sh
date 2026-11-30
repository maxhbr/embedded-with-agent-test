#!/usr/bin/env bash
# probe-check.sh — HOST-side one-shot diagnostic for the C6 debug path.
#
# Answers, in order, the questions that separate the possible causes of
# "Timeout during DMI access":
#
#   1. Does the OS see the board, and on which tty?
#   2. Does probe-rs enumerate the probe at all?
#   3. Does the debug module answer ANY DMI access? (probe-rs info)
#   4. Does a reset through the same DMI path succeed? (probe-rs reset)
#   5. Is the app running? (does the console still emit?)
#
# Interpretation is printed at the end. Run it with the watcher stopped.
#
#   scripts/probe-check.sh
#   scripts/probe-check.sh > probe-check.txt 2>&1
set -uo pipefail
# Repo root. Run in place, the checkout is the parent of scripts/. Run as
# a nix app, $0 lives in a store path that also exists -- so test each
# candidate for the checkout's shape instead of trusting the first one
# that is merely a directory. $PWD is the last candidate because `nix run`
# deliberately keeps the caller's working directory.
repo_root() {
	local cand
	for cand in "${REPO_ROOT:-}" "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)" "$PWD"; do
		if [[ -n "$cand" && -d "$cand/app" && -d "$cand/scripts" ]]; then
			printf '%s\n' "$cand"
			return 0
		fi
	done
	return 1
}
if ! REPO_ROOT=$(repo_root); then
	echo "probe-check: cannot find the checkout (looked at \$REPO_ROOT, $(dirname "${BASH_SOURCE[0]}")/.., \$PWD)" >&2
	echo "  run this from the repository root (nix run .#device-watch), or set REPO_ROOT" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 1
CHIP=${PROBE_RS_CHIP:-esp32c6}

hr() { printf '\n===== %s =====\n' "$*"; }

hr "1. devices"
ls -l /dev/ttyACM* /dev/ttyUSB* 2>&1
echo "--- /dev/serial/by-id:"
ls -l /dev/serial/by-id/ 2>&1 | sed 's/^/  /'
echo "--- Espressif USB descriptors (VID 303a):"
found=0
for d in /sys/bus/usb/devices/*/; do
	v=$(cat "$d/idVendor" 2>/dev/null) || continue
	[[ "$v" == "303a" ]] || continue
	found=1
	printf '  %s\n    idProduct %s\n    product   %s\n    serial    %s\n    driver    %s\n' \
		"$d" "$(cat "$d/idProduct" 2>/dev/null)" \
		"$(cat "$d/product" 2>/dev/null)" \
		"$(cat "$d/serial" 2>/dev/null)" \
		"$(basename "$(readlink -f "$d/driver" 2>/dev/null)" 2>/dev/null)"
done
(( found )) || echo "  none found (board unplugged, or not on USB)"

hr "2. probe-rs list"
probe-rs list 2>&1 | head -10

hr "3. probe-rs info (needs DMI for registers/core info)"
timeout 20 probe-rs info --chip "$CHIP" 2>&1 | head -25
info_rc=$?

hr "4. reset through the same DMI path"
timeout 20 probe-rs reset --chip "$CHIP" 2>&1 | head -10
reset_rc=$?

hr "5. is anything else holding the port?"
( command -v fuser >/dev/null 2>&1 && fuser -v /dev/ttyACM* 2>&1 ) || echo "  (fuser unavailable)"
pgrep -af "probe-rs|openocd|pyocd|tio|picocom|minicom|gdb" 2>/dev/null || echo "  no debug/console processes"

hr "6. kernel view"
dmesg 2>/dev/null | grep -iE "usb|ttyacm|jtag|cdc_acm" | tail -15 \
	|| echo "  (dmesg not readable without privileges)"

hr "verdict"
if ! ls /dev/ttyACM* >/dev/null 2>&1; then
	echo "NO DEVICE: the board is not enumerating at all."
	echo "  -> cable/port problem, or the board is held in reset."
elif (( reset_rc != 0 )); then
	echo "DMI DEAD: even probe-rs reset cannot reach the debug module."
	echo "  The app may still run (check the console), but the debug module"
	echo "  does not answer. On the ESP32-C6 this almost always means the"
	echo "  USB-Serial-JTAG unit is wedged across esptool sessions."
	echo "  -> PHYSICALLY UNPLUG AND REPLUG the USB cable, then re-run."
	echo "  -> If it persists across a replug, the firmware left the"
	echo "     peripheral misconfigured: check for reachable debug via a"
	echo "     different route (esptool --after no-reset, or OpenOCD)."
else
	echo "DMI ALIVE: probe-rs reset succeeded, so the debug module answers."
	echo "  -> scripts/gdb-server.sh should now attach; if it does not,"
	echo "     the remaining suspect is the gdbserver's own attach sequence,"
	echo "     not the hardware."
fi
