#!/usr/bin/env python3
"""Offline SELinux policy verification gate using secilc against real vendor_a.img CILs."""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def resolve_sys_base(sysroot: Path) -> Path:
    if (sysroot / "system").is_dir() and (
        (sysroot / "system" / "build.prop").is_file()
        or (sysroot / "system" / "etc" / "selinux").is_dir()
    ):
        return sysroot / "system"
    return sysroot


def extract_vendor_cils(vendor_img: Path, out_dir: Path) -> str:
    if not shutil.which("debugfs"):
        raise RuntimeError("debugfs not found in PATH (install e2fsprogs).")
    files = (
        "vendor_sepolicy.cil",
        "plat_pub_versioned.cil",
        "plat_sepolicy_vers.txt",
    )
    for fname in files:
        dst = out_dir / fname
        res = subprocess.run(
            ["debugfs", "-R", f"dump etc/selinux/{fname} {dst}", str(vendor_img)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0 or not dst.is_file() or dst.stat().st_size == 0:
            raise RuntimeError(
                f"Failed to extract etc/selinux/{fname} from {vendor_img}: "
                f"rc={res.returncode} stderr={res.stderr.strip()}"
            )
    vers = (out_dir / "plat_sepolicy_vers.txt").read_text(encoding="utf-8").strip()
    if not vers:
        raise RuntimeError("vendor plat_sepolicy_vers.txt is empty.")
    return vers


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Compile A12 system + A10 vendor SELinux CILs via secilc."
    )
    ap.add_argument("--sysroot", required=True, help="Merged system root directory")
    ap.add_argument("--vendor-img", required=True, help="Path to stock vendor_a.img")
    ap.add_argument(
        "--extra-cil",
        action="append",
        default=[],
        help="Optional extra CIL file(s) to include in compilation test",
    )
    args = ap.parse_args()

    if not shutil.which("secilc"):
        print("[ERROR] secilc not found in PATH (install secilc).", file=sys.stderr)
        return 1

    sysroot = Path(args.sysroot).resolve()
    vendor_img = Path(args.vendor_img).resolve()
    if not sysroot.is_dir():
        print(f"[ERROR] Sysroot directory not found: {sysroot}", file=sys.stderr)
        return 1
    if not vendor_img.is_file():
        print(f"[ERROR] Vendor image not found: {vendor_img}", file=sys.stderr)
        return 1

    sys_base = resolve_sys_base(sysroot)
    tmp = Path(tempfile.mkdtemp(prefix="ux10_secilc_"))
    try:
        vers = extract_vendor_cils(vendor_img, tmp)
        candidates = [
            sys_base / "etc/selinux/plat_sepolicy.cil",
            sys_base / f"etc/selinux/mapping/{vers}.cil",
            sys_base / f"etc/selinux/mapping/{vers}.compat.cil",
            sys_base / "system_ext/etc/selinux/system_ext_sepolicy.cil",
            sys_base / f"system_ext/etc/selinux/mapping/{vers}.cil",
            sys_base / "product/etc/selinux/product_sepolicy.cil",
            sys_base / f"product/etc/selinux/mapping/{vers}.cil",
            tmp / "vendor_sepolicy.cil",
            tmp / "plat_pub_versioned.cil",
        ]
        for extra in args.extra_cil:
            candidates.append(Path(extra).resolve())

        cils = [p for p in candidates if p.is_file() and p.stat().st_size > 0]
        if len(cils) < 5:
            print(
                f"[ERROR] Too few CIL files discovered ({len(cils)}) under {sys_base}",
                file=sys.stderr,
            )
            return 1

        out_pol = tmp / "sepolicy.bin"
        cmd = [
            "secilc",
            "-m",
            "-M",
            "true",
            "-G",
            "-N",
            "-c",
            "30",
            "-o",
            str(out_pol),
            "-f",
            "/dev/null",
        ] + [str(p) for p in cils]

        print(f"[SEPOLICY-VERIFY] vendor plat_sepolicy_vers={vers}, files={len(cils)}")
        for p in cils:
            print(f"  - {p} ({p.stat().st_size:,} B)")

        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            print(
                f"[SEPOLICY-VERIFY] FAIL: secilc exited {res.returncode}",
                file=sys.stderr,
            )
            if res.stdout:
                print(res.stdout, file=sys.stderr)
            if res.stderr:
                print(res.stderr, file=sys.stderr)
            return res.returncode

        if not out_pol.is_file() or out_pol.stat().st_size == 0:
            print("[SEPOLICY-VERIFY] FAIL: output sepolicy.bin is missing or empty.", file=sys.stderr)
            return 1

        if res.stderr.strip():
            print(f"[SEPOLICY-VERIFY] STDERR warnings:\n{res.stderr.strip()}")
        print(
            f"[SEPOLICY-VERIFY] PASS: compiled {out_pol.stat().st_size:,} bytes "
            f"(policyvers=30, {len(cils)} CILs)"
        )
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
