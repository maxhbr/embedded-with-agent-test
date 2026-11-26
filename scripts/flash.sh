#!/usr/bin/env bash
# Flash build/zephyr/zephyr.bin to the ESP32-C6 from the HOST
# (the mysbx sandbox has no /dev/ttyACM* — private /dev by design).
#
# Wraps `west flash` (esp32 runner → esptool) with the SDK env this
# repo needs. Run from the repo root on the host:
#
#   scripts/flash.sh                  # flash, then esptool resets the board
#
# Any extra args go to west flash (e.g. -- --baud 921600).
# ESPTOOL_PORT overrides the port (default /dev/ttyACM0).
set -euo pipefail
cd "$(dirname "$0")/.."

if ! ls /dev/ttyACM* >/dev/null 2>&1; then
  echo "error: no /dev/ttyACM* — is the board attached?" >&2
  exit 1
fi

. ./scripts/zephyr-env.sh

PORT="${ESPTOOL_PORT:-/dev/ttyACM0}"
exec west flash --build-dir build --esp-device "$PORT" "$@"
