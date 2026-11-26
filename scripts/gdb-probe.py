#!/usr/bin/env python3
"""Speak the GDB Remote Serial Protocol to a gdbserver, without killing it.

A bare TCP connect (my earlier test) makes probe-rs's gdbstub block on a
read and then die on EOF ('failed to fill whole buffer'). This script
performs a real RSP handshake instead, then closes cleanly with the
optional disconnect packet, so the server survives.

Usage: scripts/gdb-probe.py [--host ::1] [--port 3333] [--keep]
  --keep  omit the final 'D' (detach) packet — use when a real gdb
          session will follow on the same connection (not implemented:
          this always closes; --keep only skips the detach packet)
"""
import socket, sys, argparse

def rsp_checksum(data: bytes) -> int:
    return sum(data) & 0xFF

def parse_args():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="::1")
    p.add_argument("--port", type=int, default=3333)
    p.add_argument("--keep", action="store_true")
    return p.parse_args()

def main() -> int:
    args = parse_args()
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    s.settimeout(5)
    try:
        s.connect((args.host, args.port))
    except OSError as e:
        print(f"connect failed: {e}")
        return 1

    def send_packet(payload: bytes):
        pkt = b"$" + payload + b"#" + f"{rsp_checksum(payload):02x}".encode()
        s.sendall(pkt)

    def read_packet() -> bytes | None:
        buf = b""
        while True:
            c = s.recv(1)
            if not c:
                return None
            if c == b"$":
                break
        while True:
            c = s.recv(1)
            if not c:
                return None
            if c == b"#":
                s.recv(2)  # checksum
                return buf
            buf += c

    print(f"connected to [{args.host}]:{args.port}")
    try:
        send_packet(b"qSupported:multiprocess+;xmlRegisters=i386")
        print("qSupported ->", read_packet())
        send_packet(b"?")
        print("? (stop reason) ->", read_packet())
        send_packet(b"qAttached")
        print("qAttached ->", read_packet())
        if not args.keep:
            send_packet(b"D")
            print("detach ->", read_packet())
    except (socket.timeout, OSError) as e:
        print(f"RSP exchange error: {e}")
        return 1
    finally:
        s.close()
    print("OK — handshake complete, server should still be alive")
    return 0

if __name__ == "__main__":
    sys.exit(main())
