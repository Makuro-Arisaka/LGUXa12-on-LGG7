# LGUXa12-on-LGG7

> [!CAUTION]
> **防砖红线与免责声明（刷机前必读）**
>
> 1. **免责声明**：本项目为社区实验性移植工具链与补丁仓库，不提供任何明示或暗示的担保。因刷机导致的设备变砖、数据丢失、基带/校准损坏或保修失效，均由操作者自行承担风险。
> 2. **严禁 `LM-G710TM`（T-Mobile）刷入**：T-Mobile 版本 ABL/RSA 签名链完全独立，`scripts/stage1_device/check_g710vm.ps1` 检测到会硬拦截；强刷将直接变砖。
> 3. **必须保留原厂 Android 10（`30d+`）底层**：目标槽位须先处于官方 Android 10（提供 VNDK 29 `/vendor`），本方案对物理 `/vendor` **零修改**。
> 4. **先冷备份、保回滚槽**：强烈建议保留另一 A/B 槽位为完好官方 Android 10 底包，并在动手前通过 QFIL 9008 / Root 完整备份 `modemst1`、`modemst2`、`fsg`、`fsc`、`ftm`、`persist`、`drm`、`abl`、`xbl`、`tz`、`OP`。
> 5. **严禁硬搬他人 EDL 9008 UFS 扇区坐标**：不同地区/版本固件的 GPT 分区偏移可能不同！请务必使用 **Fastboot 按分区名刷写**（`vbmeta_<slot>`、`boot_<slot>`、`system_<slot>`），或使用 **QFIL Partition Manager 读取当前设备真实 GPT 后按分区名刷写**。

> [!WARNING]
> **数据清空与无加密 `/data` 强警告**
>
> 为绕过 Android 12 `keystore2` 与原厂 Android 10 `vold` FBE v1 的兼容问题，[`patches/init/ux10_ramdata_setup.sh`](./patches/init/ux10_ramdata_setup.sh) 会在**首次开机 `early-fs` 自动将 `userdata` 格式化为无加密 `ext4`（`LABEL=ux10_data`）**。
> - **刷前务必完整备份机身内部存储与个人数据**；
> - 无加密 `/data` 在设备物理丢失时存在被直接读取数据的风险，请自行评估是否用于主力机；
> - 脚本内置硬拦截：仅允许 `/dev/block/sd*`（UFS），严格拒绝 `*mmcblk*`，**不会格式化或写入 microSD / TF 卡**。

将 **LG Velvet 4G（`LM-G910EMW` / `caymanslm`）Android 12 + LG UX 10** 移植至 **LG G7 ThinQ（`LM-G710VM` / `judyln`, SDM845）** 的开源补丁工具链、自动化构建脚本与 Release 发布指南。

---

## 1. 单机硬件差异与支持状态矩阵

> [!IMPORTANT]
> **蜂窝 / 基带单机差异披露**：本项目的开发测试机**基带硬件已物理损坏**，因此所有 **SIM / 蜂窝数据 / 通话 / VoLTE / IMS** 功能均**未实测**。为规避无基带设备上的开机墓碑与崩溃循环，当前默认配置包含以下两处临时处理：
> - [`scripts/stage3_merge/debloat_blacklist.txt`](./scripts/stage3_merge/debloat_blacklist.txt)：移除了 `system/system_ext/app/atfwd`（进程 `com.qualcomm.telephony`）
> - [`patches/props/judyln_common.prop`](./patches/props/judyln_common.prop)：设置了 `ro.vendor.lge.feature.use_lge_data_iwlan=false`
>
> 若你的设备基带完好，可按需注释/移除上述两项后重新构建测试，并欢迎提交日志反馈。

| 状态 | 子系统 / 特性 | 说明 |
| :--- | :--- | :--- |
| **已验证可用（Working）** | 系统启动与 SELinux | 原生冷启动 **`Enforcing`**（最小权限 CIL + `secilc` 离线门禁），`release` 默认 `ro.adb.secure=1` / `ro.debuggable=0` / `ro.secure=1` |
| **已验证可用（Working）** | 显示 / 宽刘海 / 休眠 | `1440×3120` @ `560 DPI` IPS LCD，内置圆角刘海 RRO（`JudylnCutoutOverlay.apk`）与 `lge-res` RRO（`JudylnLgeResOverlay.apk`），锁屏背光归零 |
| **已验证可用（Working）** | Wi-Fi 与 SoftAP 热点 | `on lapex-mount` 内存挂载 1 字节 DEX 补丁后的 `service-wifi.jar`（适配 A10 vendor `hostapd@1.0/@1.1`） |
| **已验证可用（Working）** | 震动马达（`DW7800`） | 纯 Bionic AArch64 AIDL→HIDL 桥接服务 `ux10_vibrator_bridge` + 内存 `bind-mount` 修补版 `immvibed` |
| **已验证可用（Working）** | microSD / TF 卡（`mmc0`） | `0001-mmc-sd-uhs-fallback.patch` **渐进降级**：健康卡槽仍优先 `UHS-I / 4-bit`，仅在数据超时（`-110`）时降级至 `1-bit HS`（~33.58 MHz）或 `1-bit DS` 保障稳定读写 |
| **已验证可用（Working）** | 基础存储与外设枚举 | 无加密持久 `ext4` `userdata`（`LABEL=ux10_data`）、后置指纹、传感器枚举、USB MTP 与手动授权 ADB |
| **已验证可用（Working）** | 锁屏 PIN/图案 + 指纹重启解锁 | 正常工作 |
| **已验证可用（Working）** | 相机全模式 | 前摄、后置广角切换、录像与闪光灯正常工作 |
| **已验证可用（Working）** | 音频进阶特性 | 麦克风录音、Quad DAC 与蓝牙音频正常工作 |
| **未完整测试（Untested / Beta）** | 蜂窝 / SIM / 通话 / VoLTE / IMS | 开发机基带物理损坏，**完全未实测**（见上方还原说明） |
| **未完整测试（Untested / Beta）** | 充电与无线充 | QC3.0 / PD 快充、Qi 无线充（`IDTP9222`）与整夜 Doze 掉电待全面测试 |
| **未完整测试（Untested / Beta）** | Play Integrity / Widevine | 未内置伪装模块，DRM/L1 与完整性校验状态需按个人需求配置 |
| **已知不支持（Not Supported）** | IPS LCD 息屏显示（AOD / SignBoard） | 受限于 A12 SurfaceFlinger 与 G7 A10 SDM845 HWC `LP2` 差异，已在 `JudylnLgeResOverlay.apk` 中干净禁用 |

---

## 2. 双轨构建（`--build-type release|debug`）

| 选项 | `release`（默认） | `debug` |
| :--- | :--- | :--- |
| **SELinux 默认值** | `enforcing` | `permissive` |
| **ADB / 调试属性** | `ro.adb.secure=1`、`ro.debuggable=0`、`ro.secure=1`、`persist.service.adb.enable=0`、`persist.service.debuggable=0` | `ro.adb.secure=0`、`ro.debuggable=1`、`ro.secure=0`、`persist.service.adb.enable=1` |
| **USB 默认模式** | `mtp`（默认关闭 ADB） | `mtp,adb` |
| **预置公钥 / 诊断脚本 / 自动跳过向导** | 全部移除 | 保留（`init.judyln_ux10_debug.rc`） |
| **boot ramdisk** | 还原 `init -> /system/bin/init`、`default.prop -> prop.default`，清除追踪 `busybox` 与调试 RC | 注入调试属性与调试 RC |

---

## 3. 仓库结构与版权合规

```text
LGUXa12-on-LGG7/
├── LICENSE                         # MIT 协议（含内核补丁 GPLv2 双协议声明）
├── CHANGELOG.md                    # 脱敏里程碑变更日志
├── README.md                       # 本文档
├── config.env                      # 共享机型、分区容量红线与禁刷列表
├── patches/
│   ├── apply_patches.sh            # 双轨补丁入口（现场生成 ux10_service-wifi.jar / ux10_immvibed）
│   ├── camera/                     # G7 camera_config.xml
│   ├── cutout/judyln_cutout_overlay/  # 宽刘海圆角 RRO 源码、构建文档与预编译 APK
│   ├── init/                       # 硬件 init RC、bind-mount 脚本与 debug 诊断脚本
│   ├── kernel/                     # GPLv2 mmc0 降级补丁、ReSukiSU/BakaSU 补丁与 fragment
│   ├── keystore2/                  # Keymaster 3.0 vs keystore2 兼容性指南
│   ├── lge_res_overlay/            # G7 lge-res RRO 源码、构建文档与预编译 APK
│   ├── props/                      # common / debug / a12 / a11 属性覆写
│   ├── selinux/                    # 最小 CIL 规则、secilc 门禁与 AVC 差分工具
│   ├── vibrator/                   # ux10_vibrator_bridge C++ 源码、二进制、VINTF 与 immvibed 补丁器
│   ├── vintf/                      # VINTF 兼容矩阵放宽 XML 与脚本
│   └── wifi/                       # service-wifi.jar 1 字节 DEX 补丁器
└── scripts/
    ├── stage1_device/              # 机型校验（拦截 G710TM）与关键分区冷备份
    ├── stage2_unpack/              # WSL2 工具链初始化与 KDZ 解包审计
    ├── stage3_merge/               # system + product 合并、精简、补丁与 ext4 打包
    ├── stage4_boot/                # boot 镜像修补、内核构建与 enforcing 重打包
    └── stage5_triage/              # 刷机、日志采集与实机 SELinux 审计
```

- **不含闭源专有二进制**：仓库不分发 `ux10_service-wifi.jar`、`ux10_immvibed`、`*.img`、`*.kdz`、`*.keystore` 或个人 ADB 公钥。运行构建脚本时，`patches/apply_patches.sh` 会自动从你准备的供体 `com.android.wifi.apex` 与原厂 `vendor` 镜像中提取原始文件，并调用 `patch_service_wifi.py`、`patch_immvibed.py` 现场生成补丁产物。
- **仓内保留的 3 个原创预编译产物**均附完整源码与复现构建文档：
  - `patches/cutout/judyln_cutout_overlay/JudylnCutoutOverlay.apk`（见同目录 [`README.md`](./patches/cutout/judyln_cutout_overlay/README.md)）
  - `patches/lge_res_overlay/JudylnLgeResOverlay.apk`（见同目录 [`README.md`](./patches/lge_res_overlay/README.md)）
  - `patches/vibrator/ux10_vibrator_bridge`（源码 `ux10_vibrator_bridge.cpp`，构建脚本 `build_vibrator_bridge.sh`）

---

## 4. 前置准备与端到端构建

### 4.1 环境要求与所需文件

- **构建环境**：Linux 或 Windows 10/11 + WSL2（Ubuntu）；Stage 1/5 的设备检查与刷机脚本运行于 PowerShell
- **所需文件**（构建前放入 `artifacts/` 目录，该目录默认不纳入 Git 跟踪）：
  - 供体 KDZ：`artifacts/input/` 下放入合法获取的 LG Velvet 4G Android 12（`30x`）KDZ
  - 基础内核启动镜像：`artifacts/input/boot_judyln_4.9.337.img`
  - VNDK v29 APEX：`artifacts/input/com.android.vndk.v29.apex`
  - 静态 AArch64 `busybox`：`artifacts/tools/bin/busybox_arm64`
  - 本机原厂 Android 10 `vendor` 备份：`artifacts/input/vendor_a.img`（或运行 `scripts/stage1_device/backup_critical.ps1` 生成在 `artifacts/backups/<timestamp>/vendor_a.img`，脚本会自动发现；亦可用 `--vendor-img <path>` 显式传入）
  - 可选浏览器 APK：`artifacts/input/Via.apk`

### 4.2 构建命令（WSL2）

```bash
# Stage 2: 初始化工具并解包供体 KDZ
bash scripts/stage2_unpack/setup_wsl_tools.sh
bash scripts/stage2_unpack/unpack_and_audit.sh --profile a12

# Stage 3: 合并 system + product、应用补丁并打包 release + enforcing 镜像
bash scripts/stage3_merge/merge_and_debloat.sh \
    --profile a12 \
    --build-type release \
    --selinux enforcing \
    --vendor-img artifacts/input/vendor_a.img

# Stage 4: 生成 vbmeta_disabled.img 与 release + enforcing boot 镜像
bash scripts/stage4_boot/build_or_patch_boot.sh \
    --mode patch \
    --profile a12 \
    --build-type release \
    --selinux enforcing \
    --boot artifacts/input/boot_judyln_4.9.337.img

# 若使用自定义编译的 4.9.337 内核重打包：
bash scripts/stage4_boot/build_enforcing_boot.sh \
    --build-type release \
    --base-boot artifacts/out/boot_port.img \
    --kernel /path/to/Image.gz
```

产物校验红线（定义于 `config.env`）：
- `system_port.img`：推荐预算 `< 4,508,876,800 B`（绝对上限 `< 4,756,340,736 B`），须通过 `e2fsck -fn` 与 `secilc` 校验
- `boot_port_enforcing.img`：`<= 67,108,864 B`
- `vbmeta_disabled.img`：`4,096 B`（`AVB0`，offset `120` 处 `flags=3`）

---

## 5. 从原厂 Android 10 刷写指南

### 5.1 仅需刷写目标槽位（以 `_b` 为例）的 3 个分区

```powershell
fastboot flash --disable-verity --disable-verification vbmeta_b artifacts\out\vbmeta_disabled.img
fastboot flash boot_b artifacts\out\boot_port_enforcing.img
fastboot flash system_b artifacts\out\system_port.img
fastboot set_active b
fastboot reboot
```

- **关于 EDL 9008**：若 USB 3.0 下 Fastboot 不稳定，可通过 **QFIL Partition Manager** 读取当前设备实时 GPT 后，按分区名（`vbmeta_<slot>`、`boot_<slot>`、`system_<slot>`）写入并校验，**严禁照抄他人机器的固定扇区偏移**，存储类型务必选择 **`ufs`（4096B 扇区，严禁选 `emmc`）**。
- **禁刷分区**：`vendor`、`dtbo`、`abl`、`xbl`、`xbl_config`、`tz`、`modem`、`modemst1`、`modemst2`、`fsg`、`fsc`、`ftm`、`laf`、`persist`、`drm`、`OP`、`gpt`。
- **首次启动 `release` 版默认关闭 ADB**：正常走完开机向导进入主界面后，请手动前往 **设置 → 关于手机 → 软件信息 → 连续点击内部版本号 → 开发者选项 → 开启 USB 调试**，并在弹窗中手动授权电脑端 ADB 公钥。

---

## 6. 下载 Release 镜像与解压校验

Releases 中 `system_port.img` 以 `zstd` 压缩分发（若超出单文件体积上限会按分卷提供），同时提供 BakaSU Root 版与无 Root 版 `boot` 镜像按需选用。

下载完成后请先核对 `SHA256SUMS.txt`，再合并解压得到 `system_port.img`：

```bash
# Linux / WSL2
sha256sum -c SHA256SUMS.txt
# 若为分卷文件，先合并：
cat system_port.img.zst.part* > system_port.img.zst
zstd -d system_port.img.zst -o system_port.img
```

```powershell
# Windows PowerShell 校验示例
Get-FileHash -Algorithm SHA256 .\system_port.img.zst.part00, .\boot_port_enforcing_bakasu.img, .\vbmeta_disabled.img
```

<details>
<summary>维护者打包参考（压缩、分卷与生成校验文件）</summary>

```bash
zstd -19 -T0 -o system_port.img.zst artifacts/out/system_port.img
split -b 1800M -d -a 2 system_port.img.zst system_port.img.zst.part
sha256sum \
    system_port.img.zst* \
    boot_port_enforcing_bakasu.img \
    boot_port_enforcing_noroot.img \
    vbmeta_disabled.img > SHA256SUMS.txt
```

</details>

---

## 7. GPLv2 Kernel Source & Credits

本项目分发的 Linux 内核补丁（`patches/kernel/*.patch`）、配置片段（`patches/kernel/*.fragment`）及任何编译产出的内核镜像遵循 **GNU General Public License v2.0（GPLv2）**；其余原创脚本、C++ 代码与文档遵循 [MIT License](./LICENSE)。

### 7.1 内核基线与补丁来源

- **上游内核基线**：`https://github.com/LineageOS/android_kernel_lge_sdm845.git`（branch `lineage-22.2`，commit `fd5c4e9f8`）
- **可选 Root 集成**：`Baka-SU/BakaSU`（branch `main`，commit `591cb528`，无 Root 版跳过此项即可）
- **本仓补丁与配置片段**：
  - `patches/kernel/judyln_resukisu_4.9.337.patch` — ReSukiSU / BakaSU 4.9.337 内核适配补丁
  - `patches/kernel/0001-mmc-sd-uhs-fallback.patch` — `mmc0` SD/microSD 渐进降级补丁（`UHS-I → 3.3V HS 4-bit → 3.3V HS 1-bit → 25MHz DS 1-bit`）
  - `patches/kernel/judyln_resukisu.fragment` — BakaSU Kconfig 片段
  - `patches/kernel/judyln_ux10_debug.fragment` — A12 cgroup/BPF/pstore/SELinux-develop 必需 Kconfig 片段

### 7.2 内核复现编译步骤（WSL2 / Linux）

```bash
git clone --branch lineage-22.2 https://github.com/LineageOS/android_kernel_lge_sdm845.git kernel_sdm845
cd kernel_sdm845
git checkout fd5c4e9f8

# 应用本仓补丁（无 Root 版跳过 judyln_resukisu_4.9.337.patch 与 BakaSU 集成）
git apply /path/to/LGUXa12-on-LGG7/patches/kernel/0001-mmc-sd-uhs-fallback.patch
# （可选 BakaSU 版）接入 Baka-SU/BakaSU @ 591cb528 并应用 judyln_resukisu_4.9.337.patch

mkdir -p out
make O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    lineageos_judyln_defconfig

ARCH=arm64 scripts/kconfig/merge_config.sh -m -O out out/.config \
    /path/to/LGUXa12-on-LGG7/patches/kernel/judyln_ux10_debug.fragment
# （可选 BakaSU 版）再合入 judyln_resukisu.fragment

make O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    olddefconfig

make -j"$(nproc)" O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    Image.gz
```

编译得到的 `out/arch/arm64/boot/Image.gz` 可直接通过 `scripts/stage4_boot/build_enforcing_boot.sh --build-type release --kernel out/arch/arm64/boot/Image.gz` 重打包进 `boot_port_enforcing.img`。

### 7.3 第三方工具致谢与商标声明

- 致谢以下开源项目与工具链：LineageOS、Baka-SU/BakaSU、`magiskboot`（Magisk）、`kdztools`、`lpunpack_and_lpmake`、`secilc`（SELinux Project）、`e2fsprogs`、`erofs-utils`、LLVM/Clang。
- `LG`、`LG G7 ThinQ`、`LG Velvet`、`LG UX` 为 LG Electronics 注册商标；`Qualcomm`、`Snapdragon` 为 Qualcomm 注册商标；`Android` 为 Google LLC 注册商标。本项目为非官方社区研究项目，与上述公司无任何隶属或背书关系，不包含任何官方固件或专有闭源二进制。
