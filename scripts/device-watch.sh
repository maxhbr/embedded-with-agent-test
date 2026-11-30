#!/usr/bin/env bash
# device-watch.sh — host-side build → flash → gdbserver supervisor.
#
# Runs on the HOST (it needs /dev/ttyACM0). Watches the build artifact,
# and on every change (debounced) it stops the old gdbserver, flashes
# the new image, and (with --gdbserver) starts a fresh gdbserver. It
# records everything under __logs/<index>-<hash>/. An agent inside the mysbx sandbox cannot touch
# the host, but the repo is bound read-write — so it observes the whole
# deployment by reading those files.
#
# Contract for the sandbox agent (see README "Device loop" section):
#   __logs/latest -> current run dir
#   __logs/state               one-line global state
#   __logs/watcher-heartbeat   updated every poll (proves the loop lives)
#   <run>/state                same, per run
#   <run>/metadata.txt         build/flash metadata
#   <run>/artifact.bin(+sha256) exact bytes that were flashed
#   <run>/fetch.log            esptool output
#   <run>/gdb-server.log       gdbserver output
#   markers: build-seen flashing flash-success flash-failure
#            gdb-server-stopping gdb-server-ready gdb-server-failed
#            gdb-server-restarted failure
#
# Usage:
#   scripts/device-watch.sh                 # watch forever, flash only
#   scripts/device-watch.sh --gdbserver     # also launch a gdbserver per deploy
#   scripts/device-watch.sh --once          # deploy the current build, then exit
#   scripts/device-watch.sh --dry-run       # exercise the state machine only
#   DEBOUNCE=5 scripts/device-watch.sh      # longer debounce
#
# Env knobs: ARTIFACT, LOG_ROOT, DEBOUNCE, POLL, GDB_PORT, IDLE_WAIT,
#            SERVER_WATCH=0 (do not restart a dying gdbserver),
#            SETTLE (seconds between flash and debug attach, default 3),
#            SERVER_RETRIES (attach attempts, default 3),
#            GDBSERVER=1 (same as --gdbserver)
set -uo pipefail

# print this script's own doc block: the wrapper prepends PATH setup, so
# anchor on the shebang line and stop at the first non-comment line
help() {
	# keep only what follows the last shebang: the wrapper prepends its
	# own PATH export in front of the script's text
	awk '/^#!/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }' "$0" |
		sed '/^#!/d; s/^# \{0,1\}//' | sed '/^set /,$d'
	exit 0
}

ONCE=0
DRY_RUN=0
GDBSERVER=${GDBSERVER:-0}
for arg in "$@"; do
	case "$arg" in
		--gdbserver) GDBSERVER=1 ;;
		--once)      ONCE=1 ;;
		--dry-run)   DRY_RUN=1 ;;
		-h|--help) help ;;
		*) echo "device-watch: unknown argument: $arg" >&2; exit 2 ;;
	esac
done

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
	echo "device-watch: cannot find the checkout (looked at \$REPO_ROOT, $(dirname "${BASH_SOURCE[0]}")/.., \$PWD)" >&2
	echo "  run this from the repository root (nix run .#device-watch), or set REPO_ROOT" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 1

ARTIFACT=${ARTIFACT:-build/zephyr/zephyr.bin}
LOG_ROOT=${LOG_ROOT:-__logs}
DEBOUNCE=${DEBOUNCE:-3}          # seconds the artifact hash must stay constant
POLL=${POLL:-1}                  # seconds between change polls
GDB_PORT=${GDB_PORT:-3333}
IDLE_WAIT=${IDLE_WAIT:-120}      # max seconds to wait for a gdb client to detach
SERVER_WATCH=${SERVER_WATCH:-1}   # restart the gdbserver if it dies
SETTLE=${SETTLE:-3}              # seconds between flash and debug attach
SERVER_RETRIES=${SERVER_RETRIES:-3}  # attach attempts before giving up
FLASH_SCRIPT=${FLASH_SCRIPT:-scripts/flash.sh}
SERVER_SCRIPT=${SERVER_SCRIPT:-scripts/gdb-server.sh}

mkdir -p "$LOG_ROOT" || { echo "device-watch: cannot create $LOG_ROOT" >&2; exit 1; }

# ---- single instance -------------------------------------------------------
# flock is util-linux (present on the host, not in the sandbox tool set);
# fall back to a pidfile check so the loop still guards against doubles.
if command -v flock >/dev/null 2>&1; then
	exec 9>"$LOG_ROOT/.watcher.lock"
	if ! flock -n 9; then
		echo "device-watch: another watcher holds $LOG_ROOT/.watcher.lock" >&2
		exit 1
	fi
else
	if [[ -f "$LOG_ROOT/watcher.pid" ]] && kill -0 "$(cat "$LOG_ROOT/watcher.pid" 2>/dev/null)" 2>/dev/null; then
		echo "device-watch: watcher already running (pid $(cat "$LOG_ROOT/watcher.pid"))" >&2
		exit 1
	fi
fi

PID_FILE="$LOG_ROOT/.gdb-server.pid"
RUN_DIR=""
LAST_HASH=""

log() {
	local msg
	msg="[$(date -Is)] $*"
	printf '%s\n' "$msg"
	if [[ -n "$RUN_DIR" && -d "$RUN_DIR" ]]; then
		printf '%s\n' "$msg" >>"$RUN_DIR/watcher.log"
	fi
	printf '%s\n' "$msg" >>"$LOG_ROOT/watcher.log"
}

# atomic single-line state file; never let the agent read a partial line
set_state() {
	local s=$1
	printf '%s\n' "$s" >"$LOG_ROOT/state.tmp.$$" &&
		mv -f "$LOG_ROOT/state.tmp.$$" "$LOG_ROOT/state"
	if [[ -n "$RUN_DIR" && -d "$RUN_DIR" ]]; then
		printf '%s\n' "$s" >"$RUN_DIR/state.tmp.$$" &&
			mv -f "$RUN_DIR/state.tmp.$$" "$RUN_DIR/state"
	fi
}

mark() {
	[[ -n "$RUN_DIR" && -d "$RUN_DIR" ]] && : >"$RUN_DIR/$1"
}

artifact_hash() {
	[[ -f "$ARTIFACT" ]] || return 1
	sha256sum "$ARTIFACT" 2>/dev/null | cut -c1-16
}

# the port probe-rs binds; /proc/net/tcp{,6} list local_address:port in hex
port_hex() { printf '%04X' "$GDB_PORT"; }

port_listening() {
	local hex
	hex=$(port_hex)
	awk -v p=":$hex" 'FNR>1 && $2 ~ p"$" && $4=="0A" {f=1} END{exit !f}' \
		/proc/net/tcp /proc/net/tcp6 2>/dev/null
}

client_connected() {
	local hex
	hex=$(port_hex)
	awk -v p=":$hex" 'FNR>1 && $4=="01" && $2 ~ p"$" {c++} END{exit !c}' \
		/proc/net/tcp /proc/net/tcp6 2>/dev/null
}

pid_alive() { [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null; }

gdb_pid() {
	[[ -f "$PID_FILE" ]] && cat "$PID_FILE" 2>/dev/null
}

stop_gdb() {
	local pid
	pid=$(gdb_pid)
	if pid_alive "$pid"; then
		log "stopping gdbserver (pid $pid)"
		kill -TERM "$pid" 2>/dev/null
		for _ in $(seq 1 50); do
			pid_alive "$pid" || break
			sleep 0.1
		done
		pid_alive "$pid" && kill -KILL "$pid" 2>/dev/null
	fi
	# stray probe-rs gdb from an earlier watcher run
	pkill -f "probe-rs gdb --chip esp32c6" 2>/dev/null
	rm -f "$PID_FILE"
	# wait for the port to be released so the flash can open the device
	for _ in $(seq 1 50); do
		port_listening || break
		sleep 0.1
	done
}

start_gdb() {
	local attempt=${1:-1}
	local logf="$RUN_DIR/gdb-server.log"
	local args=()

	# attempt 1: plain attach; 2: attach under reset; 3+: reset-halt
	case "$attempt" in
		1) ;;
		2) args+=(--connect-under-reset) ;;
		*) args+=(--connect-under-reset --reset-halt) ;;
	esac

	log "starting gdbserver (attempt $attempt/${SERVER_RETRIES}${args[0]:+, ${args[*]}})"
	if command -v setsid >/dev/null 2>&1; then
		setsid nohup "$SERVER_SCRIPT" "${args[@]}" >>"$logf" 2>&1 &
	else
		nohup "$SERVER_SCRIPT" "${args[@]}" >>"$logf" 2>&1 &
	fi
	local pid=$!
	printf '%s\n' "$pid" >"$PID_FILE"
	printf '%s\n' "$pid" >>"$RUN_DIR/gdb-server.pids"

	for _ in $(seq 1 60); do
		if ! pid_alive "$pid"; then
			log "gdbserver exited during startup"
			return 1
		fi
		port_listening && return 0
		sleep 0.25
	done
	log "gdbserver did not bind :$GDB_PORT within 15s"
	return 1
}

# Capture what the host can see about the probe, so a failure is
# diagnosable from the sandbox without access to the host. Runs only
# after every attach attempt failed.
capture_probe_diagnostics() {
	local out="$RUN_DIR/probe-diagnostics.txt"
	{
		echo "=== captured: $(date -Is)"
		echo "=== probe-rs version"
		probe-rs --version 2>&1 | head -2
		echo
		echo "=== probe-rs list (visible probes)"
		probe-rs list 2>&1 | head -20
		echo
		echo "=== devices"
		ls -l /dev/ttyACM* /dev/ttyUSB* 2>&1
		ls -l /dev/serial/by-id/ 2>&1 | sed 's/^/  /'
		echo
		echo "=== usb descriptors (Espressif)"
		for d in /sys/bus/usb/devices/*/; do
			v=$(cat "$d/idVendor" 2>/dev/null) || continue
			[[ "$v" == "303a" ]] || continue
			echo "  $d"
			echo "    idVendor  $(cat "$d/idVendor" 2>/dev/null)"
			echo "    idProduct $(cat "$d/idProduct" 2>/dev/null)"
			echo "    product   $(cat "$d/product" 2>/dev/null)"
			echo "    serial    $(cat "$d/serial" 2>/dev/null)"
			echo "    driver    $(basename "$(readlink -f "$d/driver" 2>/dev/null)" 2>/dev/null)"
		done
		echo
		echo "=== kernel messages mentioning usb/tty/jtag (last 40)"
		dmesg 2>/dev/null | grep -iE "usb|ttyacm|jtag|cdc_acm" | tail -40 \
			|| echo "  (dmesg not readable without privileges)"
		echo
		echo "=== configured chip / port"
		echo "  chip=$CHIP port=$GDB_PORT"
	} >"$out" 2>&1
	log "probe diagnostics written to $out"
}

# retry wrapper: a wedged USB-Serial-JTAG unit often needs a reset-held
# attach; escalate and retry instead of failing the whole deployment
start_gdb_retrying() {
	local attempt
	for (( attempt = 1; attempt <= SERVER_RETRIES; attempt++ )); do
		if start_gdb "$attempt"; then
			return 0
		fi
		stop_gdb
		if (( attempt < SERVER_RETRIES )); then
			local backoff=$(( attempt * 2 ))
			log "attach attempt $attempt failed; retrying in ${backoff}s"
			mark gdb-server-retry
			set_state retrying-gdbserver
			sleep "$backoff"
		fi
	done
	return 1
}

wait_for_idle() {
	local waited=0
	while client_connected; do
		if (( waited == 0 )); then
			log "gdb client attached; deferring redeploy"
			set_state waiting-for-idle-debugger
		fi
		(( waited >= IDLE_WAIT )) && { log "idle wait exceeded; deploying anyway"; return 0; }
		sleep 1
		(( waited++ ))
	done
}

next_index() {
	local max=0 n
	for d in "$LOG_ROOT"/[0-9]*-*; do
		[[ -d "$d" ]] || continue
		n=${d##*/}
		n=${n%%-*}
		[[ $n =~ ^[0-9]+$ ]] || continue
		# Strip leading zeros: ((...)) treats 008 as invalid octal.
		n=$((10#$n))
		(( n > max )) && max=$n
	done
	echo $(( max + 1 ))
}

write_metadata() {
	local hash=$1
	{
		echo "index:        $(basename "$RUN_DIR")"
		echo "artifact:     $ARTIFACT"
		echo "artifact_sha: $hash"
		echo "artifact_bytes: $(stat -c %s "$ARTIFACT" 2>/dev/null)"
		echo "git_commit:   $(git rev-parse HEAD 2>/dev/null)"
		echo "git_short:    $(git rev-parse --short HEAD 2>/dev/null)"
		echo "git_dirty:    $(git diff --quiet 2>/dev/null && echo no || echo yes)"
		echo "git_branch:   $(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
		echo "started:      $(date -Is)"
		echo "host:         $(uname -n)"
		echo "kernel:       $(uname -r)"
		echo "gdb_port:     $GDB_PORT"
		echo "gdbserver:    $GDBSERVER"
		echo "dry_run:      $DRY_RUN"
	} >"$RUN_DIR/metadata.txt"
}

deploy() {
	local hash=$1 idx start end rc
	idx=$(next_index)
	RUN_DIR="$LOG_ROOT/$(printf '%03d' "$idx")-$hash"
	# A retry of the SAME artifact must not land in the previous run's
	# directory (they used to collide, mixing two attempts' logs and
	# markers). Suffix with a counter when the name is already taken.
	local base="$RUN_DIR" n=2
	while [[ -e "$RUN_DIR" ]]; do
		RUN_DIR="${base}.${n}"
		(( n++ ))
	done
	mkdir -p "$RUN_DIR" || return 1

	ln -sfn "$(basename "$RUN_DIR")" "$LOG_ROOT/latest"
	set_state deploying
	mark build-seen
	write_metadata "$hash"

	# exact bytes that go to the device, hash-verifiable by the agent
	if ! cp -f "$ARTIFACT" "$RUN_DIR/artifact.bin" 2>/dev/null; then
		log "cannot copy artifact"
		mark failure
		set_state failed
		return 1
	fi
	sha256sum "$RUN_DIR/artifact.bin" >"$RUN_DIR/artifact.sha256" 2>/dev/null

	log "deploying build $hash -> $RUN_DIR"
	wait_for_idle

	if (( GDBSERVER )); then
		set_state stopping-gdbserver
		mark gdb-server-stopping
	fi
	stop_gdb

	if (( DRY_RUN )); then
		sleep 1
		echo "dry run: not flashing" >"$RUN_DIR/flash.log"
		rc=0
	else
		set_state flashing
		mark flashing
		start=$(date +%s)
		"$FLASH_SCRIPT" >"$RUN_DIR/flash.log" 2>&1
		rc=$?
		end=$(date +%s)
		echo "flash_seconds: $(( end - start ))" >>"$RUN_DIR/metadata.txt"
	fi

	if (( rc != 0 )); then
		log "flash failed (rc=$rc) — see $RUN_DIR/flash.log"
		mark flash-failure
		mark failure
		printf 'flash-failed rc=%d\n' "$rc" >"$RUN_DIR/state.tmp.$$" &&
			mv -f "$RUN_DIR/state.tmp.$$" "$RUN_DIR/state"
		set_state flash-failed
		return 1
	fi
	mark flash-success
	log "flash ok"

	if (( ! GDBSERVER )); then
		set_state deployed
		log "deploy complete for build $hash (gdbserver disabled)"
		return 0
	fi

	# The board's USB-Serial-JTAG unit stays busy right after esptool's
	# hard reset; attaching too early yields "Timeout during DMI access".
	if (( SETTLE > 0 )); then
		log "settling ${SETTLE}s before debug attach"
		sleep "$SETTLE"
	fi

	set_state starting-gdbserver
	if (( DRY_RUN )); then
		echo "dry run: not starting gdbserver" >"$RUN_DIR/gdb-server.log"
		mark gdb-server-ready
		set_state gdb-server-ready
		log "dry run complete for build $hash"
		return 0
	fi

	if start_gdb_retrying; then
		mark gdb-server-ready
		set_state gdb-server-ready
		log "gdbserver ready on [::1]:$GDB_PORT (pid $(gdb_pid))"
		return 0
	fi

	mark gdb-server-failed
	mark failure
	capture_probe_diagnostics
	set_state gdb-server-failed
	return 1
}

cleanup() {
	log "shutting down"
	stop_gdb
	set_state stopped
	rm -f "$LOG_ROOT/watcher.pid"
	exit 0
}
trap cleanup INT TERM

printf '%s\n' "$$" >"$LOG_ROOT/watcher.pid"
log "watching $ARTIFACT (debounce ${DEBOUNCE}s, poll ${POLL}s, port $GDB_PORT)"
(( GDBSERVER )) || log "gdbserver disabled (pass --gdbserver to launch it)"
[[ $DRY_RUN -eq 1 ]] && log "DRY RUN: no flashing, no gdbserver"

while :; do
	date -Is >"$LOG_ROOT/watcher-heartbeat"

	hash=$(artifact_hash) || hash=""
	if [[ -z "$hash" ]]; then
		[[ -f "$LOG_ROOT/state" ]] || set_state waiting-for-artifact
		[[ "$(cat "$LOG_ROOT/state" 2>/dev/null)" != "waiting-for-artifact" ]] &&
			set_state waiting-for-artifact
		sleep "$POLL"
		continue
	fi

	if [[ "$hash" != "$LAST_HASH" ]]; then
		# debounce: the hash must stay constant for DEBOUNCE seconds
		stable=0
		cur=$hash
		while (( stable < DEBOUNCE )); do
			sleep 1
			new=$(artifact_hash) || new=""
			if [[ "$new" == "$cur" ]]; then
				(( stable++ ))
			else
				cur=$new
				stable=0
				[[ -z "$cur" ]] && break
			fi
		done
		if [[ -n "$cur" ]]; then
			deploy "$cur"
			LAST_HASH=$cur
		fi
		(( ONCE )) && break
		continue
	fi

	# gdbserver watchdog
	if (( GDBSERVER && SERVER_WATCH && ! DRY_RUN )) && [[ "$(cat "$LOG_ROOT/state" 2>/dev/null)" == "gdb-server-ready" ]]; then
		if ! pid_alive "$(gdb_pid)"; then
			log "gdbserver died; restarting"
			mark gdb-server-restarted
			set_state restarting-gdbserver
			if start_gdb_retrying; then
				set_state gdb-server-ready
				log "gdbserver restarted (pid $(gdb_pid))"
			else
				mark gdb-server-failed
				set_state gdb-server-failed
			fi
		fi
	fi

	sleep "$POLL"
done

(( DRY_RUN )) || stop_gdb
# do not mask a failure/never-served state on a --once exit
cur=$(cat "$LOG_ROOT/state" 2>/dev/null)
case "$cur" in
	flash-failed|gdb-server-failed|failed) log "exiting with state: $cur" ;;
	*) set_state idle ;;
esac
