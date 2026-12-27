#!/usr/bin/env bash
# ==============================================================================
# scripts/stage4_boot/build_or_patch_boot.sh
# Stage 4: Boot Image Patcher / LineageOS 4.9.337 Kernel Builder + VBMeta Generator
# Target: LG G7 ThinQ (LM-G710VM / judyln, sdm845) -> LG UX 10 PoC (a12 / a11)
#
# Modes:
#   --mode patch        Unpack existing judyln 4.9.337 boot.img via magiskboot,
#                       append androidboot.selinux=permissive (deduplicated),
#                       inject early ADB props + PoC init rc into ramdisk, repack,
#                       enforce <= TARGET_BOOT_MAX_BYTES, and emit vbmeta_disabled.img.
#   --mode build        Clone/update LineageOS sdm845 kernel (lineage-22.2), apply
#                       patches/kernel/judyln_ux10_debug.fragment, verify mandatory
#                       kconfig flags, cross-compile Image.gz-dtb with Clang/arm64,
#                       repack with donor boot header/ramdisk, and emit vbmeta_disabled.img.
#   --mode vbmeta-only  Generate and verify vbmeta_disabled.img (AVB0 flags=3, 4096B).
#
# Strict LF line endings. Dynamically sources config.env.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CONFIG_FILE="$REPO_ROOT/config.env"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "[ERROR] Missing shared config: $CONFIG_FILE" >&2
    exit 1
fi
# shellcheck source=../../config.env
source "$CONFIG_FILE"

# Load Stage 2 tools environment if available
TOOLS_ABS="$REPO_ROOT/${TOOLS_DIR:-artifacts/tools}"
if [[ -f "$TOOLS_ABS/env.sh" ]]; then
    # shellcheck disable=SC1090
    source "$TOOLS_ABS/env.sh"
fi
export PATH="$TOOLS_ABS/bin:$PATH"

MODE="patch"
BOOT_INPUT="$REPO_ROOT/${STOCK_BOOT_INPUT:-artifacts/input/boot_judyln_4.9.337.img}"
BOOT_OUTPUT="$REPO_ROOT/${OUT_BOOT_IMG:-artifacts/out/boot_port.img}"
VBMETA_OUTPUT="$REPO_ROOT/${OUT_VBMETA_IMG:-artifacts/out/vbmeta_disabled.img}"
PROFILE="${DONOR_PROFILE:-a12}"
BUILD_TYPE="release"
SELINUX_MODE=""
SELINUX_EXPLICIT=0
KERNEL_DIR="$REPO_ROOT/${WORK_DIR:-artifacts/work}/kernel_sdm845"
SHALLOW_DEPTH="1"
CLANG_DIR=""
JOBS="$(nproc 2>/dev/null || echo 4)"
ENABLE_SERIAL=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --mode <patch|build|vbmeta-only>  Execution mode (default: patch)
  --build-type <release|debug>      Build track (default: release; debug enables PoC ADB props/rc)
  --selinux <enforcing|permissive>  Target SELinux cmdline/prop mode (default: enforcing for release, permissive for debug)
  --boot <path>                     Input donor/stock boot.img (default: ${STOCK_BOOT_INPUT})
  --output <path>                   Output boot image path (default: ${OUT_BOOT_IMG})
  --vbmeta-out <path>               Output disabled vbmeta path (default: ${OUT_VBMETA_IMG})
  --profile <a12|a11>               Donor Android profile (default: ${DONOR_PROFILE:-a12})
  --serial                          Append androidboot.console=ttyMSM0 for UART triage
  --kernel-dir <path>               Kernel source directory for --mode build
  --shallow-depth <N>               Git clone depth for --mode build (default: 1; 0=full)
  --clang-dir <path>                Optional Clang/LLVM toolchain bin directory
  --jobs <N>                        Parallel make jobs for --mode build (default: auto)
  --dry-run                         Print planned actions without writing images
  -h, --help                        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)
            MODE="${2:-}"
            shift 2
            ;;
        --build-type)
            BUILD_TYPE="${2:-}"
            shift 2
            ;;
        --selinux)
            SELINUX_MODE="${2:-}"
            SELINUX_EXPLICIT=1
            shift 2
            ;;
        --boot)
            BOOT_INPUT="${2:-}"
            shift 2
            ;;
        --output)
            BOOT_OUTPUT="${2:-}"
            shift 2
            ;;
        --vbmeta-out)
            VBMETA_OUTPUT="${2:-}"
            shift 2
            ;;
        --profile)
            PROFILE="${2:-}"
            shift 2
            ;;
        --serial)
            ENABLE_SERIAL=1
            shift
            ;;
        --kernel-dir)
            KERNEL_DIR="${2:-}"
            shift 2
            ;;
        --shallow-depth)
            SHALLOW_DEPTH="${2:-1}"
            shift 2
            ;;
        --clang-dir)
            CLANG_DIR="${2:-}"
            shift 2
            ;;
        --jobs)
            JOBS="${2:-4}"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$MODE" in
    patch|build|vbmeta-only) ;;
    *)
        echo "[ERROR] Invalid --mode '$MODE'. Expected: patch | build | vbmeta-only" >&2
        exit 2
        ;;
esac

if [[ "$BUILD_TYPE" != "release" && "$BUILD_TYPE" != "debug" ]]; then
    echo "[ERROR] Invalid --build-type '$BUILD_TYPE'. Expected: release | debug" >&2
    exit 2
fi

if [[ "$SELINUX_EXPLICIT" -eq 0 ]]; then
    if [[ "$BUILD_TYPE" == "release" ]]; then
        SELINUX_MODE="enforcing"
    else
        SELINUX_MODE="permissive"
    fi
fi

if [[ "$SELINUX_MODE" != "enforcing" && "$SELINUX_MODE" != "permissive" ]]; then
    echo "[ERROR] Invalid --selinux '$SELINUX_MODE'. Expected: enforcing | permissive" >&2
    exit 2
fi

if [[ "$PROFILE" != "a12" && "$PROFILE" != "a11" ]]; then
    echo "[ERROR] Invalid --profile '$PROFILE'. Expected: a12 | a11" >&2
    exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "[ERROR] python3 is required." >&2
    exit 1
fi

# Resolve all user-supplied path options to absolute paths before any subshell `cd`
resolve_abs_path() {
    local raw_path="$1"
    if [[ -z "$raw_path" ]]; then
        echo ""
        return 0
    fi
    python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$raw_path"
}

BOOT_INPUT="$(resolve_abs_path "$BOOT_INPUT")"
BOOT_OUTPUT="$(resolve_abs_path "$BOOT_OUTPUT")"
VBMETA_OUTPUT="$(resolve_abs_path "$VBMETA_OUTPUT")"
KERNEL_DIR="$(resolve_abs_path "$KERNEL_DIR")"
if [[ -n "$CLANG_DIR" ]]; then
    CLANG_DIR="$(resolve_abs_path "$CLANG_DIR")"
fi

BOOT_MAX_BYTES="${TARGET_BOOT_MAX_BYTES:-67108864}"
KERNEL_FRAGMENT="$REPO_ROOT/patches/kernel/judyln_ux10_debug.fragment"
INIT_POC_RC="$REPO_ROOT/patches/init/init.judyln_ux10_poc.rc"
INIT_DEBUG_RC="$REPO_ROOT/patches/init/init.judyln_ux10_debug.rc"

echo "=============================================================================="
echo "[STAGE4-BOOT] Target         : ${TARGET_DEVICE:-judyln} (${TARGET_MODEL:-LM-G710VM})"
echo "[STAGE4-BOOT] Mode           : $MODE"
echo "[STAGE4-BOOT] Build Type     : $BUILD_TYPE"
echo "[STAGE4-BOOT] SELinux Mode   : $SELINUX_MODE"
echo "[STAGE4-BOOT] Profile        : $PROFILE"
echo "[STAGE4-BOOT] Input boot.img : $BOOT_INPUT"
echo "[STAGE4-BOOT] Output boot    : $BOOT_OUTPUT (limit <= ${BOOT_MAX_BYTES} bytes)"
echo "[STAGE4-BOOT] Output vbmeta  : $VBMETA_OUTPUT (AVB0 flags=3)"
echo "[STAGE4-BOOT] Serial console : $( [[ "$ENABLE_SERIAL" -eq 1 ]] && echo 'enabled (ttyMSM0)' || echo 'disabled' )"
echo "[STAGE4-BOOT] Dry run        : $DRY_RUN"
echo "=============================================================================="

# ------------------------------------------------------------------------------
# Helper: Locate magiskboot
# ------------------------------------------------------------------------------
find_magiskboot() {
    if [[ -x "$TOOLS_ABS/bin/magiskboot" ]]; then
        echo "$TOOLS_ABS/bin/magiskboot"
        return 0
    fi
    if command -v magiskboot >/dev/null 2>&1; then
        command -v magiskboot
        return 0
    fi
    return 1
}

# ------------------------------------------------------------------------------
# Helper: Generate & Verify vbmeta_disabled.img (flags=3, 4096 bytes)
# ------------------------------------------------------------------------------
generate_vbmeta_disabled() {
    local out_path="$1"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would generate disabled AVB2 vbmeta image (flags=3, 4096B) -> $out_path"
        return 0
    fi

    mkdir -p "$(dirname "$out_path")"

    local avbtool_bin=""
    if [[ -x "$TOOLS_ABS/bin/avbtool" ]]; then
        avbtool_bin="$TOOLS_ABS/bin/avbtool"
    elif command -v avbtool >/dev/null 2>&1; then
        avbtool_bin="$(command -v avbtool)"
    fi

    if [[ -n "$avbtool_bin" ]]; then
        echo "[INFO] Generating vbmeta via avbtool: $avbtool_bin"
        "$avbtool_bin" make_vbmeta_image \
            --flags 3 \
            --padding_size 4096 \
            --output "$out_path"
    else
        echo "[INFO] avbtool not installed; generating deterministic AOSP AVB0 header (flags=3, 4096B) via Python 3."
        python3 - "$out_path" <<'PYEOF'
import struct
import sys
from pathlib import Path

out_file = Path(sys.argv[1])

# AOSP libavb AvbVBMetaImageHeader (256 bytes, big-endian):
#   0..4    magic ("AVB0")
#   4..8    required_libavb_version_major (1)
#   8..12   required_libavb_version_minor (0)
#   12..20  authentication_data_block_size (0)
#   20..28  auxiliary_data_block_size (0)
#   28..32  algorithm_type (0 = AVB_ALGORITHM_TYPE_NONE)
#   32..112 hash/sig/pubkey/metadata/descriptors offset & size (10 x uint64 = 0)
#   112..120 rollback_index (0)
#   120..124 flags (3 = HASHTREE_DISABLED | VERIFICATION_DISABLED)
#   124..128 rollback_index_location (0)
#   128..176 release_string (48 bytes null-padded)
#   176..256 reserved (80 zero bytes)
HEADER_FMT = ">4sIIQQIQQQQQQQQQQQII48s80x"
assert struct.calcsize(HEADER_FMT) == 256, f"Unexpected header size: {struct.calcsize(HEADER_FMT)}"

release = b"avbtool 1.2.0"
header = struct.pack(
    HEADER_FMT,
    b"AVB0",
    1,  # major
    0,  # minor
    0,  # authentication_data_block_size
    0,  # auxiliary_data_block_size
    0,  # algorithm_type (NONE)
    0, 0,  # hash offset, size
    0, 0,  # signature offset, size
    0, 0,  # public_key offset, size
    0, 0,  # public_key_metadata offset, size
    0, 0,  # descriptors offset, size
    0,  # rollback_index
    3,  # flags: disable-verity (1) | disable-verification (2)
    0,  # rollback_index_location
    release,
)

image = header + b"\x00" * (4096 - len(header))
assert len(image) == 4096
out_file.write_bytes(image)
PYEOF
    fi

    # Strict post-generation verification (matches Stage 5 fastboot pre-flight check)
    python3 - "$out_path" <<'PYEOF'
import hashlib
import struct
import sys
from pathlib import Path

p = Path(sys.argv[1])
data = p.read_bytes()
if len(data) < 256 or (len(data) % 4096) != 0:
    raise SystemExit(f"[ERROR] Invalid vbmeta size: {len(data)} bytes (expected 4096-byte aligned)")
magic = data[0:4]
if magic != b"AVB0":
    raise SystemExit(f"[ERROR] Invalid AVB magic: {magic!r}")
major, minor = struct.unpack(">II", data[4:12])
flags, = struct.unpack(">I", data[120:124])
if flags != 3:
    raise SystemExit(f"[ERROR] Invalid AVB flags at offset 120: {flags} (expected 3)")
sha256 = hashlib.sha256(data).hexdigest()
print(f"[OK] Verified vbmeta: {p} (size={len(data)}B, magic=AVB0, ver={major}.{minor}, flags={flags}, sha256={sha256[:16]}...)")
PYEOF
}

# ------------------------------------------------------------------------------
# Helper: Patch unpacked boot header cmdline + ramdisk early ADB/init rc & repack
# ------------------------------------------------------------------------------
patch_and_repack_boot() {
    local input_boot="$1"
    local output_boot="$2"
    local replacement_kernel="${3:-}"
    local magiskboot_bin="$4"

    if [[ ! -f "$input_boot" ]]; then
        echo "[ERROR] Input boot image not found: $input_boot" >&2
        echo "[HINT] Place a valid judyln 4.9.337 boot.img (e.g., from LineageOS 22.2 judyln or Stage 1 backup) at:" >&2
        echo "       $input_boot" >&2
        exit 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would unpack $input_boot via $magiskboot_bin"
        if [[ -n "$replacement_kernel" ]]; then
            echo "[DRY-RUN] Would replace kernel payload with $replacement_kernel"
        fi
        if [[ "$SELINUX_MODE" == "permissive" ]]; then
            echo "[DRY-RUN] Would append androidboot.selinux=permissive (deduplicated)$( [[ "$ENABLE_SERIAL" -eq 1 ]] && echo ' + androidboot.console=ttyMSM0' ) to boot header cmdline"
        else
            echo "[DRY-RUN] Would strip androidboot.selinux=permissive (enforcing mode)$( [[ "$ENABLE_SERIAL" -eq 1 ]] && echo ' + androidboot.console=ttyMSM0' ) in boot header cmdline"
        fi
        if [[ "$BUILD_TYPE" == "release" ]]; then
            echo "[DRY-RUN] [release] Would enforce secure ramdisk props (ro.adb.secure=1, ro.debuggable=0, ro.secure=1, persist.sys.usb.config=mtp), remove debug rc/adb_keys, and restore /init symlink if trace wrapper found"
        else
            echo "[DRY-RUN] [debug] Would inject early ADB props + init.judyln_ux10_poc.rc/debug.rc into ramdisk.cpio (if present)"
        fi
        echo "[DRY-RUN] Would repack to $output_boot and enforce size <= ${BOOT_MAX_BYTES} bytes"
        return 0
    fi

    local work_tmp
    work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/judyln_boot_XXXXXX")"
    trap 'rm -rf "${work_tmp:-}"' RETURN

    mkdir -p "$(dirname "$output_boot")"

    (
        cd "$work_tmp"
        echo "[INFO] Unpacking donor/stock boot image: $input_boot"
        "$magiskboot_bin" unpack -h "$input_boot"

        if [[ ! -f "$work_tmp/header" ]]; then
            echo "[ERROR] magiskboot unpack -h did not produce header file." >&2
            exit 1
        fi

        if [[ -n "$replacement_kernel" ]]; then
            if [[ ! -f "$replacement_kernel" ]]; then
                echo "[ERROR] Built kernel payload missing: $replacement_kernel" >&2
                exit 1
            fi
            echo "[INFO] Replacing kernel binary with built Image.gz-dtb: $replacement_kernel"
            cp -f "$replacement_kernel" "$work_tmp/kernel"
        fi

        # Check if ramdisk ships first_stage_ramdisk/fstab.judy* so we can bypass stock dtbo DT fstab
        local bypass_dt_fstab=0
        if [[ -f "$work_tmp/ramdisk.cpio" ]]; then
            if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists first_stage_ramdisk/fstab.judyln" >/dev/null 2>&1 \
                || "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists first_stage_ramdisk/fstab.judy" >/dev/null 2>&1; then
                bypass_dt_fstab=1
            fi
        fi

        # Cleanly edit cmdline and (for a12) os_version/os_patch_level in magiskboot header
        python3 - "$work_tmp/header" "$ENABLE_SERIAL" "$bypass_dt_fstab" "$PROFILE" "$SELINUX_MODE" <<'PYEOF'
import sys
from pathlib import Path

header_path = Path(sys.argv[1])
enable_serial = sys.argv[2] == "1"
bypass_dt_fstab = sys.argv[3] == "1"
profile = sys.argv[4]
selinux_mode = sys.argv[5]

lines = header_path.read_text(encoding="utf-8", errors="replace").splitlines()
updated = False
saw_os_ver = False
saw_os_patch = False
out_lines = []

for line in lines:
    if line.startswith("cmdline="):
        raw_cmd = line[len("cmdline="):]
        tokens = [t for t in raw_cmd.split() if t]
        filtered = []
        seen = set()
        for tok in tokens:
            if tok.startswith("androidboot.selinux="):
                continue
            if enable_serial and tok.startswith("androidboot.console="):
                continue
            if bypass_dt_fstab and tok.startswith("androidboot.android_dt_dir="):
                continue
            if tok not in seen:
                filtered.append(tok)
                seen.add(tok)
        if selinux_mode == "permissive":
            filtered.append("androidboot.selinux=permissive")
        if bypass_dt_fstab:
            filtered.append("androidboot.android_dt_dir=/proc/device-tree/nonexistent")
        if enable_serial:
            filtered.append("androidboot.console=ttyMSM0")
        new_cmd = " ".join(filtered)
        out_lines.append(f"cmdline={new_cmd}")
        updated = True
        print(f"[OK] Updated boot cmdline: {new_cmd}")
    elif profile == "a12" and line.startswith("os_version="):
        out_lines.append("os_version=12.0.0")
        saw_os_ver = True
        print("[OK] Set boot header os_version=12.0.0 (match donor a12 for Keymaster 3.0)")
    elif profile == "a12" and line.startswith("os_patch_level="):
        out_lines.append("os_patch_level=2023-05")
        saw_os_patch = True
        print("[OK] Set boot header os_patch_level=2023-05 (match donor a12 for Keymaster 3.0)")
    else:
        out_lines.append(line)

if not updated:
    extra_toks = []
    if selinux_mode == "permissive":
        extra_toks.append("androidboot.selinux=permissive")
    if bypass_dt_fstab:
        extra_toks.append("androidboot.android_dt_dir=/proc/device-tree/nonexistent")
    if enable_serial:
        extra_toks.append("androidboot.console=ttyMSM0")
    extra = " ".join(extra_toks)
    out_lines.append(f"cmdline={extra}")
    print(f"[OK] Added boot cmdline: {extra}")

if profile == "a12":
    if not saw_os_ver:
        out_lines.append("os_version=12.0.0")
        print("[OK] Added boot header os_version=12.0.0")
    if not saw_os_patch:
        out_lines.append("os_patch_level=2023-05")
        print("[OK] Added boot header os_patch_level=2023-05")

with header_path.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write("\n".join(out_lines) + "\n")
PYEOF

        # Patch ramdisk.cpio if present (release-sanitize or debug-inject)
        if [[ -f "$work_tmp/ramdisk.cpio" ]]; then
            echo "[INFO] Inspecting ramdisk.cpio (build_type=$BUILD_TYPE, selinux=$SELINUX_MODE)..."
            local ramdisk_dir="$work_tmp/ramdisk_stage"
            mkdir -p "$ramdisk_dir"

            if [[ "$BUILD_TYPE" == "release" ]]; then
                local local_prop="$ramdisk_dir/prop.default"
                local src_prop=""
                if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists prop.default" >/dev/null 2>&1; then
                    src_prop="prop.default"
                elif "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists default.prop" >/dev/null 2>&1; then
                    src_prop="default.prop"
                fi
                if [[ -n "$src_prop" ]]; then
                    "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "extract $src_prop $local_prop"
                else
                    : > "$local_prop"
                fi
                python3 - "$local_prop" "$SELINUX_MODE" <<'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
selinux_mode = sys.argv[2]
overrides = {
    "ro.adb.secure": "1",
    "ro.debuggable": "0",
    "ro.secure": "1",
    "persist.sys.usb.config": "mtp",
    "persist.service.adb.enable": "0",
    "persist.service.debuggable": "0",
    "ro.boot.selinux": selinux_mode,
}
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
seen = set()
for line in lines:
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        k = stripped.split("=", 1)[0].strip()
        if k in overrides:
            if k not in seen:
                out.append(f"{k}={overrides[k]}")
                seen.add(k)
            continue
    out.append(line)
for k, v in overrides.items():
    if k not in seen:
        out.append(f"{k}={v}")
with p.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write("\n".join(out) + "\n")
PYEOF
                "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 prop.default $local_prop"
                echo "[OK] [release] Hardened ramdisk prop.default"

                for stale_entry in \
                    "system/etc/init/init.judyln_ux10_poc.rc" \
                    "init.judyln_ux10_poc.rc" \
                    "system/etc/init/init.judyln_ux10_debug.rc" \
                    "system/etc/ux10_adb_keys"; do
                    if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists $stale_entry" >/dev/null 2>&1; then
                        "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "rm $stale_entry"
                        echo "[OK] [release] Removed ramdisk:$stale_entry"
                    fi
                done

                local fix_init_symlink=0
                local extracted_init="$ramdisk_dir/init.check"
                if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "extract init $extracted_init" >/dev/null 2>&1; then
                    if grep -q "UX10-R8-RAMDISK" "$extracted_init" 2>/dev/null; then
                        fix_init_symlink=1
                        "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "rm busybox" >/dev/null 2>&1 || true
                        echo "[OK] [release] Detected trace init wrapper; will restore init -> /system/bin/init and removed trace busybox"
                    fi
                fi

                python3 - "$work_tmp/ramdisk.cpio" "$fix_init_symlink" <<'PYEOF'
import sys
from pathlib import Path

cpio_path = Path(sys.argv[1])
fix_init = sys.argv[2] == "1"
data = cpio_path.read_bytes()

def align4(n: int) -> int:
    return (n + 3) & ~3

def make_newc_entry(name: str, body: bytes, mode: int, ino: int, mtime: int = 0) -> bytes:
    name_b = name.encode("utf-8") + b"\x00"
    hdr = (
        f"070701"
        f"{ino:08X}{mode:08X}{0:08X}{0:08X}"
        f"{1:08X}{mtime:08X}{len(body):08X}"
        f"{0:08X}{0:08X}{0:08X}{0:08X}"
        f"{len(name_b):08X}{0:08X}"
    ).encode("ascii")
    out = bytearray(hdr + name_b)
    if len(out) % 4:
        out += b"\x00" * (4 - (len(out) % 4))
    out += body
    if len(out) % 4:
        out += b"\x00" * (4 - (len(out) % 4))
    return bytes(out)

pos = 0
entries = []
max_ino = 100
while pos + 110 <= len(data):
    magic = data[pos:pos + 6]
    if magic not in (b"070701", b"070702"):
        raise SystemExit(f"[ERROR] Unexpected cpio magic at {pos}: {magic!r}")
    fields = [int(data[pos + 6 + i * 8:pos + 6 + (i + 1) * 8], 16) for i in range(13)]
    ino, mode, _, _, _, mtime, filesize, _, _, _, _, namesize, _ = fields
    max_ino = max(max_ino, ino)
    name_start = pos + 110
    name_end = name_start + namesize
    name = data[name_start:name_end - 1].decode("utf-8", "surrogateescape")
    data_start = align4(name_end)
    data_end = data_start + filesize
    next_pos = align4(data_end)
    if name == "TRAILER!!!":
        break
    if name == "default.prop":
        pos = next_pos
        continue
    if fix_init and name == "init":
        pos = next_pos
        continue
    entries.append(data[pos:next_pos])
    pos = next_pos

out = bytearray()
for e in entries:
    out += e
max_ino += 1
out += make_newc_entry("default.prop", b"prop.default", 0o120600, max_ino)
if fix_init:
    max_ino += 1
    out += make_newc_entry("init", b"/system/bin/init", 0o120750, max_ino)
out += make_newc_entry("TRAILER!!!", b"", 0, 0)
cpio_path.write_bytes(bytes(out))
print(f"[OK] [release] Wrote exact newc cpio symlinks (default.prop -> prop.default, fix_init={fix_init})")
PYEOF
            else
                local prop_injected=0
                for candidate in "prop.default" "default.prop" "system/etc/prop.default"; do
                    local local_prop="$ramdisk_dir/$(basename "$candidate")"
                    if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists $candidate" >/dev/null 2>&1; then
                        "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "extract $candidate $local_prop"
                        python3 - "$local_prop" "$SELINUX_MODE" <<'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
selinux_mode = sys.argv[2]
overrides = {
    "ro.adb.secure": "0",
    "ro.debuggable": "1",
    "ro.secure": "0",
    "persist.sys.usb.config": "mtp,adb",
    "persist.service.adb.enable": "1",
    "ro.boot.selinux": selinux_mode,
}
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
seen = set()
for line in lines:
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        k = stripped.split("=", 1)[0].strip()
        if k in overrides:
            if k not in seen:
                out.append(f"{k}={overrides[k]}")
                seen.add(k)
            continue
    out.append(line)
for k, v in overrides.items():
    if k not in seen:
        out.append(f"{k}={v}")
with p.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write("\n".join(out) + "\n")
PYEOF
                        "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 $candidate $local_prop"
                        echo "[OK] [debug] Injected early ADB props into ramdisk:$candidate"
                        prop_injected=1
                    fi
                done

                if [[ "$prop_injected" -eq 0 ]]; then
                    local new_prop="$ramdisk_dir/prop.default"
                    cat > "$new_prop" <<EOF
# Injected by stage4_boot/build_or_patch_boot.sh for LG G7 judyln UX10 debug
ro.adb.secure=0
ro.debuggable=1
ro.secure=0
persist.sys.usb.config=mtp,adb
persist.service.adb.enable=1
ro.boot.selinux=${SELINUX_MODE}
EOF
                    "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 prop.default $new_prop"
                    echo "[OK] [debug] Created ramdisk:prop.default with early ADB triage props"
                fi

                # Stage init.judyln_ux10_poc.rc & debug rc in ramdisk if init layout present
                if [[ -f "$INIT_POC_RC" ]]; then
                    if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists init.rc" >/dev/null 2>&1 \
                        || "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists system/etc/init" >/dev/null 2>&1; then
                        if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists system/etc/init" >/dev/null 2>&1; then
                            "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 system/etc/init/init.judyln_ux10_poc.rc $INIT_POC_RC"
                            echo "[OK] [debug] Added init.judyln_ux10_poc.rc to ramdisk:system/etc/init/"
                            if [[ -f "$INIT_DEBUG_RC" ]]; then
                                "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 system/etc/init/init.judyln_ux10_debug.rc $INIT_DEBUG_RC"
                                echo "[OK] [debug] Added init.judyln_ux10_debug.rc to ramdisk:system/etc/init/"
                            fi
                        else
                            "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 init.judyln_ux10_poc.rc $INIT_POC_RC"
                            echo "[OK] [debug] Added init.judyln_ux10_poc.rc to ramdisk root"
                        fi
                    else
                        echo "[INFO] Ramdisk appears minimal/SAR-only; init scripts are primary-staged in /system/etc/init/ via Stage 3."
                    fi
                fi
            fi

            # Sanitize first-stage fstab inside ramdisk: strip ,avb on /system & /vendor
            # and strip ,formattable on shared non-A/B drm/persdata partitions.
            for fstab_entry in "first_stage_ramdisk/fstab.judyln" "first_stage_ramdisk/fstab.judy" "system/etc/recovery.fstab"; do
                if "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "exists $fstab_entry" >/dev/null 2>&1; then
                    local local_fstab="$ramdisk_dir/$(echo "$fstab_entry" | tr '/' '_')"
                    "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "extract $fstab_entry $local_fstab"
                    python3 - "$local_fstab" "$fstab_entry" <<'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
entry = sys.argv[2]
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
changed = 0
for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        out.append(line)
        continue
    parts = stripped.split()
    if len(parts) < 5:
        out.append(line)
        continue
    src, mnt, fstype, mnt_flags, fsmgr = parts[0], parts[1], parts[2], parts[3], parts[4]
    flags = [f for f in fsmgr.split(",") if f]
    orig_flags = list(flags)
    if mnt in ("/system", "/vendor"):
        flags = [f for f in flags if not (f == "avb" or f.startswith("avb="))]
    if mnt in ("/mnt/vendor/persist-lg", "/metadata") or src.endswith("/drm") or src.endswith("/persdata"):
        flags = [f for f in flags if f != "formattable"]
    if flags != orig_flags:
        changed += 1
        new_fsmgr = ",".join(flags) if flags else "defaults"
        out.append(f"{src}\t{mnt}\t{fstype}\t{mnt_flags}\t{new_fsmgr}")
    else:
        out.append(line)

if changed > 0:
    with p.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(out) + "\n")
    print(f"[OK] Sanitized {changed} line(s) in ramdisk:{entry}")
else:
    print(f"[INFO] No fstab changes needed in ramdisk:{entry}")
PYEOF
                    "$magiskboot_bin" cpio "$work_tmp/ramdisk.cpio" "add 0644 $fstab_entry $local_fstab"
                fi
            done
        else
            echo "[INFO] No ramdisk.cpio found in boot.img (pure SAR boot image); early ADB & init.rc rely on /system patches."
        fi

        echo "[INFO] Repacking boot image..."
        "$magiskboot_bin" repack "$input_boot" "$work_tmp/new-boot.img"

        local out_size
        out_size="$(stat -c%s "$work_tmp/new-boot.img")"
        if [[ "$out_size" -gt "$BOOT_MAX_BYTES" ]]; then
            echo "[ERROR] Repacked boot image (${out_size} bytes) exceeds TARGET_BOOT_MAX_BYTES (${BOOT_MAX_BYTES} bytes)!" >&2
            echo "[ERROR] Refusing to write oversized boot image to $output_boot." >&2
            exit 1
        fi

        cp -f "$work_tmp/new-boot.img" "$output_boot"
        local sha256_boot
        sha256_boot="$(sha256sum "$output_boot" | awk '{print $1}')"
        echo "[OK] Boot image ready: $output_boot (${out_size} / ${BOOT_MAX_BYTES} bytes, sha256=${sha256_boot:0:16}...)"
    )
}

# ------------------------------------------------------------------------------
# Helper: Clone/update LineageOS sdm845 kernel, apply fragment, verify & compile
# ------------------------------------------------------------------------------
build_kernel_image() {
    local ksrc="$KERNEL_DIR"
    local kout="$ksrc/out"
    local repo_url="${KERNEL_REPO_URL:-https://github.com/LineageOS/android_kernel_lge_sdm845.git}"
    local branch="${KERNEL_BRANCH:-lineage-22.2}"
    local defconfig="${KERNEL_DEFCONFIG:-lineageos_judyln_defconfig}"

    if [[ ! -f "$KERNEL_FRAGMENT" ]]; then
        echo "[ERROR] Kernel config fragment missing: $KERNEL_FRAGMENT" >&2
        exit 1
    fi

    if [[ -n "$CLANG_DIR" ]]; then
        export PATH="$CLANG_DIR:$PATH"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would clone/update $repo_url (branch=$branch, depth=$SHALLOW_DEPTH) -> $ksrc"
        echo "[DRY-RUN] Would configure $defconfig + merge $KERNEL_FRAGMENT"
        echo "[DRY-RUN] Would verify CONFIG_SECURITY_SELINUX_DEVELOP=y, BPF, cgroup, pstore, ext4/f2fs encryption"
        echo "[DRY-RUN] Would compile Image.gz-dtb with ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- (-j$JOBS)"
        return 0
    fi

    for tool in git make clang; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "[ERROR] Missing build prerequisite: $tool" >&2
            echo "[HINT] Install in WSL2 Ubuntu: sudo apt-get install -y git make bc bison flex libssl-dev clang lld llvm gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi" >&2
            exit 1
        fi
    done

    if ! command -v aarch64-linux-gnu-as >/dev/null 2>&1 && ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
        echo "[ERROR] Missing aarch64 cross-toolchain (aarch64-linux-gnu-*)." >&2
        echo "[HINT] Install: sudo apt-get install -y gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi" >&2
        exit 1
    fi

    mkdir -p "$(dirname "$ksrc")"
    if [[ -d "$ksrc/.git" ]]; then
        echo "[INFO] Updating existing kernel checkout in $ksrc (branch $branch)..."
        git -C "$ksrc" fetch --depth "${SHALLOW_DEPTH:-1}" origin "$branch" || git -C "$ksrc" fetch origin "$branch"
        git -C "$ksrc" checkout -B "$branch" "origin/$branch"
    else
        echo "[INFO] Cloning $repo_url (branch $branch) -> $ksrc..."
        local clone_args=(clone --branch "$branch" --single-branch)
        if [[ "$SHALLOW_DEPTH" != "0" ]]; then
            clone_args+=(--depth "$SHALLOW_DEPTH")
        fi
        git "${clone_args[@]}" "$repo_url" "$ksrc"
    fi

    mkdir -p "$kout"
    local common_make=(
        O="$kout"
        ARCH=arm64
        CC=clang
        CLANG_TRIPLE=aarch64-linux-gnu-
        CROSS_COMPILE=aarch64-linux-gnu-
        CROSS_COMPILE_ARM32=arm-linux-gnueabi-
    )

    echo "[INFO] Generating base defconfig: $defconfig"
    make -C "$ksrc" "${common_make[@]}" "$defconfig"

    echo "[INFO] Merging PoC debug fragment: $KERNEL_FRAGMENT"
    (
        cd "$ksrc"
        ARCH=arm64 scripts/kconfig/merge_config.sh -m -O "$kout" "$kout/.config" "$KERNEL_FRAGMENT"
    )
    make -C "$ksrc" "${common_make[@]}" olddefconfig

    # Verify required kernel config flags before burning CPU on full build
    echo "[INFO] Verifying mandatory kconfig flags in $kout/.config..."
    local required_flags=(
        "CONFIG_SECURITY_SELINUX=y"
        "CONFIG_SECURITY_SELINUX_DEVELOP=y"
        "CONFIG_SECURITY_SELINUX_BOOTPARAM=y"
        "CONFIG_PSTORE=y"
        "CONFIG_PSTORE_CONSOLE=y"
        "CONFIG_PSTORE_RAM=y"
        "CONFIG_PSTORE_PMSG=y"
        "CONFIG_PSI=y"
        "CONFIG_CGROUP_FREEZER=y"
        "CONFIG_CGROUP_PIDS=y"
        "CONFIG_CGROUP_BPF=y"
        "CONFIG_BPF_SYSCALL=y"
        "CONFIG_BPF_JIT=y"
        "CONFIG_ANDROID_BINDER_IPC=y"
        "CONFIG_EXT4_FS_SECURITY=y"
        "CONFIG_EXT4_FS_ENCRYPTION=y"
        "CONFIG_F2FS_FS_ENCRYPTION=y"
        "CONFIG_OVERLAY_FS=y"
    )
    local missing=0
    for flag in "${required_flags[@]}"; do
        if ! grep -qx "$flag" "$kout/.config"; then
            echo "[ERROR] Required kernel config flag missing after merge_config: $flag" >&2
            missing=1
        fi
    done
    if grep -qx "CONFIG_BPF_JIT_ALWAYS_ON=y" "$kout/.config"; then
        echo "[WARN] CONFIG_BPF_JIT_ALWAYS_ON=y is enabled; recommended disabled on Linux 4.9 bring-up." >&2
    fi
    if [[ "$missing" -ne 0 ]]; then
        echo "[ERROR] Kernel .config verification failed. Check $kout/.config against $KERNEL_FRAGMENT." >&2
        exit 1
    fi
    echo "[OK] All mandatory kernel flags verified in $kout/.config."

    echo "[INFO] Building Image.gz-dtb with -j$JOBS..."
    make -C "$ksrc" -j"$JOBS" "${common_make[@]}" Image.gz-dtb

    local built_image="$kout/arch/arm64/boot/Image.gz-dtb"
    if [[ ! -f "$built_image" ]]; then
        echo "[ERROR] Build completed without producing $built_image" >&2
        exit 1
    fi
    echo "[OK] Built kernel payload: $built_image ($(stat -c%s "$built_image") bytes)"
}

# ------------------------------------------------------------------------------
# Main Dispatch
# ------------------------------------------------------------------------------
case "$MODE" in
    vbmeta-only)
        generate_vbmeta_disabled "$VBMETA_OUTPUT"
        ;;
    patch)
        MAGISKBOOT_BIN=""
        if [[ "$DRY_RUN" -eq 1 ]]; then
            MAGISKBOOT_BIN="$(find_magiskboot || echo "$TOOLS_ABS/bin/magiskboot")"
        else
            if ! MAGISKBOOT_BIN="$(find_magiskboot)"; then
                echo "[ERROR] magiskboot not found in $TOOLS_ABS/bin or PATH." >&2
                echo "[HINT] Run scripts/stage2_unpack/setup_wsl_tools.sh first." >&2
                exit 1
            fi
        fi
        patch_and_repack_boot "$BOOT_INPUT" "$BOOT_OUTPUT" "" "$MAGISKBOOT_BIN"
        generate_vbmeta_disabled "$VBMETA_OUTPUT"
        ;;
    build)
        MAGISKBOOT_BIN=""
        if [[ "$DRY_RUN" -eq 1 ]]; then
            MAGISKBOOT_BIN="$(find_magiskboot || echo "$TOOLS_ABS/bin/magiskboot")"
        else
            if ! MAGISKBOOT_BIN="$(find_magiskboot)"; then
                echo "[ERROR] magiskboot not found in $TOOLS_ABS/bin or PATH (needed to repack built Image.gz-dtb)." >&2
                echo "[HINT] Run scripts/stage2_unpack/setup_wsl_tools.sh first." >&2
                exit 1
            fi
        fi
        build_kernel_image
        patch_and_repack_boot "$BOOT_INPUT" "$BOOT_OUTPUT" "$KERNEL_DIR/out/arch/arm64/boot/Image.gz-dtb" "$MAGISKBOOT_BIN"
        generate_vbmeta_disabled "$VBMETA_OUTPUT"
        ;;
esac

echo "[STAGE4-BOOT] Completed mode='$MODE' successfully."
