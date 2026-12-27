#!/usr/bin/env python3
"""Safely relax Android VINTF framework compatibility_matrix*.xml files for judyln PoC.

- Reads target HAL names and fallback versions from compatibility_matrix_relax.xml.
- Locates compatibility_matrix*.xml under the target sysroot's etc/vintf directories.
- Creates a one-time .orig backup before modifying any XML file.
- Marks matching HALs (plus any vendor.lge.hardware.* / vendor.trustonic.* /
  vendor.egistec.*) as optional="true" and ensures legacy versions (e.g.
  keymaster@3.0, sensors@1.0) are permitted alongside newer versions.
- Validates the resulting XML strictly before writing with LF line endings.
"""

from __future__ import annotations

import argparse
import copy
import shutil
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

RELAX_PREFIXES = (
    "vendor.lge.hardware.",
    "vendor.trustonic.",
    "vendor.egistec.",
)


def parse_relax_spec(spec_path: Path) -> tuple[dict[str, set[str]], dict[str, ET.Element]]:
    tree = ET.parse(spec_path)
    root = tree.getroot()
    versions_by_hal: dict[str, set[str]] = {}
    elements_by_hal: dict[str, ET.Element] = {}
    for hal in root.findall("hal"):
        name_el = hal.find("name")
        if name_el is None or not (name_el.text and name_el.text.strip()):
            continue
        hal_name = name_el.text.strip()
        vers = {v.text.strip() for v in hal.findall("version") if v.text and v.text.strip()}
        versions_by_hal.setdefault(hal_name, set()).update(vers)
        elements_by_hal[hal_name] = hal
    return versions_by_hal, elements_by_hal


def should_relax(hal_name: str, exact_names: set[str]) -> bool:
    if hal_name in exact_names:
        return True
    return any(hal_name.startswith(prefix) for prefix in RELAX_PREFIXES)


def relax_matrix_file(
    xml_path: Path,
    versions_by_hal: dict[str, set[str]],
    elements_by_hal: dict[str, ET.Element],
    inject_missing: bool,
    dry_run: bool,
) -> tuple[bool, int, int]:
    """Return (modified, relaxed_count, injected_count)."""
    try:
        tree = ET.parse(xml_path)
    except ET.ParseError as exc:
        print(f"[WARN] Skipping malformed XML {xml_path}: {exc}", file=sys.stderr)
        return False, 0, 0

    root = tree.getroot()
    if root.tag != "compatibility-matrix":
        return False, 0, 0

    exact_names = set(versions_by_hal.keys())
    seen_hals: set[str] = set()
    relaxed_count = 0
    injected_count = 0
    modified = False

    for hal in root.findall("hal"):
        name_el = hal.find("name")
        if name_el is None or not (name_el.text and name_el.text.strip()):
            continue
        hal_name = name_el.text.strip()
        seen_hals.add(hal_name)

        if not should_relax(hal_name, exact_names):
            continue

        if hal.get("optional") != "true":
            hal.set("optional", "true")
            relaxed_count += 1
            modified = True

        # Ensure required legacy versions (e.g. keymaster 3.0, sensors 1.0) are allowed
        if hal_name in versions_by_hal:
            existing_vers = {
                v.text.strip() for v in hal.findall("version") if v.text and v.text.strip()
            }
            missing_vers = sorted(versions_by_hal[hal_name] - existing_vers)
            if missing_vers:
                # Insert <version> right after <name>
                insert_idx = 1
                for idx, child in enumerate(list(hal)):
                    if child.tag == "name":
                        insert_idx = idx + 1
                        break
                for ver in missing_vers:
                    ver_el = ET.Element("version")
                    ver_el.text = ver
                    hal.insert(insert_idx, ver_el)
                    insert_idx += 1
                modified = True

    if inject_missing:
        for hal_name, template_el in elements_by_hal.items():
            if hal_name not in seen_hals:
                new_el = copy.deepcopy(template_el)
                new_el.set("optional", "true")
                root.append(new_el)
                injected_count += 1
                modified = True

    if not modified:
        return False, 0, 0

    if hasattr(ET, "indent"):
        ET.indent(tree, space="    ")

    serialized = ET.tostring(root, encoding="unicode", xml_declaration=False)
    output_text = serialized.replace("\r\n", "\n").replace("\r", "\n")
    if not output_text.endswith("\n"):
        output_text += "\n"

    # Validate XML parses back cleanly before touching disk
    ET.fromstring(output_text)

    if dry_run:
        print(
            f"[DRY-RUN] Would update {xml_path} "
            f"(relaxed={relaxed_count}, injected={injected_count})"
        )
        return True, relaxed_count, injected_count

    backup_path = xml_path.with_name(xml_path.name + ".orig")
    if not backup_path.exists():
        shutil.copy2(xml_path, backup_path)

    with xml_path.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write(output_text)

    print(
        f"[OK] Relaxed VINTF matrix: {xml_path} "
        f"(relaxed={relaxed_count}, injected={injected_count}, backup={backup_path.name})"
    )
    return True, relaxed_count, injected_count


def discover_vintf_matrices(sysroot: Path) -> list[Path]:
    candidate_dirs = [
        sysroot / "system" / "etc" / "vintf",
        sysroot / "etc" / "vintf",
        sysroot / "system" / "product" / "etc" / "vintf",
        sysroot / "product" / "etc" / "vintf",
        sysroot / "system" / "system_ext" / "etc" / "vintf",
        sysroot / "system_ext" / "etc" / "vintf",
    ]
    found: list[Path] = []
    seen_real: set[Path] = set()
    for directory in candidate_dirs:
        if not directory.is_dir():
            continue
        for xml_file in sorted(directory.glob("compatibility_matrix*.xml")):
            if xml_file.name.endswith(".orig"):
                continue
            resolved = xml_file.resolve()
            if resolved not in seen_real:
                seen_real.add(resolved)
                found.append(xml_file)
    return found


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Relax VINTF framework compatibility matrices for LG G7 judyln UX10 PoC."
    )
    parser.add_argument("--sysroot", required=True, type=Path, help="Merged system root directory")
    parser.add_argument(
        "--relax-xml",
        required=True,
        type=Path,
        help="Path to compatibility_matrix_relax.xml",
    )
    parser.add_argument(
        "--install-standalone",
        action="store_true",
        help="Also stage compatibility_matrix_judyln_poc.xml into etc/vintf if no matrix exists",
    )
    parser.add_argument("--dry-run", action="store_true", help="Report actions without modifying files")
    args = parser.parse_args()

    if not args.relax_xml.is_file():
        print(f"[ERROR] Relax XML not found: {args.relax_xml}", file=sys.stderr)
        return 1

    versions_by_hal, elements_by_hal = parse_relax_spec(args.relax_xml)
    matrices = discover_vintf_matrices(args.sysroot)

    if not matrices:
        if args.install_standalone:
            target_dir = (
                args.sysroot / "system" / "etc" / "vintf"
                if (args.sysroot / "system").is_dir()
                else args.sysroot / "etc" / "vintf"
            )
            target_file = target_dir / "compatibility_matrix_judyln_poc.xml"
            if args.dry_run:
                print(f"[DRY-RUN] No existing compatibility_matrix*.xml found; would stage {target_file}")
                return 0
            target_dir.mkdir(parents=True, exist_ok=True)
            content = args.relax_xml.read_text(encoding="utf-8").replace("\r\n", "\n")
            ET.fromstring(content)
            with target_file.open("w", encoding="utf-8", newline="\n") as fh:
                fh.write(content)
            print(f"[OK] Staged standalone VINTF relaxation matrix: {target_file}")
            return 0
        print(f"[WARN] No compatibility_matrix*.xml found under {args.sysroot}", file=sys.stderr)
        return 0

    total_modified = 0
    total_relaxed = 0
    total_injected = 0

    # Inject missing optional entries only into the primary compatibility_matrix.xml
    # (or highest numbered framework matrix) to keep device-specific matrices clean.
    primary_candidates = [m for m in matrices if m.name == "compatibility_matrix.xml"]
    primary_target = primary_candidates[0] if primary_candidates else matrices[0]

    for matrix_path in matrices:
        inject = matrix_path == primary_target
        mod, rel, inj = relax_matrix_file(
            matrix_path,
            versions_by_hal,
            elements_by_hal,
            inject_missing=inject,
            dry_run=args.dry_run,
        )
        if mod:
            total_modified += 1
        total_relaxed += rel
        total_injected += inj

    print(
        f"[SUMMARY] VINTF matrices scanned={len(matrices)}, "
        f"modified={total_modified}, hals_relaxed={total_relaxed}, hals_injected={total_injected}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
