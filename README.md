# LGUXa12-on-LGG7

将 **LG Velvet 4G（`LM-G910EMW` / `caymanslm`）** 的 **Android 12（LG UX 10）** 移植至 **LG G7 ThinQ（`LM-G710VM` / `judyln`, Snapdragon 845）** 的构建脚本与补丁仓库。

**中文** | [English](./README.en.md)

> [!CAUTION]
> **刷机前必读与免责声明**
>
> 1. **风险自担**：本项目为非官方社区移植研究，不提供任何担保。刷机可能导致设备变砖、数据丢失、校准分区损坏或保修失效，请自行承担全部风险。
> 2. **切勿刷入 `LM-G710TM`（T-Mobile 版）**：`G710TM` 采用独立的 ABL/RSA 签名链，强刷会直接变砖（`scripts/stage1_device/check_g710vm.ps1` 已内置型号拦截）。
> 3. **底层需为官方 Android 10（`30d` 及以上）**：移植系统依赖原厂 Android 10 的 `/vendor` 分区（VNDK 29），刷入与运行全程不会修改物理 `/vendor` 分区。
> 4. **先备份关键分区并保留备用槽位**：建议保留另一 A/B 槽位为完好官方 Android 10，便于随时切换回滚；动手前请先通过 QFIL 或 Root 备份 `modemst1`、`modemst2`、`fsg`、`fsc`、`ftm`、`persist`、`drm`、`abl`、`xbl`、`tz`、`OP`。
> 5. **请勿照搬他人的 9008 扇区起始地址**：不同地区或版本固件的 GPT 分区偏移可能不同。请使用 **Fastboot 按分区名刷入**（`vbmeta_<slot>`、`boot_<slot>`、`system_<slot>`），或在 **QFIL Partition Manager 中读取本机 GPT 后按分区名刷写**。

> [!WARNING]
> **首次开机自动格式化 `userdata`（无加密 `/data`）**
>
> 受限于 Android 12 `keystore2` 与原厂 Android 10 `vold` FBE v1 的兼容性，[`patches/init/ux10_ramdata_setup.sh`](./patches/init/ux10_ramdata_setup.sh) 会在**首次开机 `early-fs` 阶段自动将 `userdata` 格式化为无加密 `ext4`（卷标 `ux10_data`）**。
> - **刷机前请务必完整备份机身内部存储中的所有资料**；
> - 无加密 `/data` 在手机丢失时存在数据被直接读取的风险，请自行权衡是否作为主力机使用；
> - 格式化脚本仅匹配 UFS 分区（`/dev/block/sd*`）并排除 `*mmcblk*`，不会触碰 microSD / TF 卡。

---

## 1. 功能与硬件状态

> [!IMPORTANT]
> **关于基带与蜂窝网络的说明**：开发所用的测试机**因软件问题丢失了 IMEI（找不到原 IMEI 备份，并非硬件损坏）**，因此 **SIM 卡识别、移动数据、通话、短信、VoLTE / IMS** 均未测试。为避免无 IMEI / 蜂窝异常设备开机时反复崩溃，仓库默认做了两处处理：
> - [`scripts/stage3_merge/debloat_blacklist.txt`](./scripts/stage3_merge/debloat_blacklist.txt)：移除了 `system/system_ext/app/atfwd`（进程 `com.qualcomm.telephony`）
> - [`patches/props/judyln_common.prop`](./patches/props/judyln_common.prop)：设置了 `ro.vendor.lge.feature.use_lge_data_iwlan=false`
>
> 如果你的设备基带与 IMEI 正常，可在上述两处注释或改回原值后重新构建测试，欢迎提交日志反馈。

| 状态 | 模块 | 说明 |
| :--- | :--- | :--- |
| **可用** | 系统引导与 SELinux | 冷启动默认开启 **`Enforcing`**；`release` 构建默认关闭调试后门（`ro.adb.secure=1`、`ro.debuggable=0`） |
| **可用** | 屏幕显示与休眠 | `1440×3120` @ `560 DPI` IPS LCD，适配 G7 宽刘海圆角 Overlay 与亮度曲线，息屏背光正常归零 |
| **可用** | Wi-Fi 与个人热点 | 启动时通过 `on lapex-mount` 挂载修补后的 `service-wifi.jar`，适配 Android 10 `hostapd@1.0/@1.1` |
| **可用** | 震动马达（`DW7800`） | 通过 `ux10_vibrator_bridge` 桥接 Android 12 AIDL 与原厂 HIDL 震动服务，并在内存中挂载修补版 `immvibed` |
| **可用** | microSD / TF 卡 | 内核合入 `0001-mmc-sd-uhs-fallback.patch` 渐进降级补丁：正常卡槽优先运行于 `UHS-I / 4-bit`，遇到数据超时（`-110`）时自动降级至 `1-bit HS`（约 33.58 MHz）以保证稳定读写 |
| **可用** | 锁屏与后置指纹 | PIN / 图案锁屏、后置电容指纹录入识别及重启后解锁正常 |
| **可用** | 相机 | 前摄拍照、后置主摄/超广角切换、录像收音与闪光灯正常 |
| **可用** | 音频与录音 | 扬声器、麦克风录音（启用 Codec2 `ccodec=4` 并补齐 `vndk-sp-29` 兼容链接）、Quad DAC 与蓝牙音频正常 |
| **可用** | 存储与日常连接 | 持久 `userdata`、各类传感器、USB MTP 传文件及开发者选项手动开启 ADB 正常 |
| **未测试** | 蜂窝网络 / 通话 / VoLTE | 测试机存在软件层 IMEI 丢失问题（无备份），未实测（还原方法见上文） |
| **未测试** | 高压快充与无线充电 | 基础有线充电正常；QC3.0 / PD 快充协议握手、Qi 无线充电及整夜待机功耗尚未完整测试 |
| **未测试** | Play Integrity / Widevine | 未内置认证修复模块，DRM 等级与完整性校验请按需自行配置 |
| **不支持** | 息屏显示（AOD） | G7 为 IPS LCD，受限于 Android 12 SurfaceFlinger 与原厂 Android 10 HWC 差异无法在 Doze 状态下正常刷帧，已默认关闭 |

---

## 2. 构建模式（`release` / `debug`）

构建脚本通过 `--build-type release|debug` 区分日常使用版本与移植排障版本，默认为 `release`：

| 项目 | `release`（默认，推荐日常使用） | `debug`（仅用于移植排障） |
| :--- | :--- | :--- |
| **SELinux 默认模式** | `enforcing` | `permissive` |
| **ADB 与系统调试属性** | `ro.adb.secure=1`、`ro.debuggable=0`、`ro.secure=1` | `ro.adb.secure=0`、`ro.debuggable=1`、`ro.secure=0` |
| **开机默认 USB 模式** | `mtp`（默认关闭 ADB） | `mtp,adb` |
| **诊断脚本 / 预置公钥 / 跳过向导** | 不安装 | 安装（定义于 `init.judyln_ux10_debug.rc`） |
| **`boot` ramdisk** | 清理调试属性与调试 `init` 脚本，保持标准 `/init` 启动入口 | 注入早期 ADB 调试属性与排障 `init` 脚本 |

---

## 3. 目录结构

```text
LGUXa12-on-LGG7/
├── LICENSE                         # MIT 许可证（附内核补丁 GPLv2 说明）
├── CHANGELOG.md                    # 版本变更记录
├── README.md                       # 项目说明文档
├── config.env                      # 机型常量、分区体积上限与禁刷分区列表
├── patches/
│   ├── apply_patches.sh            # 系统补丁主脚本
│   ├── camera/                     # G7 相机配置 camera_config_judyln.xml
│   ├── cutout/judyln_cutout_overlay/  # 宽刘海圆角 RRO 源码、构建说明与 APK
│   ├── init/                       # init RC 脚本与早期挂载脚本
│   ├── kernel/                     # 内核补丁（mmc0 降级、ReSukiSU/BakaSU）与配置片段
│   ├── keystore2/                  # Keymaster 3.0 与 Android 12 keystore2 兼容说明
│   ├── lge_res_overlay/            # G7 lge-res RRO 源码、构建说明与 APK
│   ├── props/                      # 系统属性配置（common / debug / a12 / a11）
│   ├── selinux/                    # SELinux CIL 策略、secilc 离线校验与日志分析脚本
│   ├── vibrator/                   # 震动 AIDL→HIDL 桥接源码/程序与 immvibed 补丁脚本
│   ├── vintf/                      # VINTF 兼容矩阵调整配置与脚本
│   └── wifi/                       # service-wifi.jar 热点兼容补丁脚本
└── scripts/
    ├── stage1_device/              # 机型检查与关键分区备份脚本（PowerShell）
    ├── stage2_unpack/              # WSL2 依赖安装与供体 KDZ 解包脚本
    ├── stage3_merge/               # system/product 合并、精简、打补丁与 ext4 打包脚本
    ├── stage4_boot/                # boot 镜像修补、内核编译与 enforcing 打包脚本
    └── stage5_triage/              # Fastboot 刷入、开机日志抓取与 SELinux 审计脚本
```

- **关于专有二进制**：本仓库不包含任何官方固件镜像或闭源二进制文件（如 `service-wifi.jar`、`immvibed`、`*.img`、`*.kdz`）。构建时脚本会自动从你本地准备的供体固件和原厂 `vendor` 备份中提取对应文件并打上补丁。
- **附带的预编译小组件**：仓库中保留了 3 个由本仓源码编译的组件，均可按对应目录文档自行重编：
  - `patches/cutout/judyln_cutout_overlay/JudylnCutoutOverlay.apk`（见 [`patches/cutout/judyln_cutout_overlay/README.md`](./patches/cutout/judyln_cutout_overlay/README.md)）
  - `patches/lge_res_overlay/JudylnLgeResOverlay.apk`（见 [`patches/lge_res_overlay/README.md`](./patches/lge_res_overlay/README.md)）
  - `patches/vibrator/ux10_vibrator_bridge`（源码 `ux10_vibrator_bridge.cpp`，编译脚本 `build_vibrator_bridge.sh`）

---

## 4. 使用预编译 Release 镜像刷机

如果你直接从 GitHub Releases 下载编译好的镜像，请先校验哈希并解压，再刷入目标槽位。

### 4.1 校验与解压

Releases 中的 `system_port.img` 采用 `zstd` 压缩（体积较大时会拆分为 `.part00`、`.part01` 等分卷），`boot` 镜像提供含 **BakaSU Root** 与**无 Root** 两个版本，任选其一即可：

```bash
# Linux / WSL2
sha256sum -c SHA256SUMS.txt
# 若下载的是分卷文件，先合并为完整 .zst：
cat system_port.img.zst.part* > system_port.img.zst
zstd -d system_port.img.zst -o system_port.img
```

```powershell
# Windows PowerShell 校验哈希
Get-FileHash -Algorithm SHA256 .\system_port.img.zst*, .\boot_port_enforcing*.img, .\vbmeta_disabled.img
```

### 4.2 刷入目标槽位（以 `_b` 槽为例）

确认手机为已解锁 Bootloader 的 `LM-G710VM`（非 `G710TM`），且目标槽位底包为官方 Android 10（`30d` 及以上）后，仅需刷写以下 3 个分区：

```powershell
fastboot flash --disable-verity --disable-verification vbmeta_b vbmeta_disabled.img
fastboot flash boot_b boot_port_enforcing.img
fastboot flash system_b system_port.img
fastboot set_active b
fastboot reboot
```

- **QFIL / 9008 刷入提示**：若电脑 USB 3.0 端口下 Fastboot 连接不稳定，可在 QFIL 中将存储类型设为 **`ufs`（4096 字节扇区，切勿选 `emmc`）**，打开 **Partition Manager** 读取本机分区表后，按名称找到 `vbmeta_b`、`boot_b`、`system_b` 分别右键刷入对应镜像。
- **切勿触碰的分区**：`vendor`、`dtbo`、`abl`、`xbl`、`xbl_config`、`tz`、`modem`、`modemst1`、`modemst2`、`fsg`、`fsc`、`ftm`、`laf`、`persist`、`drm`、`OP`、`gpt`。
- **开启 USB 调试**：`release` 版开机后默认关闭 ADB。进入桌面后，前往 **设置 → 关于手机 → 软件信息**，连续点击**内部版本号**开启开发者选项，再进入**开发者选项 → 开启 USB 调试**并在手机弹窗中允许电脑连接。

---

## 5. 从源码自行构建

### 5.1 环境与所需文件

- **环境**：Linux，或 Windows 10/11 + WSL2（Ubuntu）；`stage1_device` 与 `stage5_triage` 脚本在 Windows PowerShell 下运行。
- **准备本地输入文件**（按以下路径放入项目根目录下的 `artifacts/`）：
  - `artifacts/input/<Velvet_A12_30x>.kdz`：LG Velvet 4G（`LM-G910EMW`）Android 12 官方 KDZ 固件
  - `artifacts/input/boot_judyln_4.9.337.img`：`judyln` Linux 4.9.337 基础 `boot.img`
  - `artifacts/input/com.android.vndk.v29.apex`：Android 10 VNDK v29 APEX 包
  - `artifacts/tools/bin/busybox_arm64`：静态编译的 AArch64 `busybox` 二进制
  - `artifacts/input/vendor_a.img`：从本机备份出的 LG G7 官方 Android 10 `vendor` 分区镜像（若已用 `backup_critical.ps1` 备份到 `artifacts/backups/<时间戳>/vendor_a.img`，脚本会自动查找，也可通过 `--vendor-img` 指定路径）
  - `artifacts/input/Via.apk`（可选）：若存在则预装为轻量浏览器，不存在自动跳过

### 5.2 构建步骤（WSL2 / Linux）

```bash
# 1. 安装构建依赖并解包供体 KDZ
bash scripts/stage2_unpack/setup_wsl_tools.sh
bash scripts/stage2_unpack/unpack_and_audit.sh --profile a12

# 2. 合并 system + product、应用补丁并生成 system_port.img
bash scripts/stage3_merge/merge_and_debloat.sh \
    --profile a12 \
    --build-type release \
    --selinux enforcing \
    --vendor-img artifacts/input/vendor_a.img

# 3. 生成 vbmeta_disabled.img 与修补后的 boot 镜像
bash scripts/stage4_boot/build_or_patch_boot.sh \
    --mode patch \
    --profile a12 \
    --build-type release \
    --selinux enforcing \
    --boot artifacts/input/boot_judyln_4.9.337.img

# 4.（可选）替换自定义编译的 4.9.337 内核 Image.gz 并打包 boot_port_enforcing.img
bash scripts/stage4_boot/build_enforcing_boot.sh \
    --build-type release \
    --base-boot artifacts/out/boot_port.img \
    --kernel /path/to/Image.gz
```

打包完成后，脚本会自动校验生成镜像（参数见 `config.env`）：
- `artifacts/out/system_port.img`：体积需小于 `4,508,876,800 B`（分区硬上限 `4,756,340,736 B`），并通过 `e2fsck -fn` 与 `secilc` 策略编译检查
- `artifacts/out/boot_port_enforcing.img`：`<= 67,108,864 B`（64 MiB）
- `artifacts/out/vbmeta_disabled.img`：`4,096 B`（`AVB0`，`flags=3`）

---

## 6. 内核源码（GPLv2）与致谢

仓库中的 Linux 内核补丁（`patches/kernel/*.patch`）、内核配置片段（`patches/kernel/*.fragment`）及编译生成的内核镜像遵循 **GNU General Public License v2.0（GPLv2）**；其余脚本、C++ 桥接源码、Overlay 资源与文档遵循 [MIT License](./LICENSE)。

### 6.1 内核基线与补丁

- **内核源码基线**：`https://github.com/LineageOS/android_kernel_lge_sdm845.git`（分支 `lineage-22.2`，提交 `fd5c4e9f8`）
- **可选 Root 方案**：`Baka-SU/BakaSU`（分支 `main`，提交 `591cb528`；编译无 Root 内核时跳过即可）
- **本仓内核补丁**：
  - `patches/kernel/0001-mmc-sd-uhs-fallback.patch`：`mmc0` microSD 卡槽渐进降级补丁（`UHS-I → 3.3V HS 4-bit → 3.3V HS 1-bit → 25MHz DS 1-bit`）
  - `patches/kernel/judyln_ux10_debug.fragment`：Android 12 所需的 cgroup、BPF、pstore 与 SELinux Kconfig 配置
  - `patches/kernel/judyln_resukisu_4.9.337.patch` & `judyln_resukisu.fragment`：ReSukiSU / BakaSU 4.9.337 适配补丁与配置（仅 Root 版需要）

### 6.2 编译内核（WSL2 / Linux）

```bash
git clone --branch lineage-22.2 https://github.com/LineageOS/android_kernel_lge_sdm845.git kernel_sdm845
cd kernel_sdm845
git checkout fd5c4e9f8

# 合入 microSD 降级补丁
git apply /path/to/LGUXa12-on-LGG7/patches/kernel/0001-mmc-sd-uhs-fallback.patch
# 如需编译 BakaSU Root 版，在此处接入 Baka-SU/BakaSU @ 591cb528 并应用 judyln_resukisu_4.9.337.patch

mkdir -p out
make O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    lineageos_judyln_defconfig

ARCH=arm64 scripts/kconfig/merge_config.sh -m -O out out/.config \
    /path/to/LGUXa12-on-LGG7/patches/kernel/judyln_ux10_debug.fragment
# 如编译 BakaSU Root 版，再合入 judyln_resukisu.fragment

make O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    olddefconfig

make -j"$(nproc)" O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    Image.gz
```

编译完成后得到的 `out/arch/arm64/boot/Image.gz`，可通过上文 `build_enforcing_boot.sh` 打包进 `boot_port_enforcing.img`。

### 6.3 致谢与声明

- 感谢 LineageOS、Baka-SU/BakaSU、Magisk（`magiskboot`）、`kdztools`、`lpunpack_and_lpmake`、SELinux Project（`secilc`）、`e2fsprogs`、`erofs-utils` 与 LLVM/Clang 等开源项目。
- `LG`、`LG G7 ThinQ`、`LG Velvet`、`LG UX` 为 LG Electronics 注册商标；`Qualcomm`、`Snapdragon` 为 Qualcomm 注册商标；`Android` 为 Google LLC 注册商标。本项目为非官方爱好者项目，与上述厂商无关，亦不分发任何专有固件。
