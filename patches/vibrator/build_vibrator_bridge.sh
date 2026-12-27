#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/ux10_vibrator_bridge.cpp"
OUT="$SCRIPT_DIR/ux10_vibrator_bridge"
SYSROOT="/tmp/android_vib_sysroot/lib64"
OBJ="/tmp/ux10_vibrator_bridge.o"

for lib in libbinder_ndk.so libhidlbase.so libutils.so liblog.so libc.so libm.so libdl.so; do
    if [[ ! -f "$SYSROOT/$lib" ]]; then
        echo "[ERROR] Missing sysroot library: $SYSROOT/$lib" >&2
        exit 1
    fi
done

clang++-19 \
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

ld.lld-19 \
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
