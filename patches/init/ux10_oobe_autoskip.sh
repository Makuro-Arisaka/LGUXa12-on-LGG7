#!/system/bin/busybox sh
# LG G7 ThinQ (LM-G710VM / judyln) - Auto-skip OOBE/SetupWizard on RAM-ext4 /data boots
# Runs once on sys.boot_completed=1 so fresh RAM /data lands directly on LG UX 10 Home.
# Strict LF line endings.

BB="/system/bin/busybox"

kmsg() {
    echo "[UX10-POC] oobe: $*" > /dev/kmsg 2>/dev/null || true
}

PROV="$(/system/bin/settings get global device_provisioned 2>/dev/null || true)"
SETUP="$(/system/bin/settings get secure user_setup_complete 2>/dev/null || true)"

if [ "${PROV}" = "1" ] && [ "${SETUP}" = "1" ]; then
    kmsg "already provisioned, skipping"
    exit 0
fi

kmsg "auto-provisioning RAM /data (was device_provisioned=${PROV}, user_setup_complete=${SETUP})"
/system/bin/settings put global device_provisioned 1 2>/dev/null || true
/system/bin/settings put secure user_setup_complete 1 2>/dev/null || true
/system/bin/pm disable com.google.android.setupwizard >/dev/kmsg 2>&1 || true
/system/bin/pm disable com.android.LGSetupWizard >/dev/kmsg 2>&1 || true
/system/bin/am start -a android.intent.action.MAIN -c android.intent.category.HOME >/dev/kmsg 2>&1 || true
kmsg "auto-provision complete"
exit 0
