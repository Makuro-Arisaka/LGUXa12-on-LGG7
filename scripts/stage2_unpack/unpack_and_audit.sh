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
KDZ_PATH=""
WORK_OVERRIDE=""
DRY_RUN=0
SKIP_EXTRACT=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Unpacks an LG Velvet 4G (${DONOR_MODEL}, ${DONOR_DEVICE}) KDZ firmware (Android 12 30x or Android 11 20x),
extracts dynamic/standalone partitions (never touches GPT or physical block devices), inspects
filesystem types and exact used bytes, and emits Markdown + JSON audit reports comparing sizes
against TARGET_SYSTEM_MAX_BYTES and TARGET_SYSTEM_BUDGET_BYTES from config.env.

Options:
  --profile a12|a11   Donor firmware profile (default from config.env: ${DONOR_PROFILE:-a12})
  --kdz <path>        Path to donor KDZ file (default: auto-discover in ${DONOR_KDZ_DIR})
  --work-dir <path>   Override unpack output directory (default: ${UNPACK_DIR}/<profile>)
  --skip-extract      Skip KDZ/DZ/lpunpack extraction and audit existing images in work dir
  --dry-run           Print planned steps without unpacking or modifying files
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            PROFILE="$2"
            shift 2
            ;;
        --kdz)
            KDZ_PATH="$2"
            shift 2
            ;;
        --work-dir)
            WORK_OVERRIDE="$2"
            shift 2
            ;;
        --skip-extract)
            SKIP_EXTRACT=1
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

ABS_DONOR_KDZ_DIR="$(resolve_path "${DONOR_KDZ_DIR:-artifacts/input}")"
ABS_UNPACK_BASE="$(resolve_path "${UNPACK_DIR:-artifacts/unpack}")"
ABS_AUDIT_DIR="$(resolve_path "${AUDIT_DIR:-artifacts/audit}")"
ABS_AUDIT_REPORT_MD="$(resolve_path "${AUDIT_REPORT_FILE:-artifacts/audit/partition_audit.md}")"

if [[ -n "${WORK_OVERRIDE}" ]]; then
    ABS_WORK_DIR="$(resolve_path "${WORK_OVERRIDE}")"
else
    ABS_WORK_DIR="${ABS_UNPACK_BASE}/${PROFILE}"
fi

# Safety guard: refuse block devices
refuse_block_device() {
    local p="$1"
    local label="$2"
    if [[ "${p}" == /dev/* || -b "${p}" ]]; then
        echo "[ERROR] Safety guard: refusing ${label} pointing to device path '${p}'" >&2
        exit 1
    fi
}

refuse_block_device "${ABS_WORK_DIR}" "--work-dir"
refuse_block_device "${ABS_AUDIT_DIR}" "AUDIT_DIR"
refuse_block_device "${ABS_AUDIT_REPORT_MD}" "AUDIT_REPORT_FILE"

log() {
    printf '[unpack_and_audit][%s] %s\n' "${PROFILE}" "$*"
}

warn() {
    printf '[unpack_and_audit][%s][WARN] %s\n' "${PROFILE}" "$*" >&2
}

SUDO=""
if [[ "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
fi

# Auto-discover KDZ if not explicitly supplied
discover_kdz() {
    local dir="$1"
    local prof="$2"
    local found=""
    if [[ ! -d "${dir}" ]]; then
        return 1
    fi
    if [[ "${prof}" == "a12" ]]; then
        found="$(find -L "${dir}" -maxdepth 2 -type f -iname '*G910*30*.kdz' 2>/dev/null | sort | head -n 1 || true)"
        if [[ -z "${found}" ]]; then
            found="$(find -L "${dir}" -maxdepth 2 -type f -iname '*30*.kdz' ! -iname '*G710*' 2>/dev/null | sort | head -n 1 || true)"
        fi
    else
        found="$(find -L "${dir}" -maxdepth 2 -type f -iname '*G910*20*.kdz' 2>/dev/null | sort | head -n 1 || true)"
        if [[ -z "${found}" ]]; then
            found="$(find -L "${dir}" -maxdepth 2 -type f -iname '*20*.kdz' ! -iname '*G710*' 2>/dev/null | sort | head -n 1 || true)"
        fi
    fi
    if [[ -z "${found}" ]]; then
        found="$(find -L "${dir}" -maxdepth 2 -type f -iname '*.kdz' ! -iname '*G710*' 2>/dev/null | sort | head -n 1 || true)"
    fi
    if [[ -n "${found}" ]]; then
        printf '%s\n' "${found}"
        return 0
    fi
    return 1
}

if [[ -z "${KDZ_PATH}" && "${SKIP_EXTRACT}" -eq 0 ]]; then
    if KDZ_PATH="$(discover_kdz "${ABS_DONOR_KDZ_DIR}" "${PROFILE}")"; then
        log "Auto-discovered KDZ: ${KDZ_PATH}"
    else
        if [[ "${DRY_RUN}" -eq 1 ]]; then
            KDZ_PATH="${ABS_DONOR_KDZ_DIR}/<donor_${PROFILE}.kdz>"
            warn "No KDZ found in ${ABS_DONOR_KDZ_DIR}; continuing in --dry-run mode."
        else
            echo "[ERROR] No KDZ file found in ${ABS_DONOR_KDZ_DIR}. Pass --kdz <path> or place donor firmware there." >&2
            exit 1
        fi
    fi
elif [[ -n "${KDZ_PATH}" ]]; then
    KDZ_PATH="$(resolve_path "${KDZ_PATH}")"
    refuse_block_device "${KDZ_PATH}" "--kdz"
    if [[ ! -f "${KDZ_PATH}" && "${DRY_RUN}" -eq 0 && "${SKIP_EXTRACT}" -eq 0 ]]; then
        echo "[ERROR] KDZ file does not exist: ${KDZ_PATH}" >&2
        exit 1
    fi
fi

# Resolve tool binaries
UNKDZ_CMD="${UNKDZ_BIN:-}"
if [[ -z "${UNKDZ_CMD}" || ! -x "${UNKDZ_CMD}" ]]; then
    if [[ -f "${ABS_TOOLS_DIR}/kdztools/unkdz.py" ]]; then
        UNKDZ_CMD="python3 ${ABS_TOOLS_DIR}/kdztools/unkdz.py"
    elif command -v unkdz >/dev/null 2>&1; then
        UNKDZ_CMD="$(command -v unkdz)"
    fi
fi

UNDZ_CMD="${UNDZ_BIN:-}"
if [[ -z "${UNDZ_CMD}" || ! -x "${UNDZ_CMD}" ]]; then
    if [[ -f "${ABS_TOOLS_DIR}/kdztools/undz.py" ]]; then
        UNDZ_CMD="python3 ${ABS_TOOLS_DIR}/kdztools/undz.py"
    elif command -v undz >/dev/null 2>&1; then
        UNDZ_CMD="$(command -v undz)"
    fi
fi

LPUNPACK_CMD="${LPUNPACK_BIN:-}"
if [[ -z "${LPUNPACK_CMD}" || ! -x "${LPUNPACK_CMD}" ]]; then
    if command -v lpunpack >/dev/null 2>&1; then
        LPUNPACK_CMD="$(command -v lpunpack)"
    fi
fi

SIMG2IMG_CMD="${SIMG2IMG_BIN:-}"
if [[ -z "${SIMG2IMG_CMD}" || ! -x "${SIMG2IMG_CMD}" ]]; then
    if command -v simg2img >/dev/null 2>&1; then
        SIMG2IMG_CMD="$(command -v simg2img)"
    fi
fi

DZ_DIR="${ABS_WORK_DIR}/dz"
PART_RAW_DIR="${ABS_WORK_DIR}/dz_partitions"
LP_DIR="${ABS_WORK_DIR}/lp_partitions"
FINAL_IMG_DIR="${ABS_WORK_DIR}/images"

TMP_MNT=""
cleanup() {
    if [[ -n "${TMP_MNT}" && -d "${TMP_MNT}" ]]; then
        if mountpoint -q "${TMP_MNT}" 2>/dev/null; then
            ${SUDO} umount "${TMP_MNT}" || true
        fi
        rmdir "${TMP_MNT}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

is_sparse_image() {
    local img="$1"
    python3 - "${img}" <<'PY'
import sys
with open(sys.argv[1], "rb") as f:
    magic = f.read(4)
sys.exit(0 if magic == b"\x3a\xff\x26\xed" else 1)
PY
}

assemble_chunks_if_needed() {
    local src_dir="$1"
    local base_name="$2"
    local out_file="$3"

    # Collect matching chunked files such as super_0.bin, super_1.bin or super.img_0
    local -a chunks=()
    while IFS= read -r line; do
        chunks+=("${line}")
    done < <(find "${src_dir}" -maxdepth 2 -type f \( -iname "${base_name}_*.bin" -o -iname "${base_name}_*.img" -o -iname "${base_name}.*.bin" \) | sort -V)

    if [[ "${#chunks[@]}" -gt 0 ]]; then
        log "Assembling ${#chunks[@]} chunks for ${base_name} -> ${out_file}"
        rm -f "${out_file}"
        local chunk
        for chunk in "${chunks[@]}"; do
            if is_sparse_image "${chunk}"; then
                log "  Converting sparse chunk ${chunk} via simg2img..."
                local raw_chunk="${chunk}.raw.tmp"
                "${SIMG2IMG_CMD}" "${chunk}" "${raw_chunk}"
                cat "${raw_chunk}" >> "${out_file}"
                rm -f "${raw_chunk}"
            else
                cat "${chunk}" >> "${out_file}"
            fi
        done
        return 0
    fi
    return 1
}

find_single_part() {
    local src_dir="$1"
    shift
    local pat
    for pat in "$@"; do
        local hit
        hit="$(find "${src_dir}" -maxdepth 2 -type f \( -iname "${pat}.img" -o -iname "${pat}.bin" -o -iname "${pat}.image" \) | head -n 1 || true)"
        if [[ -n "${hit}" ]]; then
            printf '%s\n' "${hit}"
            return 0
        fi
    done
    return 1
}

materialize_raw_image() {
    local src_img="$1"
    local dst_img="$2"
    if [[ ! -f "${src_img}" ]]; then
        return 1
    fi
    if is_sparse_image "${src_img}"; then
        if [[ -z "${SIMG2IMG_CMD}" ]]; then
            echo "[ERROR] Sparse image detected (${src_img}) but simg2img is missing." >&2
            exit 1
        fi
        log "Converting sparse image ${src_img} -> ${dst_img}"
        "${SIMG2IMG_CMD}" "${src_img}" "${dst_img}"
    elif [[ "${src_img}" != "${dst_img}" ]]; then
        ln -sf "${src_img}" "${dst_img}"
    fi
    return 0
}

if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "DRY-RUN plan:"
    printf '  Config:             %s\n' "${CONFIG_FILE}"
    printf '  Target device:      %s (%s)\n' "${TARGET_MODEL}" "${TARGET_DEVICE}"
    printf '  Donor device:       %s (%s) profile=%s\n' "${DONOR_MODEL}" "${DONOR_DEVICE}" "${PROFILE}"
    printf '  KDZ input:          %s\n' "${KDZ_PATH:-<skip-extract>}"
    printf '  Work dir:           %s\n' "${ABS_WORK_DIR}"
    printf '  Audit MD:           %s\n' "${ABS_AUDIT_REPORT_MD}"
    printf '  Audit JSON:         %s/partition_audit_%s.json\n' "${ABS_AUDIT_DIR}" "${PROFILE}"
    printf '  MAX system bytes:   %s\n' "${TARGET_SYSTEM_MAX_BYTES}"
    printf '  BUDGET sys bytes:   %s\n' "${TARGET_SYSTEM_BUDGET_BYTES}"
    printf '  MAX vendor bytes:   %s\n' "${TARGET_VENDOR_MAX_BYTES}"
    printf '  Tools resolved:     unkdz=%s | undz=%s | lpunpack=%s | simg2img=%s\n' \
        "${UNKDZ_CMD:-MISSING}" "${UNDZ_CMD:-MISSING}" "${LPUNPACK_CMD:-MISSING}" "${SIMG2IMG_CMD:-MISSING}"
    printf '  Pipeline:\n'
    printf '    1. %s -f "%s" -x -o "%s"\n' "${UNKDZ_CMD:-unkdz}" "${KDZ_PATH:-<kdz>}" "${DZ_DIR}"
    printf '    2. %s -f "<dz>" -s -d "%s"\n' "${UNDZ_CMD:-undz}" "${PART_RAW_DIR}"
    printf '    3. Assemble chunked super/system/product/vendor & run simg2img if sparse\n'
    printf '    4. %s "<super.raw.img>" "%s" (if super exists)\n' "${LPUNPACK_CMD:-lpunpack}" "${LP_DIR}"
    printf '    5. Inspect ext4/erofs/f2fs used bytes and write audit reports\n'
    exit 0
fi

mkdir -p "${ABS_WORK_DIR}" "${DZ_DIR}" "${PART_RAW_DIR}" "${LP_DIR}" "${FINAL_IMG_DIR}" "${ABS_AUDIT_DIR}" "$(dirname "${ABS_AUDIT_REPORT_MD}")"

if [[ "${SKIP_EXTRACT}" -eq 0 ]]; then
    if [[ -z "${UNKDZ_CMD}" || -z "${UNDZ_CMD}" ]]; then
        echo "[ERROR] kdztools (unkdz/undz) not found. Run scripts/stage2_unpack/setup_wsl_tools.sh first." >&2
        exit 1
    fi

    # Step 1: KDZ -> DZ
    DZ_FILE="$(find "${DZ_DIR}" -maxdepth 2 -type f -iname '*.dz' | head -n 1 || true)"
    if [[ -z "${DZ_FILE}" ]]; then
        log "Extracting KDZ -> DZ: ${KDZ_PATH}"
        # Support both -o and -d CLI conventions across kdztools forks
        # shellcheck disable=SC2086
        if ! ${UNKDZ_CMD} -f "${KDZ_PATH}" -x -o "${DZ_DIR}"; then
            warn "unkdz -o failed, retrying with -d..."
            # shellcheck disable=SC2086
            ${UNKDZ_CMD} -f "${KDZ_PATH}" -x -d "${DZ_DIR}"
        fi
        DZ_FILE="$(find "${DZ_DIR}" -maxdepth 2 -type f -iname '*.dz' | head -n 1 || true)"
        if [[ -z "${DZ_FILE}" ]]; then
            echo "[ERROR] No .dz file extracted into ${DZ_DIR}." >&2
            exit 1
        fi
    else
        log "Reusing existing DZ file: ${DZ_FILE}"
    fi

    # Step 2: DZ -> raw/chunked partitions
    EXISTING_PARTS="$(find "${PART_RAW_DIR}" -maxdepth 2 -type f | head -n 1 || true)"
    if [[ -z "${EXISTING_PARTS}" ]]; then
        log "Extracting DZ -> partitions: ${DZ_FILE}"
        # Prefer -s (single reconstructed image per partition) for modern LG super/dynamic layouts
        # shellcheck disable=SC2086
        if ! ${UNDZ_CMD} -f "${DZ_FILE}" -s -d "${PART_RAW_DIR}"; then
            warn "undz -s failed, retrying with -i chunked extract..."
            # shellcheck disable=SC2086
            ${UNDZ_CMD} -f "${DZ_FILE}" -i -d "${PART_RAW_DIR}"
        fi
    else
        log "Reusing existing extracted partitions in ${PART_RAW_DIR}"
    fi

    # Step 3: Handle super image (dynamic partitions on A11/A12) or standalone partitions
    SUPER_CAND=""
    if SUPER_CAND="$(find_single_part "${PART_RAW_DIR}" "super" "super_a" "super_b")"; then
        SUPER_RAW="${FINAL_IMG_DIR}/super.raw.img"
        materialize_raw_image "${SUPER_CAND}" "${SUPER_RAW}"
    elif assemble_chunks_if_needed "${PART_RAW_DIR}" "super" "${FINAL_IMG_DIR}/super.raw.img"; then
        SUPER_RAW="${FINAL_IMG_DIR}/super.raw.img"
    else
        SUPER_RAW=""
    fi

    if [[ -n "${SUPER_RAW}" && -f "${SUPER_RAW}" ]]; then
        if is_sparse_image "${SUPER_RAW}"; then
            mv "${SUPER_RAW}" "${SUPER_RAW}.sparse"
            "${SIMG2IMG_CMD}" "${SUPER_RAW}.sparse" "${SUPER_RAW}"
            rm -f "${SUPER_RAW}.sparse"
        fi
        if [[ -z "${LPUNPACK_CMD}" ]]; then
            echo "[ERROR] super image found (${SUPER_RAW}) but lpunpack is missing. Run setup_wsl_tools.sh." >&2
            exit 1
        fi
        LP_EXISTING="$(find "${LP_DIR}" -maxdepth 1 -type f -name '*.img' | head -n 1 || true)"
        if [[ -z "${LP_EXISTING}" ]]; then
            log "Running lpunpack on ${SUPER_RAW} -> ${LP_DIR}"
            if ! "${LPUNPACK_CMD}" --slot=0 "${SUPER_RAW}" "${LP_DIR}"; then
                warn "lpunpack --slot=0 failed, retrying without --slot..."
                "${LPUNPACK_CMD}" "${SUPER_RAW}" "${LP_DIR}"
            fi
        else
            log "Reusing existing lpunpack outputs in ${LP_DIR}"
        fi
    else
        log "No super image found; checking standalone partition images in ${PART_RAW_DIR}"
    fi

    # Step 4: Link/materialize canonical images in FINAL_IMG_DIR
    for part in system product vendor system_ext odm; do
        src=""
        if [[ -d "${LP_DIR}" ]] && src="$(find_single_part "${LP_DIR}" "${part}_a" "${part}" "${part}_b")"; then
            materialize_raw_image "${src}" "${FINAL_IMG_DIR}/${part}.img" || true
        elif src="$(find_single_part "${PART_RAW_DIR}" "${part}_a" "${part}" "${part}_b")"; then
            materialize_raw_image "${src}" "${FINAL_IMG_DIR}/${part}.img" || true
        elif assemble_chunks_if_needed "${PART_RAW_DIR}" "${part}" "${FINAL_IMG_DIR}/${part}.img"; then
            if is_sparse_image "${FINAL_IMG_DIR}/${part}.img"; then
                mv "${FINAL_IMG_DIR}/${part}.img" "${FINAL_IMG_DIR}/${part}.img.sparse"
                "${SIMG2IMG_CMD}" "${FINAL_IMG_DIR}/${part}.img.sparse" "${FINAL_IMG_DIR}/${part}.img"
                rm -f "${FINAL_IMG_DIR}/${part}.img.sparse"
            fi
        fi
    done

    # Record optional OP / boot / vbmeta presence for downstream scripts
    for extra in OP OP_a OP_b boot boot_a vbmeta vbmeta_a dtbo dtbo_a; do
        extra_src="$(find_single_part "${PART_RAW_DIR}" "${extra}" || true)"
        if [[ -n "${extra_src}" && ! -e "${FINAL_IMG_DIR}/${extra}.img" ]]; then
            ln -sf "${extra_src}" "${FINAL_IMG_DIR}/${extra}.img" || true
        fi
    done
fi

# Step 5: Inspect each partition image (filesystem magic + exact used bytes)
detect_fs_type() {
    local img="$1"
    python3 - "${img}" <<'PY'
import sys
path = sys.argv[1]
with open(path, "rb") as f:
    f.seek(0)
    h0 = f.read(4)
    if h0 == b"\x3a\xff\x26\xed":
        print("sparse")
        sys.exit(0)
    f.seek(0x400)
    h400 = f.read(4)
    if h400 == b"\xe2\xe1\xf5\xe0":
        print("erofs")
        sys.exit(0)
    if h400 == b"\x10\x20\xf5\xf2":
        print("f2fs")
        sys.exit(0)
    f.seek(0x438)
    h438 = f.read(2)
    if h438 == b"\x53\xef":
        print("ext4")
        sys.exit(0)
print("unknown")
PY
}

inspect_partition_json() {
    local name="$1"
    local img="$2"
    if [[ ! -f "${img}" ]]; then
        printf '{"name":"%s","present":false}\n' "${name}"
        return 0
    fi

    local real_img
    real_img="$(readlink -f "${img}")"
    local img_bytes
    img_bytes="$(stat -c '%s' "${real_img}")"
    local fs_type
    fs_type="$(detect_fs_type "${real_img}")"
    local used_bytes=""
    local fs_total_bytes=""
    local free_bytes=""
    local method="unknown"
    local note=""

    if [[ "${fs_type}" == "ext4" ]]; then
        if command -v dumpe2fs >/dev/null 2>&1; then
            local dump_out
            if dump_out="$(dumpe2fs -h "${real_img}" 2>/dev/null)"; then
                local b_count b_free b_size
                b_count="$(printf '%s\n' "${dump_out}" | awk -F: '/^Block count:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
                b_free="$(printf '%s\n' "${dump_out}" | awk -F: '/^Free blocks:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
                b_size="$(printf '%s\n' "${dump_out}" | awk -F: '/^Block size:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
                if [[ -n "${b_count}" && -n "${b_free}" && -n "${b_size}" ]]; then
                    fs_total_bytes="$((b_count * b_size))"
                    free_bytes="$((b_free * b_size))"
                    used_bytes="$(((b_count - b_free) * b_size))"
                    method="dumpe2fs"
                fi
            fi
        fi
        if [[ -z "${used_bytes}" && -n "${SUDO}" ]]; then
            TMP_MNT="$(mktemp -d)"
            if ${SUDO} mount -t ext4 -o ro,loop "${real_img}" "${TMP_MNT}" 2>/dev/null; then
                read -r fs_total_bytes used_bytes free_bytes < <(df -B1 --output=size,used,avail "${TMP_MNT}" | tail -n 1)
                method="mount_df"
                ${SUDO} umount "${TMP_MNT}" || true
            fi
            rmdir "${TMP_MNT}" 2>/dev/null || true
            TMP_MNT=""
        fi
    elif [[ "${fs_type}" == "erofs" ]]; then
        if command -v dump.erofs >/dev/null 2>&1; then
            local erofs_out
            if erofs_out="$(dump.erofs "${real_img}" 2>/dev/null)"; then
                local eb_count eb_size
                eb_count="$(printf '%s\n' "${erofs_out}" | awk -F: '/Filesystem blocks/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
                eb_size="$(printf '%s\n' "${erofs_out}" | awk -F: '/Blocksize/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
                if [[ -n "${eb_count}" && -n "${eb_size}" ]]; then
                    used_bytes="$((eb_count * eb_size))"
                    fs_total_bytes="${used_bytes}"
                    free_bytes=0
                    method="dump.erofs"
                fi
            fi
        fi
        if [[ -z "${used_bytes}" ]]; then
            used_bytes="${img_bytes}"
            fs_total_bytes="${img_bytes}"
            free_bytes=0
            method="erofs_image_size"
            note="EROFS is read-only packed; decompressed ext4 footprint will be larger after unpacking."
        fi
    elif [[ "${fs_type}" == "f2fs" ]]; then
        if [[ -n "${SUDO}" ]]; then
            TMP_MNT="$(mktemp -d)"
            if ${SUDO} mount -t f2fs -o ro,loop "${real_img}" "${TMP_MNT}" 2>/dev/null; then
                read -r fs_total_bytes used_bytes free_bytes < <(df -B1 --output=size,used,avail "${TMP_MNT}" | tail -n 1)
                method="mount_df"
                ${SUDO} umount "${TMP_MNT}" || true
            fi
            rmdir "${TMP_MNT}" 2>/dev/null || true
            TMP_MNT=""
        fi
    fi

    if [[ -z "${used_bytes}" ]]; then
        used_bytes="${img_bytes}"
        fs_total_bytes="${img_bytes}"
        free_bytes=0
        method="fallback_file_size"
        note="Could not parse filesystem metadata; fell back to raw file size."
    fi

    python3 - "${name}" "${real_img}" "${fs_type}" "${img_bytes}" "${fs_total_bytes}" "${used_bytes}" "${free_bytes}" "${method}" "${note}" <<'PY'
import json, sys
name, path, fs_type, img_b, fs_b, used_b, free_b, method, note = sys.argv[1:]
print(json.dumps({
    "name": name,
    "present": True,
    "path": path,
    "fs_type": fs_type,
    "image_bytes": int(img_b),
    "fs_total_bytes": int(fs_b),
    "used_bytes": int(used_b),
    "free_bytes": int(free_b),
    "measure_method": method,
    "note": note,
}))
PY
}

PARTS_JSON_FILE="${ABS_WORK_DIR}/partitions_raw.jsonl"
: > "${PARTS_JSON_FILE}"
for p in system product system_ext vendor odm; do
    inspect_partition_json "${p}" "${FINAL_IMG_DIR}/${p}.img" >> "${PARTS_JSON_FILE}"
done

OUT_JSON_PROFILE="${ABS_AUDIT_DIR}/partition_audit_${PROFILE}.json"
OUT_JSON_LATEST="${ABS_AUDIT_DIR}/partition_audit_latest.json"
OUT_MD_PROFILE="${ABS_AUDIT_DIR}/partition_audit_${PROFILE}.md"

python3 - "${PROFILE}" "${KDZ_PATH:-skip-extract}" "${ABS_WORK_DIR}" \
    "${TARGET_MODEL}" "${TARGET_DEVICE}" "${DONOR_MODEL}" "${DONOR_DEVICE}" \
    "${TARGET_SYSTEM_MAX_BYTES}" "${TARGET_SYSTEM_BUDGET_BYTES}" "${TARGET_VENDOR_MAX_BYTES}" \
    "${OUT_JSON_PROFILE}" "${OUT_JSON_LATEST}" "${OUT_MD_PROFILE}" "${ABS_AUDIT_REPORT_MD}" \
    "${PARTS_JSON_FILE}" <<'PY'
import datetime, json, shutil, sys

(
    profile, kdz_path, work_dir,
    target_model, target_device, donor_model, donor_device,
    max_sys_s, budget_sys_s, max_ven_s,
    out_json_profile, out_json_latest, out_md_profile, out_md_main,
    parts_jsonl_path
) = sys.argv[1:16]

max_sys = int(max_sys_s)
budget_sys = int(budget_sys_s)
max_ven = int(max_ven_s)

parts = {}
with open(parts_jsonl_path, "r", encoding="utf-8") as pf:
    for line in pf:
        line = line.strip()
        if not line:
            continue
        obj = json.loads(line)
        parts[obj["name"]] = obj

def mib(b): return round(b / (1024 * 1024), 2)
def gib(b): return round(b / (1024 * 1024 * 1024), 3)

sys_p = parts.get("system", {})
prod_p = parts.get("product", {})
ext_p = parts.get("system_ext", {})
ven_p = parts.get("vendor", {})

sys_used = sys_p.get("used_bytes", 0) if sys_p.get("present") else 0
sys_img = sys_p.get("image_bytes", 0) if sys_p.get("present") else 0
prod_used = prod_p.get("used_bytes", 0) if prod_p.get("present") else 0
prod_img = prod_p.get("image_bytes", 0) if prod_p.get("present") else 0
ext_used = ext_p.get("used_bytes", 0) if ext_p.get("present") else 0
ext_img = ext_p.get("image_bytes", 0) if ext_p.get("present") else 0
ven_img = ven_p.get("image_bytes", 0) if ven_p.get("present") else 0

comb_sp_used = sys_used + prod_used
comb_sp_img = sys_img + prod_img
comb_spe_used = sys_used + prod_used + ext_used
comb_spe_img = sys_img + prod_img + ext_img

headroom_max_used = max_sys - comb_sp_used
headroom_budget_used = budget_sys - comb_sp_used
debloat_needed_budget = max(0, comb_sp_used - budget_sys)
debloat_needed_max = max(0, comb_sp_used - max_sys)

any_erofs = any(p.get("present") and p.get("fs_type") == "erofs" for p in (sys_p, prod_p, ext_p))

if not sys_p.get("present"):
    recommendation = "MISSING_SYSTEM_IMAGE"
    rec_detail = "Donor system image was not found. Verify KDZ extraction and lpunpack output."
elif comb_sp_used <= budget_sys and not any_erofs:
    recommendation = "MERGE_DIRECT"
    rec_detail = "Combined system + product used bytes fit within TARGET_SYSTEM_BUDGET_BYTES. Light debloat still recommended for ext4 metadata headroom."
elif comb_sp_used <= max_sys:
    recommendation = "MERGE_AFTER_DEBLOAT"
    rec_detail = (
        f"Combined system + product is within TARGET_SYSTEM_MAX_BYTES but requires "
        f"at least {mib(debloat_needed_budget)} MiB debloat to fit TARGET_SYSTEM_BUDGET_BYTES"
        + (" (EROFS note: decompressed ext4 size will exceed packed image size!)." if any_erofs else ".")
    )
else:
    recommendation = "OVER_MAX_AGGRESSIVE_DEBLOAT_OR_A11_FALLBACK"
    rec_detail = (
        f"Combined system + product used bytes exceed TARGET_SYSTEM_MAX_BYTES by {mib(debloat_needed_max)} MiB "
        f"and exceed TARGET_SYSTEM_BUDGET_BYTES by {mib(debloat_needed_budget)} MiB. "
        f"Run aggressive debloat in stage 3 or fall back to Android 11 (20x) profile."
    )

ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
report = {
    "timestamp_utc": ts,
    "profile": profile,
    "kdz_path": kdz_path,
    "work_dir": work_dir,
    "target": {
        "model": target_model,
        "device": target_device,
        "system_max_bytes": max_sys,
        "system_budget_bytes": budget_sys,
        "vendor_max_bytes": max_ven,
    },
    "donor": {
        "model": donor_model,
        "device": donor_device,
    },
    "partitions": parts,
    "summary": {
        "system_plus_product_used_bytes": comb_sp_used,
        "system_plus_product_image_bytes": comb_sp_img,
        "system_plus_product_plus_ext_used_bytes": comb_spe_used,
        "system_plus_product_plus_ext_image_bytes": comb_spe_img,
        "headroom_vs_max_bytes": headroom_max_used,
        "headroom_vs_budget_bytes": headroom_budget_used,
        "debloat_needed_for_budget_bytes": debloat_needed_budget,
        "debloat_needed_for_max_bytes": debloat_needed_max,
        "contains_erofs": any_erofs,
        "vendor_within_target_max": (ven_img <= max_ven) if ven_p.get("present") else None,
        "recommendation": recommendation,
        "recommendation_detail": rec_detail,
    },
}

with open(out_json_profile, "w", encoding="utf-8", newline="\n") as f:
    json.dump(report, f, indent=2)
    f.write("\n")
shutil.copyfile(out_json_profile, out_json_latest)

rows = []
for name in ("system", "product", "system_ext", "vendor", "odm"):
    p = parts.get(name, {})
    if p.get("present"):
        rows.append(
            f"| `{name}` | `{p['fs_type']}` | {p['image_bytes']:,} ({mib(p['image_bytes'])} MiB) "
            f"| {p['used_bytes']:,} ({mib(p['used_bytes'])} MiB) "
            f"| {p['free_bytes']:,} ({mib(p['free_bytes'])} MiB) | `{p['measure_method']}` |"
        )
    else:
        rows.append(f"| `{name}` | absent | - | - | - | - |")

md = "\n".join([
    f"# Partition Size Audit ({donor_model} `{profile}` -> {target_model})",
    "",
    f"- Timestamp (UTC): `{ts}`",
    f"- KDZ Input: `{kdz_path}`",
    f"- Work Dir: `{work_dir}`",
    f"- Target `system` MAX: `{max_sys:,}` bytes ({mib(max_sys)} MiB / {gib(max_sys)} GiB)",
    f"- Target `system` BUDGET: `{budget_sys:,}` bytes ({mib(budget_sys)} MiB / {gib(budget_sys)} GiB)",
    f"- Target `vendor` MAX: `{max_ven:,}` bytes ({mib(max_ven)} MiB / {gib(max_ven)} GiB)",
    "",
    "## Partition Breakdown",
    "",
    "| Partition | FS | Image Bytes | Used Bytes | Free Bytes | Method |",
    "| --- | --- | ---: | ---: | ---: | --- |",
    *rows,
    "",
    "## Merge Feasibility Summary",
    "",
    f"- `system + product` used: `{comb_sp_used:,}` bytes ({mib(comb_sp_used)} MiB / {gib(comb_sp_used)} GiB)",
    f"- `system + product` raw image: `{comb_sp_img:,}` bytes ({mib(comb_sp_img)} MiB / {gib(comb_sp_img)} GiB)",
    f"- `system + product + system_ext` used: `{comb_spe_used:,}` bytes ({mib(comb_spe_used)} MiB / {gib(comb_spe_used)} GiB)",
    f"- Headroom vs `TARGET_SYSTEM_MAX_BYTES`: `{headroom_max_used:,}` bytes ({mib(headroom_max_used)} MiB)",
    f"- Headroom vs `TARGET_SYSTEM_BUDGET_BYTES`: `{headroom_budget_used:,}` bytes ({mib(headroom_budget_used)} MiB)",
    f"- Minimum debloat for BUDGET: `{debloat_needed_budget:,}` bytes ({mib(debloat_needed_budget)} MiB)",
    f"- Minimum debloat for MAX: `{debloat_needed_max:,}` bytes ({mib(debloat_needed_max)} MiB)",
    f"- Contains EROFS: `{any_erofs}`",
    "",
    f"### Recommendation: `{recommendation}`",
    "",
    rec_detail,
    "",
    "> Never write to GPT or physical block devices during unpack/audit.",
    "",
])

with open(out_md_profile, "w", encoding="utf-8", newline="\n") as f:
    f.write(md)
shutil.copyfile(out_md_profile, out_md_main)

print(f"[unpack_and_audit][{profile}] Audit written:")
print(f"  Markdown: {out_md_main}")
print(f"  JSON:     {out_json_profile}")
print(f"  Latest:   {out_json_latest}")
print(f"  Result:   {recommendation} (system+product used = {mib(comb_sp_used)} MiB / budget = {mib(budget_sys)} MiB / max = {mib(max_sys)} MiB)")
PY
