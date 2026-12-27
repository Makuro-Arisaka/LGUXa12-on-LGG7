#!/usr/bin/env python3
"""Reproducible 1-byte DEX patcher for Velvet A12 service-wifi.jar.

Changes WifiNative.startHostapd() invoke-direct target at 0x135602 from
startAndWaitForHostapdExConnection()Z (method@0x21b7, requires @1.2/@3.0)
to standard AOSP startAndWaitForHostapdConnection()Z (method@0x21b6, @1.0/@1.1).
"""
import hashlib
import struct
import sys
import zipfile
import zlib
from pathlib import Path


def read_uleb128(data: bytes, pos: int) -> tuple[int, int]:
    val = 0
    shift = 0
    while True:
        b = data[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if not (b & 0x80):
            return val, pos
        shift += 7


def read_dex_string(data: bytes, str_off: int, idx: int) -> str:
    off = struct.unpack_from("<I", data, str_off + idx * 4)[0]
    _, pos = read_uleb128(data, off)
    end = data.index(0, pos)
    return data[pos:end].decode("utf-8", "replace")


def verify_and_patch_dex(dex_bytes: bytes) -> bytes:
    dex = bytearray(dex_bytes)
    if dex[:4] != b"dex\n":
        raise ValueError("Invalid DEX magic")

    _, str_off = struct.unpack_from("<II", dex, 56)
    _, type_off = struct.unpack_from("<II", dex, 64)
    meth_cnt, meth_off = struct.unpack_from("<II", dex, 88)

    def method_full_name(mid: int) -> str:
        if mid >= meth_cnt:
            raise ValueError(f"method@{mid:#x} out of range ({meth_cnt})")
        cls_i, _, name_i = struct.unpack_from("<HHI", dex, meth_off + mid * 8)
        cls_str_i = struct.unpack_from("<I", dex, type_off + cls_i * 4)[0]
        return f"{read_dex_string(dex, str_off, cls_str_i)}.{read_dex_string(dex, str_off, name_i)}"

    m_orig = method_full_name(0x21B7)
    m_new = method_full_name(0x21B6)
    if m_orig != "Lcom/android/server/wifi/WifiNative;.startAndWaitForHostapdExConnection":
        raise ValueError(f"Unexpected method@0x21b7: {m_orig}")
    if m_new != "Lcom/android/server/wifi/WifiNative;.startAndWaitForHostapdConnection":
        raise ValueError(f"Unexpected method@0x21b6: {m_new}")

    expected_insns = bytes.fromhex("7010b7210500")
    actual_insns = bytes(dex[0x135602:0x135608])
    if actual_insns != expected_insns:
        raise ValueError(f"Unexpected bytes at 0x135602: {actual_insns.hex()} != {expected_insns.hex()}")

    dex[0x135604] = 0xB6

    sha1 = hashlib.sha1(dex[32:]).digest()
    dex[12:32] = sha1
    adler = zlib.adler32(dex[12:]) & 0xFFFFFFFF
    struct.pack_into("<I", dex, 8, adler)
    return bytes(dex)


def write_aligned_zip(src_zip: Path, dst_zip: Path, patched_dex: bytes) -> None:
    entries = []
    with zipfile.ZipFile(src_zip, "r") as zin:
        for info in zin.infolist():
            raw = patched_dex if info.filename == "classes.dex" else zin.read(info.filename)
            entries.append((info, raw))

    # Manually write ZIP entries so any ZIP_STORED entry (especially classes.dex) is 4-byte aligned.
    with dst_zip.open("wb") as out:
        central = []
        for info, raw in entries:
            fname_b = info.filename.encode("utf-8")
            compress_type = info.compress_type
            crc = zlib.crc32(raw) & 0xFFFFFFFF
            if compress_type == zipfile.ZIP_STORED:
                comp = raw
            elif compress_type == zipfile.ZIP_DEFLATED:
                co = zlib.compressobj(zlib.Z_DEFAULT_COMPRESSION, zlib.DEFLATED, -zlib.MAX_WBITS)
                comp = co.compress(raw) + co.flush()
            else:
                raise ValueError(f"Unsupported compress_type {compress_type} for {info.filename}")

            local_off = out.tell()
            extra = b""
            if compress_type == zipfile.ZIP_STORED:
                align = 4096 if info.filename.endswith(".so") else 4
                data_start = local_off + 30 + len(fname_b)
                rem = data_start % align
                if rem != 0:
                    pad = align - rem
                    extra = b"\x00" * pad

            dos_time = (info.date_time[3] << 11) | (info.date_time[4] << 5) | (info.date_time[5] // 2)
            dos_date = ((info.date_time[0] - 1980) << 9) | (info.date_time[1] << 5) | info.date_time[2]
            flags = 0x0800 if (info.flag_bits & 0x0800) else 0
            local_hdr = struct.pack(
                "<IHHHHHIIIHH",
                0x04034B50,
                20,
                flags,
                compress_type,
                dos_time,
                dos_date,
                crc,
                len(comp),
                len(raw),
                len(fname_b),
                len(extra),
            )
            out.write(local_hdr)
            out.write(fname_b)
            out.write(extra)
            data_pos = out.tell()
            if info.filename == "classes.dex":
                assert data_pos % 4 == 0, f"classes.dex unaligned at {data_pos}"
            out.write(comp)

            cd_hdr = struct.pack(
                "<IHHHHHHIIIHHHHHII",
                0x02014B50,
                20,
                20,
                flags,
                compress_type,
                dos_time,
                dos_date,
                crc,
                len(comp),
                len(raw),
                len(fname_b),
                0,
                0,
                0,
                info.internal_attr,
                info.external_attr,
                local_off,
            )
            central.append(cd_hdr + fname_b)

        cd_off = out.tell()
        for c in central:
            out.write(c)
        cd_size = out.tell() - cd_off
        eocd = struct.pack(
            "<IHHHHIIH",
            0x06054B50,
            0,
            0,
            len(central),
            len(central),
            cd_size,
            cd_off,
            0,
        )
        out.write(eocd)


def main() -> int:
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <input_service-wifi.jar> <output_ux10_service-wifi.jar>", file=sys.stderr)
        return 2
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    with zipfile.ZipFile(src, "r") as zin:
        orig_dex = zin.read("classes.dex")
    patched_dex = verify_and_patch_dex(orig_dex)
    dst.parent.mkdir(parents=True, exist_ok=True)
    write_aligned_zip(src, dst, patched_dex)
    print(f"[OK] Patched {src} -> {dst} ({dst.stat().st_size} B, sha256={hashlib.sha256(dst.read_bytes()).hexdigest()})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
