#!/usr/bin/env bash
# Flash build/zephyr/zephyr.bin to the ESP32-C6 from the HOST
# (the mysbx sandbox has no /dev/ttyACM* — private /dev by design).
#
# Uses esptool directly, mirroring Zephyr's own esp32 runner
# (zephyr/scripts/west_commands/runners/esp32.py):
#   esptool --port PORT --baud N --after hard-reset \
#     write-flash -u --flash-mode dio --flash-freq 80m \
#     --flash-size 4MB 0x0 build/zephyr/zephyr.bin
#
# Why not `west flash` host-side: the build dir bakes in sandbox-only
# paths (SDK, gdb, openocd under /mysbx-home) and west would re-run
# CMake against them. Why not probe-rs: its ELF loader demands an
# ESP-IDF app descriptor (.rodata_desc / esp_app_desc), which Zephyr
# does not link into the ELF — the bootable image is the post-build
# esptool-generated zephyr.bin, and that is what we write.
#
# Usage (repo root, host):
#   scripts/flash.sh               # flash + hard-reset, then console hint
#   scripts/flash.sh --erase       # erase the whole flash first
#   ESPTOOL_PORT=/dev/ttyACM1 scripts/flash.sh
#
# Exit status is esptool's. Do not test for /dev/ttyACM* after flashing:
# the board reboots and the USB-Serial-JTAG unit re-enumerates, so the
# node is briefly absent and such a check reports failure on a good
# flash. The pre-flight check above only avoids a pointless esptool run.
set -euo pipefail

# print this script's own doc block before the repo guard: the wrapper
# prepends its own PATH setup, so keep only the text after the last
# shebang line and stop at the first non-comment line
help() {
	awk '/^#!/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }' "$0" |
		sed '/^#!/d; s/^# \{0,1\}//' | sed '/^set /,$d'
	exit 0
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  help
fi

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
	echo "flash: cannot find the checkout (looked at \$REPO_ROOT, $(dirname "${BASH_SOURCE[0]}")/.., \$PWD)" >&2
	echo "  run this from the repository root (nix run .#device-watch), or set REPO_ROOT" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 1

if ! command -v esptool >/dev/null 2>&1; then
  echo "error: esptool not found on PATH (host-side tool)" >&2
  exit 1
fi
if ! ls /dev/ttyACM* >/dev/null 2>&1; then
  echo "error: no /dev/ttyACM* — is the board attached?" >&2
  exit 1
fi

BIN=build/zephyr/zephyr.bin
if [[ ! -f "$BIN" ]]; then
  echo "error: $BIN not found — run 'west build -b esp32c6_devkitc -s app' in the sandbox first" >&2
  exit 1
fi

PORT="${ESPTOOL_PORT:-/dev/ttyACM0}"
BAUD="${ESPTOOL_BAUD:-921600}"

ERASE=()
if [[ "${1:-}" == "--erase" ]]; then
  ERASE=(erase_flash)
  set --   # consumed
fi

if [[ ${#ERASE[@]} -gt 0 ]]; then
  echo "==> erasing flash"
  esptool --port "$PORT" --chip esp32c6 "${ERASE[@]}"
fi

echo "==> flashing $BIN to $PORT"
esptool --port "$PORT" --chip esp32c6 --baud "$BAUD" \
  --after hard-reset \
  write-flash -u \
  --flash-mode dio --flash-freq 80m --flash-size 4MB \
  0x0 "$BIN"
rc=$?
# The board has already rebooted by now and the USB-Serial-JTAG unit
# re-enumerates, so /dev/ttyACM* can be absent for a moment. That is
# expected after a successful flash and must not turn success into
# failure (it did: a post-flash `ls /dev/ttyACM*` guard raced the
# re-enumeration and the watcher recorded flash-failed on a good write).
if (( rc != 0 )); then
  echo "error: esptool failed (rc=$rc)" >&2
  exit "$rc"
fi

echo "==> flash ok; device re-enumerates during reset"
echo "==> serial console appears as: tio $PORT"
exit 0
