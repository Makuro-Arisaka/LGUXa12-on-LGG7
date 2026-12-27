#!/usr/bin/env python3
"""Reproducible patcher for LG G7 /vendor/bin/immvibed Android version cap.

Patches the hard-coded supported Android release cap from "10" to "99" in both:
  1. 0x1ab9c: mov w8, #0x3031 (28 06 86 52) -> mov w8, #0x3939 (28 27 87 52)
  2. 0x23e6c: "10\\0" -> "99\\0"
"""
import hashlib
import sys
from pathlib import Path


def patch_immvibed(data: bytes) -> bytes:
    buf = bytearray(data)
    orig_insn = bytes.fromhex("28068652")
    new_insn = bytes.fromhex("28278752")
    if bytes(buf[0x1AB9C:0x1ABA0]) != orig_insn:
        raise ValueError(
            f"Unexpected instruction at 0x1ab9c: {buf[0x1AB9C:0x1ABA0].hex()} != {orig_insn.hex()}"
        )
    orig_str = b"10\x00LG;LGE\x00"
    if bytes(buf[0x23E6C:0x23E76]) != orig_str:
        raise ValueError(
            f"Unexpected string at 0x23e6c: {bytes(buf[0x23E6C:0x23E76])!r} != {orig_str!r}"
        )
    buf[0x1AB9C:0x1ABA0] = new_insn
    buf[0x23E6C:0x23E6E] = b"99"
    return bytes(buf)


def main() -> int:
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <input_immvibed> <output_ux10_immvibed>", file=sys.stderr)
        return 2
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    patched = patch_immvibed(src.read_bytes())
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(patched)
    dst.chmod(0o755)
    print(f"[OK] Patched {src} -> {dst} ({len(patched)} B, sha256={hashlib.sha256(patched).hexdigest()})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
