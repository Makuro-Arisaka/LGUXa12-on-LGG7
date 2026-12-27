#!/usr/bin/env bash
# ==============================================================================
# scripts/stage4_boot/build_enforcing_boot.sh
# Builds an SELinux enforcing boot image (release-hardened by default) preserving
# androidboot.android_dt_dir, optional kernelsu.preinit=0, kernel_dtb, and
# optional replacement Image.gz kernel. Never overwrites protected rollback archives.
#
# Strict LF line endings.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CONFIG_FILE="$REPO_ROOT/config.env"

if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=../../config.env
    source "$CONFIG_FILE"
fi

TOOLS_ABS="$REPO_ROOT/${TOOLS_DIR:-artifacts/tools}"
if [[ -f "$TOOLS_ABS/env.sh" ]]; then
    # shellcheck disable=SC1090
    source "$TOOLS_ABS/env.sh"
fi
export PATH="$TOOLS_ABS/bin:$PATH"

BUILD_TYPE="release"
WITH_KSU=0
BASE_BOOT=""
KERNEL_IMG=""
OUT_BOOT="$REPO_ROOT/${OUT_DIR:-artifacts/out}/boot_port_enforcing.img"
DEFAULT_PORT_BOOT="$REPO_ROOT/${OUT_BOOT_IMG:-artifacts/out/boot_port.img}"
BOOT_CAP_BYTES="${TARGET_BOOT_MAX_BYTES:-67108864}"
ARCHIVE_PERM="$REPO_ROOT/${OUT_DIR:-artifacts/out}/boot_port_r21_permissive.img"
ARCHIVE_R22="$REPO_ROOT/${OUT_DIR:-artifacts/out}/boot_port_enforcing_r22.img"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --build-type <release|debug>  Build track (default: release; sanitizes ramdisk props/rc/init)
  --with-ksu                    Ensure kernelsu.preinit=0 is present and verified in cmdline
  --base-boot <path>            Input base boot.img (default: artifacts/out/boot_port.img or boot_port_enforcing.img)
  --kernel <path>               Optional replacement kernel (Image.gz or raw Image)
  --output <path>               Output boot image path (default: artifacts/out/boot_port_enforcing.img)
  -h, --help                    Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-type)
            BUILD_TYPE="${2:-}"
            shift 2
            ;;
        --with-ksu)
            WITH_KSU=1
            shift
            ;;
        --base-boot)
            BASE_BOOT="${2:-}"
            shift 2
            ;;
        --kernel)
            KERNEL_IMG="${2:-}"
            shift 2
            ;;
        --output)
            OUT_BOOT="${2:-}"
            shift 2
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

if [[ "$BUILD_TYPE" != "release" && "$BUILD_TYPE" != "debug" ]]; then
    echo "[ERROR] Invalid --build-type '$BUILD_TYPE'. Expected 'release' or 'debug'." >&2
    exit 2
fi

resolve_abs() {
    python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$1"
}

if [[ -z "$BASE_BOOT" ]]; then
    if [[ -f "$DEFAULT_PORT_BOOT" ]]; then
        BASE_BOOT="$DEFAULT_PORT_BOOT"
    elif [[ -f "$OUT_BOOT" ]]; then
        BASE_BOOT="$OUT_BOOT"
    else
        BASE_BOOT="$DEFAULT_PORT_BOOT"
    fi
fi

BASE_BOOT="$(resolve_abs "$BASE_BOOT")"
OUT_BOOT="$(resolve_abs "$OUT_BOOT")"
ARCHIVE_PERM_ABS="$(resolve_abs "$ARCHIVE_PERM")"
ARCHIVE_R22_ABS="$(resolve_abs "$ARCHIVE_R22")"
if [[ -n "$KERNEL_IMG" ]]; then
    KERNEL_IMG="$(resolve_abs "$KERNEL_IMG")"
fi

if [[ "$OUT_BOOT" == "$ARCHIVE_PERM_ABS" || "$OUT_BOOT" == "$ARCHIVE_R22_ABS" ]]; then
    echo "[ERROR] Refusing to overwrite protected rollback archive: $OUT_BOOT" >&2
    exit 2
fi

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

read_cmdline_py() {
    python3 - "$1" <<'PYEOF'
import sys
from pathlib import Path
hdr = Path(sys.argv[1]).read_bytes()[:2048]
cmdline = hdr[64:576].split(b"\x00", 1)[0].decode("ascii", "replace").strip()
extra = hdr[608:1632].split(b"\x00", 1)[0].decode("ascii", "replace").strip()
full = " ".join(p for p in (cmdline, extra) if p)
print(full)
PYEOF
}

MAGISKBOOT="$(find_magiskboot || true)"
if [[ -z "$MAGISKBOOT" ]]; then
    echo "[ERROR] magiskboot not found in $TOOLS_ABS/bin or PATH." >&2
    exit 1
fi

if [[ ! -f "$BASE_BOOT" ]]; then
    echo "[ERROR] Missing base boot image: $BASE_BOOT" >&2
    exit 1
fi

if [[ -n "$KERNEL_IMG" && ! -f "$KERNEL_IMG" ]]; then
    echo "[ERROR] Missing replacement kernel image: $KERNEL_IMG" >&2
    exit 1
fi

BASE_CMDLINE="$(read_cmdline_py "$BASE_BOOT")"
REQUIRE_KSU_PREINIT=0
if [[ "$WITH_KSU" -eq 1 || "$BASE_CMDLINE" == *"kernelsu.preinit=0"* ]]; then
    REQUIRE_KSU_PREINIT=1
fi
echo "[INFO] Build type   : $BUILD_TYPE (with_ksu=$WITH_KSU, preserve_ksu_preinit=$REQUIRE_KSU_PREINIT)"
echo "[INFO] Base boot    : $BASE_BOOT"
echo "[INFO] Base cmdline : $BASE_CMDLINE"

WORK="$(mktemp -d /tmp/ux10_enforcing_boot_XXXXXX)"
cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

cp -f "$BASE_BOOT" "$WORK/boot_in.img"
UNPACK_OUT="$(cd "$WORK" && "$MAGISKBOOT" unpack -h boot_in.img 2>&1)"
echo "$UNPACK_OUT"

ORIG_DTB_SZ="$(stat -c '%s' "$WORK/kernel_dtb" 2>/dev/null || echo 0)"
if [[ "$ORIG_DTB_SZ" -le 0 ]]; then
    echo "[ERROR] Missing or empty kernel_dtb in base boot: ORIG_DTB_SZ=$ORIG_DTB_SZ" >&2
    exit 1
fi

# Optional kernel replacement: decompress gzipped Image.gz so magiskboot repack compresses once
if [[ -n "$KERNEL_IMG" ]]; then
    IS_GZ="$(python3 -c 'import sys; d=open(sys.argv[1],"rb").read(2); print("1" if d==b"\x1f\x8b" else "0")' "$KERNEL_IMG")"
    if [[ "$IS_GZ" == "1" ]]; then
        gzip -dc "$KERNEL_IMG" > "$WORK/kernel"
        echo "[OK] Decompressed gzipped replacement kernel: $KERNEL_IMG -> $WORK/kernel"
    else
        cp -f "$KERNEL_IMG" "$WORK/kernel"
        echo "[OK] Copied raw replacement kernel: $KERNEL_IMG -> $WORK/kernel"
    fi
fi
EXPECTED_KERNEL_SHA="$(sha256sum "$WORK/kernel" | awk '{print $1}')"
echo "[INFO] Expected raw kernel SHA256: $EXPECTED_KERNEL_SHA"

# Edit cmdline: remove androidboot.selinux=permissive; ensure required android_dt_dir (and optional kernelsu.preinit=0)
python3 - "$WORK/header" "$REQUIRE_KSU_PREINIT" <<'PYEOF'
import sys
from pathlib import Path

hdr_path = Path(sys.argv[1])
req_ksu = sys.argv[2] == "1"
dt_tok = "androidboot.android_dt_dir=/proc/device-tree/nonexistent"
ksu_tok = "kernelsu.preinit=0"

lines = hdr_path.read_text(encoding="utf-8").splitlines()
out = []
found_cmdline = False
removed_tok = False
injected = []
for ln in lines:
    if ln.startswith("cmdline="):
        found_cmdline = True
        val = ln[len("cmdline="):].strip()
        toks = [t for t in val.split() if t != "androidboot.selinux=permissive"]
        if len(toks) < len(val.split()):
            removed_tok = True
        if dt_tok not in toks:
            toks = [t for t in toks if not t.startswith("androidboot.android_dt_dir=")]
            toks.append(dt_tok)
            injected.append(dt_tok)
        if req_ksu and ksu_tok not in toks:
            toks = [t for t in toks if not t.startswith("kernelsu.preinit=")]
            toks.append(ksu_tok)
            injected.append(ksu_tok)
        new_val = " ".join(toks)
        if "androidboot.selinux=permissive" in new_val:
            raise SystemExit("[ERROR] androidboot.selinux=permissive still present!")
        out.append(f"cmdline={new_val}")
    else:
        out.append(ln)

if not found_cmdline:
    raise SystemExit("[ERROR] Missing cmdline= line in magiskboot header")

with hdr_path.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write("\n".join(out) + "\n")
print(f"[OK] Header cmdline enforcing verified (removed_permissive={removed_tok}, injected={injected})")
PYEOF

# Sanitize ramdisk in release mode
if [[ "$BUILD_TYPE" == "release" && -f "$WORK/ramdisk.cpio" ]]; then
    mkdir -p "$WORK/rd_stage"
    SRC_PROP=""
    if "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "exists prop.default" >/dev/null 2>&1; then
        SRC_PROP="prop.default"
    elif "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "exists default.prop" >/dev/null 2>&1; then
        SRC_PROP="default.prop"
    fi
    if [[ -z "$SRC_PROP" ]]; then
        echo "[ERROR] Missing prop.default/default.prop in ramdisk.cpio" >&2
        exit 1
    fi

    "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "extract $SRC_PROP $WORK/rd_stage/prop.default"
    python3 - "$WORK/rd_stage/prop.default" <<'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
overrides = {
    "ro.adb.secure": "1",
    "ro.debuggable": "0",
    "ro.secure": "1",
    "persist.service.adb.enable": "0",
    "persist.service.debuggable": "0",
    "persist.sys.usb.config": "mtp",
    "ro.boot.selinux": "enforcing",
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
    "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "add 0644 prop.default $WORK/rd_stage/prop.default"
    echo "[OK] [release] Hardened ramdisk prop.default"

    for stale_entry in \
        "system/etc/init/init.judyln_ux10_poc.rc" \
        "init.judyln_ux10_poc.rc" \
        "system/etc/init/init.judyln_ux10_debug.rc" \
        "system/etc/ux10_adb_keys"; do
        if "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "exists $stale_entry" >/dev/null 2>&1; then
            "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "rm $stale_entry"
            echo "[OK] [release] Removed ramdisk:$stale_entry"
        fi
    done

    FIX_INIT_SYMLINK=0
    if "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "extract init $WORK/rd_stage/init.check" >/dev/null 2>&1; then
        if grep -q "UX10-R8-RAMDISK" "$WORK/rd_stage/init.check" 2>/dev/null; then
            FIX_INIT_SYMLINK=1
            "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "rm busybox" >/dev/null 2>&1 || true
            echo "[OK] [release] Detected trace init wrapper; will restore init -> /system/bin/init and removed trace busybox"
        fi
    fi

    # Rewrite symlink entries in newc cpio directly (magiskboot cpio ln strips leading '/' and zeroes mode)
    python3 - "$WORK/ramdisk.cpio" "$FIX_INIT_SYMLINK" <<'PYEOF'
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

    # Verify first_stage_ramdisk/fstab.judyln remains sanitized
    if "$MAGISKBOOT" cpio "$WORK/ramdisk.cpio" "extract first_stage_ramdisk/fstab.judyln $WORK/rd_stage/fstab.judyln" >/dev/null 2>&1; then
        python3 - "$WORK/rd_stage/fstab.judyln" <<'PYEOF'
import sys
from pathlib import Path

for raw in Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").splitlines():
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    parts = s.split()
    if len(parts) < 5:
        continue
    src, mnt, flags = parts[0], parts[1], parts[4].split(",")
    if mnt in ("/system", "/vendor") and any(f == "avb" or f.startswith("avb=") for f in flags):
        raise SystemExit(f"[ERROR] fstab.judyln still has avb on {mnt}: {raw}")
    if (mnt in ("/mnt/vendor/persist-lg", "/metadata") or src.endswith("/drm") or src.endswith("/persdata")) and "formattable" in flags:
        raise SystemExit(f"[ERROR] fstab.judyln still has formattable on {mnt}: {raw}")
print("[OK] [release] Verified first_stage_ramdisk/fstab.judyln sanitization intact")
PYEOF
    fi
fi

EXPECTED_RAMDISK_SZ="$(stat -c '%s' "$WORK/ramdisk.cpio" 2>/dev/null || echo 0)"
if [[ "$EXPECTED_RAMDISK_SZ" -le 0 ]]; then
    echo "[ERROR] Expected positive RAMDISK_SZ, got $EXPECTED_RAMDISK_SZ" >&2
    exit 1
fi

REPACK_OUT="$(cd "$WORK" && "$MAGISKBOOT" repack boot_in.img boot_out.img 2>&1)"
echo "$REPACK_OUT"

NEW_SZ="$(stat -c '%s' "$WORK/boot_out.img")"
if (( NEW_SZ > BOOT_CAP_BYTES )); then
    echo "[ERROR] Repacked boot_out.img ($NEW_SZ B) exceeds cap ($BOOT_CAP_BYTES B)!" >&2
    exit 1
fi
if (( NEW_SZ < BOOT_CAP_BYTES )); then
    truncate -s "$BOOT_CAP_BYTES" "$WORK/boot_out.img"
    echo "[INFO] Padded boot_out.img from $NEW_SZ B -> $BOOT_CAP_BYTES B"
fi

# Re-unpack output in a clean subdir to strictly verify kernel, DTB, ramdisk, cmdline
mkdir -p "$WORK/verify/r"
cp -f "$WORK/boot_out.img" "$WORK/verify/boot_v.img"
VERIFY_OUT="$(cd "$WORK/verify" && "$MAGISKBOOT" unpack -h boot_v.img 2>&1)"
VER_RAMDISK_SZ="$(stat -c '%s' "$WORK/verify/ramdisk.cpio" 2>/dev/null || echo 0)"
VER_DTB_SZ="$(stat -c '%s' "$WORK/verify/kernel_dtb" 2>/dev/null || echo 0)"
VER_KERNEL_SHA="$(sha256sum "$WORK/verify/kernel" | awk '{print $1}')"

if ! printf '%s\n' "$VERIFY_OUT" | grep -q 'KERNEL_FMT.*\[gzip\]'; then
    echo "[ERROR] Unexpected KERNEL_FMT after repack:" >&2
    echo "$VERIFY_OUT" >&2
    exit 1
fi
if [[ "$EXPECTED_RAMDISK_SZ" != "$VER_RAMDISK_SZ" ]]; then
    echo "[ERROR] RAMDISK_SZ mismatch after repack: expected=$EXPECTED_RAMDISK_SZ got=$VER_RAMDISK_SZ" >&2
    exit 1
fi
if [[ "$ORIG_DTB_SZ" != "$VER_DTB_SZ" ]]; then
    echo "[ERROR] KERNEL_DTB_SZ mismatch after repack: expected=$ORIG_DTB_SZ got=$VER_DTB_SZ" >&2
    exit 1
fi
if [[ "$EXPECTED_KERNEL_SHA" != "$VER_KERNEL_SHA" ]]; then
    echo "[ERROR] Raw kernel SHA256 mismatch after repack: expected=$EXPECTED_KERNEL_SHA got=$VER_KERNEL_SHA" >&2
    exit 1
fi

FINAL_CMDLINE="$(read_cmdline_py "$WORK/boot_out.img")"
if [[ "$FINAL_CMDLINE" == *"androidboot.selinux=permissive"* ]]; then
    echo "[ERROR] Repacked image still contains androidboot.selinux=permissive!" >&2
    exit 1
fi
if [[ "$FINAL_CMDLINE" != *"androidboot.android_dt_dir=/proc/device-tree/nonexistent"* ]]; then
    echo "[ERROR] Repacked image missing required token: androidboot.android_dt_dir=/proc/device-tree/nonexistent" >&2
    exit 1
fi
if [[ "$REQUIRE_KSU_PREINIT" -eq 1 && "$FINAL_CMDLINE" != *"kernelsu.preinit=0"* ]]; then
    echo "[ERROR] Repacked image missing expected token: kernelsu.preinit=0" >&2
    exit 1
fi

if [[ "$BUILD_TYPE" == "release" ]]; then
    (cd "$WORK/verify/r" && cpio -idmu < ../ramdisk.cpio 2>/dev/null || true)
    INIT_TARGET="$(readlink "$WORK/verify/r/init" || echo "NOT_SYMLINK")"
    DEFPROP_TARGET="$(readlink "$WORK/verify/r/default.prop" || echo "NOT_SYMLINK")"
    if [[ "$INIT_TARGET" != "/system/bin/init" ]]; then
        echo "[ERROR] Ramdisk /init symlink invalid: $INIT_TARGET" >&2
        exit 1
    fi
    if [[ "$DEFPROP_TARGET" != "prop.default" ]]; then
        echo "[ERROR] Ramdisk /default.prop symlink invalid: $DEFPROP_TARGET" >&2
        exit 1
    fi
    if [[ -e "$WORK/verify/r/busybox" ]]; then
        echo "[ERROR] Ramdisk still contains trace busybox!" >&2
        exit 1
    fi
    python3 - "$WORK/verify/r" <<'PYEOF'
import os, re, sys
from pathlib import Path

root = Path(sys.argv[1])
prop_re = re.compile(r"^\s*(ro\.adb\.secure\s*=\s*0|ro\.debuggable\s*=\s*1|ro\.secure\s*=\s*0)\s*$")
setprop_re = re.compile(r"^\s*setprop\s+(ro\.adb\.secure\s+0|ro\.debuggable\s+1|ro\.secure\s+0)\b")
token_re = re.compile(r"(ux10_adb_keys|ux10_oobe_autoskip|start\s+ux10_flight_recorder|UX10-R8-RAMDISK)")

hits = []
for dp, _, fns in os.walk(root):
    for fn in fns:
        p = Path(dp) / fn
        if p.is_symlink() or not p.is_file():
            continue
        if not (fn.endswith(".prop") or fn.endswith(".rc") or fn in ("prop.default", "default.prop", "init")):
            continue
        try:
            txt = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for i, ln in enumerate(txt.splitlines(), 1):
            if ln.lstrip().startswith("#"):
                continue
            if prop_re.match(ln) or setprop_re.match(ln) or token_re.search(ln):
                hits.append(f"{p.relative_to(root)}:{i}: {ln}")

if hits:
    raise SystemExit("[ERROR] Residual debug/insecure entries found in release ramdisk:\n" + "\n".join(hits))
print("[OK] [release] Ramdisk scan clean: zero insecure props, setprop overrides, or debug tokens")
PYEOF
fi

mkdir -p "$(dirname "$OUT_BOOT")"
cp -f "$WORK/boot_out.img" "$OUT_BOOT"
OUT_SHA="$(sha256sum "$OUT_BOOT" | awk '{print $1}')"
FINAL_BYTES="$(stat -c '%s' "$OUT_BOOT")"

echo "=============================================================================="
echo "[ENFORCING-BOOT] PASS"
echo "  Build type     : $BUILD_TYPE"
echo "  Base boot      : $BASE_BOOT"
echo "  Enforcing boot : $OUT_BOOT ($FINAL_BYTES B, $OUT_SHA)"
echo "  KERNEL SHA256  : $VER_KERNEL_SHA (matches expected, gzip)"
echo "  RAMDISK_SZ     : $VER_RAMDISK_SZ B (matches sanitized)"
echo "  KERNEL_DTB_SZ  : $VER_DTB_SZ B (matches orig)"
echo "  Final cmdline  : $FINAL_CMDLINE"
echo "=============================================================================="
