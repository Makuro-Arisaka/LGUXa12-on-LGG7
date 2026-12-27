# Changelog

All notable sanitized milestones for **LGUXa12-on-LGG7** (`LM-G710VM` / `judyln`).

## [Unreleased] — Community Release Hardening
- Fixed microphone / audio recording (`MediaRecorder: start failed: -2147483648` / `libhidlmemory`) by preferring Android 12 Codec2 (`debug.stagefright.ccodec=4`, removing `omx_default_rank*` overrides) and adding `/system/lib{,64}/vndk-sp-29 -> /apex/com.android.vndk.v29/lib{,64}` compatibility symlinks (`u:object_r:system_lib_file:s0`).
- Added dual-track `--build-type release|debug` (default: `release`) across `apply_patches.sh`, `merge_and_debloat.sh`, `build_or_patch_boot.sh`, and `build_enforcing_boot.sh`.
- Enforced release security defaults in both `system` and `boot` ramdisk: `ro.adb.secure=1`, `ro.debuggable=0`, `ro.secure=1`, `persist.service.adb.enable=0`, `persist.service.debuggable=0`, `persist.sys.usb.config=mtp`, `ro.boot.selinux=enforcing`.
- Removed pre-authorized ADB keys, unauthorized early ADB triggers, diagnostic services (`ux10_flight_recorder`, `ux10_post_apex_diag`), `pstore` boot export, and `ux10_oobe_autoskip` from `release` builds (isolated in `judyln_debug.prop` / `init.judyln_ux10_debug.rc` for `--build-type debug`).
- Restored exact `newc` CPIO symlinks (`init -> /system/bin/init`, `default.prop -> prop.default`) and removed trace `busybox` from `release` boot ramdisk.
- Switched `ux10_service-wifi.jar` and `ux10_immvibed` to on-the-fly generation via `patch_service_wifi.py` and `patch_immvibed.py` (no proprietary binaries committed to Git); added `--vendor-img` forwarding in `merge_and_debloat.sh` and vendor image auto-discovery.
- Added MIT `LICENSE` (with GPLv2 kernel notice), `patches/lge_res_overlay/README.md`, Release large-image packaging guide, GPLv2 kernel provenance, and anti-brick / single-device disclosure documentation.

## Stability & Hardware Bring-Up
- **microSD / TF Card (`mmc0`)**: Added `patches/kernel/0001-mmc-sd-uhs-fallback.patch` with progressive fallback (`UHS-I → 3.3V HS 4-bit → 3.3V HS 1-bit → 25MHz DS 1-bit`) using DMA-safe `mmc_app_sd_status()` probing.
- **Wi-Fi Hotspot (SoftAP)**: Added reproducible 1-byte DEX patch (`patches/wifi/patch_service_wifi.py`) redirecting `HostapdExHal` to AOSP `HostapdHal` (`@1.0/@1.1`), bind-mounted synchronously in `on lapex-mount`.
- **Vibration Motor (`DW7800` / Immersion)**: Added pure Bionic AArch64 AIDL→HIDL bridge (`ux10_vibrator_bridge`) running in `hal_vibrator_default` via dedicated `ux10_vibrator_bridge_exec` SELinux type, paired with early-fs bind-mount of patched `immvibed` (`"10"` → `"99"`).
- **Crash-loop & NPE Cleanup**: Added `LGSignBoard` and `atfwd` to `debloat_blacklist.txt`, silenced `.lgedataservice` via `ro.vendor.lge.feature.use_lge_data_iwlan=false` and dedicated `judyln_iwlan_prop`, fixed Navigation Settings `NumberFormatException` via `ro.vendor.lge.feature.platform_version_original=10`, and fixed Contacts `ContactLED` NPE in `JudylnLgeResOverlay.apk`.

## SELinux Hardening & Root Kernel
- Curated minimal SELinux CIL allow-rules (`patches/selinux/judyln_ux10_enforcing.cil`) with offline `secilc` verification gate (`verify_sepolicy.py`), achieving native cold-boot `Enforcing`.
- Integrated optional `Baka-SU/BakaSU` (`commit 591cb528`) on `LineageOS/android_kernel_lge_sdm845` (`4.9.337`, `commit fd5c4e9f8`) with `kernelsu.preinit=0`.

## Initial Bring-Up
- Established zero-vendor-modification architecture pairing LG Velvet 4G (`LM-G910EMW` A12 `30l`) `system` + `product` (SAR merge) with stock LG G7 ThinQ (`LM-G710VM` A10 `30d` VNDK 29) `vendor`.
- Added early-fs memory bind-mount setup (`ux10_ramdata_setup.sh`) for unencrypted persistent `ext4` `userdata` (`LABEL=ux10_data`, strict UFS-only `/dev/block/sd*` guard) and AudioPolicy `mirrorlink` stripping.
- Added VINTF framework matrix relaxation (`patches/vintf/`), Keymaster 3.0 / Trustonic mitigations, rear capacitive fingerprint overrides, G7 `camera_config.xml`, AI key mapping, and wide-notch rounded cutout RRO (`JudylnCutoutOverlay.apk`).
