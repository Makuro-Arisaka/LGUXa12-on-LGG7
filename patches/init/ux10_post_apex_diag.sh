#!/system/bin/busybox sh
# LG G7 ThinQ (LM-G710VM / judyln) - Post-APEX Default-Namespace Diagnostics
# Triggered on `property:apexd.status=ready` (after enter_default_mount_ns) so it
# inspects the real default mount namespace (/apex/com.android.adbd, /data, loopN).
# Writes bounded snapshots to /mnt/vendor/power/ux10_boot_b_post_apex.txt (cap 3 MiB).
# Never formats any partition or alters LG files. Strict LF line endings.

BB="/system/bin/busybox"
LOG_DIR="/mnt/vendor/power"
ALT_LOG_DIR="/dev/ux10_power"
MAX_BYTES=3145728
LOCK_FILE="/dev/.ux10_post_apex_diag.started"

kmsg() {
    echo "[UX10-POC] post_apex_diag: $*" > /dev/kmsg 2>/dev/null || true
}

gp() {
    if [ -x /system/bin/getprop ]; then
        /system/bin/getprop "$1" 2>/dev/null || true
    fi
}

if [ -e "${LOCK_FILE}" ]; then
    kmsg "already started in this boot, skipping re-entry"
    exit 0
fi
echo "started" > "${LOCK_FILE}" 2>/dev/null || true

kmsg "launched in default namespace (pid=$$)"

POWER_DEV=""
tries=0
while [ "${tries}" -lt 16 ]; do
    for cand in /dev/block/bootdevice/by-name/power /dev/block/by-name/power /dev/block/sda8; do
        if [ -b "${cand}" ] || [ -e "${cand}" ]; then
            POWER_DEV="${cand}"
            break 2
        fi
    done
    tries=$((tries + 1))
    "${BB}" usleep 500000 2>/dev/null || "${BB}" sleep 1
done

if [ -z "${POWER_DEV}" ]; then
    kmsg "power block device not found"
    exit 0
fi

MOUNT_TARGET=""
if "${BB}" grep -q " ${LOG_DIR} " /proc/mounts 2>/dev/null; then
    MOUNT_TARGET="${LOG_DIR}"
else
    "${BB}" mkdir -p "${LOG_DIR}" 2>/dev/null || true
    if "${BB}" mount -t ext4 -o rw,noatime "${POWER_DEV}" "${LOG_DIR}" 2>/dev/null; then
        MOUNT_TARGET="${LOG_DIR}"
    elif "${BB}" grep -q " ${LOG_DIR} " /proc/mounts 2>/dev/null; then
        MOUNT_TARGET="${LOG_DIR}"
    else
        "${BB}" mkdir -p "${ALT_LOG_DIR}" 2>/dev/null || true
        if "${BB}" mount -t ext4 -o rw,noatime "${POWER_DEV}" "${ALT_LOG_DIR}" 2>/dev/null; then
            MOUNT_TARGET="${ALT_LOG_DIR}"
        fi
    fi
fi

if [ -z "${MOUNT_TARGET}" ]; then
    kmsg "failed to mount ${POWER_DEV} rw"
    exit 0
fi

LOG_FILE="${MOUNT_TARGET}/ux10_boot_b_post_apex.txt"
kmsg "writing ${LOG_FILE}"

# Snapshot 0: default-namespace apex, usb-ffs, mount, and property overview
{
    echo "============================================================"
    echo "[UX10-POC] POST-APEX DEFAULT-NS DIAG START (T+0s)"
    echo "DATE: $("${BB}" date 2>/dev/null || echo unknown)"
    echo "--- /apex ---"
    "${BB}" ls -la /apex 2>&1
    echo "--- /apex/com.android.adbd ---"
    "${BB}" ls -la /apex/com.android.adbd 2>&1
    echo "--- /apex/com.android.adbd/bin ---"
    "${BB}" ls -la /apex/com.android.adbd/bin 2>&1
    echo "--- /dev/usb-ffs/adb ---"
    "${BB}" ls -la /dev/usb-ffs/adb 2>&1
    echo "--- /config/usb_gadget/g1 ---"
    "${BB}" ls -la /config/usb_gadget/g1 2>&1
    echo "--- mount (apex|data|loop|ffs) ---"
    "${BB}" mount 2>&1 | "${BB}" grep -E 'apex|data|loop|ffs'
    echo "--- getprop (usb|adb|apex|boot|crypto|lge.property) ---"
    if [ -x /system/bin/getprop ]; then
        /system/bin/getprop 2>&1 | "${BB}" grep -E 'usb|adb|apex|boot|crypto|lge\.property'
    fi
    echo "============================================================"
} > "${LOG_FILE}" 2>&1
"${BB}" sync

dump_snapshot() {
    tag="$1"
    cur_sz="$("${BB}" wc -c < "${LOG_FILE}" 2>/dev/null || echo 0)"
    if [ "${cur_sz:-0}" -ge "${MAX_BYTES}" ]; then
        echo "[UX10-POC] post_apex_diag: reached ${MAX_BYTES} bytes cap, stopping" >> "${LOG_FILE}" 2>&1
        "${BB}" sync
        exit 0
    fi
    {
        echo ""
        echo "----- SNAPSHOT ${tag} @ $("${BB}" date 2>/dev/null || echo unknown) -----"
        echo "init.svc.adbd=$(gp init.svc.adbd)"
        echo "init.svc.zygote=$(gp init.svc.zygote)"
        echo "init.svc.vendor.lge-property-hal-2-0=$(gp init.svc.vendor.lge-property-hal-2-0)"
        echo "init.svc.vendor.lge-bootproperty-hal-1-0=$(gp init.svc.vendor.lge-bootproperty-hal-1-0)"
        echo "init.svc.vendor.cdsprpcd=$(gp init.svc.vendor.cdsprpcd)"
        echo "sys.usb.configfs=$(gp sys.usb.configfs)"
        echo "sys.usb.controller=$(gp sys.usb.controller)"
        echo "sys.usb.config=$(gp sys.usb.config)"
        echo "sys.usb.state=$(gp sys.usb.state)"
        echo "sys.usb.ffs.ready=$(gp sys.usb.ffs.ready)"
        echo "sys.boot_completed=$(gp sys.boot_completed)"
        echo "--- userspace ps ---"
        "${BB}" ps 2>&1 | "${BB}" grep -v '\[' | "${BB}" head -n 140
        echo "--- lshal (property|keymaster|composer|audio|boot|hwcomposer) ---"
        if [ -x /system/bin/lshal ]; then
            /system/bin/lshal 2>&1 | "${BB}" grep -i -E 'property|keymaster|composer|audio|boot|hwcomposer' | "${BB}" head -n 80
        else
            echo "lshal missing"
        fi
        echo "--- service list (top 90) ---"
        if [ -x /system/bin/service ]; then
            /system/bin/service list 2>&1 | "${BB}" head -n 90
        else
            echo "service missing"
        fi
        echo "--- logcat filtered (main,system,crash tail 350) ---"
        if [ -x /system/bin/logcat ]; then
            /system/bin/logcat -b main,system,crash -d -v threadtime 2>&1 \
                | "${BB}" grep -v -E 'cdsprpcd|fastrpc_apps_user|avc: denied|CamX|qti_rmnet' \
                | "${BB}" tail -n 350
        fi
        echo "--- /data/anr ---"
        "${BB}" ls -lt /data/anr 2>&1 | "${BB}" head -n 10
        latest_anr="$("${BB}" ls -t /data/anr 2>/dev/null | "${BB}" head -n 1)"
        if [ -n "${latest_anr}" ] && [ -f "/data/anr/${latest_anr}" ]; then
            echo ">>> tail /data/anr/${latest_anr} <<<"
            "${BB}" tail -n 80 "/data/anr/${latest_anr}" 2>&1
        fi
        echo "--- /data/tombstones ---"
        "${BB}" ls -lt /data/tombstones 2>&1 | "${BB}" head -n 10
        latest_ts="$("${BB}" ls -t /data/tombstones 2>/dev/null | "${BB}" head -n 1)"
        if [ -n "${latest_ts}" ] && [ -f "/data/tombstones/${latest_ts}" ]; then
            echo ">>> tail /data/tombstones/${latest_ts} <<<"
            "${BB}" tail -n 80 "/data/tombstones/${latest_ts}" 2>&1
        fi
    } >> "${LOG_FILE}" 2>&1
    "${BB}" sync
}

dump_snapshot "T+0s"
"${BB}" sleep 12
dump_snapshot "T+12s"
"${BB}" sleep 18
dump_snapshot "T+30s"
"${BB}" sleep 30
dump_snapshot "T+60s"
"${BB}" sleep 45
dump_snapshot "T+105s"
"${BB}" sleep 20
dump_snapshot "T+125s"

kmsg "complete"
"${BB}" sync
exit 0
