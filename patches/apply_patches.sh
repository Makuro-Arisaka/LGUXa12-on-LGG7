#!/usr/bin/env bash
# ==============================================================================
# patches/apply_patches.sh
# Idempotent system-root patch applier for LG G7 ThinQ (LM-G710VM / judyln)
# -> LG UX 10 PoC (Donor Velvet 4G LM-G910EMW Android 12 30x / Android 11 20x).
#
# Interface for Stage 3 (scripts/stage3_merge/merge_and_debloat.sh):
#   patches/apply_patches.sh --profile <a12|a11> --sysroot <merged_system_dir> \
#       [--dry-run] [--no-fbe-disable] [--cupss-root <path>]
#
# Strict LF line endings. Never modifies /vendor or host block devices.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_FILE="$REPO_ROOT/config.env"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "[ERROR] Missing shared config: $CONFIG_FILE" >&2
    exit 1
fi
# shellcheck source=../config.env
source "$CONFIG_FILE"

PROFILE="${DONOR_PROFILE:-a12}"
BUILD_TYPE="release"
SYSROOT=""
DRY_RUN=0
NO_FBE_DISABLE=0
CUPSS_ROOT="${TARGET_CUPSS_ROOT:-/oem/OP}"
SELINUX_MODE=""
SELINUX_EXPLICIT=0
ENABLE_DIAG=0
VENDOR_REF_IMG=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --sysroot <merged_system_dir> [options]

Options:
  --profile <a12|a11>               Donor Android profile (default from config.env: ${DONOR_PROFILE:-a12})
  --build-type <release|debug>      Build track (default: release; debug restores PoC ADB/diag/OOBE)
  --sysroot <dir>                   Merged system root directory (SAR root or direct /system root)
  --vendor-img <path>               Optional stock vendor ext4 image for on-the-fly immvibed patch & secilc
  --cupss-root <path>               Override LG CUPSS rootdir prop (default: ${TARGET_CUPSS_ROOT:-/oem/OP})
  --selinux <permissive|enforcing>  Target SELinux mode (default: enforcing for release, permissive for debug)
  --enable-diag                     Inject early flight-recorder trigger into hw/init.rc (debug only)
  --no-fbe-disable                  Skip FBE encryption override mitigation props (keep strict FBE props)
  --dry-run                         Preview all patch actions without modifying target files
  -h, --help                        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            PROFILE="${2:-}"
            shift 2
            ;;
        --build-type)
            BUILD_TYPE="${2:-}"
            shift 2
            ;;
        --sysroot)
            SYSROOT="${2:-}"
            shift 2
            ;;
        --vendor-img)
            VENDOR_REF_IMG="${2:-}"
            shift 2
            ;;
        --cupss-root)
            CUPSS_ROOT="${2:-}"
            shift 2
            ;;
        --selinux)
            SELINUX_MODE="${2:-}"
            SELINUX_EXPLICIT=1
            shift 2
            ;;
        --enable-diag)
            ENABLE_DIAG=1
            shift
            ;;
        --no-fbe-disable)
            NO_FBE_DISABLE=1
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
            exit 2
            ;;
    esac
done

if [[ "$BUILD_TYPE" != "release" && "$BUILD_TYPE" != "debug" ]]; then
    echo "[ERROR] Invalid --build-type '$BUILD_TYPE'. Expected 'release' or 'debug'." >&2
    exit 2
fi

if [[ "$SELINUX_EXPLICIT" -eq 0 ]]; then
    if [[ "$BUILD_TYPE" == "release" ]]; then
        SELINUX_MODE="enforcing"
    else
        SELINUX_MODE="permissive"
    fi
fi

if [[ "$SELINUX_MODE" != "permissive" && "$SELINUX_MODE" != "enforcing" ]]; then
    echo "[ERROR] Invalid --selinux '$SELINUX_MODE'. Expected 'permissive' or 'enforcing'." >&2
    exit 2
fi

if [[ "$BUILD_TYPE" == "release" && "$ENABLE_DIAG" -eq 1 ]]; then
    echo "[ERROR] --enable-diag is only permitted with --build-type debug." >&2
    exit 2
fi

if [[ -z "$VENDOR_REF_IMG" ]]; then
    if [[ -f "$REPO_ROOT/artifacts/input/vendor_a.img" ]]; then
        VENDOR_REF_IMG="$REPO_ROOT/artifacts/input/vendor_a.img"
    else
        VENDOR_REF_IMG="$(find -L "$REPO_ROOT/artifacts/backups" -maxdepth 2 -type f -name 'vendor_a.img' 2>/dev/null | sort -r | head -n 1 || true)"
        if [[ -z "$VENDOR_REF_IMG" ]]; then
            VENDOR_REF_IMG="$(find -L "$REPO_ROOT/artifacts/backups" -maxdepth 2 -type f -name 'vendor_b.img' 2>/dev/null | sort -r | head -n 1 || true)"
        fi
    fi
fi

if [[ "$PROFILE" != "a12" && "$PROFILE" != "a11" ]]; then
    echo "[ERROR] Invalid --profile '$PROFILE'. Expected 'a12' or 'a11'." >&2
    exit 2
fi

if [[ -z "$SYSROOT" ]]; then
    echo "[ERROR] --sysroot <merged_system_dir> is required." >&2
    usage >&2
    exit 2
fi

if [[ ! -d "$SYSROOT" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Sysroot '$SYSROOT' does not exist yet; continuing in dry-run preview mode."
    else
        echo "[ERROR] Sysroot directory does not exist: $SYSROOT" >&2
        exit 1
    fi
fi

# Resolve SAR layout (<sysroot>/system/...) vs direct /system layout (<sysroot>/...)
if [[ -d "$SYSROOT/system" && ( -f "$SYSROOT/system/build.prop" || -d "$SYSROOT/system/etc" ) ]]; then
    SYS_BASE="$SYSROOT/system"
    LAYOUT_TYPE="SAR (system-as-root)"
else
    SYS_BASE="$SYSROOT"
    LAYOUT_TYPE="direct-system"
fi

if [[ -d "$SYS_BASE/product" ]]; then
    PRODUCT_BASE="$SYS_BASE/product"
elif [[ -d "$SYSROOT/product" && ! -L "$SYSROOT/product" ]]; then
    PRODUCT_BASE="$SYSROOT/product"
else
    PRODUCT_BASE="$SYS_BASE/product"
fi

COMMON_PROP="$SCRIPT_DIR/props/judyln_common.prop"
DEBUG_PROP="$SCRIPT_DIR/props/judyln_debug.prop"
PROFILE_PROP="$SCRIPT_DIR/props/${PROFILE}_mitigations.prop"
INIT_RC_SRC="$SCRIPT_DIR/init/init.judyln_ux10_poc.rc"
INIT_DEBUG_RC_SRC="$SCRIPT_DIR/init/init.judyln_ux10_debug.rc"
FLIGHT_REC_SRC="$SCRIPT_DIR/init/ux10_flight_recorder.sh"
RAMDATA_SRC="$SCRIPT_DIR/init/ux10_ramdata_setup.sh"
POST_APEX_DIAG_SRC="$SCRIPT_DIR/init/ux10_post_apex_diag.sh"
OOBE_SKIP_SRC="$SCRIPT_DIR/init/ux10_oobe_autoskip.sh"
HOST_ADBKEY_SRC="$REPO_ROOT/artifacts/input/host_adbkey.pub"
BUSYBOX_SRC="$REPO_ROOT/artifacts/tools/bin/busybox_arm64"
VNDK29_APEX_SRC="$REPO_ROOT/artifacts/input/com.android.vndk.v29.apex"
VINTF_XML_SRC="$SCRIPT_DIR/vintf/compatibility_matrix_relax.xml"
VINTF_PY="$SCRIPT_DIR/vintf/relax_vintf.py"
CAM_CFG_SRC="$SCRIPT_DIR/camera/camera_config_judyln.xml"
SELINUX_CIL_SRC="$SCRIPT_DIR/selinux/judyln_ux10_enforcing.cil"
SELINUX_VERIFY_PY="$SCRIPT_DIR/selinux/verify_sepolicy.py"
CUTOUT_SRC_DIR="$SCRIPT_DIR/cutout/judyln_cutout_overlay"
CUTOUT_PREBUILT_APK="$CUTOUT_SRC_DIR/JudylnCutoutOverlay.apk"
LGE_RES_OVERLAY_APK="$SCRIPT_DIR/lge_res_overlay/JudylnLgeResOverlay.apk"
VIA_APK_SRC="$REPO_ROOT/artifacts/input/Via.apk"
WIFI_AP_PATCH_PY="$SCRIPT_DIR/wifi/patch_service_wifi.py"
WIFI_AP_JAR_SRC="$SCRIPT_DIR/wifi/ux10_service-wifi.jar"
WIFI_AP_SCRIPT_SRC="$SCRIPT_DIR/init/ux10_wifi_ap_patch.sh"
VIB_BRIDGE_BIN_SRC="$SCRIPT_DIR/vibrator/ux10_vibrator_bridge"
VIB_BRIDGE_XML_SRC="$SCRIPT_DIR/vibrator/ux10_vibrator_bridge.xml"
IMMVIBED_PATCH_PY="$SCRIPT_DIR/vibrator/patch_immvibed.py"
IMMVIBED_PATCHED_SRC="$SCRIPT_DIR/vibrator/ux10_immvibed"

for req_file in "$COMMON_PROP" "$PROFILE_PROP" "$INIT_RC_SRC" "$RAMDATA_SRC" "$VINTF_XML_SRC" "$VINTF_PY" "$CAM_CFG_SRC" "$SELINUX_CIL_SRC" "$SELINUX_VERIFY_PY" "$WIFI_AP_PATCH_PY" "$WIFI_AP_SCRIPT_SRC" "$VIB_BRIDGE_BIN_SRC" "$VIB_BRIDGE_XML_SRC" "$IMMVIBED_PATCH_PY"; do
    if [[ ! -f "$req_file" ]]; then
        echo "[ERROR] Required patch asset missing: $req_file" >&2
        exit 1
    fi
done

if [[ "$BUILD_TYPE" == "debug" ]]; then
    for req_dbg in "$DEBUG_PROP" "$INIT_DEBUG_RC_SRC" "$FLIGHT_REC_SRC" "$POST_APEX_DIAG_SRC" "$OOBE_SKIP_SRC"; do
        if [[ ! -f "$req_dbg" ]]; then
            echo "[ERROR] Required debug patch asset missing: $req_dbg" >&2
            exit 1
        fi
    done
fi

if [[ ! -f "$BUSYBOX_SRC" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN][WARN] External asset missing: $BUSYBOX_SRC (place static arm64 busybox here before running apply mode)"
    else
        echo "[ERROR] External static arm64 busybox missing: $BUSYBOX_SRC" >&2
        echo "[HINT] Place a static aarch64 busybox binary at artifacts/tools/bin/busybox_arm64 before running Stage 3." >&2
        exit 1
    fi
fi

if [[ "$PROFILE" == "a12" && ! -f "$VNDK29_APEX_SRC" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN][WARN] External asset missing for profile a12: $VNDK29_APEX_SRC (extract from stock A10 or LineageOS VNDK v29 APEX)"
    else
        echo "[ERROR] Required VNDK v29 APEX missing for profile a12: $VNDK29_APEX_SRC" >&2
        echo "[HINT] Place com.android.vndk.v29.apex at artifacts/input/com.android.vndk.v29.apex before running Stage 3." >&2
        exit 1
    fi
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "[ERROR] python3 is required to apply prop and VINTF patches cleanly." >&2
    exit 1
fi

echo "=============================================================================="
echo "[UX10-PATCH] Target Device : ${TARGET_DEVICE:-judyln} (${TARGET_MODEL:-LM-G710VM})"
echo "[UX10-PATCH] Profile       : $PROFILE"
echo "[UX10-PATCH] Build Type    : $BUILD_TYPE"
echo "[UX10-PATCH] Sysroot       : $SYSROOT ($LAYOUT_TYPE)"
echo "[UX10-PATCH] System Base   : $SYS_BASE"
echo "[UX10-PATCH] Product Base  : $PRODUCT_BASE"
echo "[UX10-PATCH] Vendor Ref    : $VENDOR_REF_IMG"
echo "[UX10-PATCH] DPI / CUPSS   : ${TARGET_DPI:-560} / $CUPSS_ROOT"
echo "[UX10-PATCH] SELinux Mode  : $SELINUX_MODE (enable_diag=$ENABLE_DIAG)"
echo "[UX10-PATCH] FBE Hints     : $( [[ "$NO_FBE_DISABLE" -eq 1 ]] && echo 'DISABLED (--no-fbe-disable)' || echo 'ENABLED (triage props only, /vendor untouched)' )"
echo "[UX10-PATCH] Mode          : $( [[ "$DRY_RUN" -eq 1 ]] && echo 'DRY-RUN' || echo 'APPLY' )"
echo "=============================================================================="

SUMMARY_PROPS=0
SUMMARY_INIT="skipped"
SUMMARY_VINTF="pending"
SUMMARY_STRONGBOX=0
SUMMARY_SELINUX="pending"
SUMMARY_CUTOUT="pending"
SUMMARY_LGE_RES_OV="pending"
SUMMARY_VIA="pending"
SUMMARY_R27_ASSETS="pending"

# ------------------------------------------------------------------------------
# 1. Apply Prop Overrides (idempotent, one-time .orig backup, LF enforced)
# ------------------------------------------------------------------------------
apply_prop_file() {
    local target_prop="$1"
    local mode="$2" # full | product-override

    python3 - "$target_prop" "$COMMON_PROP" "$PROFILE_PROP" \
        "${TARGET_DPI:-560}" "$CUPSS_ROOT" "$NO_FBE_DISABLE" "$DRY_RUN" "$mode" \
        "$BUILD_TYPE" "$DEBUG_PROP" "$SELINUX_MODE" <<'PYEOF'
import shutil
import sys
from pathlib import Path

target_path = Path(sys.argv[1])
common_path = Path(sys.argv[2])
profile_path = Path(sys.argv[3])
target_dpi = sys.argv[4]
cupss_root = sys.argv[5]
no_fbe_disable = sys.argv[6] == "1"
dry_run = sys.argv[7] == "1"
mode = sys.argv[8]
build_type = sys.argv[9]
debug_path = Path(sys.argv[10])
selinux_mode = sys.argv[11]

FBE_KEYS = {
    "ro.crypto.allow_encrypt_override",
    "ro.crypto.uses_fs_ioc_add_encryption_key",
}
PRODUCT_OVERRIDE_KEYS = {
    "ro.sf.lcd_density",
    "persist.vendor.display.lcd_density",
    "persist.sys.usb.config",
    "ro.vendor.lge.capp_cupss.rootdir",
    "ro.lge.capp_cupss.rootdir",
    "persist.vendor.fingerprint.type",
    "ro.vendor.fingerprint.type",
    "ro.lge.fingerprint.type",
    "ro.hardware.fingerprint.udfps",
    "ro.vendor.lge.fod.enable",
    "ro.control_privapp_permissions",
    "ro.vendor.lge.feature.platform_version_original",
    "ro.vendor.lge.feature.use_lge_data_iwlan",
}

def load_props(path: Path) -> list[tuple[str, str]]:
    items: list[tuple[str, str]] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        items.append((k.strip(), v.strip()))
    return items

sources = [common_path, profile_path]
if build_type == "debug" and debug_path.is_file():
    sources.append(debug_path)

merged: dict[str, str] = {}
order: list[str] = []
for src in sources:
    for k, v in load_props(src):
        if no_fbe_disable and k in FBE_KEYS:
            continue
        if k == "ro.sf.lcd_density" or k == "persist.vendor.display.lcd_density":
            v = target_dpi
        elif k in ("ro.vendor.lge.capp_cupss.rootdir", "ro.lge.capp_cupss.rootdir"):
            v = cupss_root
        if k not in merged:
            order.append(k)
        merged[k] = v

if "ro.boot.selinux" not in merged:
    order.append("ro.boot.selinux")
merged["ro.boot.selinux"] = selinux_mode

if mode == "product-override":
    order = [k for k in order if k in PRODUCT_OVERRIDE_KEYS]
    merged = {k: merged[k] for k in order}

BEGIN_MARK = "# BEGIN JUDYLN_UX10_POC_PROPS"
END_MARK = "# END JUDYLN_UX10_POC_PROPS"

existing_lines: list[str] = []
if target_path.exists():
    existing_lines = target_path.read_text(encoding="utf-8", errors="replace").splitlines()

# Strip any previous managed block for strict idempotency
cleaned: list[str] = []
in_block = False
for line in existing_lines:
    if line.strip() == BEGIN_MARK:
        in_block = True
        continue
    if line.strip() == END_MARK:
        in_block = False
        continue
    if in_block:
        continue
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        key = stripped.split("=", 1)[0].strip()
        if key in merged:
            cleaned.append(f"# [judyln-poc overridden] {line}")
            continue
    cleaned.append(line)

# Remove trailing blank lines before appending managed block
while cleaned and cleaned[-1] == "":
    cleaned.pop()

block = [
    "",
    BEGIN_MARK,
    "# Managed by patches/apply_patches.sh (LG G7 judyln LG UX 10 PoC)",
]
for k in order:
    block.append(f"{k}={merged[k]}")
block.append(END_MARK)

new_content = "\n".join(cleaned + block) + "\n"

if dry_run:
    print(f"[DRY-RUN] Would apply {len(order)} props ({mode}) to {target_path}")
    sys.exit(0)

target_path.parent.mkdir(parents=True, exist_ok=True)
if target_path.exists():
    backup = target_path.with_name(target_path.name + ".orig")
    if not backup.exists():
        shutil.copy2(target_path, backup)

with target_path.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write(new_content)

print(f"[OK] Applied {len(order)} props ({mode}) -> {target_path}")
PYEOF
}

BUILD_PROP="$SYS_BASE/build.prop"
apply_prop_file "$BUILD_PROP" "full"
SUMMARY_PROPS=$((SUMMARY_PROPS + 1))

for extra_prop in \
    "$PRODUCT_BASE/etc/build.prop" \
    "$PRODUCT_BASE/build.prop" \
    "$SYS_BASE/system_ext/etc/build.prop"; do
    if [[ -f "$extra_prop" ]]; then
        apply_prop_file "$extra_prop" "product-override"
        SUMMARY_PROPS=$((SUMMARY_PROPS + 1))
    fi
done

# ------------------------------------------------------------------------------
# 2. Install Early-Boot PoC Init Script, Static BusyBox & Flight Recorder
# ------------------------------------------------------------------------------
INIT_DST_DIR="$SYS_BASE/etc/init"
INIT_DST="$INIT_DST_DIR/init.judyln_ux10_poc.rc"
INIT_DEBUG_DST="$INIT_DST_DIR/init.judyln_ux10_debug.rc"
FLIGHT_REC_DST="$SYS_BASE/bin/ux10_flight_recorder.sh"
RAMDATA_DST="$SYS_BASE/bin/ux10_ramdata_setup.sh"
POST_APEX_DIAG_DST="$SYS_BASE/bin/ux10_post_apex_diag.sh"
OOBE_SKIP_DST="$SYS_BASE/bin/ux10_oobe_autoskip.sh"
BUSYBOX_DST="$SYS_BASE/bin/busybox"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Would install $INIT_RC_SRC -> $INIT_DST (0644, selinux=$SELINUX_MODE)"
    echo "[DRY-RUN] Would install $BUSYBOX_SRC -> $BUSYBOX_DST (0755)"
    echo "[DRY-RUN] Would install $RAMDATA_SRC -> $RAMDATA_DST (0755)"
    if [[ "$BUILD_TYPE" == "debug" ]]; then
        echo "[DRY-RUN] [debug] Would install $INIT_DEBUG_RC_SRC -> $INIT_DEBUG_DST (0644)"
        echo "[DRY-RUN] [debug] Would install $FLIGHT_REC_SRC -> $FLIGHT_REC_DST (0755)"
        echo "[DRY-RUN] [debug] Would install $POST_APEX_DIAG_SRC -> $POST_APEX_DIAG_DST (0755)"
        echo "[DRY-RUN] [debug] Would install $OOBE_SKIP_SRC -> $OOBE_SKIP_DST (0755)"
        echo "[DRY-RUN] [debug] Would install host adbkey.pub (if present) -> $SYS_BASE/etc/ux10_adb_keys & $SYSROOT/adb_keys (0644)"
        if [[ "$ENABLE_DIAG" -eq 1 ]]; then
            echo "[DRY-RUN] [debug] Would inject 'start ux10_flight_recorder' after 'start ueventd' in hw/init.rc"
        fi
    else
        echo "[DRY-RUN] [release] Would skip & purge debug rc, flight recorder, post-apex diag, OOBE autoskip, and ux10_adb_keys"
        echo "[DRY-RUN] [release] Would strip any 'start ux10_flight_recorder' trigger from hw/init.rc"
    fi
    echo "[DRY-RUN] Would install $CAM_CFG_SRC -> $SYS_BASE/system_ext/etc/camera_config.xml (0644)"
    echo "[DRY-RUN] Would append 'key 377   ASSIST' to $SYS_BASE/usr/keylayout/gpio-keys.kl"
    echo "[DRY-RUN] Would disarm update_verifier.rc, lgupdate_verifier.rc, exec_start update_verifier*, and quarantine verifier binaries"
    echo "[DRY-RUN] Would disarm reboot_on_failure in apexd.rc, bpfloader.rc, hw/init.rc, init.mid.rc"
    echo "[DRY-RUN] Would deduplicate exact vendor collisions in system_ext_property_contexts"
    echo "[DRY-RUN] Would ensure $SYSROOT/oem/OP directory exists (0755)"
    if [[ "$PROFILE" == "a12" ]]; then
        echo "[DRY-RUN] Would create VNDK-SP v29 compat symlinks -> $SYS_BASE/lib{,64}/vndk-sp-29"
    fi
    SUMMARY_INIT="dry-run (build_type=$BUILD_TYPE, selinux=$SELINUX_MODE)"
else
    mkdir -p "$INIT_DST_DIR"
    cp -f "$INIT_RC_SRC" "$INIT_DST"
    chmod 0644 "$INIT_DST"
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$INIT_DST" 2>/dev/null || true
    fi
    echo "[OK] Installed hardware init rc -> $INIT_DST"

    mkdir -p "$SYS_BASE/bin"
    cp -f "$BUSYBOX_SRC" "$BUSYBOX_DST"
    chmod 0755 "$BUSYBOX_DST"
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$BUSYBOX_DST" 2>/dev/null || true
    fi
    echo "[OK] Installed static arm64 busybox -> $BUSYBOX_DST"

    cp -f "$RAMDATA_SRC" "$RAMDATA_DST"
    chmod 0755 "$RAMDATA_DST"
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$RAMDATA_DST" 2>/dev/null || true
    fi
    echo "[OK] Installed persistent userdata/bind-mount setup script -> $RAMDATA_DST"

    if [[ "$BUILD_TYPE" == "debug" ]]; then
        cp -f "$INIT_DEBUG_RC_SRC" "$INIT_DEBUG_DST"
        chmod 0644 "$INIT_DEBUG_DST"
        cp -f "$FLIGHT_REC_SRC" "$FLIGHT_REC_DST"
        chmod 0755 "$FLIGHT_REC_DST"
        cp -f "$POST_APEX_DIAG_SRC" "$POST_APEX_DIAG_DST"
        chmod 0755 "$POST_APEX_DIAG_DST"
        cp -f "$OOBE_SKIP_SRC" "$OOBE_SKIP_DST"
        chmod 0755 "$OOBE_SKIP_DST"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$INIT_DEBUG_DST" 2>/dev/null || true
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$FLIGHT_REC_DST" 2>/dev/null || true
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$POST_APEX_DIAG_DST" 2>/dev/null || true
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$OOBE_SKIP_DST" 2>/dev/null || true
        fi
        echo "[OK] [debug] Installed debug rc, flight recorder, post-apex diag, and OOBE auto-skip"
    else
        rm -f \
            "$INIT_DEBUG_DST" \
            "$FLIGHT_REC_DST" \
            "$POST_APEX_DIAG_DST" \
            "$OOBE_SKIP_DST" \
            "$SYS_BASE/etc/ux10_adb_keys" \
            "$SYSROOT/adb_keys"
        echo "[OK] [release] Purged debug rc, diag scripts, OOBE auto-skip, and pre-authorized adb_keys"
    fi

    CAM_CFG_DST="$SYS_BASE/system_ext/etc/camera_config.xml"
    if [[ -d "$(dirname "$CAM_CFG_DST")" ]]; then
        if [[ -f "$CAM_CFG_DST" && ! -f "${CAM_CFG_DST}.orig" ]]; then
            cp -f "$CAM_CFG_DST" "${CAM_CFG_DST}.orig"
        fi
        cp -f "$CAM_CFG_SRC" "$CAM_CFG_DST"
        chmod 0644 "$CAM_CFG_DST"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$CAM_CFG_DST" 2>/dev/null || true
        fi
        echo "[OK] Installed G7 camera_config.xml -> $CAM_CFG_DST"
    fi

    GPIO_KL="$SYS_BASE/usr/keylayout/gpio-keys.kl"
    if [[ -f "$GPIO_KL" ]]; then
        if [[ ! -f "${GPIO_KL}.orig" ]]; then
            cp -f "$GPIO_KL" "${GPIO_KL}.orig"
        fi
        if grep -qE '^key[[:space:]]+377[[:space:]]' "$GPIO_KL"; then
            echo "[OK] G7 AI key (377) already mapped in $GPIO_KL"
        else
            python3 - "$GPIO_KL" <<'PYEOF'
import sys
from pathlib import Path
p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
if txt and not txt.endswith("\n"):
    txt += "\n"
txt += "key 377   ASSIST\n"
with p.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write(txt)
PYEOF
            chmod 0644 "$GPIO_KL"
            if command -v setfattr >/dev/null 2>&1; then
                setfattr -n security.selinux -v "u:object_r:system_file:s0" "$GPIO_KL" 2>/dev/null || true
            fi
            echo "[OK] Mapped G7 AI key (377 -> ASSIST) in $GPIO_KL"
        fi
    else
        echo "[INFO] gpio-keys.kl absent (skipped): $GPIO_KL"
    fi

    if [[ "$BUILD_TYPE" == "debug" ]]; then
        if [[ -f "$HOST_ADBKEY_SRC" ]]; then
            mkdir -p "$SYS_BASE/etc"
            cp -f "$HOST_ADBKEY_SRC" "$SYS_BASE/etc/ux10_adb_keys"
            chmod 0644 "$SYS_BASE/etc/ux10_adb_keys"
            cp -f "$HOST_ADBKEY_SRC" "$SYSROOT/adb_keys"
            chmod 0644 "$SYSROOT/adb_keys"
            if command -v setfattr >/dev/null 2>&1; then
                setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SYS_BASE/etc/ux10_adb_keys" 2>/dev/null || true
                setfattr -n security.selinux -v "u:object_r:rootfs:s0" "$SYSROOT/adb_keys" 2>/dev/null || true
            fi
            echo "[OK] [debug] Installed host adbkey.pub -> $SYS_BASE/etc/ux10_adb_keys & $SYSROOT/adb_keys"
        else
            echo "[WARN] [debug] Host adbkey.pub not found at $HOST_ADBKEY_SRC; ADB may show unauthorized."
        fi
    fi

    for uv_bin in \
        "$SYS_BASE/bin/update_verifier" \
        "$SYS_BASE/system_ext/bin/lgupdate_verifier"; do
        if [[ -f "$uv_bin" ]]; then
            mv -f "$uv_bin" "${uv_bin}.disabled.orig"
            echo "[OK] Quarantined verifier binary -> ${uv_bin}.disabled.orig"
        fi
    done

    python3 - "$SYS_BASE" <<'PYEOF'
import re
import shutil
import sys
from pathlib import Path

sys_base = Path(sys.argv[1])
targets = [
    sys_base / "etc/init/update_verifier.rc",
    sys_base / "system_ext/etc/init/lgupdate_verifier.rc",
]

for rc in targets:
    if not rc.is_file():
        print(f"[INFO] verifier rc absent, skipped: {rc}")
        continue
    backup = rc.with_name(rc.name + ".orig")
    if not backup.exists():
        shutil.copy2(rc, backup)
    lines = rc.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    in_svc = False
    has_disabled = False
    changed = 0
    for ln in lines:
        stripped = ln.strip()
        if re.match(r"^service\s+\S*update_verifier\S*\s+", stripped):
            if in_svc and not has_disabled:
                out.append("    disabled # [judyln-poc disarmed]")
                changed += 1
            in_svc = True
            has_disabled = False
            out.append(ln)
            continue
        if in_svc and stripped and not ln[0].isspace() and not stripped.startswith("#"):
            if not has_disabled:
                out.append("    disabled # [judyln-poc disarmed]")
                changed += 1
            in_svc = False
        if in_svc:
            if stripped == "disabled" or stripped.startswith("disabled "):
                has_disabled = True
            elif re.match(r"^class\s+late_start\b", stripped):
                indent = ln[:len(ln) - len(ln.lstrip())]
                out.append(f"{indent}# [judyln-poc disarmed] {stripped}")
                changed += 1
                continue
        out.append(ln)
    if in_svc and not has_disabled:
        out.append("    disabled # [judyln-poc disarmed]")
        changed += 1
    if changed > 0:
        with rc.open("w", encoding="utf-8", newline="\n") as fh:
            fh.write("\n".join(out) + "\n")
    print(f"[OK] Disarmed verifier rc {rc}: changes={changed}")
PYEOF

    python3 - "$SYS_BASE" "$SYSROOT" "$ENABLE_DIAG" <<'PYEOF'
import re
import shutil
import sys
from pathlib import Path

sys_base = Path(sys.argv[1])
sysroot = Path(sys.argv[2])
enable_diag = sys.argv[3] == "1"

rc_targets = [
    sys_base / "etc/init/apexd.rc",
    sys_base / "etc/init/bpfloader.rc",
    sys_base / "etc/init/hw/init.rc",
    sysroot / "init.mid.rc",
]

disarm_prefix = "# [judyln-poc disarmed] "
inject_marker = "# [judyln-poc flight-recorder]"
inject_line = "    start ux10_flight_recorder"

for rc in rc_targets:
    if not rc.is_file():
        print(f"[INFO] RC target absent, skipped: {rc}")
        continue
    backup = rc.with_name(rc.name + ".orig")
    if not backup.exists():
        shutil.copy2(rc, backup)
    lines = rc.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    disarmed = 0
    injected = False
    stripped_diag = 0
    has_marker = any(inject_marker in ln for ln in lines)
    is_hw_init = rc == (sys_base / "etc/init/hw/init.rc")
    for ln in lines:
        stripped = ln.lstrip()
        if is_hw_init and not enable_diag:
            if inject_marker in ln or stripped == "start ux10_flight_recorder":
                stripped_diag += 1
                continue
        if not stripped.startswith("#") and re.match(r"^(reboot_on_failure|exec_start\s+update_verifier\w*)\b", stripped):
            indent = ln[:len(ln) - len(stripped)]
            out.append(f"{indent}{disarm_prefix}{stripped}")
            disarmed += 1
            continue
        out.append(ln)
        if is_hw_init and enable_diag and not has_marker and not injected and stripped == "start ueventd":
            out.append(f"    {inject_marker}")
            out.append(inject_line)
            injected = True
    if disarmed > 0 or injected or stripped_diag > 0:
        with rc.open("w", encoding="utf-8", newline="\n") as fh:
            fh.write("\n".join(out) + "\n")
    print(f"[OK] Patched {rc}: disarmed_reboot_on_failure={disarmed}, injected_early_recorder={injected}, stripped_diag={stripped_diag}")
PYEOF

    python3 - "$SYS_BASE" <<'PYEOF'
import shutil
import sys
from pathlib import Path

sys_base = Path(sys.argv[1])
pc = sys_base / "system_ext/etc/selinux/system_ext_property_contexts"
dup_keys = {
    "product.lge.adb_root",
    "ro.product.lge.enable_root",
}
if not pc.is_file():
    print(f"[INFO] system_ext_property_contexts absent, skipped: {pc}")
    sys.exit(0)
backup = pc.with_name(pc.name + ".orig")
if not backup.exists():
    shutil.copy2(pc, backup)
lines = pc.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
deduped = 0
for ln in lines:
    stripped = ln.lstrip()
    if stripped and not stripped.startswith("#"):
        key = stripped.split()[0]
        if key in dup_keys:
            out.append(f"# [judyln-poc dedup-vendor] {ln}")
            deduped += 1
            continue
    out.append(ln)
if deduped > 0:
    with pc.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(out) + "\n")
print(f"[OK] Deduplicated {pc}: commented_vendor_collisions={deduped}")

iwlan_entry = "net.iwlan_possible u:object_r:judyln_iwlan_prop:s0 exact string"
cur_lines = pc.read_text(encoding="utf-8", errors="replace").splitlines()
if not any(ln.lstrip().startswith("net.iwlan_possible ") for ln in cur_lines):
    cur_lines.append("")
    cur_lines.append("# [judyln-poc] Dedicated narrow prop type to silence .lgedataservice crash loop")
    cur_lines.append(iwlan_entry)
    with pc.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(cur_lines) + "\n")
    print(f"[OK] Appended net.iwlan_possible -> judyln_iwlan_prop in {pc}")
else:
    print(f"[OK] net.iwlan_possible already mapped in {pc}")
PYEOF

    mkdir -p "$SYSROOT/oem/OP"
    chmod 0755 "$SYSROOT/oem" "$SYSROOT/oem/OP"
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "u:object_r:op_file:s0" "$SYSROOT/oem" 2>/dev/null || true
        setfattr -n security.selinux -v "u:object_r:op_file:s0" "$SYSROOT/oem/OP" 2>/dev/null || true
    fi
    echo "[OK] Ensured mountpoint exists with op_file xattr -> $SYSROOT/oem/OP"

    if [[ "$PROFILE" == "a12" ]]; then
        VNDK29_APEX_DST="$SYS_BASE/apex/com.android.vndk.v29.apex"
        mkdir -p "$SYS_BASE/apex"
        cp -f "$VNDK29_APEX_SRC" "$VNDK29_APEX_DST"
        chmod 0644 "$VNDK29_APEX_DST"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$VNDK29_APEX_DST" 2>/dev/null || true
        fi
        echo "[OK] Installed VNDK v29 APEX -> $VNDK29_APEX_DST"

        mkdir -p "$SYS_BASE/lib" "$SYS_BASE/lib64"
        ln -sfn /apex/com.android.vndk.v29/lib "$SYS_BASE/lib/vndk-sp-29"
        ln -sfn /apex/com.android.vndk.v29/lib64 "$SYS_BASE/lib64/vndk-sp-29"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -h -n security.selinux -v "u:object_r:system_lib_file:s0" "$SYS_BASE/lib/vndk-sp-29" 2>/dev/null || true
            setfattr -h -n security.selinux -v "u:object_r:system_lib_file:s0" "$SYS_BASE/lib64/vndk-sp-29" 2>/dev/null || true
        fi
        echo "[OK] Created VNDK-SP v29 compat symlinks -> /system/lib{,64}/vndk-sp-29"
    fi

    SUMMARY_INIT="installed ($INIT_DST, build_type=$BUILD_TYPE, selinux=$SELINUX_MODE)"
fi

# ------------------------------------------------------------------------------
# 3. Disable StrongBox Feature Advertisement XML on Android 12 (judyln lacks StrongBox)
# ------------------------------------------------------------------------------
if [[ "$PROFILE" == "a12" ]]; then
    for sb_xml in \
        "$SYS_BASE/etc/permissions/android.hardware.strongbox_keystore.xml" \
        "$PRODUCT_BASE/etc/permissions/android.hardware.strongbox_keystore.xml" \
        "$SYS_BASE/system_ext/etc/permissions/android.hardware.strongbox_keystore.xml"; do
        if [[ -f "$sb_xml" ]]; then
            if [[ "$DRY_RUN" -eq 1 ]]; then
                echo "[DRY-RUN] Would quarantine StrongBox permission XML: $sb_xml"
            else
                mv -f "$sb_xml" "${sb_xml}.disabled.orig"
                echo "[OK] Quarantined StrongBox permission XML -> ${sb_xml}.disabled.orig"
            fi
            SUMMARY_STRONGBOX=$((SUMMARY_STRONGBOX + 1))
        fi
    done
fi

# ------------------------------------------------------------------------------
# 3b. Round 16 Hardware & SELinux Fixes (Rear FP RRO, Telephony seapp, BT & NFC)
# ------------------------------------------------------------------------------
LGE_RRO_APK="$PRODUCT_BASE/overlay/lge-res__auto_generated_rro_product.apk"
if [[ -f "$LGE_RRO_APK" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would quarantine Velvet product RRO (forces UDFPS=3 & POLED): $LGE_RRO_APK"
    else
        mv -f "$LGE_RRO_APK" "${LGE_RRO_APK}.disabled.orig"
        echo "[OK] Quarantined Velvet product RRO -> ${LGE_RRO_APK}.disabled.orig"
    fi
elif [[ -f "${LGE_RRO_APK}.disabled.orig" ]]; then
    echo "[OK] Velvet product RRO already quarantined: ${LGE_RRO_APK}.disabled.orig"
else
    echo "[INFO] Velvet product RRO absent (skipped): $LGE_RRO_APK"
fi

SEAPP_CTX="$SYS_BASE/system_ext/etc/selinux/system_ext_seapp_contexts"
if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Would comment out name=com.qualcomm.telephony in $SEAPP_CTX"
elif [[ -f "$SEAPP_CTX" ]]; then
    python3 - "$SEAPP_CTX" <<'PYEOF'
import shutil
import sys
from pathlib import Path

seapp = Path(sys.argv[1])
backup = seapp.with_name(seapp.name + ".orig")
if not backup.exists():
    shutil.copy2(seapp, backup)
lines = seapp.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
changed = 0
for ln in lines:
    stripped = ln.lstrip()
    if stripped and not stripped.startswith("#") and "name=com.qualcomm.telephony" in stripped:
        out.append(f"# [judyln-poc use-vendor-qtelephony] {ln}")
        changed += 1
        continue
    out.append(ln)
if changed > 0:
    with seapp.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(out) + "\n")
print(f"[OK] Patched {seapp}: commented_qtelephony={changed}")
PYEOF
else
    echo "[INFO] system_ext_seapp_contexts absent (skipped): $SEAPP_CTX"
fi

if [[ "$PROFILE" == "a12" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would apply byte-verified BT patch to $SYS_BASE/system_ext/lib64/libbluetooth_qti.so"
        echo "[DRY-RUN] Would apply byte-verified NFC patch to $SYS_BASE/system_ext/lib64/libnfc-nxp-nci.lge.so"
    else
        python3 - "$SYS_BASE" <<'PYEOF'
import sys
from pathlib import Path

sys_base = Path(sys.argv[1])

PATCHES = [
    (
        "Bluetooth SCHED_OTHER + CLOCK_MONOTONIC",
        sys_base / "system_ext/lib64/libbluetooth_qti.so",
        [
            # timer_create_internal: mov w1, #1; mov w23, #1 -> mov w1, #0; mov w23, #0
            (0x3583d4, bytes.fromhex("2100805237008052"), bytes.fromhex("0100805217008052")),
            # timer_create_internal: mov w0, w19 -> mov w0, #1 (CLOCK_MONOTONIC)
            (0x358404, bytes.fromhex("e003132a"), bytes.fromhex("20008052")),
        ],
    ),
    (
        "NFC HalgetchipType PN553 null-deref bypass",
        sys_base / "system_ext/lib64/libnfc-nxp-nci.lge.so",
        [
            # NfcAdaptation::HalgetchipType(): mov w0, #7; ret (PN553 enum)
            (0x51d6c, bytes.fromhex("3f2303d5ff0306d1"), bytes.fromhex("e0008052c0035fd6")),
        ],
    ),
]

for label, path, edits in PATCHES:
    if not path.is_file():
        print(f"[ERROR] Missing binary for patch '{label}': {path}", file=sys.stderr)
        sys.exit(1)
    data = bytearray(path.read_bytes())
    applied = 0
    already = 0
    for off, orig_b, new_b in edits:
        if len(orig_b) != len(new_b):
            print(f"[ERROR] Length mismatch in patch '{label}' @ {hex(off)}", file=sys.stderr)
            sys.exit(1)
        end = off + len(orig_b)
        if end > len(data):
            print(f"[ERROR] Offset {hex(off)} out of range for {path} (size={len(data)})", file=sys.stderr)
            sys.exit(1)
        cur = bytes(data[off:end])
        if cur == orig_b:
            data[off:end] = new_b
            applied += 1
        elif cur == new_b:
            already += 1
        else:
            print(
                f"[ERROR] Byte mismatch in '{label}' ({path}) @ {hex(off)}: "
                f"got={cur.hex()}, expected_orig={orig_b.hex()}, expected_new={new_b.hex()}",
                file=sys.stderr,
            )
            sys.exit(1)
    if applied > 0:
        path.write_bytes(bytes(data))
        print(f"[OK] Patched {label}: {path} (applied={applied}, already={already})")
    else:
        print(f"[OK] Already patched {label}: {path} (already={already})")
PYEOF
    fi
fi

# ------------------------------------------------------------------------------
# 3c. Inject SELinux Hardening CIL & Toggle SELinux Mode
# ------------------------------------------------------------------------------
SYS_EXT_CIL="$SYS_BASE/system_ext/etc/selinux/system_ext_sepolicy.cil"
if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Would inject $SELINUX_CIL_SRC -> $SYS_EXT_CIL (mode=$SELINUX_MODE)"
    SUMMARY_SELINUX="dry-run (mode=$SELINUX_MODE)"
elif [[ -f "$SYS_EXT_CIL" ]]; then
    python3 - "$SYS_EXT_CIL" "$SELINUX_CIL_SRC" <<'PYEOF'
import shutil
import sys
from pathlib import Path

cil_dst = Path(sys.argv[1])
cil_src = Path(sys.argv[2])

BEGIN_MARK = "; BEGIN JUDYLN_UX10_SELINUX_HARDENING"
END_MARK = "; END JUDYLN_UX10_SELINUX_HARDENING"

backup = cil_dst.with_name(cil_dst.name + ".orig")
if not backup.exists():
    shutil.copy2(cil_dst, backup)

existing = cil_dst.read_text(encoding="utf-8", errors="replace").splitlines()
cleaned = []
in_block = False
for ln in existing:
    if ln.strip() == BEGIN_MARK:
        in_block = True
        continue
    if ln.strip() == END_MARK:
        in_block = False
        continue
    if in_block:
        continue
    cleaned.append(ln)

while cleaned and cleaned[-1] == "":
    cleaned.pop()

src_lines = cil_src.read_text(encoding="utf-8", errors="replace").splitlines()
rule_cnt = sum(1 for ln in src_lines if ln.lstrip().startswith("(allow "))
block = ["", BEGIN_MARK] + src_lines + [END_MARK]
with cil_dst.open("w", encoding="utf-8", newline="\n") as fh:
    fh.write("\n".join(cleaned + block) + "\n")
print(f"[OK] Injected {rule_cnt} SELinux CIL allow-rules -> {cil_dst}")
PYEOF
    chmod 0644 "$SYS_EXT_CIL"
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SYS_EXT_CIL" 2>/dev/null || true
    fi

    python3 - "$INIT_DST" "$BUILD_PROP" "$SELINUX_MODE" <<'PYEOF'
import sys
from pathlib import Path

init_rc = Path(sys.argv[1])
build_prop = Path(sys.argv[2])
selinux_mode = sys.argv[3]

if init_rc.is_file():
    lines = init_rc.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    injected = False
    has_enforce_zero = any(
        "write /sys/fs/selinux/enforce 0" in ln and not ln.lstrip().startswith("#")
        for ln in lines
    )
    for ln in lines:
        if selinux_mode == "enforcing":
            if "write /sys/fs/selinux/enforce 0" in ln:
                continue
            out.append(ln)
        else:
            out.append(ln)
            if not has_enforce_zero and not injected and ln.strip() == "on early-init":
                out.append("    write /sys/fs/selinux/enforce 0 # [UX10-SELINUX-PERMISSIVE]")
                injected = True
    with init_rc.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(out) + "\n")
    print(f"[OK] Configured SELinux mode '{selinux_mode}' in {init_rc} (injected_enforce0={injected})")

if build_prop.is_file():
    lines = build_prop.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    seen = False
    for ln in lines:
        if ln.startswith("ro.boot.selinux="):
            out.append(f"ro.boot.selinux={selinux_mode}")
            seen = True
        else:
            out.append(ln)
    if not seen:
        out.append(f"ro.boot.selinux={selinux_mode}")
    with build_prop.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(out) + "\n")
    print(f"[OK] Set ro.boot.selinux={selinux_mode} in {build_prop}")
PYEOF

    if command -v secilc >/dev/null 2>&1 && [[ -f "$VENDOR_REF_IMG" ]]; then
        echo "[UX10-PATCH] Running offline secilc gate against $VENDOR_REF_IMG..."
        python3 "$SELINUX_VERIFY_PY" --sysroot "$SYSROOT" --vendor-img "$VENDOR_REF_IMG"
        SUMMARY_SELINUX="injected + secilc PASS (mode=$SELINUX_MODE)"
    else
        echo "[WARN] secilc or vendor_a.img missing; skipped offline secilc gate."
        SUMMARY_SELINUX="injected (secilc skipped, mode=$SELINUX_MODE)"
    fi
else
    echo "[WARN] system_ext_sepolicy.cil not found: $SYS_EXT_CIL"
    SUMMARY_SELINUX="skipped (cil absent)"
fi

# ------------------------------------------------------------------------------
# 4. Relax VINTF Framework Compatibility Matrices
# ------------------------------------------------------------------------------
VINTF_ARGS=(
    --sysroot "$SYSROOT"
    --relax-xml "$VINTF_XML_SRC"
    --install-standalone
)
if [[ "$DRY_RUN" -eq 1 ]]; then
    VINTF_ARGS+=(--dry-run)
fi

if [[ -d "$SYSROOT" ]]; then
    python3 "$VINTF_PY" "${VINTF_ARGS[@]}"
    SUMMARY_VINTF="processed (see [SUMMARY] above)"
else
    echo "[DRY-RUN] Sysroot does not exist yet; skipping VINTF XML scan."
    SUMMARY_VINTF="dry-run (sysroot absent)"
fi

# ------------------------------------------------------------------------------
# 5. Stage Display Cutout RRO Overlay & Build Reference
# ------------------------------------------------------------------------------
OVERLAY_DST_DIR="$PRODUCT_BASE/overlay"
OVERLAY_SRC_STAGE="$OVERLAY_DST_DIR/judyln_cutout_overlay_src"

if [[ -f "$CUTOUT_PREBUILT_APK" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would install prebuilt cutout RRO APK -> $OVERLAY_DST_DIR/JudylnCutoutOverlay.apk"
        SUMMARY_CUTOUT="dry-run (prebuilt APK)"
    else
        mkdir -p "$OVERLAY_DST_DIR"
        cp -f "$CUTOUT_PREBUILT_APK" "$OVERLAY_DST_DIR/JudylnCutoutOverlay.apk"
        chmod 0644 "$OVERLAY_DST_DIR/JudylnCutoutOverlay.apk"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$OVERLAY_DST_DIR/JudylnCutoutOverlay.apk" 2>/dev/null || true
        fi
        echo "[OK] Installed prebuilt cutout RRO APK -> $OVERLAY_DST_DIR/JudylnCutoutOverlay.apk"
        SUMMARY_CUTOUT="installed APK ($OVERLAY_DST_DIR/JudylnCutoutOverlay.apk)"
    fi
else
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] No prebuilt JudylnCutoutOverlay.apk found; would stage RRO template & README at $OVERLAY_SRC_STAGE"
        SUMMARY_CUTOUT="dry-run (source template staged; build with aapt2 per README)"
    else
        mkdir -p "$OVERLAY_SRC_STAGE"
        cp -rf "$CUTOUT_SRC_DIR/." "$OVERLAY_SRC_STAGE/"
        echo "[INFO] Prebuilt JudylnCutoutOverlay.apk not found; staged RRO template & docs at $OVERLAY_SRC_STAGE"
        echo "[INFO] Build APK per patches/cutout/judyln_cutout_overlay/README.md to activate notch overlay."
        SUMMARY_CUTOUT="staged source/docs ($OVERLAY_SRC_STAGE)"
    fi
fi

# ------------------------------------------------------------------------------
# 5b. Install G7 Native lge-res RRO (LCD AOD, Rear FP=0, RGB LED=2, AI Hotkey)
# ------------------------------------------------------------------------------
if [[ -f "$LGE_RES_OVERLAY_APK" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would install G7 native lge-res RRO -> $OVERLAY_DST_DIR/JudylnLgeResOverlay.apk"
        SUMMARY_LGE_RES_OV="dry-run"
    else
        mkdir -p "$OVERLAY_DST_DIR"
        cp -f "$LGE_RES_OVERLAY_APK" "$OVERLAY_DST_DIR/JudylnLgeResOverlay.apk"
        chmod 0644 "$OVERLAY_DST_DIR/JudylnLgeResOverlay.apk"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$OVERLAY_DST_DIR/JudylnLgeResOverlay.apk" 2>/dev/null || true
        fi
        echo "[OK] Installed G7 native lge-res RRO -> $OVERLAY_DST_DIR/JudylnLgeResOverlay.apk"
        SUMMARY_LGE_RES_OV="installed ($OVERLAY_DST_DIR/JudylnLgeResOverlay.apk)"
    fi
else
    echo "[WARN] Missing G7 native lge-res RRO APK: $LGE_RES_OVERLAY_APK"
    SUMMARY_LGE_RES_OV="missing"
fi

# ------------------------------------------------------------------------------
# 5c. Preinstall Via Browser (pure dex, zero native .so)
# ------------------------------------------------------------------------------
VIA_DST_DIR="$PRODUCT_BASE/app/Via"
if [[ -f "$VIA_APK_SRC" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] Would preinstall Via Browser -> $VIA_DST_DIR/Via.apk"
        SUMMARY_VIA="dry-run"
    else
        mkdir -p "$VIA_DST_DIR"
        chmod 0755 "$VIA_DST_DIR"
        cp -f "$VIA_APK_SRC" "$VIA_DST_DIR/Via.apk"
        chmod 0644 "$VIA_DST_DIR/Via.apk"
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$VIA_DST_DIR" 2>/dev/null || true
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$VIA_DST_DIR/Via.apk" 2>/dev/null || true
        fi
        echo "[OK] Preinstalled Via Browser -> $VIA_DST_DIR/Via.apk"
        SUMMARY_VIA="installed ($VIA_DST_DIR/Via.apk)"
    fi
else
    echo "[INFO] Via Browser APK not staged ($VIA_APK_SRC); skipping."
    SUMMARY_VIA="skipped (not found)"
fi

# ------------------------------------------------------------------------------
# 5d. Install Round 27 SoftAP Jar Patch & AIDL->HIDL Vibrator Bridge
#     (Prefers on-the-fly generation via patch_service_wifi.py / patch_immvibed.py;
#      falls back to pre-patched local binaries if extraction inputs are absent.)
# ------------------------------------------------------------------------------
if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Would generate/install ux10_service-wifi.jar on-the-fly from \$SYS_BASE/apex/com.android.wifi.apex via debugfs + patch_service_wifi.py"
    if [[ -n "$VENDOR_REF_IMG" && -f "$VENDOR_REF_IMG" ]]; then
        echo "[DRY-RUN] Would generate/install ux10_immvibed on-the-fly from $VENDOR_REF_IMG via debugfs + patch_immvibed.py"
    else
        echo "[DRY-RUN][WARN] No stock vendor image detected for on-the-fly immvibed patch; pass --vendor-img <path> or place artifacts/input/vendor_a.img (or run scripts/stage1_device/backup_critical.ps1)"
    fi
    echo "[DRY-RUN] Would install ux10_wifi_ap_patch.sh, ux10_vibrator_bridge, and ux10_vibrator_bridge.xml"
    SUMMARY_R27_ASSETS="dry-run"
else
    mkdir -p "$SYS_BASE/etc" "$SYS_BASE/bin" "$SYS_BASE/system_ext/bin" "$SYS_BASE/system_ext/etc/vintf/manifest"
    R27_TMP="$(mktemp -d "${TMPDIR:-/tmp}/ux10_r27_gen_XXXXXX")"
    trap 'rm -rf "${R27_TMP:-}"' EXIT

    WIFI_GEN_SRC="prebuilt-fallback"
    WIFI_APEX="$SYS_BASE/apex/com.android.wifi.apex"
    if [[ -f "$WIFI_APEX" ]] && command -v unzip >/dev/null 2>&1 && command -v debugfs >/dev/null 2>&1; then
        if unzip -q -o "$WIFI_APEX" apex_payload.img -d "$R27_TMP" 2>/dev/null \
            && [[ -f "$R27_TMP/apex_payload.img" ]] \
            && debugfs -R "dump javalib/service-wifi.jar $R27_TMP/service-wifi.jar" "$R27_TMP/apex_payload.img" >/dev/null 2>&1 \
            && [[ -s "$R27_TMP/service-wifi.jar" ]]; then
            python3 "$WIFI_AP_PATCH_PY" "$R27_TMP/service-wifi.jar" "$SYS_BASE/etc/ux10_service-wifi.jar"
            WIFI_GEN_SRC="on-the-fly"
        fi
    fi
    if [[ "$WIFI_GEN_SRC" != "on-the-fly" ]]; then
        if [[ -f "$WIFI_AP_JAR_SRC" ]]; then
            cp -f "$WIFI_AP_JAR_SRC" "$SYS_BASE/etc/ux10_service-wifi.jar"
            echo "[INFO] Used pre-patched fallback -> $WIFI_AP_JAR_SRC"
        else
            echo "[ERROR] Cannot generate ux10_service-wifi.jar (need com.android.wifi.apex + unzip + debugfs, or fallback $WIFI_AP_JAR_SRC)" >&2
            exit 1
        fi
    fi
    chmod 0644 "$SYS_BASE/etc/ux10_service-wifi.jar"

    IMMVIBED_GEN_SRC="prebuilt-fallback"
    if [[ -f "$VENDOR_REF_IMG" ]] && command -v debugfs >/dev/null 2>&1; then
        if debugfs -R "dump bin/immvibed $R27_TMP/immvibed" "$VENDOR_REF_IMG" >/dev/null 2>&1 \
            && [[ -s "$R27_TMP/immvibed" ]]; then
            python3 "$IMMVIBED_PATCH_PY" "$R27_TMP/immvibed" "$SYS_BASE/etc/ux10_immvibed"
            IMMVIBED_GEN_SRC="on-the-fly"
        fi
    fi
    if [[ "$IMMVIBED_GEN_SRC" != "on-the-fly" ]]; then
        if [[ -f "$IMMVIBED_PATCHED_SRC" ]]; then
            cp -f "$IMMVIBED_PATCHED_SRC" "$SYS_BASE/etc/ux10_immvibed"
            echo "[INFO] Used pre-patched fallback -> $IMMVIBED_PATCHED_SRC"
        else
            echo "[ERROR] Cannot generate ux10_immvibed on-the-fly (vendor image not found or debugfs missing)." >&2
            echo "[HINT] Pass --vendor-img /path/to/vendor_a.img, or place stock G7 Android 10 vendor_a.img at artifacts/input/vendor_a.img (or run scripts/stage1_device/backup_critical.ps1)." >&2
            exit 1
        fi
    fi
    chmod 0755 "$SYS_BASE/etc/ux10_immvibed"

    rm -rf "$R27_TMP"
    trap - EXIT

    cp -f "$WIFI_AP_SCRIPT_SRC" "$SYS_BASE/bin/ux10_wifi_ap_patch.sh"
    chmod 0755 "$SYS_BASE/bin/ux10_wifi_ap_patch.sh"
    cp -f "$VIB_BRIDGE_BIN_SRC" "$SYS_BASE/system_ext/bin/ux10_vibrator_bridge"
    chmod 0755 "$SYS_BASE/system_ext/bin/ux10_vibrator_bridge"
    cp -f "$VIB_BRIDGE_XML_SRC" "$SYS_BASE/system_ext/etc/vintf/manifest/ux10_vibrator_bridge.xml"
    chmod 0644 "$SYS_BASE/system_ext/etc/vintf/manifest/ux10_vibrator_bridge.xml"
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SYS_BASE/etc/ux10_service-wifi.jar" 2>/dev/null || true
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SYS_BASE/bin/ux10_wifi_ap_patch.sh" 2>/dev/null || true
        setfattr -n security.selinux -v "u:object_r:ux10_vibrator_bridge_exec:s0" "$SYS_BASE/system_ext/bin/ux10_vibrator_bridge" 2>/dev/null || true
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SYS_BASE/system_ext/etc/vintf/manifest/ux10_vibrator_bridge.xml" 2>/dev/null || true
        setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SYS_BASE/etc/ux10_immvibed" 2>/dev/null || true
    fi
    SYS_EXT_FC="$SYS_BASE/system_ext/etc/selinux/system_ext_file_contexts"
    if [[ -f "$SYS_EXT_FC" ]] && ! grep -q '^/system/system_ext/bin/ux10_vibrator_bridge[[:space:]]' "$SYS_EXT_FC"; then
        printf '/system/system_ext/bin/ux10_vibrator_bridge\tu:object_r:ux10_vibrator_bridge_exec:s0\n' >> "$SYS_EXT_FC"
    fi
    echo "[OK] Installed R27 SoftAP patch ($WIFI_GEN_SRC) + immvibed ($IMMVIBED_GEN_SRC) + vibrator bridge into $SYS_BASE"
    SUMMARY_R27_ASSETS="installed (wifi=$WIFI_GEN_SRC, immvibed=$IMMVIBED_GEN_SRC, bridge=prebuilt)"
fi

# ------------------------------------------------------------------------------
# Final Patch Summary
# ------------------------------------------------------------------------------
echo "=============================================================================="
echo "[UX10-PATCH SUMMARY]"
echo "  Profile              : $PROFILE"
echo "  Build Type           : $BUILD_TYPE"
echo "  SELinux Mode         : $SELINUX_MODE"
echo "  Prop files patched   : $SUMMARY_PROPS"
echo "  Init RC              : $SUMMARY_INIT"
echo "  StrongBox XML muted  : $SUMMARY_STRONGBOX"
echo "  SELinux hardening    : $SUMMARY_SELINUX"
echo "  VINTF relaxation     : $SUMMARY_VINTF"
echo "  Cutout RRO overlay   : $SUMMARY_CUTOUT"
echo "  G7 lge-res RRO       : $SUMMARY_LGE_RES_OV"
echo "  Via Browser          : $SUMMARY_VIA"
echo "  R27 SoftAP/Vibrator  : $SUMMARY_R27_ASSETS"
echo "  Keystore2/FBE docs   : patches/keystore2/README.md"
echo "=============================================================================="
