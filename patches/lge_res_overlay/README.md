# LG G7 ThinQ (`judyln`) Native `lge-res` RRO Overlay

Static runtime resource overlay (`targetPackage="com.lge"`, `priority="900"`) adapting LG Velvet 4G (`caymanslm`) Android 12 UX 10 framework resources for the LG G7 ThinQ (`LM-G710VM` / `judyln`, IPS LCD `1440×3120`, rear capacitive fingerprint).

## What This Overlay Configures
- Disables OLED AOD / SignBoard / bubble / sidelight services (`config_enable_aod_service=false`, `config_poled_aod_enabled=false`, etc.), avoiding incompatible A12 SurfaceFlinger + A10 HWC `LP2` doze failures.
- Declares IPS LCD (`config_lcd_oled=false`), locks native QHD (`config_support_resolutionswitchmode=false`), keeps round-corner mask / KnockON / AI hotkey (`config_ai_hotkey=true`).
- Declares rear capacitive fingerprint position (`config_fingerprint_sensor_position=0`).
- Sets `config_hasFrontLed=false` and `config_emotionalLedType=0` to prevent `com.android.contacts` `ContactLED.getEmotionalLedType()` NPE on Velvet A12 (which lacks `LEDManager`).
- Preserves G7 multi-ALC backlight tuning (`config_minABSBacklight=127`, `config_multi_alc_brightness_margin=38`, `config_DarkeningRate=8`, `config_use_lg_multi_alc_algorithm=3`).

## Prerequisites
- Android SDK `build-tools` (`aapt2`, `apksigner`) and `keytool`
- `platforms/android-31/android.jar` (for `--profile a12`)
- Donor `lge-res.apk` extracted from merged Velvet A12 system at `/system/system_ext/framework/lge-res/lge-res.apk`

## Reproducible Build Commands

```bash
OVERLAY_DIR="patches/lge_res_overlay"
BUILD_OUT="artifacts/work/lge_res_overlay_build"
ANDROID_JAR="${ANDROID_HOME:-$HOME/Android/Sdk}/platforms/android-31/android.jar"
LGE_RES_APK="path/to/donor/system/system_ext/framework/lge-res/lge-res.apk"
mkdir -p "$BUILD_OUT"

# 1. Compile XML resources
aapt2 compile --dir "$OVERLAY_DIR/res" -o "$BUILD_OUT/res.zip"

# 2. Link static RRO targeting package "com.lge"
aapt2 link \
    -o "$BUILD_OUT/JudylnLgeResOverlay-unsigned.apk" \
    -I "$ANDROID_JAR" \
    -I "$LGE_RES_APK" \
    --manifest "$OVERLAY_DIR/AndroidManifest.xml" \
    --auto-add-overlay \
    "$BUILD_OUT/res.zip"

# 3. Generate a signing keystore (generic DN, no personal info)
if [ ! -f "$BUILD_OUT/judyln_rro.keystore" ]; then
    keytool -genkeypair -v \
        -keystore "$BUILD_OUT/judyln_rro.keystore" \
        -alias judyln_rro \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -storepass android -keypass android \
        -dname "CN=Judyln, OU=Port, O=LGG7, L=Lab, ST=NA, C=US"
fi

# 4. Sign and verify (v1/v2/v3)
apksigner sign \
    --ks "$BUILD_OUT/judyln_rro.keystore" \
    --ks-key-alias judyln_rro \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$BUILD_OUT/JudylnLgeResOverlay.apk" \
    "$BUILD_OUT/JudylnLgeResOverlay-unsigned.apk"

apksigner verify --verbose "$BUILD_OUT/JudylnLgeResOverlay.apk"
```

## Installation
`patches/apply_patches.sh` automatically copies `patches/lge_res_overlay/JudylnLgeResOverlay.apk` to `/system/product/overlay/JudylnLgeResOverlay.apk` (`0644`, `u:object_r:system_file:s0`).
