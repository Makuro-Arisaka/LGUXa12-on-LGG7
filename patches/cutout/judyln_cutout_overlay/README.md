# LG G7 ThinQ (`judyln`) Wide-Notch Display Cutout RRO Overlay

Donor LG Velvet 4G (`caymanslm`) targets a `1080x2460` OLED panel with a narrow waterdrop notch, whereas LG G7 ThinQ (`judyln`) has a `1440x3120` (`560 DPI`) IPS LCD panel with a `~560x138 px` wide notch. Without this RRO overlay, `SystemUI` status bar icons and `SurfaceFlinger` cutout insets clip into the G7 notch.

## Prerequisites (WSL2 / Linux or Android SDK Build-Tools)
- `aapt2` (Android SDK `build-tools` 30.0.3+ or 31.0.0+)
- `apksigner` (same `build-tools` directory)
- `android.jar` (`platforms/android-31/android.jar` for `--profile a12` or `platforms/android-30/android.jar` for `--profile a11`)
- A debug/platform signing keystore (e.g. `debug.keystore`)

## Build Commands

```bash
OVERLAY_DIR="patches/cutout/judyln_cutout_overlay"
BUILD_OUT="artifacts/work/cutout_overlay_build"
ANDROID_JAR="${ANDROID_HOME:-$HOME/Android/Sdk}/platforms/android-31/android.jar"
mkdir -p "$BUILD_OUT"

# 1. Compile XML resources into flat archive
aapt2 compile --dir "$OVERLAY_DIR/res" -o "$BUILD_OUT/res.zip"

# 2. Link into unsigned RRO APK targeting framework-res (package "android")
aapt2 link \
    -o "$BUILD_OUT/JudylnCutoutOverlay-unsigned.apk" \
    -I "$ANDROID_JAR" \
    --manifest "$OVERLAY_DIR/AndroidManifest.xml" \
    --auto-add-overlay \
    "$BUILD_OUT/res.zip"

# 3. Generate a one-time PoC debug keystore if you do not have a platform key
if [ ! -f "$BUILD_OUT/poc_overlay.jks" ]; then
    keytool -genkeypair -v \
        -keystore "$BUILD_OUT/poc_overlay.jks" \
        -alias poc_overlay \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -storepass android -keypass android \
        -dname "CN=Judyln UX10 PoC, O=PoC, C=US"
fi

# 4. Sign APK (v2/v3 signature required on Android 11/12)
apksigner sign \
    --ks "$BUILD_OUT/poc_overlay.jks" \
    --ks-key-alias poc_overlay \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$BUILD_OUT/JudylnCutoutOverlay.apk" \
    "$BUILD_OUT/JudylnCutoutOverlay-unsigned.apk"

apksigner verify --verbose "$BUILD_OUT/JudylnCutoutOverlay.apk"
```

## Install into Merged System Image or Live Device

### Option A: Stage into Merged System Image (Automatic via `patches/apply_patches.sh`)
Place the compiled `JudylnCutoutOverlay.apk` at:
`patches/cutout/judyln_cutout_overlay/JudylnCutoutOverlay.apk`

`patches/apply_patches.sh` automatically copies it to `/system/product/overlay/JudylnCutoutOverlay.apk` (`chmod 0644`) during Stage 3, and stages this source directory under `/system/product/overlay/judyln_cutout_overlay_src/` for reference if no prebuilt APK is present.

### Option B: Push via ADB after First Boot
```bash
adb root
adb remount
adb push artifacts/work/cutout_overlay_build/JudylnCutoutOverlay.apk /system/product/overlay/JudylnCutoutOverlay.apk
adb shell chmod 644 /system/product/overlay/JudylnCutoutOverlay.apk
adb shell cmd overlay enable --user 0 com.lge.judyln.ux10.cutout.overlay
adb reboot
```
