#!/system/bin/sh
# Bind-mount patched service-wifi.jar (routes SoftAP to AOSP HostapdHal @1.0/@1.1)
# Runs synchronously from `on lapex-mount` before zygote/system_server start.
# Strict LF line endings.

BB="/system/bin/busybox"
SRC="/system/etc/ux10_service-wifi.jar"
DST="/apex/com.android.wifi/javalib/service-wifi.jar"
STAMP="/data/dalvik-cache/.ux10_wifi_r28_cleared"

if [ ! -f "$SRC" ] || [ ! -f "$DST" ]; then
    echo "[UX10-WIFI-AP] missing src or dst; skipping" > /dev/kmsg
    exit 0
fi

if ! "$BB" grep -q " $DST " /proc/mounts 2>/dev/null; then
    if "$BB" mount -o bind "$SRC" "$DST"; then
        echo "[UX10-WIFI-AP] bind-mounted $SRC -> $DST" > /dev/kmsg
    else
        echo "[UX10-WIFI-AP] ERROR bind-mounting $SRC -> $DST" > /dev/kmsg
        exit 1
    fi
fi

if [ ! -f "$STAMP" ]; then
    "$BB" rm -f /data/dalvik-cache/arm64/apex@com.android.wifi@javalib@service-wifi.jar@classes.* 2>/dev/null || true
    "$BB" touch "$STAMP" 2>/dev/null || true
fi

exit 0
