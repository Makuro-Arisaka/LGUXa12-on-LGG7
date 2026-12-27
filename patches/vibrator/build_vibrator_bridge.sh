#!/usr/bin/env bash
# Builds the Bionic AArch64 AIDL->HIDL vibrator bridge (ux10_vibrator_bridge).
# Override defaults with:
#   ANDROID_VIB_SYSROOT=/path/to/a12/lib64 CXX=clang++ LD_LLD=ld.lld bash build_vibrator_bridge.sh
# Required libraries come from the unpacked donor Android 12 /system/lib64
# (and com.android.runtime APEX bionic libs where applicable).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/ux10_vibrator_bridge.cpp"
OUT="$SCRIPT_DIR/ux10_vibrator_bridge"
SYSROOT="${ANDROID_VIB_SYSROOT:-/tmp/android_vib_sysroot/lib64}"
CXX="${CXX:-$(command -v clang++-19 || command -v clang++ || true)}"
LD_LLD="${LD_LLD:-$(command -v ld.lld-19 || command -v ld.lld || true)}"
OBJ="/tmp/ux10_vibrator_bridge.o"

if [[ -z "$CXX" || -z "$LD_LLD" ]]; then
    echo "[ERROR] clang++ and ld.lld are required (install clang + lld or set CXX/LD_LLD)." >&2
    exit 1
fi

for lib in libbinder_ndk.so libhidlbase.so libutils.so liblog.so libc.so libm.so libdl.so; do
    if [[ ! -f "$SYSROOT/$lib" ]]; then
        echo "[ERROR] Missing sysroot library: $SYSROOT/$lib" >&2
        echo "[HINT] Populate these 7 AArch64 .so files from donor A12 /system/lib64 and set ANDROID_VIB_SYSROOT." >&2
        exit 1
    fi
done

"$CXX" \
    --target=aarch64-linux-android31 \
    -O2 \
    -fPIE \
    -fno-exceptions \
    -fno-rtti \
    -fno-stack-protector \
    -nostdlib \
    -nostdlib++ \
    -Wall -Wextra -Werror \
    -c "$SRC" \
    -o "$OBJ"

"$LD_LLD" \
    --dynamic-linker=/system/bin/linker64 \
    -pie \
    -z now \
    -z relro \
    -e _start \
    -L"$SYSROOT" \
    -o "$OUT" \
    "$OBJ" \
    -lbinder_ndk \
    -lhidlbase \
    -lutils \
    -llog \
    -lc \
    -lm \
    -ldl

rm -f "$OBJ"
echo "[OK] Built $OUT ($(stat -c '%s' "$OUT") B, sha256=$(sha256sum "$OUT" | awk '{print $1}'))"
readelf -d "$OUT" | grep -E 'NEEDED|INTERP' || true
