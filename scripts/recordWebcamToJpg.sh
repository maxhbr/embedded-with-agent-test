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
# Focus: the BRIO autofocuses, and autofocus is exactly what makes a
# snapshot of a 1.3" panel unreadable — it hunts, and it locks onto
# whatever has contrast (the cable, the desk). So every capture pins the
# lens through v4l2-ctl before reading frames:
#
#   --focus near   default. The closest the lens goes, i.e. the minimum
#                  of the focus_absolute range. Right for a board a few
#                  centimetres in front of the camera.
#   --focus far    the maximum of the range (towards infinity).
#   --focus <N>    an explicit control value. The range is per device
#                  and per node; read it with
#                  `nix run .#v4l2-ctl -- -d /dev/videoN --list-ctrls`.
#   --focus auto   leave continuous autofocus on (old behaviour).
#   --focus off    do not touch focus at all.
#
# Continuous autofocus is switched off before the absolute value is
# set: while it is on, the driver ignores focus_absolute (autofocus is
# its master control). The value is re-asserted every FOCUS_REFRESH
# frames, because the UVC restore path can move the lens back.
#
# Usage:
#   scripts/recordWebcamToJpg.sh                # loop forever, 1 fps
#   scripts/recordWebcamToJpg.sh --once         # single frame
#   scripts/recordWebcamToJpg.sh --interval 0.5 # faster
#   scripts/recordWebcamToJpg.sh --width 1280 --height 720
#   scripts/recordWebcamToJpg.sh --focus near   # closest focus (default)
#   scripts/recordWebcamToJpg.sh --focus 0      # same on most BRIOs
#   scripts/recordWebcamToJpg.sh --crop 120 200 60 180
#
# --crop A B C D crops A px from the top, B px from the right, C px from
# the bottom and D px from the left (clockwise, like measuring a bezel).
# The LCD rarely fills the sensor frame — the raw shot is mostly desk,
# cable and bezel, so the tooling reading shot.jpg has to find the panel
# in the picture before it can judge what the panel shows. A fixed crop
# reframes every frame so the display is the whole picture, which makes
# downstream reading simpler. Cropping happens after capture, before
# the JPEG is written; --width/--height still select the sensor format.
#
# Output (all inside the repo so the sandbox can read it):
#   __webcam/shot.jpg          newest frame, replaced atomically
#   __webcam/shot.jpg.tmp      in-flight frame (never read this)
#   __webcam/latest.txt        timestamp of the newest successful frame
#   __webcam/state             ok | no-device | capture-failed | stopped
#   __webcam/focus             "<node> <ctrl> <value|auto>" last applied
#   __webcam/focus.log         v4l2-ctl problems (focus is best-effort)
#   __webcam/frames/<ts>.jpg   rolling archive (FPS_KEEP newest)
#   __webcam/capture.log       ffmpeg stderr, one section per node tried
#
# Env: WEBCAM_VIDPID (default 046d:085e), WIDTH, HEIGHT, INTERVAL,
#      FPS_KEEP (archive depth, default 10), QUALITY (mjpeg q, default 3),
#      FOCUS (near|far|auto|off|<N>), FOCUS_REFRESH (frames between
#      re-asserts, default 30, 0 = only on node change), FOCUS_CTRL
#      (default focus_absolute), CROP ("TOP RIGHT BOTTOM LEFT" in px,
#      empty = no crop), REPO_ROOT (default: the checkout this
#      script lives in, or the exported one when built as a nix app)
set -uo pipefail

# --help only prints the doc block, so it is answered before the guard
# below (which exits when the checkout cannot be found).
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
	echo "recordWebcamToJpg: cannot find the checkout (looked at \$REPO_ROOT, $(dirname "${BASH_SOURCE[0]}")/.., \$PWD)" >&2
	echo "  run this from the repository root (nix run .#recordWebcamToJpg), or set REPO_ROOT" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 1

VIDPID=${WEBCAM_VIDPID:-046d:085e}
WIDTH=${WIDTH:-1920}
HEIGHT=${HEIGHT:-1080}
INTERVAL=${INTERVAL:-1}
FPS_KEEP=${FPS_KEEP:-10}
QUALITY=${QUALITY:-3}
FOCUS=${FOCUS:-near}
FOCUS_REFRESH=${FOCUS_REFRESH:-30}
FOCUS_CTRL=${FOCUS_CTRL:-focus_absolute}
CROP_TOP=0 CROP_RIGHT=0 CROP_BOTTOM=0 CROP_LEFT=0

OUT_DIR=__webcam
SHOT="$OUT_DIR/shot.jpg"
ARCHIVE="$OUT_DIR/frames"
FOCUS_LOG="$OUT_DIR/focus.log"

ONCE=0
while (( $# )); do
	case "$1" in
		--once)     ONCE=1; shift ;;
		--interval) INTERVAL="${2:?--interval needs a value}"; shift 2 ;;
		--width)    WIDTH="${2:?--width needs a value}"; shift 2 ;;
		--height)   HEIGHT="${2:?--height needs a value}"; shift 2 ;;
		--device)   VIDPID="${2:?--device needs VID:PID}"; shift 2 ;;
		--focus)    FOCUS="${2:?--focus needs a value}"; shift 2 ;;
		--crop)
			[[ $# -ge 5 ]] ||
				{ echo "recordWebcamToJpg: --crop needs four values: TOP RIGHT BOTTOM LEFT" >&2; exit 2; }
			CROP_TOP="$2"; CROP_RIGHT="$3"; CROP_BOTTOM="$4"; CROP_LEFT="$5"
			shift 5 ;;
		*) echo "recordWebcamToJpg: unknown argument: $1" >&2; exit 2 ;;
	esac
done

# env form of --crop, for callers that configure everything through the
# environment the way WIDTH/HEIGHT work: one string, four numbers
if [[ -n "${CROP:-}" ]]; then
	read -r CROP_TOP CROP_RIGHT CROP_BOTTOM CROP_LEFT _ <<<"$CROP" || true
fi
for _v in "$CROP_TOP" "$CROP_RIGHT" "$CROP_BOTTOM" "$CROP_LEFT"; do
	[[ "$_v" =~ ^[0-9]+$ ]] ||
		{ echo "recordWebcamToJpg: crop values must be non-negative integers (got '$_v')" >&2; exit 2; }
done
if (( CROP_TOP + CROP_BOTTOM >= HEIGHT )); then
	echo "recordWebcamToJpg: crop removes the whole frame (top+bottom $(( CROP_TOP + CROP_BOTTOM )) >= height $HEIGHT)" >&2
	exit 2
fi
if (( CROP_LEFT + CROP_RIGHT >= WIDTH )); then
	echo "recordWebcamToJpg: crop removes the whole frame (left+right $(( CROP_LEFT + CROP_RIGHT )) >= width $WIDTH)" >&2
	exit 2
fi

# ffmpeg args for the crop; empty when --crop was not given, so the
# un-cropped command line is unchanged
FILTER_ARGS=()
if (( CROP_TOP || CROP_RIGHT || CROP_BOTTOM || CROP_LEFT )); then
	# crop wants w:h:x:y — colon-separated. The WxH shorthand is NOT
	# accepted here (ffmpeg 9: "Invalid chars 'x900' at the end of
	# expression '1540x900'"). Verified against a real frame.
	FILTER_ARGS=(-vf "crop=$(( WIDTH - CROP_LEFT - CROP_RIGHT )):$(( HEIGHT - CROP_TOP - CROP_BOTTOM )):$CROP_LEFT:$CROP_TOP")
fi

case "$FOCUS" in
	near|far|auto|off) ;;
	"") echo "recordWebcamToJpg: --focus needs near|far|auto|off|<value>" >&2; exit 2 ;;
	*) [[ "$FOCUS" =~ ^-?[0-9]+$ ]] ||
		{ echo "recordWebcamToJpg: --focus accepts near|far|auto|off|<integer>" >&2; exit 2; } ;;
esac

mkdir -p "$ARCHIVE" || exit 1

set_state() {
	printf '%s\n' "$1" >"$OUT_DIR/.state.$$" && mv -f "$OUT_DIR/.state.$$" "$OUT_DIR/state"
}

# $1 on PATH, else one of the explicit store candidates (the host
# profile may not carry the tool even though the store does).
find_tool() {
	local name=$1 cand
	shift
	if cand=$(command -v "$name" 2>/dev/null); then
		printf '%s\n' "$cand"
		return 0
	fi
	for cand in "$@"; do
		[[ -x "$cand" ]] && { printf '%s\n' "$cand"; return 0; }
	done
	return 1
}

FFMPEG=$(find_tool ffmpeg \
	/nix/store/*ffmpeg-headless-*/bin/ffmpeg \
	/nix/store/*-ffmpeg-*-bin/bin/ffmpeg || true)
if [[ -z "$FFMPEG" ]]; then
	echo "recordWebcamToJpg: ffmpeg not found (use 'nix run .#recordWebcamToJpg')" >&2
	set_state capture-failed
	exit 1
fi

# focus is best-effort: a camera without v4l2 controls, or a host
# without v4l2-ctl, still records frames
V4L2CTL=$(find_tool v4l2-ctl /nix/store/*-v4l-utils-*/bin/v4l2-ctl || true)
if [[ -z "$V4L2CTL" && "$FOCUS" != off ]]; then
	echo "recordWebcamToJpg: v4l2-ctl not found — recording without pinning focus" >&2
	echo "  (use 'nix run .#recordWebcamToJpg', or --focus off to silence this)"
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

focus_note() {
	printf '%s %s\n' "$(date -Is)" "$*" >>"$FOCUS_LOG"
}

# does this node expose that control at all?
ctrl_exists() {
	local node=$1 ctrl=$2
	[[ -n "$V4L2CTL" ]] || return 1
	"$V4L2CTL" -d "/dev/$node" --list-ctrls 2>/dev/null |
		grep -qE "^[[:space:]]*${ctrl}([[:space:]]|$)"
}

# "<min> <max>" of an integer control, from v4l2-ctl --list-ctrls
ctrl_bounds() {
	local node=$1 ctrl=$2 line
	line=$("$V4L2CTL" -d "/dev/$node" --list-ctrls 2>/dev/null |
		grep -E "^[[:space:]]*${ctrl}([[:space:]]|$)" | head -1)
	[[ "$line" =~ min=(-?[0-9]+) ]] || return 1
	local min=${BASH_REMATCH[1]} max
	[[ "$line" =~ max=(-?[0-9]+) ]] || return 1
	max=${BASH_REMATCH[1]}
	printf '%s %s\n' "$min" "$max"
}

# UVC makes focus_absolute a slave of continuous autofocus: while the
# master is on, writes to the slave are ignored (or rejected with
# EINVAL). Kernels spell the master focus_automatic_continuous or
# focus_auto, depending on the mapping, so try both.
set_autofocus() {
	local node=$1 on=$2 c
	for c in focus_automatic_continuous focus_auto; do
		ctrl_exists "$node" "$c" &&
			"$V4L2CTL" -d "/dev/$node" --set-ctrl="$c=$on" >/dev/null 2>&1
	done
}

# Put the lens where --focus asked on the node we are about to read.
# Returns 1 when it could not be set; callers never treat that as fatal.
apply_focus() {
	local node=$1 range min max value
	if [[ "$FOCUS" == off ]]; then
		return 0
	fi
	if [[ -z "$V4L2CTL" ]]; then
		return 1
	fi
	if [[ "$FOCUS" == auto ]]; then
		set_autofocus "$node" 1
		printf '%s auto -\n' "$node" >"$OUT_DIR/.focus.$$" &&
			mv -f "$OUT_DIR/.focus.$$" "$OUT_DIR/focus"
		return 0
	fi
	if ! ctrl_exists "$node" "$FOCUS_CTRL"; then
		return 1
	fi

	range=$(ctrl_bounds "$node" "$FOCUS_CTRL") || range=""
	min="" max=""
	if [[ -n "$range" ]]; then
		min=${range%% *}
		max=${range##* }
	fi

	case "$FOCUS" in
		near) value=$min ;;
		far)  value=$max ;;
		*)    value=$FOCUS ;;
	esac
	if [[ -z "$value" ]]; then
		focus_note "/dev/$node: no usable range for $FOCUS_CTRL, focus untouched"
		return 1
	fi
	# a node without readable bounds still accepts the raw value; only
	# clamp when we know the range
	if [[ -n "$min" && -n "$max" ]]; then
		if (( value < min )); then
			focus_note "/dev/$node: $FOCUS_CTRL=$value is below min, using $min"
			value=$min
		elif (( value > max )); then
			focus_note "/dev/$node: $FOCUS_CTRL=$value is above max, using $max"
			value=$max
		fi
	fi

	set_autofocus "$node" 0
	if ! "$V4L2CTL" -d "/dev/$node" --set-ctrl="$FOCUS_CTRL=$value" >/dev/null 2>&1; then
		focus_note "/dev/$node: $FOCUS_CTRL=$value rejected (is autofocus stuck?)"
		return 1
	fi
	printf '%s %s %s\n' "$node" "$FOCUS_CTRL" "$value" >"$OUT_DIR/.focus.$$" &&
		mv -f "$OUT_DIR/.focus.$$" "$OUT_DIR/focus"
	return 0
}

# grab one frame from the first node that yields a non-empty JPEG
capture_once() {
	local node out rc nodes
	nodes=$(find_video_nodes)
	if [[ -z "$nodes" ]]; then
		set_state no-device
		printf '%s no video node for %s\n' "$(date -Is)" "$VIDPID" >"$OUT_DIR/capture.log"
		return 1
	fi

	# one section per node attempt: the BRIO's metadata node always
	# fails with "Inappropriate ioctl", and an overwrite-per-attempt
	# log would let that mask the real error from the capture node
	: >"$OUT_DIR/capture.log"
	for node in $nodes; do
		# pin the lens before the device is opened: focus is applied
		# once per node, then re-asserted every FOCUS_REFRESH frames
		# because the driver's restore path can move it back. A failed
		# attempt does not count, so the next capture retries.
		if [[ "$node" != "$FOCUS_ON_NODE" ]] ||
			{ (( FOCUS_REFRESH > 0 )) && (( FOCUS_FRAMES >= FOCUS_REFRESH )); }; then
			if apply_focus "$node"; then
				FOCUS_ON_NODE=$node
				FOCUS_FRAMES=0
			fi
		fi

		out="$OUT_DIR/.shot.$$.jpg"
		printf '=== /dev/%s ===\n' "$node" >>"$OUT_DIR/capture.log"
		# -frames:v 1 with single-image mjpeg output; -y overwrites
		"$FFMPEG" -hide_banner -loglevel error -y \
			-f v4l2 -video_size "${WIDTH}x${HEIGHT}" \
			-i "/dev/$node" \
			"${FILTER_ARGS[@]}" \
			-frames:v 1 -q:v "$QUALITY" \
			"$out" >>"$OUT_DIR/capture.log" 2>&1
		rc=$?
		if (( rc == 0 )) && [[ -s "$out" ]]; then
			mv -f "$out" "$SHOT"
			date -Is >"$OUT_DIR/latest.txt"
			cp -f "$SHOT" "$ARCHIVE/$(date +%Y%m%dT%H%M%S%3N).jpg"
			FOCUS_FRAMES=$(( FOCUS_FRAMES + 1 ))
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

FOCUS_ON_NODE=""
FOCUS_FRAMES=0

set_state starting
if (( ONCE )); then
	capture_once && { echo "wrote $SHOT"; exit 0; }
	echo "capture failed (see $OUT_DIR/capture.log)" >&2
	exit 1
fi

echo "watching $VIDPID at ${WIDTH}x${HEIGHT}, focus=${FOCUS}, one frame every ${INTERVAL}s -> $SHOT"
while :; do
	if capture_once; then
		trim_archive
	fi
	sleep "$INTERVAL"
done
