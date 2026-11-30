#!/usr/bin/env bash
# Start a GDB server for the ESP32-C6 on the host (NOT inside the mysbx
# sandbox — the sandbox has a private /dev and cannot see the debug probe).
#
# Uses probe-rs instead of pyocd: pyocd has no support for Espressif
# targets (no CMSIS packs exist for them), and the stock OpenOCD 0.12.0
# ships no target/esp32c6.cfg either. probe-rs 0.32 knows esp32c6
# natively and drives the chip's built-in USB-Serial-JTAG directly —
# no external probe, no config files.
#
# Usage:
#   scripts/gdb-server.sh [-c CHIP] [-p PORT] [-r] [-- EXTRA_PROBE_RS_ARGS...]
#   scripts/gdb-server.sh                      # esp32c6 on localhost:3333
#   scripts/gdb-server.sh -r                   # reset-and-halt on attach
#   scripts/gdb-server.sh -x                   # attach under reset (use when
#                                              # the port is wedged: DMI timeout)
#
# Connect from another terminal (host side):
#   riscv32-esp-elf-gdb build/zephyr/zephyr.elf     # or gdb-multiarch
#   (gdb) target remote localhost:3333
#   (gdb) monitor reset halt
#
# Flashing (host side, same tool):
#   probe-rs download --chip esp32c6 build/zephyr/zephyr.elf
#   probe-rs erase --chip esp32c6
#
# Serial console:  tio /dev/ttyACM0   (USB-Serial-JTAG console, 115200)
#
# Environment overrides: PROBE_RS_CHIP, GDB_PORT
set -euo pipefail

CHIP="${PROBE_RS_CHIP:-esp32c6}"
PORT="${GDB_PORT:-3333}"
RESET_HALT=0
CONNECT_UNDER_RESET=0

usage() {
  awk '/^#!/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }' "$0" |
    sed '/^#!/d; s/^# \{0,1\}//' | sed '/^set /,$d'
  exit 1
}
# Manual parsing instead of getopts: the watcher passes long options
# (--connect-under-reset), and getopts rejects anything it does not know
# in its optstring by falling into usage. Both spellings are accepted;
# anything unrecognised is handed to probe-rs untouched.
EXTRA=()
while (( $# )); do
  case "$1" in
    -c|--chip)             CHIP="${2:?-c needs a value}";   shift 2 ;;
    -p|--port)             PORT="${2:?-p needs a value}";   shift 2 ;;
    -r|--reset-halt)       RESET_HALT=1;                    shift   ;;
    -x|--connect-under-reset) CONNECT_UNDER_RESET=1;        shift   ;;
    -h|--help)             usage ;;
    --)                    shift; EXTRA+=("$@"); break     ;;
    *)                     EXTRA+=("$1");                   shift   ;;
  esac
done

if ! command -v probe-rs >/dev/null 2>&1; then
  echo "error: probe-rs not found on PATH (host-side tool — is dev.embedded enabled?)" >&2
  exit 1
fi

if ! ls /dev/ttyACM* >/dev/null 2>&1; then
  echo "warning: no /dev/ttyACM* visible — is the board attached?" >&2
fi

ARGS=(gdb --chip "$CHIP" --gdb-connection-string "localhost:${PORT}")
if [[ "$RESET_HALT" -eq 1 ]]; then
  ARGS+=(--reset-halt)
fi
if [[ "$CONNECT_UNDER_RESET" -eq 1 ]]; then
  ARGS+=(--connect-under-reset)
fi

echo "==> probe-rs gdb --chip ${CHIP} --gdb-connection-string localhost:${PORT}"
echo "==> gdb: (gdb) target remote localhost:${PORT}"
exec probe-rs "${ARGS[@]}" "${EXTRA[@]+"${EXTRA[@]}"}"
