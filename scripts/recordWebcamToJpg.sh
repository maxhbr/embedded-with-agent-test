#!/usr/bin/env bash
# recordWebcamToJpg.sh — HOST-side webcam snapshots of the display.
#
# The webcam points at the device's LCD, so a fresh JPEG is a direct
# visual check of whether the ST7789V is actually drawing (which no
# amount of gdb can tell you: the driver can report success while the
# panel stays dark).
#
# Same split as the rest of the tooling: the sandbox has a private /dev
# and cannot open the webcam, so this runs on the host. Everything it
# produces is written into the repo, and the repo is bound read-write —
# so the sandbox agent sees the newest frame by reading
# __webcam/shot.jpg, no host access needed.
#
# Target webcam: Logitech BRIO (046d:085e). It is selected by VID:PID
# through udev, not by a hardcoded /dev/videoN, because the number
# changes with enumeration order. The BRIO exposes several nodes
# (metadata, and often two video nodes); the script picks the first
# that actually produces frames.
#
# Usage:
#   scripts/recordWebcamToJpg.sh                # loop forever, 1 fps
#   scripts/recordWebcamToJpg.sh --once         # single frame
#   scripts/recordWebcamToJpg.sh --interval 0.5 # faster
#   scripts/recordWebcamToJpg.sh --width 1280 --height 720
#
# Output (all inside the repo so the sandbox can read it):
#   __webcam/shot.jpg          newest frame, replaced atomically
#   __webcam/shot.jpg.tmp      in-flight frame (never read this)
#   __webcam/latest.txt        timestamp of the newest successful frame
#   __webcam/state             ok | no-device | capture-failed | stopped
#   __webcam/frames/<ts>.jpg   rolling archive (FPS_KEEP newest)
#   __webcam/capture.log       ffmpeg stderr for the newest attempt
#
# Env: WEBCAM_VIDPID (default 046d:085e), WIDTH, HEIGHT, INTERVAL,
#      FPS_KEEP (archive depth, default 10), QUALITY (mjpeg q, default 3)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

VIDPID=${WEBCAM_VIDPID:-046d:085e}
WIDTH=${WIDTH:-1920}
HEIGHT=${HEIGHT:-1080}
INTERVAL=${INTERVAL:-1}
FPS_KEEP=${FPS_KEEP:-10}
QUALITY=${QUALITY:-3}

OUT_DIR=__webcam
SHOT="$OUT_DIR/shot.jpg"
ARCHIVE="$OUT_DIR/frames"

ONCE=0
while (( $# )); do
	case "$1" in
		--once)     ONCE=1; shift ;;
		--interval) INTERVAL="${2:?--interval needs a value}"; shift 2 ;;
		--width)    WIDTH="${2:?--width needs a value}"; shift 2 ;;
		--height)   HEIGHT="${2:?--height needs a value}"; shift 2 ;;
		--device)   VIDPID="${2:?--device needs VID:PID}"; shift 2 ;;
		-h|--help)  sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "recordWebcamToJpg: unknown argument: $1" >&2; exit 2 ;;
	esac
done

mkdir -p "$ARCHIVE" || exit 1

set_state() {
	printf '%s\n' "$1" >"$OUT_DIR/.state.$$" && mv -f "$OUT_DIR/.state.$$" "$OUT_DIR/state"
}

# ffmpeg: on PATH, else from the nix store (the host profile may not
# carry it even though the store does)
FFMPEG=$(command -v ffmpeg 2>/dev/null)
if [[ -z "$FFMPEG" ]]; then
	for cand in /nix/store/*-ffmpeg-*-bin/bin/ffmpeg /nix/store/*-ffmpeg-headless-*/bin/ffmpeg; do
		[[ -x "$cand" ]] && { FFMPEG=$cand; break; }
	done
fi
if [[ -z "$FFMPEG" ]]; then
	echo "recordWebcamToJpg: ffmpeg not found (install it, or add it to the profile)" >&2
	set_state capture-failed
	exit 1
fi

# resolve the video nodes that belong to VID:PID via sysfs
find_video_nodes() {
	local vpath dev vendor product
	for vpath in /sys/class/video4linux/video*; do
		[[ -e "$vpath" ]] || continue
		dev=$(readlink -f "$vpath/device" 2>/dev/null) || continue
		# walk up until a USB device with idVendor/idProduct is found
		while [[ -n "$dev" && "$dev" != "/" ]]; do
			if [[ -f "$dev/idVendor" && -f "$dev/idProduct" ]]; then
				vendor=$(cat "$dev/idVendor" 2>/dev/null)
				product=$(cat "$dev/idProduct" 2>/dev/null)
				if [[ "${vendor}:${product}" == "$VIDPID" ]]; then
					basename "$vpath"   # e.g. video2
				fi
				break
			fi
			dev=$(dirname "$dev")
		done
	done
}

# grab one frame from the first node that yields a non-empty JPEG
capture_once() {
	local node out rc nodes
	nodes=$(find_video_nodes)
	if [[ -z "$nodes" ]]; then
		set_state no-device
		echo "$(date -Is) no video node for $VIDPID" >"$OUT_DIR/capture.log"
		return 1
	fi

	for node in $nodes; do
		out="$OUT_DIR/.shot.$$.jpg"
		# -frames:v 1 with single-image mjpeg output; -y overwrites
		"$FFMPEG" -hide_banner -loglevel error -y \
			-f v4l2 -video_size "${WIDTH}x${HEIGHT}" \
			-i "/dev/$node" \
			-frames:v 1 -q:v "$QUALITY" \
			"$out" >"$OUT_DIR/capture.log" 2>&1
		rc=$?
		if (( rc == 0 )) && [[ -s "$out" ]]; then
			mv -f "$out" "$SHOT"
			date -Is >"$OUT_DIR/latest.txt"
			cp -f "$SHOT" "$ARCHIVE/$(date +%Y%m%dT%H%M%S%3N).jpg"
			set_state ok
			return 0
		fi
		rm -f "$out"
	done

	set_state capture-failed
	return 1
}

trim_archive() {
	local n
	n=$(ls -1 "$ARCHIVE"/*.jpg 2>/dev/null | wc -l)
	if (( n > FPS_KEEP )); then
		ls -1t "$ARCHIVE"/*.jpg 2>/dev/null | tail -n +$(( FPS_KEEP + 1 )) | xargs -r rm -f
	fi
}

cleanup() {
	set_state stopped
	exit 0
}
trap cleanup INT TERM

set_state starting
if (( ONCE )); then
	capture_once && { echo "wrote $SHOT"; exit 0; }
	echo "capture failed (see $OUT_DIR/capture.log)" >&2
	exit 1
fi

echo "watching $VIDPID at ${WIDTH}x${HEIGHT}, one frame every ${INTERVAL}s -> $SHOT"
while :; do
	if capture_once; then
		trim_archive
	fi
	sleep "$INTERVAL"
done
