#!/usr/bin/env python3
"""Parse AVC denial logs, filter documented noise, diff against CIL, and emit candidates."""

import argparse
import collections
import re
import sys
from pathlib import Path

AVC_RE = re.compile(
    r"avc:\s+denied\s+\{\s*([^}]+)\s*\}\s+for\s+(.*?)\s+"
    r"scontext=u:r:([^:]+):s0(?::[^\s]+)?\s+"
    r"tcontext=u:(?:r|object_r):([^:]+):s0(?::[^\s]+)?\s+"
    r"tclass=([^\s]+)"
)

CIL_ALLOW_RE = re.compile(
    r"^\s*\(allow\s+([^\s()]+)\s+([^\s()]+)\s+\(([^\s()]+)\s+\(([^)]+)\)\)\)",
)

META_EXTRACT_RE = re.compile(r'\b(comm|path|name|interface|property|capability)=("[^"]*"|\S+)')


def load_cil_allows(cil_path: Path) -> dict[tuple[str, str, str], set[str]]:
    allows: dict[tuple[str, str, str], set[str]] = collections.defaultdict(set)
    if not cil_path.is_file():
        return allows
    for raw in cil_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.split(";", 1)[0].strip()
        if not line:
            continue
        m = CIL_ALLOW_RE.match(line)
        if not m:
            continue
        sc, tc, cls, perms_s = m.groups()
        for p in perms_s.split():
            allows[(sc, tc, cls)].add(p)
    return allows


def format_sample_meta(meta: str) -> str:
    parts = [f"{k}={v}" for k, v in META_EXTRACT_RE.findall(meta)]
    if parts:
        return " ".join(parts[:4])
    return meta[:100]


def is_filtered_noise(sc: str, tc: str, cls: str, perms: set[str], meta: str) -> str | None:
    # property_list() scan noise across /dev/__properties__/
    if sc in ("hal_camera_default", "toolbox") and tc.endswith("_prop") and cls == "file":
        if perms <= {"getattr", "open"}:
            return "prop_scan_noise"
    if sc == "toolbox" and "comm=\"getprop\"" in meta and tc.endswith("_prop") and cls == "file":
        if perms <= {"getattr", "open", "read"}:
            return "prop_scan_noise"
    # JDWP / ADB debug socket connectto su (artifact of permissive adbd running in su domain)
    if tc == "su" and cls == "unix_stream_socket" and "006A6477702D636F6E74726F6C" in meta:
        return "jdwp_su_noise"
    # /oem/OP unlabeled denials resolved by setting security.selinux=u:object_r:op_file:s0
    if tc == "unlabeled" and cls == "dir" and ('name="OP"' in meta or 'path="/oem"' in meta):
        return "oem_op_unlabeled_fixed"
    # README.md staged under overlay src dir (non-APK file)
    if tc == "unlabeled" and "judyln_cutout_overlay_src" in meta:
        return "cutout_src_unlabeled"
    return None


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Diff AVC denials from logcat/dmesg against a SELinux CIL file."
    )
    ap.add_argument("--logs", nargs="+", required=True, help="Input logcat/dmesg file(s)")
    ap.add_argument("--cil", required=True, help="Existing CIL allow-rule file")
    ap.add_argument("--out-report", default="", help="Optional Markdown diff report output")
    ap.add_argument("--out-candidates", default="", help="Optional candidate CIL output")
    ap.add_argument(
        "--include-su",
        action="store_true",
        help="Include su/init diagnostic denials in uncovered summary",
    )
    args = ap.parse_args()

    cil_path = Path(args.cil)
    allows = load_cil_allows(cil_path)

    raw_lines = 0
    raw_single_perms: set[tuple[str, str, str, str]] = set()
    noise_counts: collections.Counter[str] = collections.Counter()
    covered: dict[tuple[str, str, str], set[str]] = collections.defaultdict(set)
    uncovered: dict[tuple[str, str, str], set[str]] = collections.defaultdict(set)
    samples: dict[tuple[str, str, str], str] = {}
    deferred_init_su: dict[tuple[str, str, str], set[str]] = collections.defaultdict(set)

    for log_s in args.logs:
        lp = Path(log_s)
        if not lp.is_file():
            print(f"[WARN] Log file not found, skipping: {lp}", file=sys.stderr)
            continue
        with lp.open("r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if "avc:" not in line or "denied" not in line:
                    continue
                m = AVC_RE.search(line)
                if not m:
                    continue
                raw_lines += 1
                perms = set(m.group(1).split())
                meta = m.group(2)
                sc, tc, cls = m.group(3), m.group(4), m.group(5)
                for p in perms:
                    raw_single_perms.add((sc, tc, cls, p))

                reason = is_filtered_noise(sc, tc, cls, perms, meta)
                if reason is not None:
                    noise_counts[reason] += 1
                    continue

                key = (sc, tc, cls)
                if key not in samples:
                    samples[key] = format_sample_meta(meta)

                allowed_perms = allows.get(key, set())
                for p in perms:
                    if p in allowed_perms:
                        covered[key].add(p)
                    elif not args.include_su and sc in ("su", "init", "kernel", "toolbox"):
                        deferred_init_su[key].add(p)
                    else:
                        uncovered[key].add(p)

    cov_perm_cnt = sum(len(v) for v in covered.values())
    uncov_perm_cnt = sum(len(v) for v in uncovered.values())
    def_perm_cnt = sum(len(v) for v in deferred_init_su.values())

    print("=== AVC DIFF SUMMARY ===")
    print(f"  CIL rules loaded          : {len(allows)} (sc,tc,cls) tuples")
    print(f"  Raw AVC denial lines      : {raw_lines}")
    print(f"  Unique raw single perms   : {len(raw_single_perms)}")
    for k, v in sorted(noise_counts.items()):
        print(f"  Filtered [{k:23s}]: {v} lines")
    print(f"  Covered by CIL            : {cov_perm_cnt} perms ({len(covered)} tuples)")
    print(f"  Uncovered (functional)    : {uncov_perm_cnt} perms ({len(uncovered)} tuples)")
    print(f"  Deferred (su/init/k/tbox) : {def_perm_cnt} perms ({len(deferred_init_su)} tuples)")

    by_sc: dict[str, list[tuple[tuple[str, str, str], set[str]]]] = collections.defaultdict(list)
    for key, ps in sorted(uncovered.items()):
        by_sc[key[0]].append((key, ps))

    if by_sc:
        print("\n=== UNCOVERED FUNCTIONAL DENIALS ===")
        for sc in sorted(by_sc.keys()):
            print(f"  [{sc}]")
            for (s, tc, cls), ps in by_sc[sc]:
                pstr = " ".join(sorted(ps))
                print(f"    (allow {s} {tc} ({cls} ({pstr})))  ; {samples.get((s, tc, cls), '')}")

    if args.out_candidates:
        cand_lines = [
            "; Auto-generated candidate CIL rules for uncovered AVC denials.",
            "; Review carefully before merging into judyln_ux10_enforcing.cil.",
            "",
        ]
        for (sc, tc, cls), ps in sorted(uncovered.items()):
            pstr = " ".join(sorted(ps))
            cand_lines.append(
                f"(allow {sc} {tc} ({cls} ({pstr}))) ; {samples.get((sc, tc, cls), '')}"
            )
        out_c = Path(args.out_candidates)
        out_c.parent.mkdir(parents=True, exist_ok=True)
        with out_c.open("w", encoding="utf-8", newline="\n") as fh:
            fh.write("\n".join(cand_lines) + "\n")
        print(f"[OK] Wrote candidate CIL -> {out_c}")

    if args.out_report:
        md = [
            "# SELinux AVC Coverage & Diff Report",
            "",
            f"- CIL baseline: `{cil_path}` (`{len(allows)}` tuples)",
            f"- Raw AVC lines: `{raw_lines}` (`{len(raw_single_perms)}` unique single perms)",
            f"- Covered by CIL: `{cov_perm_cnt}` perms (`{len(covered)}` tuples)",
            f"- Uncovered functional: `{uncov_perm_cnt}` perms (`{len(uncovered)}` tuples)",
            f"- Deferred (`su`/`init`/`kernel`/`toolbox`): `{def_perm_cnt}` perms (`{len(deferred_init_su)}` tuples)",
            "",
            "## Filtered Noise",
            "",
        ]
        for k, v in sorted(noise_counts.items()):
            md.append(f"- `{k}`: `{v}` lines")
        md.extend(["", "## Uncovered Functional Rules", ""])
        if not by_sc:
            md.append("None! All non-noise functional denials are covered.")
        else:
            for sc in sorted(by_sc.keys()):
                md.append(f"### `{sc}`")
                md.append("")
                md.append("```cil")
                for (s, tc, cls), ps in by_sc[sc]:
                    pstr = " ".join(sorted(ps))
                    md.append(f"(allow {s} {tc} ({cls} ({pstr}))) ; {samples.get((s, tc, cls), '')}")
                md.append("```")
                md.append("")
        if deferred_init_su:
            md.extend(["## Deferred Diagnostic Domains (`su`/`init`/`kernel`/`toolbox`)", ""])
            md.append(f"Count: `{len(deferred_init_su)}` tuples (`{def_perm_cnt}` perms). Top 25:")
            md.append("")
            md.append("```cil")
            for (s, tc, cls), ps in sorted(deferred_init_su.items())[:25]:
                pstr = " ".join(sorted(ps))
                md.append(f"(allow {s} {tc} ({cls} ({pstr}))) ; {samples.get((s, tc, cls), '')}")
            md.append("```")
        out_r = Path(args.out_report)
        out_r.parent.mkdir(parents=True, exist_ok=True)
        with out_r.open("w", encoding="utf-8", newline="\n") as fh:
            fh.write("\n".join(md) + "\n")
        print(f"[OK] Wrote AVC diff report -> {out_r}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
