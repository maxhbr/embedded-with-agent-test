#!/usr/bin/env bash
# Build the application in the sandbox with a named configuration.
#
#   scripts/build.sh            # normal: USB-Serial-JTAG console, no gdb
#   scripts/build.sh --debug    # console off, peripheral free for probe-rs
#   scripts/build.sh --no-display  # bisect: no display stack at all
#   scripts/build.sh --pristine # force a clean configure
#
# The two configurations differ in the devicetree (who owns the
# USB-Serial-JTAG peripheral) and in Kconfig, so switching between them
# requires a pristine build; the script does that automatically when it
# detects a mode switch.
set -euo pipefail

# --help only prints the doc block, so it is answered before the repo
# guard below (this script runs from a store path as a nix app)
case "${1:-}" in
	-h|--help)
		awk '/^#!/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }' "$0" |
			sed '/^#!/d; s/^# \{0,1\}//' | sed '/^set /,$d'
		exit 0
		;;
esac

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
	echo "build: cannot find the checkout (looked at \$REPO_ROOT, $(dirname "${BASH_SOURCE[0]}")/.., \$PWD)" >&2
	echo "  run this from the repository root (nix run .#device-watch), or set REPO_ROOT" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 1

MODE=normal
PRISTINE=0
for arg in "$@"; do
	case "$arg" in
		--debug)      MODE=debug ;;
		--normal)     MODE=normal ;;
		--no-display) MODE=no-display ;;
		--pristine)   PRISTINE=1 ;;
		*) echo "build: unknown argument: $arg" >&2; exit 2 ;;
	esac
done

# shellcheck disable=SC1091
. scripts/zephyr-env.sh >/dev/null

STAMP=build/.build-mode
if [[ -f "$STAMP" ]]; then
	prev=$(cat "$STAMP" 2>/dev/null || echo "")
	if [[ "$prev" != "$MODE" ]]; then
		echo "==> build mode $prev -> $MODE: pristine rebuild"
		PRISTINE=1
	fi
fi

# A build dir configured elsewhere (typically on the host, whose
# ZEPHYR_SDK_INSTALL_DIR is a home path that does not exist in the
# sandbox) poisons every later build here with
# "Could not find a package configuration file provided by Zephyr-sdk".
# Detect the mismatch and reconfigure from scratch instead of failing.
if [[ -f build/CMakeCache.txt ]]; then
	cached_sdk=$(sed -n 's/^ZEPHYR_SDK_INSTALL_DIR:INTERNAL=//p' build/CMakeCache.txt | head -1)
	if [[ -n "${cached_sdk:-}" && "$cached_sdk" != "$ZEPHYR_SDK_INSTALL_DIR" ]]; then
		echo "==> build dir was configured with ZEPHYR_SDK_INSTALL_DIR=$cached_sdk"
		echo "    but this shell uses $ZEPHYR_SDK_INSTALL_DIR: pristine rebuild"
		PRISTINE=1
	fi
	if ! grep -q "^ZEPHYR_SDK_INSTALL_DIR:INTERNAL=${ZEPHYR_SDK_INSTALL_DIR}$" build/CMakeCache.txt \
	   && [[ -z "${cached_sdk:-}" ]]; then
		echo "==> build dir has no usable SDK pin: pristine rebuild"
		PRISTINE=1
	fi
fi

EXTRA=()
if [[ $PRISTINE -eq 1 ]]; then
	EXTRA+=(-p always)
fi

if [[ "$MODE" == debug ]]; then
	echo "==> debug build: console off, USB-Serial-JTAG free for probe-rs"
	west build "${EXTRA[@]}" -b esp32c6_devkitc -s app -- \
		-DEXTRA_CONF_FILE=debug.conf \
		-DEXTRA_DTC_OVERLAY_FILE=debug.overlay
elif [[ "$MODE" == no-display ]]; then
	echo "==> no-display build (bisect): no ST7789V/SPI2 at all"
	west build "${EXTRA[@]}" -b esp32c6_devkitc -s app -- \
		-DEXTRA_CONF_FILE=no-display.conf \
		-DEXTRA_DTC_OVERLAY_FILE=no-display.overlay
else
	echo "==> normal build: USB-Serial-JTAG console"
	west build "${EXTRA[@]}" -b esp32c6_devkitc -s app
fi

mkdir -p build
printf '%s\n' "$MODE" >"$STAMP"
echo "==> built ($MODE): build/zephyr/zephyr.bin"
