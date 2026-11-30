# embedded-with-agent-test

Testing the mysbx embedded split: firmware development inside the
`mysbx-embedded` sandbox, flashing and debugging on the host kernel —
with the ESP32-C6 dev board as the target.

## The sandbox split (why the scripts exist)

`mysbx-embedded` is **build + emulation only**: every mysbx backend
creates a private `/dev` (bwrap `base_binds`, `/dev` is in
`PROTECTED_DESTS`), so `/dev/ttyACM0` — the C6's built-in
USB-Serial-JTAG debug interface — is invisible inside the sandbox.
There is no device passthrough; this is by design.

The **connection to the host outside of the sandbox** is the network:
this sandbox runs with `network = "shared"`, i.e. the same network
namespace as the host, so a gdbserver listening on the host loopback is
reachable from inside the sandbox over plain TCP. That closes the loop:

```
┌── sandbox (mysbx-embedded, bubblewrap) ──────────────┐
│  west / arm-none-eabi-gcc / qemu   build + emulate   │
│  gdb (multiarch, riscv+arm)        debug client     │
└──────────────┬──────────────────────────────────────┘
               │ TCP, GDB remote serial protocol
               │ target remote [::1]:3333   (shared netns)
┌──────────────┴──────────────────────────────────────┐
│  host kernel: /dev/ttyACM0  ← ESP32-C6 USB-JTAG-Serial
│  scripts/gdb-server.sh → probe-rs gdbserver          │
└──────────────────────────────────────────────────────┘
```

Not all host-bound servers are reachable: only ports actually bound on
the shared netns. probe-rs's gdbstub binds `[::1]:3333` (IPv6 loopback)
in practice — `127.0.0.1` is refused — so always connect via
`[::1]:3333` (or `localhost` when it resolves to `::1`).

## Target: ESP32-C6

The board exposes the C6's **on-chip USB-Serial-JTAG** unit
(`/dev/serial/by-id/usb-Espressif_USB_JTAG_serial_debug_unit_*`).
No external probe is needed. The C6 is a **RISC-V** core, which rules
out two of the usual tools:

- **pyocd** has no Espressif support at all (no CMSIS packs exist).
- stock **OpenOCD 0.12.0** ships no `target/esp32c6.cfg` (only the
  Xtensa ESP32/S2/S3 configs); Espressif's OpenOCD fork is not in
  nixpkgs.

**probe-rs** (0.32) knows `esp32c6` natively and drives the
USB-Serial-JTAG directly — that is what the scripts use.

## Scripts

Everything in `scripts/` is also packaged as a flake app, so the host
does not need any of these tools in its profile — and each app gets
exactly the dependencies it uses (see "Flake apps" below). Inside the
sandbox, run the scripts directly (they source `scripts/zephyr-env.sh`);
on the host, prefer `nix run`.

| script | where it runs | what it does |
|---|---|---|
| `scripts/gdb-server.sh` | **host** | starts `probe-rs gdb --chip esp32c6 --gdb-connection-string localhost:3333` |
| `scripts/gdb-probe.py` | sandbox or host | safe health check: speaks a real GDB RSP handshake, detaches cleanly |
| `scripts/gdb-server.sh -r` | host | same, plus `--reset-halt` on attach |

## Flake apps

`flake.nix` wraps each script into an app with its own `runtimeInputs`
(`writeShellApplication`, so `PATH` holds exactly what that script
calls). Nothing has to be installed on the host; run from the repo root
so the scripts find `build/`, `__webcam/` and `__logs/`:

```bash
nix run .#recordWebcamToJpg -- --once      # default app: webcam -> __webcam/shot.jpg
nix run .#flash                            # esptool write-flash + hard reset
nix run .#gdb-server -- -r                 # probe-rs gdbserver on [::1]:3333
nix run .#probe-check                      # DMI/debug-path diagnostic
nix run .#gdb-probe                        # RSP handshake, leaves the server alive
nix run .#device-watch -- --gdbserver      # flash-on-change supervisor
nix run .#v4l2-ctl -- -d /dev/video2 --list-ctrls
nix run .#build -- --debug                 # sandbox-side Zephyr build
nix run .#fetch-zephyr-sdk                 # assemble the Zephyr SDK
nix run .# -- --once                       # `default` is recordWebcamToJpg
```

| app | dependencies added to PATH |
|---|---|
| `recordWebcamToJpg` | ffmpeg-headless, v4l-utils |
| `flash`, `device-watch` | esptool (+ probe-rs for the watcher) |
| `gdb-server`, `probe-check` | probe-rs-tools |
| `gdb-probe` | python3 with west/pyelftools |
| `build` | cmake, ninja, dtc, gperf, git, python3 + west |
| `fetch-zephyr-sdk` | curl, xz, file, patchelf |

All of them also get the base userland (bash, coreutils, findutils,
sed, grep, gawk, util-linux, procps, psmisc) and fall back to the
caller's `PATH`, so a host tool the app does not bundle is still found.

Notes:

- `nix run` keeps the caller's working directory, so run it in the
  checkout; every script accepts `REPO_ROOT=<path>` otherwise.
- Sandbox-side `build` / `fetch-zephyr-sdk` still work without the
  flake: `scripts/zephyr-env.sh` pins the store paths the sandbox
  profile already has. Use the flake apps where those paths are absent.
- `nix develop` gives one shell with all of the above plus
  `shellcheck`, `shfmt` and `nixfmt-rfc-style`; `nix fmt` formats
  `flake.nix`.
- The wrappers run shellcheck at build time and skip only the findings
these scripts trip structurally (globs as device tests, `ls` for
human-readable listings, `source` of a computed path).

### Start the server (host, from the repo root)

```bash
scripts/gdb-server.sh          # esp32c6 gdbserver on [::1]:3333
scripts/gdb-server.sh -r       # additionally reset-and-halt on attach
```

### Check / connect (from inside the sandbox)

```bash
python3 scripts/gdb-probe.py   # RSP handshake; leaves the server alive
```

> **Never health-check with a bare TCP connect** (e.g.
> `exec 3<>/dev/tcp/::1/3333`): probe-rs's gdbstub blocks on a read
> and dies on EOF — `failed to fill whole buffer` — killing the whole
> server, not just the connection. A client must speak the RSP
> protocol and close with a `D` (detach) packet. `gdb-probe.py` does
> exactly that.

### Debug session (from inside the sandbox)

```bash
gdb -q build/zephyr/zephyr.elf       # or any RISC-V ELF; needs symbols
(gdb) set architecture riscv:rv32     # usually auto-detected
(gdb) target remote [::1]:3333
(gdb) monitor reset halt
(gdb) break main
(gdb) continue
(gdb) detach                          # leaves the server running
```

Verified working: register reads (`pc`), `info threads`, `monitor
reset halt`, memory reads, disassembly at the live PC, clean detach —
all from inside the sandbox. Post-flash validation used exactly this:
`monitor reset`, let the app boot, then symbolize `pc` (lands in
`arch_cpu_idle`, our ELF) and compare `x/8i $pc` against objdump —
byte-identical.

Known limitations of the sandbox gdb against the C6:

- **gdb 17.2 (nixpkgs) segfaults on `break main`** for this RISC-V
  target (internal crash in `code_breakpoint::add_location`); its
  abrupt death also kills the probe-rs server. Use hardware reset +
  halt instead of software breakpoints.
- **probe-rs cannot read the cache-mapped IROM (`0x420…`) or DROM
  (`0x428…`) windows** while the app configures the cache itself;
  IRAM (`0x408…`) reads work. Compare code via `x/i` at a live PC in
  IRAM.
- `monitor` supports only `info`, `reset`, `reset halt`.

### Flashing and serial console (host, outside the sandbox)

```bash
scripts/flash.sh                     # esptool write-flash, mirrors Zephyr's
                                    # esp32 runner: dio/80m/4MB at 0x0, then
                                    # hard-reset. --erase wipes first.
tio /dev/ttyACM0                    # 115200, USB-Serial-JTAG console
```

`flash.sh` uses esptool on the post-build `zephyr.bin`, not probe-rs:
probe-rs's ELF loader demands an ESP-IDF app descriptor
(`esp_app_desc` in `.rodata_desc`) which Zephyr does not link into the
ELF. The bootable image is the esptool-generated `zephyr.bin`.

The board is an **ESP32-C6FH4 with 4 MB embedded flash**; the app conf
pins `CONFIG_FLASH_SIZE=4194304` (the 8 MB default produced a wrong
image header and a wedged debug port after boot).

If the gdbserver reports `Timeout during DMI access`: power-cycle the
board (unplug/replug — a hard reset via RTS does not reset the
USB-Serial-JTAG unit), then retry `scripts/gdb-server.sh`, optionally
adding `--connect-under-reset`.

## Zephyr workspace

`app/` is a minimal Zephyr 4.3.0 application following the
[zephyr-rail](https://github.com/maxhbr/zephyr-rail) layout:
`app/west.yml` (manifest pinning `zephyrproject-rtos/zephyr v4.3.0`),
`app/CMakeLists.txt`, `app/prj.conf`, `app/src/`, `app/boards/` with
per-board conf/overlay files. The west workspace lives at the repo
root (`.west/`, `zephyr/`, `modules/`, ... — all git-ignored).

Targets:

- **esp32c6_devkitc** — the real board. The overlay routes the console
  to the on-chip USB-Serial-JTAG unit, so logs arrive at the host's
  `/dev/ttyACM0` (the same port probe-rs debugs through).
- **native_sim** — in-sandbox emulation, no hardware needed.

### Bootstrapping inside the sandbox

The mysbx-embedded profile has west, cmake, qemu, gdb — but Zephyr
needs a few things it lacks. Two scripts close the gap:

```bash
scripts/fetch-zephyr-sdk.sh   # one-time: assemble SDK 0.17.4 in
                              # ~/.local/share/zephyr-sdk (minimal
                              # bundle + riscv64 toolchain + hosttools,
                              # patchelfed to the nix glibc because the
                              # sandbox has no /lib64)
west init -l app && west update   # one-time: fetch the workspace

. scripts/zephyr-env.sh       # every shell: PYTHONPATH for west's
                              # python deps, SDK vars, ninja + esptool
west build -p always -b esp32c6_devkitc -s app
```

The `PYTHONPATH` dance exists because the profile ships `west` as a
standalone `toPythonApplication` (deliberate, see the profile file),
while Zephyr's cmake requires `WEST_PYTHON` (the plain python3) to
`import west` — plus `elftools` for `gen_kobject_list.py`. All the
site-packages are already in the nix store; `zephyr-env.sh` just
points `PYTHONPATH` at them.

The SDK download needs GitHub; the sandbox network is `shared`
(unfenced), so it just works. With `network = "proxy-only"` you would
need `github.com`, `github.githubusercontent.com` and
`objects.githubusercontent.com` in `allow-domains`.

### Flash and debug loop

```bash
# host:  flash + gdbserver
probe-rs download --chip esp32c6 build/zephyr/zephyr.elf
scripts/gdb-server.sh          # [::1]:3333
# host:  console
tio /dev/ttyACM0
# sandbox: debug (build here, symbols here)
. scripts/zephyr-env.sh
gdb -q build/zephyr/zephyr.elf
(gdb) target remote [::1]:3333
(gdb) monitor reset halt
(gdb) continue
```

## Build environment gotcha: one build dir, two homes

`build/` must be configured by the environment that will compile it.
`scripts/build.sh` on the host pins `ZEPHYR_SDK_INSTALL_DIR` to
`/home/<user>/...`, which does not exist inside the sandbox; a later
sandbox build then reuses that cache and dies with

    Could not find a package configuration file provided by "Zephyr-sdk"

`build.sh` now reads the cached `ZEPHYR_SDK_INSTALL_DIR` and forces a
pristine reconfigure when it disagrees with the current shell, so the
error self-heals. If you ever see the message above anyway, the manual
equivalent is `scripts/build.sh --pristine`.

## Console vs. debugger: the USB-Serial-JTAG conflict

The ESP32-C6's single USB-Serial-JTAG unit is both the serial console
and the debug interface, so only one can own it. Zephyr's console
driver installs an ISR on that interrupt (`serial_esp32_usb.c:
esp_intr_alloc`); while it runs, probe-rs's DMI access starves and
every attach fails with `Timeout during DMI access`.

Two build configurations, one per need:

| build | console | gdb |
|---|---|---|
| `scripts/build.sh` | USB-Serial-JTAG (`tio /dev/ttyACM0`) | ✗ |
| `scripts/build.sh --debug` | none | ✓ |

```bash
scripts/build.sh --debug   # app/debug.conf + app/debug.overlay
scripts/build.sh           # back to the normal console build
```

`--debug` disables the `usb_serial` node and drops `zephyr,console` /
`zephyr,shell-uart` from chosen, leaving the peripheral free. Logging
stays enabled into the deferred RAM buffer, so messages still exist for
inspection over gdb. Switching modes changes devicetree and Kconfig, so
`build.sh` detects the switch and rebuilds pristine automatically.

Because `__logs/<run>/metadata.txt` records the artifact hash and the
watcher logs the flash, you can always tell which configuration is on
the device: the debug build produces a different `zephyr.bin` hash and
no console output.

## CO2 display: colours from the relay on nuc

The board polls the read-only CO2 relay on nuc every 30 s
(`http://192.168.1.92:8466/co2?room=Arbeitszimmer`, JSON variant)
from a dedicated thread and colours the display to hint at opening a
window. The relay computes level/hint server-side so the firmware only
needs `ppm` and `stale` (contract and rationale:
`~/myconfig/myconfig/TODO_implement_grafana_relay.md`).

**Presentation decision** (the open "full background vs. bar" choice
from the TODO): a **full-width 28 px colour bar across the top**, not
a full-colour background. White status text stays on black and stays
readable at every level, while the bar is still visible from across
the room. Under the bar: the ppm figure, the level name, and a hint
line (`LUEFTEN` / `FENSTER AUF` — the firmware's own ASCII strings,
since the 5x7 font cannot render the relay's umlauts).

Thresholds (same table as the relay):

| ppm | level | colour | hint |
|---|---|---|---|
| < 800 | good | green | |
| 800–999 | fair | yellow-green | |
| 1000–1399 | poor | amber | `LUEFTEN` |
| >= 1400 | bad | red | `FENSTER AUF` |

**The display never silently lies** (task requirement): a failed
fetch or a relay-flagged stale value keeps the last colour but cuts a
black notch into the middle of the bar and shows `STALE` in grey
where the hint would be. Before the first successful fetch the bar is
grey and the figure reads `--`. So:

| what you see | meaning |
|---|---|
| solid bar + hint | fresh data, act on the hint |
| solid bar, no hint | fresh data, no action needed |
| bar with black notch + `STALE` | last known value, older than the last poll |
| grey bar + `--` | no value ever received |

The WiFi status block moved down accordingly (SSID y=106, bars y=156,
channel y=212) and keeps its blinking refresh marker.

Gotcha for the fetch code (`app/src/co2.c`): after a response that
fits in one buffer, `http_client_req()` sets `req.data_len` to the
*unprocessed leftover* (0), not the received length — terminating the
buffer at `req.data_len` clobbers the response's first byte. Use
`internal.response.body_frag_start` / `body_frag_len` instead; the
code comments explain this in place.

## WiFi and the signal readout

The board joins the network from `.env` and shows the link quality on
the panel: SSID, a four-bar strength meter, the RSSI in dBm, the channel
and a blinking marker that proves the screen is refreshing.

Enabling the ESP32-C6 radio needs the Espressif binary blobs, which live
in `modules/hal/espressif/zephyr/blobs`. `west blobs fetch` fails in
this sandbox (`unknown fetcher for scheme "https"`), so:

```bash
scripts/fetch-wifi-blobs.sh            # all series, sha256-verified
scripts/fetch-wifi-blobs.sh esp32c6    # just this one
```

The script reads the blob list and hashes straight from the HAL module's
`module.yml`, so it stays correct if upstream adds or bumps a blob.

RSSI bar thresholds: 4 bars at -50 dBm or better, 3 at -60, 2 at -70,
1 at -80, none below. The dBm number is shown alongside the bars
because a bar count cannot distinguish -51 from -45, which is exactly
the difference that matters when judging link health.

## WiFi credentials

`cp .env.template .env` and fill it in. `.env` is git-ignored, and so is
the header generated from it, so credentials never enter the repository
or the commit history.

```bash
cp .env.template .env
$EDITOR .env                # WIFI_SSID, WIFI_PSK, WIFI_SECURITY, ...
scripts/build.sh            # ==> wifi: SSID configured (esp32c6, wpa2)
```

`scripts/build.sh` parses `.env` itself instead of sourcing it — sourcing
would execute whatever the file contains and mangle a PSK with spaces or
quotes — and writes `app/src/wifi_credentials.h` (mode 0600). That file
is generated, untracked and rewritten every build; `main.c` finds it with
`__has_include` and falls back to empty credentials, so a fresh checkout
builds and simply does not join a network.

The values are baked into the image, which is fine for a dev board and
matches how ESP-IDF does it. They are compiled from a header rather than
passed as `-D` flags on purpose: a single `-DAPP_WIFI_SSID="My Net"` with
a space in it makes CMake print `dropping a preprocessor definition` and
silently discard the value.

Only the SSID is ever logged; the PSK must not reach the console.

## Display status: working

The 1.3" 240x240 ST7789V (DIYmore/Waveshare ESP32-C6-LCD-1.3) renders
correctly: full-panel coverage, correct colours, no artifacts. Getting
there needed four fixes, each of which produced a distinct symptom, so
they are worth knowing before touching the panel code again:

| symptom | cause |
|---|---|
| nothing at all, init "succeeds" | `reset-gpios` was `GPIO_ACTIVE_HIGH`; the driver leaves reset at logical 0, holding the panel in reset. Must be `GPIO_ACTIVE_LOW`. |
| still nothing after that | the backlight pin was configured but never driven; `gpio_pin_configure_dt()` does not set the level. |
| noise / garbage | cfb is 1bpp while this driver reads RGB565, so the driver walked ~108 KB past a 7 KB buffer. `CONFIG_ASSERT=n` hid the driver's own guard. |
| (found along the way) | the app exits early if `cfb_framebuffer_init()` fails, and it fails with `-ENOMEM` when `CONFIG_HEAP_MEM_POOL_SIZE=0`. |

The app now writes RGB565 bands with `display_write()` directly — no
cfb, because cfb and this driver cannot agree on a pixel format. A full
frame buffer would be 115 KB, so frames are pushed in bands/rows.

The boot sequence ends in a static four-quadrant test pattern
(top-left red, top-right green, bottom-left blue, bottom-right white)
rather than a colour cycle: a still frame is measurable from a webcam
snapshot and pins down orientation, coverage and channel order at once.

## Watching the panel: webcam frames

The driver can report success while the panel stays dark, so the
ST7789V needs a visual check. `scripts/recordWebcamToJpg.sh` runs on
the **host** (the sandbox cannot open `/dev/video*`), captures the
Logitech BRIO pointed at the device, and writes into the repo, so the
sandbox agent reads the newest frame as a plain file:

```bash
# host
scripts/recordWebcamToJpg.sh                 # 1 fps into __webcam/shot.jpg
scripts/recordWebcamToJpg.sh --once          # single frame
scripts/recordWebcamToJpg.sh --interval 0.5 --width 1280 --height 720
scripts/recordWebcamToJpg.sh --focus near    # closest focus (the default)
```

```bash
# sandbox: look at the panel
ls -l __webcam/shot.jpg && cat __webcam/latest.txt && cat __webcam/state
```

Files: `__webcam/shot.jpg` (newest, replaced atomically via a temp
file), `latest.txt` (timestamp), `state` (`ok` | `no-device` |
`capture-failed` | `stopped`), `capture.log` (ffmpeg stderr), and
`frames/` (rolling archive, `FPS_KEEP` = 10 by default). The camera is
selected by VID:PID `046d:085e` through sysfs rather than a
`/dev/videoN` name, because the node numbers move with enumeration
order; the script tries each node of that camera until one yields a
frame. Resolution defaults to 1920x1080 — use the smaller default if
the BRIO is slow to start.

### Focus

The BRIO autofocuses, and autofocus is exactly wrong for this job: it
hunts between frames and locks onto whatever has contrast — the cable,
the desk — so a 1.3" panel comes out soft. Every capture therefore
pins the lens through `v4l2-ctl` before reading frames:

| `--focus` | meaning |
|---|---|
| `near` | default: the minimum of the `focus_absolute` range (closest) |
| `far` | the maximum (towards infinity) |
| `<N>` | an explicit control value, clamped to the device range |
| `auto` | leave continuous autofocus on (the old behaviour) |
| `off` | do not touch focus at all |

Order matters: UVC makes `focus_absolute` a slave of continuous
autofocus, so writes are ignored (`EINVAL`) while autofocus is on. The
script clears `focus_automatic_continuous` (or `focus_auto`) first.
The value is re-asserted every `FOCUS_REFRESH` frames (default 30)
because the driver's restore path can move the lens back; a failed
attempt is retried on the next capture and logged to `__webcam/focus.log`,
keeping focus best-effort — a camera without those controls still
records. `__webcam/focus` records what was applied last
(`<node> <ctrl> <value>`).

Read the real range of a node before choosing a number:

```bash
nix run .#v4l2-ctl -- -d /dev/video2 --list-ctrls
v4l2-ctl -d /dev/video2 --set-ctrl=focus_automatic_continuous=0,focus_absolute=0
```

Setting focus by hand is not sticky: the value lives in the driver and
can be restored when the device is reopened, which is why the script
re-applies it per node rather than once per run.

## Device loop: host-side supervisor, agent-side observation

The sandbox has no `/dev/ttyACM*`, so the device loop runs on the
**host**. `scripts/device-watch.sh` supervises it, and the sandbox
agent — which cannot touch the host — observes everything by reading
files in the repo (bound read-write).

### On the host

```bash
scripts/device-watch.sh              # watch build/, flash on change
scripts/device-watch.sh --gdbserver  # ... and run a gdbserver per deploy
scripts/device-watch.sh --once       # deploy the current build, exit
scripts/device-watch.sh --dry-run    # exercise the state machine only
DEBOUNCE=8 scripts/device-watch.sh   # slower debounce (default 3s)
```

Per change it: stops the previous gdbserver, flashes, and — only with
`--gdbserver` — waits `SETTLE` (default 3 s), starts a fresh gdbserver,
and records the run. Without `--gdbserver` the deployment ends in the
`deployed` state after a successful flash. The
debug attach is retried up to `SERVER_RETRIES` (default 3) times,
escalating plain -> `--connect-under-reset` -> `+ --reset-halt`; the
ESP32-C6's USB-Serial-JTAG unit reports `Timeout during DMI access` if
the debugger attaches too soon after esptool's hard reset. A gdb client attached during a new
build defers the redeploy (up to `IDLE_WAIT=120`s) so a debug session
is not cut mid-inspection. If the gdbserver dies, it is restarted
(`SERVER_WATCH=0` disables that).

### For the agent (read these, do not write them)

```
__logs/state                one line: the current state
__logs/latest -> <run>      symlink to the newest run directory
__logs/watcher-heartbeat    timestamp, refreshed every poll (loop alive)
__logs/watcher.log          the supervisor's own log
__logs/<NNN>-<hash>/        one directory per deployed artifact
    state                   that run's last state
    metadata.txt            artifact sha/size, git commit/branch/dirty,
                            host, kernel, timings
    artifact.bin            the exact bytes that were flashed
    artifact.sha256         verify them yourself
    flash.log               esptool output (errors land here)
    gdb-server.log          gdbserver output
    watcher.log             what the supervisor did for this run
    build-seen              markers, see below
```

Marker files (presence = event happened; the timestamps are in
`watcher.log`): `build-seen`, `flashing`, `flash-success`,
`flash-failure`, `gdb-server-stopping`, `gdb-server-ready`,
`gdb-server-failed`, `gdb-server-restarted`, `gdb-server-retry`,
`failure`.

State values: `waiting-for-artifact`, `deploying`,
`waiting-for-idle-debugger`, `stopping-gdbserver`, `flashing`,
`flash-failed`, `starting-gdbserver`, `gdb-server-ready`,
`gdb-server-failed`, `retrying-gdbserver`, `restarting-gdbserver`,
`stopped`, `idle`.

A typical agent check, all inside the sandbox:

```bash
state=$(cat __logs/state)
run=$(readlink -f __logs/latest)
sha256sum -c "$run/artifact.sha256"     # what is on the device
cat "$run/metadata.txt"
tail -20 "$run/flash.log" "$run/gdb-server.log"
# then debug against the freshly flashed image:
gdb -q "$run/../.."/build/zephyr/zephyr.elf   # or build/zephyr/zephyr.elf
(gdb) target remote [::1]:3333
```

A heartbeat older than a few polls means the host-side loop is gone —
the device will not be redeployed until someone restarts it.

## Sandbox notes

- `gdb` (nixpkgs, built `--enable-targets=all`) is in the embedded
  profile's `extraTools` — one binary covers riscv32 and arm.
- The repo has no `<repo>.mysbx/` sidecar yet; this run used the
  user-layer default `network = "shared"`. If a sidecar is added,
  keep the shared network — `network = "proxy-only"` would break the
  raw-TCP gdb connection to the host loopback, since the egress relay
  only forwards pinned HTTP(S) endpoints.
- Everything outside the repo (e.g. `~/scratch`) is ephemeral sandbox
  tmpfs; keep results in commits.
