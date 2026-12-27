#!/system/bin/busybox sh
# LG G7 ThinQ (LM-G710VM / judyln) - Persistent Real Userdata (sda26) & Overlay Setup
# Runs synchronously from `on early-fs` (before vendor `mount_all --early/--late`)
# to:
#   1. Mount a tiny 16 MiB tmpfs strictly to hold bind-mounted fstab/audio configs
#      (never writes to /vendor on disk).
#   2. One-time-format real UFS userdata (/dev/block/bootdevice/by-name/userdata -> sda26)
#      as unencrypted ext4 (LABEL=ux10_data) ONLY if not already labeled ux10_data.
#      HARD GUARD: strictly requires /dev/block/sd* and rejects mmcblk* (never touches TF card).
#   3. Bind-mount rewritten /vendor/etc/fstab.judyln (unencrypted /data, strip formattable
#      on all shared partitions) and fixed audio_policy_configuration.xml.
# Strict LF line endings.

BB="/system/bin/busybox"
SANDBOX_DIR="/dev/ux10_ramdata"
FSTAB_SRC="/vendor/etc/fstab.judyln"
FSTAB_OVERRIDE="${SANDBOX_DIR}/fstab.judyln"
READY_FILE="${SANDBOX_DIR}/.ready"
TMPFS_OPTS="size=16M,mode=0700"
DATA_LABEL="ux10_data"
DATA_BYNAME="/dev/block/bootdevice/by-name/userdata"

kmsg() {
    echo "[UX10-POC] userdata: $*" > /dev/kmsg 2>/dev/null || true
}

if [ -f "${READY_FILE}" ]; then
    kmsg "already initialized, skipping"
    exit 0
fi

kmsg "initializing persistent userdata & fstab/audio bind-mounts"

if [ ! -f "${FSTAB_SRC}" ]; then
    kmsg "ERROR: missing ${FSTAB_SRC}, aborting override"
    exit 0
fi

"${BB}" mkdir -p "${SANDBOX_DIR}" 2>/dev/null || exit 0
if ! "${BB}" grep -q " ${SANDBOX_DIR} " /proc/mounts 2>/dev/null; then
    if ! "${BB}" mount -t tmpfs -o "${TMPFS_OPTS}" tmpfs "${SANDBOX_DIR}" 2>/dev/null; then
        kmsg "ERROR: failed to mount tmpfs at ${SANDBOX_DIR}"
        exit 0
    fi
fi

# Bind-mount fixed AudioPolicy XML first (strip legacy mirrorlink include that fails A12 XML deserialization)
AUDIO_POLICY_SRC="/vendor/etc/audio/audio_policy_configuration.xml"
AUDIO_POLICY_OVERRIDE="${SANDBOX_DIR}/audio_policy_configuration.xml"
if [ -f "${AUDIO_POLICY_SRC}" ] && "${BB}" grep -q "mirrorlink_audio_policy_configuration.xml" "${AUDIO_POLICY_SRC}" 2>/dev/null; then
    "${BB}" grep -v "mirrorlink_audio_policy_configuration.xml" "${AUDIO_POLICY_SRC}" > "${AUDIO_POLICY_OVERRIDE}" 2>/dev/null || true
    if [ -s "${AUDIO_POLICY_OVERRIDE}" ]; then
        "${BB}" chmod 0644 "${AUDIO_POLICY_OVERRIDE}" 2>/dev/null || true
        "${BB}" chcon u:object_r:vendor_configs_file:s0 "${AUDIO_POLICY_OVERRIDE}" 2>/dev/null || true
        if "${BB}" mount --bind "${AUDIO_POLICY_OVERRIDE}" "${AUDIO_POLICY_SRC}" 2>/dev/null; then
            kmsg "bind-mounted fixed audio_policy_configuration.xml (stripped mirrorlink include)"
        else
            kmsg "WARN: failed to bind-mount fixed audio_policy_configuration.xml"
        fi
    fi
fi

# Bind-mount patched immvibed (Android release cap "10" -> "99") before late_start
IMMVIBED_SRC="/system/etc/ux10_immvibed"
IMMVIBED_DST="/vendor/bin/immvibed"
IMMVIBED_OVERRIDE="${SANDBOX_DIR}/immvibed"
if [ -f "${IMMVIBED_SRC}" ] && [ -f "${IMMVIBED_DST}" ]; then
    if "${BB}" cp -f "${IMMVIBED_SRC}" "${IMMVIBED_OVERRIDE}" 2>/dev/null; then
        "${BB}" chmod 0755 "${IMMVIBED_OVERRIDE}" 2>/dev/null || true
        "${BB}" chcon u:object_r:immvibed_exec:s0 "${IMMVIBED_OVERRIDE}" 2>/dev/null || true
        if "${BB}" mount --bind "${IMMVIBED_OVERRIDE}" "${IMMVIBED_DST}" 2>/dev/null; then
            kmsg "bind-mounted patched immvibed -> ${IMMVIBED_DST}"
        else
            kmsg "WARN: failed to bind-mount patched immvibed -> ${IMMVIBED_DST}"
        fi
    fi
fi

# Resolve real block device behind userdata symlink
DATA_REAL="$("${BB}" readlink -f "${DATA_BYNAME}" 2>/dev/null || true)"
if [ -z "${DATA_REAL}" ] || [ ! -b "${DATA_REAL}" ]; then
    for cand in /dev/block/platform/soc/*/by-name/userdata; do
        if [ -e "${cand}" ]; then
            DATA_REAL="$("${BB}" readlink -f "${cand}" 2>/dev/null || true)"
            if [ -n "${DATA_REAL}" ] && [ -b "${DATA_REAL}" ]; then
                DATA_BYNAME="${cand}"
                break
            fi
        fi
    done
fi

# HARD TF-CARD GUARD: strictly require UFS /dev/block/sd* and forbid mmcblk*
DATA_SAFE=0
if [ -n "${DATA_REAL}" ] && [ -b "${DATA_REAL}" ]; then
    case "${DATA_REAL}" in
        *mmcblk*)
            kmsg "FATAL-GUARD: refusing mmcblk device (${DATA_REAL}) - TF card protected!"
            DATA_SAFE=0
            ;;
        /dev/block/sd*)
            DATA_SAFE=1
            kmsg "verified UFS userdata target: ${DATA_BYNAME} -> ${DATA_REAL}"
            ;;
        *)
            kmsg "FATAL-GUARD: unexpected userdata target (${DATA_REAL}), refusing format"
            DATA_SAFE=0
            ;;
    esac
else
    kmsg "ERROR: userdata block device not found (by-name=${DATA_BYNAME}, real=${DATA_REAL})"
fi

if [ "${DATA_SAFE}" -eq 1 ]; then
    ALREADY_FORMATTED=0
    BLKID_OUT=""
    if [ -x /system/bin/blkid ]; then
        BLKID_OUT="$(/system/bin/blkid "${DATA_REAL}" 2>/dev/null || true)"
    fi
    if echo "${BLKID_OUT}" | "${BB}" grep -q "TYPE=\"ext4\"" && echo "${BLKID_OUT}" | "${BB}" grep -q "LABEL=\"${DATA_LABEL}\""; then
        ALREADY_FORMATTED=1
    elif [ -x /system/bin/tune2fs ]; then
        if /system/bin/tune2fs -l "${DATA_REAL}" 2>/dev/null | "${BB}" grep -q "Filesystem volume name:[[:space:]]*${DATA_LABEL}$"; then
            ALREADY_FORMATTED=1
        fi
    fi

    if [ "${ALREADY_FORMATTED}" -eq 1 ]; then
        kmsg "persistent ext4 (LABEL=${DATA_LABEL}) detected on ${DATA_REAL}, preserving data"
    else
        kmsg "first-time setup: formatting ${DATA_REAL} as unencrypted ext4 (LABEL=${DATA_LABEL}, UFS only)"
        FMT_OK=0
        if [ -x /system/bin/mke2fs ]; then
            if /system/bin/mke2fs -t ext4 -F -b 4096 -m 1 -L "${DATA_LABEL}" -O ^metadata_csum -E lazy_itable_init=1,lazy_journal_init=1,nodiscard "${DATA_REAL}" >/dev/kmsg 2>&1; then
                FMT_OK=1
                kmsg "formatted ${DATA_REAL} via /system/bin/mke2fs"
            else
                kmsg "ERROR: /system/bin/mke2fs failed on ${DATA_REAL}"
            fi
        else
            kmsg "ERROR: /system/bin/mke2fs not executable"
        fi
        if [ "${FMT_OK}" -eq 1 ] && [ -x /system/bin/tune2fs ]; then
            if /system/bin/tune2fs -l "${DATA_REAL}" 2>/dev/null | "${BB}" grep -q "Filesystem volume name:[[:space:]]*${DATA_LABEL}$"; then
                kmsg "verified volume label ${DATA_LABEL} on ${DATA_REAL}"
            else
                kmsg "WARN: could not confirm label ${DATA_LABEL} via tune2fs on ${DATA_REAL}"
            fi
        fi
    fi
fi

# Rewrite /vendor/etc/fstab.judyln:
#  1. Mount /data from real /dev/block/bootdevice/by-name/userdata as unencrypted ext4
#     (strip forceencrypt/fileencryption/encryptable/metadata_encryption/keydirectory/
#      wrappedkey/formattable/quota/reservedsize/checkpoint).
#  2. Strip formattable from all other entries so shared partitions (incl. sda8 power,
#     drm, persdata) are never reformatted by Android 12 mount_all/fsck.
"${BB}" awk -v datadev="/dev/block/bootdevice/by-name/userdata" '
/^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
{
    src = $1; mnt = $2; fstype = $3; mntflags = $4; fsmgr = $5
    if (NF < 5) { print; next }

    n = split(fsmgr, arr, ",")
    out = ""
    if (mnt == "/data") {
        for (i = 1; i <= n; i++) {
            f = arr[i]
            if (f == "" ||
                f == "formattable" ||
                f == "quota" ||
                f ~ /^forceencrypt=/ ||
                f ~ /^encryptable=/ ||
                f ~ /^fileencryption=/ ||
                f ~ /^metadata_encryption=/ ||
                f ~ /^keydirectory=/ ||
                f ~ /^wrappedkey/ ||
                f ~ /^reservedsize=/ ||
                f ~ /^checkpoint=/) {
                continue
            }
            out = (out == "" ? f : out "," f)
        }
        if (out == "") out = "latemount,wait,check"
        print datadev "\t" mnt "\t" fstype "\t" mntflags "\t" out
    } else {
        for (i = 1; i <= n; i++) {
            f = arr[i]
            if (f == "" || f == "formattable") continue
            out = (out == "" ? f : out "," f)
        }
        if (out == "") out = "defaults"
        print src "\t" mnt "\t" fstype "\t" mntflags "\t" out
    }
}
' "${FSTAB_SRC}" > "${FSTAB_OVERRIDE}"

if [ ! -s "${FSTAB_OVERRIDE}" ] || ! "${BB}" grep -q "^/dev/block/bootdevice/by-name/userdata[[:space:]]" "${FSTAB_OVERRIDE}" 2>/dev/null; then
    kmsg "ERROR: generated ${FSTAB_OVERRIDE} missing /data entry for userdata"
    exit 0
fi

"${BB}" chmod 0644 "${FSTAB_OVERRIDE}" 2>/dev/null || true
"${BB}" chcon u:object_r:vendor_configs_file:s0 "${FSTAB_OVERRIDE}" 2>/dev/null || true

if ! "${BB}" mount --bind "${FSTAB_OVERRIDE}" "${FSTAB_SRC}" 2>/dev/null; then
    kmsg "ERROR: bind-mount failed (${FSTAB_OVERRIDE} -> ${FSTAB_SRC})"
    exit 0
fi

echo "data_real=${DATA_REAL} label=${DATA_LABEL}" > "${READY_FILE}" 2>/dev/null || true
kmsg "bind-mounted overridden fstab -> ${FSTAB_SRC} (persistent /data=${DATA_REAL}, label=${DATA_LABEL})"
exit 0
