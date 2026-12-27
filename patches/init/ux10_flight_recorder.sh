#!/system/bin/busybox sh
# LG G7 ThinQ (LM-G710VM / judyln) - Static BusyBox Early-Boot Flight Recorder
# Runs completely independent of /apex/com.android.runtime/bin/linker64 so it
# survives apexd-bootstrap / boringssl_self_test / bpfloader failures.
# Writes bounded diagnostic snapshots to unencrypted ext4 /mnt/vendor/power
# (/dev/block/bootdevice/by-name/power, /dev/block/sda8) so boot traces survive
# cold-boot A/B fallback to slot _a. Never formats any partition or alters LG files.

BB="/system/bin/busybox"
LOG_DIR="/mnt/vendor/power"
ALT_LOG_DIR="/dev/ux10_power"
MAX_BYTES=2097152
LOCK_FILE="/dev/.ux10_flight_recorder.started"

kmsg() {
    echo "[UX10-POC] flight_recorder: $*" > /dev/kmsg 2>/dev/null || true
}

gp() {
    if [ -x /system/bin/getprop ]; then
        /system/bin/getprop "$1" 2>/dev/null || true
    fi
}

# Avoid clobbering trace if re-triggered later in the same boot
if [ -e "${LOCK_FILE}" ]; then
    kmsg "already started in this boot, skipping re-entry"
    exit 0
fi
echo "started" > "${LOCK_FILE}" 2>/dev/null || true

kmsg "launched via static busybox (pid=$$)"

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
    kmsg "power block device not found after 8s wait"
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
    kmsg "failed to mount ${POWER_DEV} rw on ${LOG_DIR} or ${ALT_LOG_DIR}"
    exit 0
fi

LOG_FILE="${MOUNT_TARGET}/ux10_boot_b_trace.txt"
kmsg "mounted ${POWER_DEV} at ${MOUNT_TARGET}, writing ${LOG_FILE}"

# Snapshot 0: immediate flush right after mount (survives fast crash/reboot)
{
    echo "============================================================"
    echo "[UX10-POC] STATIC FLIGHT RECORDER START (SNAPSHOT 0)"
    echo "DATE: $("${BB}" date 2>/dev/null || echo unknown)"
    echo "POWER_DEV: ${POWER_DEV}"
    echo "MOUNT_TARGET: ${MOUNT_TARGET}"
    echo "CMDLINE: $("${BB}" cat /proc/cmdline 2>/dev/null || echo unknown)"
    echo "SLOT_PROP: $(gp ro.boot.slot_suffix)"
    echo "ANDROID_PROP: $(gp ro.build.version.release)"
    echo "FINGERPRINT_PROP: $(gp ro.build.fingerprint)"
    echo "SELINUX_ENFORCE: $("${BB}" cat /sys/fs/selinux/enforce 2>/dev/null || echo unknown)"
    echo "--- /dev/block (top 40) ---"
    "${BB}" ls -la /dev/block /dev/block/bootdevice/by-name 2>&1 | "${BB}" head -n 40
    echo "--- dmesg snapshot 0 (tail 300) ---"
    "${BB}" dmesg 2>&1 | "${BB}" tail -n 300
    echo "============================================================"
} > "${LOG_FILE}" 2>&1
"${BB}" sync

i=1
while [ "${i}" -le 20 ]; do
    cur_sz="$("${BB}" wc -c < "${LOG_FILE}" 2>/dev/null || echo 0)"
    if [ "${cur_sz:-0}" -ge "${MAX_BYTES}" ]; then
        echo "[UX10-POC] flight_recorder: reached ${MAX_BYTES} bytes cap, stopping" >> "${LOG_FILE}" 2>&1
        "${BB}" sync
        break
    fi

    {
        echo ""
        echo "----- SNAPSHOT ${i}/20 @ $("${BB}" date 2>/dev/null || echo unknown) -----"
        echo "ro.boot.slot_suffix=$(gp ro.boot.slot_suffix)"
        echo "ro.build.version.release=$(gp ro.build.version.release)"
        echo "ro.apex.updatable=$(gp ro.apex.updatable)"
        echo "apexd.status=$(gp apexd.status)"
        echo "sys.usb.configfs=$(gp sys.usb.configfs)"
        echo "sys.usb.controller=$(gp sys.usb.controller)"
        echo "sys.usb.config=$(gp sys.usb.config)"
        echo "sys.usb.state=$(gp sys.usb.state)"
        echo "sys.usb.ffs.ready=$(gp sys.usb.ffs.ready)"
        echo "sys.boot_completed=$(gp sys.boot_completed)"
        echo "init.svc.ueventd=$(gp init.svc.ueventd)"
        echo "init.svc.apexd=$(gp init.svc.apexd)"
        echo "init.svc.apexd-bootstrap=$(gp init.svc.apexd-bootstrap)"
        echo "init.svc.bpfloader=$(gp init.svc.bpfloader)"
        echo "init.svc.adbd=$(gp init.svc.adbd)"
        echo "init.svc.zygote=$(gp init.svc.zygote)"
        echo "init.svc.surfaceflinger=$(gp init.svc.surfaceflinger)"
        echo "init.svc.vold=$(gp init.svc.vold)"
        echo "init.svc.keystore2=$(gp init.svc.keystore2)"
        echo "--- /apex ---"
        "${BB}" ls -la /apex 2>&1 | "${BB}" head -n 40
        if [ "${i}" -eq 1 ] || [ "${i}" -eq 3 ]; then
            echo "--- /apex/com.android.vndk.v29 ---"
            "${BB}" ls -la /apex/com.android.vndk.v29 2>&1 | "${BB}" head -n 20
            echo "--- /linkerconfig ---"
            "${BB}" ls -la /linkerconfig 2>&1 | "${BB}" head -n 30
        fi
        if [ "${i}" -eq 1 ] || [ "${i}" -eq 3 ] || [ "${i}" -eq 6 ]; then
            echo "--- mount ---"
            "${BB}" mount 2>&1 | "${BB}" head -n 60
        fi
        echo "--- ps ---"
        "${BB}" ps 2>&1 | "${BB}" head -n 80
        echo "--- dmesg (tail 250) ---"
        "${BB}" dmesg 2>&1 | "${BB}" tail -n 250
        if [ -x /system/bin/logcat ]; then
            echo "--- logcat (tail 300) ---"
            /system/bin/logcat -b all -d -v threadtime 2>&1 | "${BB}" tail -n 300 || true
        fi
    } >> "${LOG_FILE}" 2>&1
    "${BB}" sync

    if [ "$(gp sys.boot_completed)" = "1" ]; then
        echo "[UX10-POC] flight_recorder: sys.boot_completed=1 reached at snapshot ${i}" >> "${LOG_FILE}" 2>&1
        "${BB}" sync
        break
    fi

    i=$((i + 1))
    "${BB}" sleep 3
done

kmsg "complete"
"${BB}" sync
exit 0
