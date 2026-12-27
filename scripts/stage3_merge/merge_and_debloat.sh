#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CONFIG_FILE="${REPO_ROOT}/config.env"

if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "[ERROR] Missing config.env at ${CONFIG_FILE}" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "${CONFIG_FILE}"

resolve_path() {
    local p="$1"
    if [[ "${p}" = /* ]]; then
        printf '%s\n' "${p}"
    else
        printf '%s/%s\n' "${REPO_ROOT}" "${p}"
    fi
}

ABS_TOOLS_DIR="$(resolve_path "${TOOLS_DIR:-artifacts/tools}")"
if [[ -f "${ABS_TOOLS_DIR}/env.sh" ]]; then
    # shellcheck source=/dev/null
    source "${ABS_TOOLS_DIR}/env.sh"
fi

PROFILE="${DONOR_PROFILE:-a12}"
SYSTEM_IMG=""
PRODUCT_IMG=""
SYSTEM_EXT_IMG=""
VENDOR_IMG=""
OUTPUT_IMG="$(resolve_path "${OUT_SYSTEM_IMG:-artifacts/out/system_port.img}")"
BLACKLIST_FILE="${SCRIPT_DIR}/debloat_blacklist.txt"
WHITELIST_FILE="${SCRIPT_DIR}/debloat_whitelist.txt"
WORK_OVERRIDE=""
APPLY_PATCHES=1
BUILD_TYPE="release"
SELINUX_MODE=""
SELINUX_EXPLICIT=0
ALLOW_OVER_BUDGET=0
KEEP_WORK=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Merges donor 'product' partition into 'system/product' preserving permissions, ownership,
symlinks, and SELinux security.selinux xattrs; repairs /product SAR symlink and
ro.vendor.lge.capp_cupss.rootdir; applies configurable debloat lists; invokes
patches/apply_patches.sh if present; packs and verifies a clean ext4 image; and
hard-enforces TARGET_SYSTEM_MAX_BYTES / TARGET_SYSTEM_BUDGET_BYTES from config.env.

Options:
  --profile a12|a11         Donor profile (default from config.env: ${DONOR_PROFILE:-a12})
  --system-img <path>       Donor system image (default: ${UNPACK_DIR}/<profile>/images/system.img)
  --product-img <path>      Donor product image (default: ${UNPACK_DIR}/<profile>/images/product.img)
  --system-ext-img <path>   Optional donor system_ext image to merge into system/system_ext
  --vendor-img <path>       Optional stock G7 Android 10 vendor image (forwarded to apply_patches.sh)
  --output <path>           Output ext4 image (default from config.env: ${OUT_SYSTEM_IMG})
  --blacklist <path>        Override debloat blacklist file
  --whitelist <path>        Override debloat whitelist file
  --work-dir <path>         Override staging work directory
  --apply-patches                 Invoke patches/apply_patches.sh if present (default)
  --no-patches                    Skip invoking patches/apply_patches.sh
  --build-type release|debug      Build track forwarded to apply_patches.sh (default: release)
  --selinux permissive|enforcing  SELinux mode forwarded to apply_patches.sh (default: enforcing for release, permissive for debug)
  --allow-over-budget       Warn instead of failing if >= TARGET_SYSTEM_BUDGET_BYTES (still MUST be < TARGET_SYSTEM_MAX_BYTES)
  --keep-work               Keep extracted staging directory after completion
  --dry-run                 Validate inputs and print planned operations without modifying/packing
  -h, --help                Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            PROFILE="$2"
            shift 2
            ;;
        --system-img)
            SYSTEM_IMG="$2"
            shift 2
            ;;
        --product-img)
            PRODUCT_IMG="$2"
            shift 2
            ;;
        --system-ext-img)
            SYSTEM_EXT_IMG="$2"
            shift 2
            ;;
        --vendor-img)
            VENDOR_IMG="$2"
            shift 2
            ;;
        --output)
            OUTPUT_IMG="$2"
            shift 2
            ;;
        --blacklist)
            BLACKLIST_FILE="$2"
            shift 2
            ;;
        --whitelist)
            WHITELIST_FILE="$2"
            shift 2
            ;;
        --work-dir)
            WORK_OVERRIDE="$2"
            shift 2
            ;;
        --apply-patches)
            APPLY_PATCHES=1
            shift
            ;;
        --no-patches)
            APPLY_PATCHES=0
            shift
            ;;
        --build-type)
            BUILD_TYPE="$2"
            shift 2
            ;;
        --selinux)
            SELINUX_MODE="$2"
            SELINUX_EXPLICIT=1
            shift 2
            ;;
        --allow-over-budget)
            ALLOW_OVER_BUDGET=1
            shift
            ;;
        --keep-work)
            KEEP_WORK=1
            shift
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
            exit 1
            ;;
    esac
done

if [[ "${PROFILE}" != "a12" && "${PROFILE}" != "a11" ]]; then
    echo "[ERROR] Invalid --profile '${PROFILE}'. Expected 'a12' or 'a11'." >&2
    exit 1
fi
if [[ "${BUILD_TYPE}" != "release" && "${BUILD_TYPE}" != "debug" ]]; then
    echo "[ERROR] Invalid --build-type '${BUILD_TYPE}'. Expected 'release' or 'debug'." >&2
    exit 1
fi
if [[ "${SELINUX_EXPLICIT}" -eq 0 ]]; then
    if [[ "${BUILD_TYPE}" == "release" ]]; then
        SELINUX_MODE="enforcing"
    else
        SELINUX_MODE="permissive"
    fi
fi
if [[ "${SELINUX_MODE}" != "permissive" && "${SELINUX_MODE}" != "enforcing" ]]; then
    echo "[ERROR] Invalid --selinux '${SELINUX_MODE}'. Expected 'permissive' or 'enforcing'." >&2
    exit 1
fi

ABS_UNPACK_DIR="$(resolve_path "${UNPACK_DIR:-artifacts/unpack}")/${PROFILE}/images"
ABS_WORK_BASE="$(resolve_path "${WORK_DIR:-artifacts/work}")"
ABS_AUDIT_DIR="$(resolve_path "${AUDIT_DIR:-artifacts/audit}")"
OUTPUT_IMG="$(resolve_path "${OUTPUT_IMG}")"
BLACKLIST_FILE="$(resolve_path "${BLACKLIST_FILE}")"
WHITELIST_FILE="$(resolve_path "${WHITELIST_FILE}")"
PATCH_APPLIER="${REPO_ROOT}/patches/apply_patches.sh"

if [[ -z "${SYSTEM_IMG}" ]]; then
    SYSTEM_IMG="${ABS_UNPACK_DIR}/system.img"
else
    SYSTEM_IMG="$(resolve_path "${SYSTEM_IMG}")"
fi

if [[ -z "${PRODUCT_IMG}" ]]; then
    PRODUCT_IMG="${ABS_UNPACK_DIR}/product.img"
else
    PRODUCT_IMG="$(resolve_path "${PRODUCT_IMG}")"
fi

if [[ -n "${SYSTEM_EXT_IMG}" ]]; then
    SYSTEM_EXT_IMG="$(resolve_path "${SYSTEM_EXT_IMG}")"
fi

if [[ -n "${VENDOR_IMG}" ]]; then
    VENDOR_IMG="$(resolve_path "${VENDOR_IMG}")"
fi

if [[ -n "${WORK_OVERRIDE}" ]]; then
    ABS_WORK_DIR="$(resolve_path "${WORK_OVERRIDE}")"
else
    ABS_WORK_DIR="${ABS_WORK_BASE}/merge_${PROFILE}"
fi

refuse_block_device() {
    local p="$1"
    local label="$2"
    if [[ "${p}" == /dev/* || -b "${p}" ]]; then
        echo "[ERROR] Safety guard: refusing ${label} pointing to block device '${p}'" >&2
        exit 1
    fi
}

refuse_block_device "${OUTPUT_IMG}" "--output"
refuse_block_device "${ABS_WORK_DIR}" "--work-dir"
refuse_block_device "${SYSTEM_IMG}" "--system-img"
refuse_block_device "${PRODUCT_IMG}" "--product-img"
if [[ -n "${VENDOR_IMG}" ]]; then
    refuse_block_device "${VENDOR_IMG}" "--vendor-img"
fi

log() {
    printf '[merge_and_debloat][%s] %s\n' "${PROFILE}" "$*"
}

warn() {
    printf '[merge_and_debloat][%s][WARN] %s\n' "${PROFILE}" "$*" >&2
}

SUDO=""
if [[ "$(id -u)" -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    else
        warn "Not running as root and sudo unavailable; loop mounts and xattr preservation may fail."
    fi
fi

# Validate config lists exist
if [[ ! -f "${BLACKLIST_FILE}" ]]; then
    echo "[ERROR] Blacklist file not found: ${BLACKLIST_FILE}" >&2
    exit 1
fi
if [[ ! -f "${WHITELIST_FILE}" ]]; then
    echo "[ERROR] Whitelist file not found: ${WHITELIST_FILE}" >&2
    exit 1
fi

detect_fs_type() {
    local img="$1"
    python3 - "${img}" <<'PY'
import sys
with open(sys.argv[1], "rb") as f:
    f.seek(0)
    if f.read(4) == b"\x3a\xff\x26\xed":
        print("sparse"); sys.exit(0)
    f.seek(0x400)
    h400 = f.read(4)
    if h400 == b"\xe2\xe1\xf5\xe0":
        print("erofs"); sys.exit(0)
    if h400 == b"\x10\x20\xf5\xf2":
        print("f2fs"); sys.exit(0)
    f.seek(0x438)
    if f.read(2) == b"\x53\xef":
        print("ext4"); sys.exit(0)
print("unknown")
PY
}

MNT_SYS="${ABS_WORK_DIR}/mnt_system"
MNT_PROD="${ABS_WORK_DIR}/mnt_product"
MNT_EXT="${ABS_WORK_DIR}/mnt_system_ext"
MNT_OUT="${ABS_WORK_DIR}/mnt_out"
MERGED_ROOT="${ABS_WORK_DIR}/merged_root"
TMP_OUT_IMG="${ABS_WORK_DIR}/system_port.tmp.img"
DEBLOAT_JSON="${ABS_WORK_DIR}/debloat_log.json"

cleanup() {
    local m
    for m in "${MNT_OUT}" "${MNT_EXT}" "${MNT_PROD}" "${MNT_SYS}"; do
        if [[ -d "${m}" ]] && mountpoint -q "${m}" 2>/dev/null; then
            ${SUDO} umount "${m}" || ${SUDO} umount -l "${m}" || true
        fi
    done
    # Remove any leftover files from fsck.erofs --extract fallback (only when safely unmounted)
    for m in "${MNT_EXT}" "${MNT_PROD}" "${MNT_SYS}"; do
        if [[ -d "${m}" ]] && ! mountpoint -q "${m}" 2>/dev/null; then
            ${SUDO} rm -rf "${m}"
        fi
    done
}
trap cleanup EXIT

if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "DRY-RUN summary:"
    printf '  Config:             %s\n' "${CONFIG_FILE}"
    printf '  Profile:            %s\n' "${PROFILE}"
    printf '  System image:       %s (exists=%s)\n' "${SYSTEM_IMG}" "$([[ -f "${SYSTEM_IMG}" ]] && echo yes || echo no)"
    printf '  Product image:      %s (exists=%s)\n' "${PRODUCT_IMG}" "$([[ -f "${PRODUCT_IMG}" ]] && echo yes || echo no)"
    printf '  System_ext image:   %s\n' "${SYSTEM_EXT_IMG:-<none>}"
    printf '  Vendor ref image:   %s\n' "${VENDOR_IMG:-<auto-discover>}"
    printf '  Output image:       %s\n' "${OUTPUT_IMG}"
    printf '  Blacklist:          %s\n' "${BLACKLIST_FILE}"
    printf '  Whitelist:          %s\n' "${WHITELIST_FILE}"
    printf '  CUPSS rootdir:      %s\n' "${TARGET_CUPSS_ROOT:-/oem/OP}"
    printf '  Apply patches:      %s (exists=%s)\n' "${APPLY_PATCHES}" "$([[ -f "${PATCH_APPLIER}" ]] && echo yes || echo no)"
    printf '  Build type:         %s\n' "${BUILD_TYPE}"
    printf '  SELinux mode:       %s\n' "${SELINUX_MODE}"
    printf '  Allow over budget:  %s\n' "${ALLOW_OVER_BUDGET}"
    printf '  Guardrails:         BUDGET=%s bytes | MAX=%s bytes\n' "${TARGET_SYSTEM_BUDGET_BYTES}" "${TARGET_SYSTEM_MAX_BYTES}"
    if [[ -f "${SYSTEM_IMG}" ]]; then
        printf '  System FS type:     %s\n' "$(detect_fs_type "$(readlink -f "${SYSTEM_IMG}")")"
    fi
    if [[ -f "${PRODUCT_IMG}" ]]; then
        printf '  Product FS type:    %s\n' "$(detect_fs_type "$(readlink -f "${PRODUCT_IMG}")")"
    fi
    log "Dry-run complete. No images modified."
    exit 0
fi

# Verify inputs exist
if [[ ! -f "${SYSTEM_IMG}" ]]; then
    echo "[ERROR] System image not found: ${SYSTEM_IMG}. Run stage 2 unpack first or pass --system-img." >&2
    exit 1
fi
REAL_SYSTEM_IMG="$(readlink -f "${SYSTEM_IMG}")"
SYS_FS="$(detect_fs_type "${REAL_SYSTEM_IMG}")"
if [[ "${SYS_FS}" == "sparse" ]]; then
    echo "[ERROR] System image is sparse (${REAL_SYSTEM_IMG}). Convert with simg2img first." >&2
    exit 1
fi

REAL_PRODUCT_IMG=""
PROD_FS="absent"
if [[ -f "${PRODUCT_IMG}" ]]; then
    REAL_PRODUCT_IMG="$(readlink -f "${PRODUCT_IMG}")"
    PROD_FS="$(detect_fs_type "${REAL_PRODUCT_IMG}")"
    if [[ "${PROD_FS}" == "sparse" ]]; then
        echo "[ERROR] Product image is sparse (${REAL_PRODUCT_IMG}). Convert with simg2img first." >&2
        exit 1
    fi
else
    warn "Product image not found (${PRODUCT_IMG}); proceeding with system image only."
fi

REAL_EXT_IMG=""
EXT_FS="absent"
if [[ -n "${SYSTEM_EXT_IMG}" && -f "${SYSTEM_EXT_IMG}" ]]; then
    REAL_EXT_IMG="$(readlink -f "${SYSTEM_EXT_IMG}")"
    EXT_FS="$(detect_fs_type "${REAL_EXT_IMG}")"
fi

# Clean staging directories (cleanup unmounts and removes stale extracted mount dirs)
mkdir -p "${ABS_WORK_DIR}" "${ABS_AUDIT_DIR}" "$(dirname "${OUTPUT_IMG}")"
cleanup
for m in "${MNT_SYS}" "${MNT_PROD}" "${MNT_EXT}"; do
    if [[ -d "${m}" ]] && ! mountpoint -q "${m}" 2>/dev/null; then
        ${SUDO} rm -rf "${m}"
    fi
done
if [[ -d "${MERGED_ROOT}" ]]; then
    ${SUDO} rm -rf "${MERGED_ROOT}"
fi
mkdir -p "${MNT_SYS}" "${MNT_PROD}" "${MNT_EXT}" "${MNT_OUT}" "${MERGED_ROOT}"
rm -f "${TMP_OUT_IMG}" "${DEBLOAT_JSON}"

mount_ro_or_extract() {
    local img="$1"
    local fs="$2"
    local mnt="$3"
    local label="$4"

    if [[ "${fs}" == "ext4" ]]; then
        log "Mounting ${label} (ext4, ro) -> ${mnt}"
        ${SUDO} mount -t ext4 -o ro,loop "${img}" "${mnt}"
        return 0
    elif [[ "${fs}" == "erofs" ]]; then
        log "Mounting ${label} (erofs, ro) -> ${mnt}"
        if ${SUDO} mount -t erofs -o ro,loop "${img}" "${mnt}" 2>/dev/null; then
            return 0
        fi
        if command -v fsck.erofs >/dev/null 2>&1; then
            warn "Kernel erofs loop mount failed for ${label}; falling back to fsck.erofs --extract"
            ${SUDO} fsck.erofs --extract="${mnt}" "${img}"
            return 0
        fi
        echo "[ERROR] Cannot mount or extract EROFS image ${img}. Install erofs-utils or enable erofs kernel module." >&2
        exit 1
    elif [[ "${fs}" == "f2fs" ]]; then
        log "Mounting ${label} (f2fs, ro) -> ${mnt}"
        ${SUDO} mount -t f2fs -o ro,loop "${img}" "${mnt}"
        return 0
    else
        echo "[ERROR] Unsupported filesystem '${fs}' for ${label} (${img})." >&2
        exit 1
    fi
}

# 1. Copy donor system preserving permissions, ownership, hardlinks, symlinks, and security.selinux xattrs
mount_ro_or_extract "${REAL_SYSTEM_IMG}" "${SYS_FS}" "${MNT_SYS}" "system"
log "Copying system -> ${MERGED_ROOT} (rsync -aHAX --numeric-ids)..."
${SUDO} rsync -aHAX --numeric-ids "${MNT_SYS}/" "${MERGED_ROOT}/"

# Detect System-as-Root (SAR) layout
IS_SAR=0
if [[ -f "${MERGED_ROOT}/system/build.prop" ]]; then
    IS_SAR=1
    log "Detected System-as-Root (SAR) layout."
else
    log "Detected non-SAR / legacy system layout."
fi

# 2. Merge product -> system/product (preserving xattrs/ownership/symlinks)
if [[ -n "${REAL_PRODUCT_IMG}" ]]; then
    mount_ro_or_extract "${REAL_PRODUCT_IMG}" "${PROD_FS}" "${MNT_PROD}" "product"
    if [[ "${IS_SAR}" -eq 1 ]]; then
        PROD_DEST="${MERGED_ROOT}/system/product"
    else
        PROD_DEST="${MERGED_ROOT}/product"
    fi
    if [[ -L "${PROD_DEST}" ]]; then
        ${SUDO} rm -f "${PROD_DEST}"
    fi
    ${SUDO} mkdir -p "${PROD_DEST}"
    log "Merging product -> ${PROD_DEST} (rsync -aHAX --numeric-ids)..."
    ${SUDO} rsync -aHAX --numeric-ids "${MNT_PROD}/" "${PROD_DEST}/"

    # Repair root /product symlink for SAR layout
    if [[ "${IS_SAR}" -eq 1 ]]; then
        if [[ -d "${MERGED_ROOT}/product" && ! -L "${MERGED_ROOT}/product" ]]; then
            # Preserve any stray files under /product before replacing mountpoint dir with symlink
            if [[ -n "$(ls -A "${MERGED_ROOT}/product" 2>/dev/null || true)" ]]; then
                log "Migrating existing /product contents into /system/product..."
                ${SUDO} rsync -aHAX --numeric-ids --ignore-existing "${MERGED_ROOT}/product/" "${PROD_DEST}/"
            fi
            ${SUDO} rm -rf "${MERGED_ROOT}/product"
        fi
        log "Repairing SAR symlink: /product -> /system/product"
        ${SUDO} ln -sfn /system/product "${MERGED_ROOT}/product"
        if command -v setfattr >/dev/null 2>&1; then
            ${SUDO} setfattr -h -n security.selinux -v u:object_r:rootfs:s0 "${MERGED_ROOT}/product" 2>/dev/null || true
        fi
    fi
fi

# Optional system_ext merge if supplied
if [[ -n "${REAL_EXT_IMG}" ]]; then
    mount_ro_or_extract "${REAL_EXT_IMG}" "${EXT_FS}" "${MNT_EXT}" "system_ext"
    if [[ "${IS_SAR}" -eq 1 ]]; then
        EXT_DEST="${MERGED_ROOT}/system/system_ext"
    else
        EXT_DEST="${MERGED_ROOT}/system_ext"
    fi
    if [[ -L "${EXT_DEST}" ]]; then
        ${SUDO} rm -f "${EXT_DEST}"
    fi
    ${SUDO} mkdir -p "${EXT_DEST}"
    log "Merging system_ext -> ${EXT_DEST} (rsync -aHAX --numeric-ids)..."
    ${SUDO} rsync -aHAX --numeric-ids "${MNT_EXT}/" "${EXT_DEST}/"
    if [[ "${IS_SAR}" -eq 1 ]]; then
        if [[ -d "${MERGED_ROOT}/system_ext" && ! -L "${MERGED_ROOT}/system_ext" ]]; then
            ${SUDO} rm -rf "${MERGED_ROOT}/system_ext"
        fi
        ${SUDO} ln -sfn /system/system_ext "${MERGED_ROOT}/system_ext"
    fi
fi

# Unmount read-only sources early to free loop devices
if mountpoint -q "${MNT_EXT}" 2>/dev/null; then ${SUDO} umount "${MNT_EXT}" || true; fi
if mountpoint -q "${MNT_PROD}" 2>/dev/null; then ${SUDO} umount "${MNT_PROD}" || true; fi
if mountpoint -q "${MNT_SYS}" 2>/dev/null; then ${SUDO} umount "${MNT_SYS}" || true; fi

# 3. Update ro.vendor.lge.capp_cupss.rootdir mapping safely
CUPSS_TARGET="${TARGET_CUPSS_ROOT:-/oem/OP}"
log "Checking ro.vendor.lge.capp_cupss.rootdir -> ${CUPSS_TARGET}"
CUPSS_UPDATED_FILES="$(${SUDO} python3 - "${MERGED_ROOT}" "${CUPSS_TARGET}" <<'PY'
import os, shutil, sys

root = sys.argv[1]
target_val = sys.argv[2]
candidates = [
    "system/build.prop",
    "build.prop",
    "system/product/etc/build.prop",
    "system/product/build.prop",
    "product/etc/build.prop",
    "product/build.prop",
    "system/system_ext/etc/build.prop",
]
updated = []
seen_real = set()
key = "ro.vendor.lge.capp_cupss.rootdir"

for rel in candidates:
    path = os.path.join(root, rel)
    if not os.path.isfile(path) or os.path.islink(path):
        continue
    rp = os.path.realpath(path)
    if rp in seen_real:
        continue
    seen_real.add(rp)
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        lines = f.readlines()
    changed = False
    found_key = False
    new_lines = []
    for line in lines:
        if line.startswith(key + "="):
            found_key = True
            new_line = f"{key}={target_val}\n"
            if line != new_line:
                new_lines.append(new_line)
                changed = True
            else:
                new_lines.append(line)
        else:
            new_lines.append(line)
    if changed:
        bak = path + ".orig"
        if not os.path.exists(bak):
            shutil.copy2(path, bak)
        with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
            f.writelines(new_lines)
        updated.append(rel)

cupss_fallback_present = (
    os.path.isdir(os.path.join(root, "system/product/OP"))
    or os.path.isdir(os.path.join(root, "product/OP"))
)
print(",".join(updated) + (";FALLBACK_OP_IN_PRODUCT=1" if cupss_fallback_present else ";FALLBACK_OP_IN_PRODUCT=0"))
PY
)"
log "CUPSS mapping result: ${CUPSS_UPDATED_FILES}"
if [[ "${CUPSS_UPDATED_FILES}" == *"FALLBACK_OP_IN_PRODUCT=1"* ]]; then
    warn "Detected OP assets under /system/product/OP. If boot fails looking for CUPSS overlays, evaluate fallback ro.vendor.lge.capp_cupss.rootdir=/system/product/OP."
fi

# 4. Measure pre-debloat size
PRE_DEBLOAT_BYTES="$(${SUDO} du -sb "${MERGED_ROOT}" | awk '{print $1}')"
log "Merged tree size before debloat: ${PRE_DEBLOAT_BYTES} bytes"

# 5. Apply blacklist/whitelist debloat safely via Python
log "Applying debloat lists (whitelist strictly overrides blacklist)..."
${SUDO} python3 - "${MERGED_ROOT}" "${BLACKLIST_FILE}" "${WHITELIST_FILE}" "${DEBLOAT_JSON}" <<'PY'
import fnmatch, json, os, shutil, sys

root = os.path.abspath(sys.argv[1])
blacklist_path = sys.argv[2]
whitelist_path = sys.argv[3]
report_path = sys.argv[4]

def load_patterns(path):
    pats = []
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            line = line.lstrip("/").rstrip("/")
            pats.append((line, line.lower()))
    return pats

blacklist = load_patterns(blacklist_path)
whitelist = load_patterns(whitelist_path)

def is_whitelisted(rel_low):
    for orig, wp in whitelist:
        if rel_low == wp or rel_low.startswith(wp + "/") or fnmatch.fnmatchcase(rel_low, wp):
            return orig
    return None

def dir_size_bytes(path):
    total = 0
    if os.path.islink(path) or os.path.isfile(path):
        try:
            return os.lstat(path).st_size
        except OSError:
            return 0
    for dp, dns, fns in os.walk(path, followlinks=False):
        for name in fns:
            fp = os.path.join(dp, name)
            try:
                total += os.lstat(fp).st_size
            except OSError:
                pass
    return total

candidates = {}  # rel -> matched_pattern

def check_exact_or_parent(orig_pat):
    if any(ch in orig_pat for ch in "*?["):
        return
    target = os.path.join(root, orig_pat)
    if os.path.lexists(target):
        candidates[orig_pat] = orig_pat

for orig_pat, _ in blacklist:
    check_exact_or_parent(orig_pat)

# Scan common directories for case-insensitive glob matching
search_prefixes = [
    "app", "priv-app", "overlay",
    "system/app", "system/priv-app", "system/overlay",
    "system/product/app", "system/product/priv-app", "system/product/overlay",
    "product/app", "product/priv-app", "product/overlay",
    "system/system_ext/app", "system/system_ext/priv-app", "system/system_ext/overlay",
]
for sp in search_prefixes:
    sp_abs = os.path.join(root, sp)
    if not os.path.isdir(sp_abs) or os.path.islink(sp_abs):
        continue
    try:
        entries = os.listdir(sp_abs)
    except OSError:
        continue
    for entry in entries:
        rel = f"{sp}/{entry}"
        rel_low = rel.lower()
        for orig_pat, pat_low in blacklist:
            if fnmatch.fnmatchcase(rel_low, pat_low):
                candidates[rel] = orig_pat
                break

removed = []
protected = []
freed_bytes = 0

# Sort paths shallowest first so parent deletion avoids double counting
for rel in sorted(candidates.keys(), key=lambda x: (x.count("/"), x)):
    rel_low = rel.lower()
    wp = is_whitelisted(rel_low)
    if wp is not None:
        protected.append({"path": rel, "matched_blacklist": candidates[rel], "protected_by": wp})
        continue
    abs_target = os.path.abspath(os.path.join(root, rel))
    # Safety check: must stay strictly inside root
    if not abs_target.startswith(root + os.sep):
        continue
    if not os.path.lexists(abs_target):
        continue
    sz = dir_size_bytes(abs_target)
    try:
        if os.path.isdir(abs_target) and not os.path.islink(abs_target):
            shutil.rmtree(abs_target)
        else:
            os.unlink(abs_target)
        freed_bytes += sz
        removed.append({"path": rel, "matched_blacklist": candidates[rel], "bytes": sz})
    except OSError as exc:
        protected.append({"path": rel, "matched_blacklist": candidates[rel], "error": str(exc)})

summary = {
    "blacklist_entries": len(blacklist),
    "whitelist_entries": len(whitelist),
    "removed_count": len(removed),
    "protected_count": len(protected),
    "freed_bytes": freed_bytes,
    "removed": removed,
    "protected": protected,
}
with open(report_path, "w", encoding="utf-8", newline="\n") as f:
    json.dump(summary, f, indent=2)
    f.write("\n")

print(f"[debloat] Removed {len(removed)} item(s), freed {freed_bytes:,} bytes ({freed_bytes / (1024*1024):.2f} MiB); protected {len(protected)} item(s).")
PY

# 6. Conditional patch hook
PATCH_APPLIED="false"
if [[ "${APPLY_PATCHES}" -eq 1 ]]; then
    if [[ -f "${PATCH_APPLIER}" ]]; then
        PATCH_ARGS=(--profile "${PROFILE}" --build-type "${BUILD_TYPE}" --selinux "${SELINUX_MODE}" --sysroot "${MERGED_ROOT}")
        if [[ -n "${VENDOR_IMG}" ]]; then
            PATCH_ARGS+=(--vendor-img "${VENDOR_IMG}")
        fi
        log "Invoking patch applier: ${PATCH_APPLIER} ${PATCH_ARGS[*]}"
        ${SUDO} bash "${PATCH_APPLIER}" "${PATCH_ARGS[@]}"
        PATCH_APPLIED="true"
    else
        log "No patches/apply_patches.sh found yet; skipping patch step."
    fi
else
    log "Skipping patches (--no-patches)."
fi

POST_DEBLOAT_BYTES="$(${SUDO} du -sb "${MERGED_ROOT}" | awk '{print $1}')"
INODE_COUNT="$(${SUDO} find "${MERGED_ROOT}" | wc -l)"
log "Merged tree size after debloat/patches: ${POST_DEBLOAT_BYTES} bytes (${INODE_COUNT} entries)"

# 7. Pack clean ext4 image preserving all permissions, ownership, symlinks, and SELinux xattrs
# Allocate headroom for ext4 journal/metadata/inode tables (+10% + 64 MiB), aligned to 4096 bytes.
ALLOC_BYTES="$(python3 - "${POST_DEBLOAT_BYTES}" <<'PY'
import math, sys
used = int(sys.argv[1])
alloc = int(math.ceil(used * 1.10)) + (64 * 1024 * 1024)
# Align up to 4096-byte blocks
alloc = ((alloc + 4095) // 4096) * 4096
print(alloc)
PY
)"
INODES_ALLOC="$((INODE_COUNT + 4096))"

log "Creating temporary ext4 image (${ALLOC_BYTES} bytes, ${INODES_ALLOC} inodes)..."
truncate -s "${ALLOC_BYTES}" "${TMP_OUT_IMG}"
mke2fs -F -t ext4 -b 4096 -N "${INODES_ALLOC}" -m 0 -L "/" -O "^metadata_csum_seed,^orphan_file,^metadata_csum" "${TMP_OUT_IMG}" >/dev/null

log "Populating ext4 image via loop mount + rsync -aHAX --numeric-ids..."
${SUDO} mount -t ext4 -o loop "${TMP_OUT_IMG}" "${MNT_OUT}"
${SUDO} rsync -aHAX --numeric-ids "${MERGED_ROOT}/" "${MNT_OUT}/"
sync
${SUDO} umount "${MNT_OUT}"

log "Checking & shrinking ext4 image to minimal clean footprint..."
E2FSCK_RC=0
e2fsck -fy "${TMP_OUT_IMG}" >/dev/null || E2FSCK_RC=$?
if (( E2FSCK_RC >= 4 )); then
    echo "[ERROR] e2fsck -fy reported uncorrected errors (exit ${E2FSCK_RC}) on ${TMP_OUT_IMG}." >&2
    exit 1
fi
if ! resize2fs -M "${TMP_OUT_IMG}" >/dev/null; then
    warn "resize2fs -M failed; keeping allocated size ${ALLOC_BYTES} bytes."
fi

# Verify integrity strictly read-only
log "Verifying final ext4 integrity (e2fsck -fn)..."
if ! e2fsck -fn "${TMP_OUT_IMG}"; then
    echo "[ERROR] e2fsck -fn failed on packed image ${TMP_OUT_IMG}!" >&2
    exit 1
fi

FINAL_BYTES="$(stat -c '%s' "${TMP_OUT_IMG}")"
MAX_BYTES="${TARGET_SYSTEM_MAX_BYTES}"
BUDGET_BYTES="${TARGET_SYSTEM_BUDGET_BYTES}"

# 8. Hard-enforce size guardrails
STATUS="PASS"
EXIT_CODE=0

if (( FINAL_BYTES >= MAX_BYTES )); then
    STATUS="FAIL_OVER_MAX"
    EXIT_CODE=2
    echo "[ERROR] FINAL IMAGE (${FINAL_BYTES} bytes) >= TARGET_SYSTEM_MAX_BYTES (${MAX_BYTES} bytes)!" >&2
    echo "[ERROR] Refusing to write oversized image to ${OUTPUT_IMG}. Debloat more or switch to profile a11." >&2
elif (( FINAL_BYTES >= BUDGET_BYTES )); then
    if [[ "${ALLOW_OVER_BUDGET}" -eq 1 ]]; then
        STATUS="WARN_OVER_BUDGET_ALLOWED"
        warn "FINAL IMAGE (${FINAL_BYTES} bytes) >= TARGET_SYSTEM_BUDGET_BYTES (${BUDGET_BYTES} bytes), allowed via --allow-over-budget (still < MAX ${MAX_BYTES})."
    else
        STATUS="FAIL_OVER_BUDGET"
        EXIT_CODE=3
        echo "[ERROR] FINAL IMAGE (${FINAL_BYTES} bytes) >= TARGET_SYSTEM_BUDGET_BYTES (${BUDGET_BYTES} bytes)!" >&2
        echo "[ERROR] Refusing to finalize ${OUTPUT_IMG}. Debloat further or re-run with --allow-over-budget (if strictly < ${MAX_BYTES})." >&2
    fi
fi

# Always write merge reports even if guardrail blocks output
MERGE_JSON_PROFILE="${ABS_AUDIT_DIR}/merge_report_${PROFILE}.json"
MERGE_JSON_LATEST="${ABS_AUDIT_DIR}/merge_report_latest.json"
MERGE_MD_PROFILE="${ABS_AUDIT_DIR}/merge_report_${PROFILE}.md"
MERGE_MD_LATEST="${ABS_AUDIT_DIR}/merge_report_latest.md"

python3 - "${PROFILE}" "${REAL_SYSTEM_IMG}" "${REAL_PRODUCT_IMG:-none}" "${OUTPUT_IMG}" \
    "${PRE_DEBLOAT_BYTES}" "${POST_DEBLOAT_BYTES}" "${FINAL_BYTES}" \
    "${BUDGET_BYTES}" "${MAX_BYTES}" "${STATUS}" "${PATCH_APPLIED}" \
    "${CUPSS_TARGET}" "${CUPSS_UPDATED_FILES}" "${DEBLOAT_JSON}" \
    "${MERGE_JSON_PROFILE}" "${MERGE_JSON_LATEST}" "${MERGE_MD_PROFILE}" "${MERGE_MD_LATEST}" \
    "${BUILD_TYPE}" "${SELINUX_MODE}" <<'PY'
import datetime, json, shutil, sys

(
    profile, sys_img, prod_img, out_img,
    pre_b, post_b, final_b,
    budget_b, max_b, status, patch_applied,
    cupss_target, cupss_result, debloat_json,
    j_prof, j_latest, m_prof, m_latest,
    build_type, selinux_mode
) = sys.argv[1:]

pre_b, post_b, final_b = int(pre_b), int(post_b), int(final_b)
budget_b, max_b = int(budget_b), int(max_b)

with open(debloat_json, "r", encoding="utf-8") as f:
    debloat = json.load(f)

def mib(b): return round(b / (1024 * 1024), 2)
def gib(b): return round(b / (1024 * 1024 * 1024), 3)

ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
report = {
    "timestamp_utc": ts,
    "profile": profile,
    "build_type": build_type,
    "selinux_mode": selinux_mode,
    "status": status,
    "system_img": sys_img,
    "product_img": prod_img,
    "output_img": out_img if status in ("PASS", "WARN_OVER_BUDGET_ALLOWED") else None,
    "patch_applied": patch_applied == "true",
    "cupss_rootdir_target": cupss_target,
    "cupss_update_result": cupss_result,
    "sizes": {
        "pre_debloat_bytes": pre_b,
        "post_debloat_bytes": post_b,
        "final_ext4_bytes": final_b,
        "target_budget_bytes": budget_b,
        "target_max_bytes": max_b,
        "margin_to_budget_bytes": budget_b - final_b,
        "margin_to_max_bytes": max_b - final_b,
    },
    "debloat": {
        "removed_count": debloat["removed_count"],
        "protected_count": debloat["protected_count"],
        "freed_bytes": debloat["freed_bytes"],
        "removed": debloat["removed"],
        "protected": debloat["protected"],
    },
}

with open(j_prof, "w", encoding="utf-8", newline="\n") as f:
    json.dump(report, f, indent=2)
    f.write("\n")
shutil.copyfile(j_prof, j_latest)

md = "\n".join([
    f"# System + Product Merge Report (`{profile}`)",
    "",
    f"- Timestamp (UTC): `{ts}`",
    f"- Build Type: `{build_type}`",
    f"- SELinux Mode: `{selinux_mode}`",
    f"- Status: `{status}`",
    f"- System Source: `{sys_img}`",
    f"- Product Source: `{prod_img}`",
    f"- Output Image: `{out_img}`",
    f"- Patches Applied: `{patch_applied}`",
    f"- CUPSS Rootdir: `{cupss_target}` ({cupss_result})",
    "",
    "## Size Guardrails",
    "",
    f"- Pre-debloat tree: `{pre_b:,}` bytes ({mib(pre_b)} MiB)",
    f"- Post-debloat/patch tree: `{post_b:,}` bytes ({mib(post_b)} MiB)",
    f"- Final packed ext4: `{final_b:,}` bytes ({mib(final_b)} MiB / {gib(final_b)} GiB)",
    f"- `TARGET_SYSTEM_BUDGET_BYTES`: `{budget_b:,}` bytes ({mib(budget_b)} MiB) — margin: `{budget_b - final_b:,}` bytes ({mib(budget_b - final_b)} MiB)",
    f"- `TARGET_SYSTEM_MAX_BYTES`: `{max_b:,}` bytes ({mib(max_b)} MiB) — margin: `{max_b - final_b:,}` bytes ({mib(max_b - final_b)} MiB)",
    "",
    "## Debloat Summary",
    "",
    f"- Removed items: `{debloat['removed_count']}` (`{debloat['freed_bytes']:,}` bytes / {mib(debloat['freed_bytes'])} MiB freed)",
    f"- Protected items (whitelist/errors): `{debloat['protected_count']}`",
    "",
])
with open(m_prof, "w", encoding="utf-8", newline="\n") as f:
    f.write(md)
shutil.copyfile(m_prof, m_latest)
PY

if [[ "${EXIT_CODE}" -ne 0 ]]; then
    rm -f "${TMP_OUT_IMG}"
    exit "${EXIT_CODE}"
fi

mv -f "${TMP_OUT_IMG}" "${OUTPUT_IMG}"
log "SUCCESS: Wrote verified ext4 image -> ${OUTPUT_IMG} (${FINAL_BYTES} bytes)"
log "Merge report: ${MERGE_MD_PROFILE} | ${MERGE_JSON_PROFILE}"

if [[ "${KEEP_WORK}" -eq 0 ]]; then
    ${SUDO} rm -rf "${MERGED_ROOT}"
fi
