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

| script | where it runs | what it does |
|---|---|---|
| `scripts/gdb-server.sh` | **host** | starts `probe-rs gdb --chip esp32c6 --gdb-connection-string localhost:3333` |
| `scripts/gdb-probe.py` | sandbox or host | safe health check: speaks a real GDB RSP handshake, detaches cleanly |
| `scripts/gdb-server.sh -r` | host | same, plus `--reset-halt` on attach |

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
reset halt`, disassembly of the C6 ROM (`li a5,8; csrs mstatus,a5`),
clean detach — all from inside the sandbox.

### Flashing and serial console (host, outside the sandbox)

```bash
probe-rs download --chip esp32c6 build/zephyr/zephyr.elf
tio /dev/ttyACM0                      # 115200, USB-Serial-JTAG console
```

An autonomous flashing tier also exists as the `agnt-embedded` agent
user (dialout + plugdev), see the myconfig repo.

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
