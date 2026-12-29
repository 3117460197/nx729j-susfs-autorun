# 红魔 8 Pro+（NX729J）GKI 5.15.167 — SukiSU-Nova 35207-7 + SUSFS v2.4.0 + Autorun

在已验证可构建的 **NX729J SukiSU-Nova 35207-7 + SUSFS v2.4.0 + KPM** 内置内核工程上，
追加移植原 `init_boot` 中 `kernelsu.ko` 的 **Autorun 自部署**功能，继续用 GitHub Actions 构建并打包成 AnyKernel3。

- 目标设备/基线：Nubia NX729J（红魔 8 Pro+，SM8550 / kalama），RedMagicOS 10.0.12 / Android 15 / GKI `5.15.167-android13-8`
- KSU：SukiSU-Nova v3.0.1 管理器版本码 **35207**，内核 UAPI **7**（builtin 分支 `c776d8abddc2e67a4cfed5f2b6acff0f6869ada1`）
- SUSFS：v2.4.0（`938c1b80` + pershoot 共存修复），inline KSU hooks，全部子选项开启
- 刷入对象：当前活动槽位的 `boot` 分区（AnyKernel3 zip；**不是** `init_boot`）

## 本仓库相对 SUSFS 基线新增的内容

原 `init_boot` 里的 `kernelsu.ko` 除了 KernelSU 本体，还在 `.data` 中内嵌了一份完整的
**143,824 字节 `adb/autorun`（Autorun v3.0.9）**，并在内核态负责释放、设标签、注册 init 服务。
SukiSU-Nova 本身没有这段逻辑。本仓库把它完整移植进 built-in 内核：

1. `harness/autorun/autorun.bin`：原始 payload 的逐字节副本
   - 长度：`143824`
   - SHA-256：`206cfd3be329410a2875c791a60c43fa67f4d38db2df21c413ca74dd82e24338`
2. `harness/patches/install_autorun.py`：在 CI 检出 SukiSU-Nova 后执行，完成：
   - 生成 `kernel/feature/autorun_blob.c`（payload 作为内核只读数据嵌入）
   - 生成 `kernel/feature/autorun.c`：`ksu_autorun_deploy()`，由 `on_post_fs_data()` 调用
   - 修改 `core/unity.h`：把 `feature/autorun.c` 编入内置 SukiSU-Nova 的 unity 构建
   - 修改 `runtime/boot_event.c`：在 `ksu_load_allow_list()` / `ksu_dynamic_manager_load()` 之后调用部署，并在 `on_module_mounted()` 再做一次幂等重试
   - 修改 `runtime/ksud_integration.c`：在 `KERNEL_SU_RC` 中追加原版 `service mybinary /data/adb/autorun` 定义，并在 `boot_completed` 时 `start mybinary`
   - 恢复原 `.ko` 的旧模块参数 `norc`，并让 built-in 的 `allow_shell` 也可通过内核参数设置
3. 数值/行为与原 `.ko` 对齐：
   - 目标文件已存在 → **跳过，不覆盖**（`O_EXCL` → `-EEXIST` → `autorun file exists, skipping creation`）
   - 不存在 → 写出 `/data/adb/autorun`（0755 模式，完整写入循环）
   - 设置 `security.selinux = u:r:ksu:s0`
   - init.rc 服务：
     ```
     service mybinary /data/adb/autorun
         user root
         group root
         seclabel u:r:ksu:s0
         disabled
         oneshot
     on property:sys.boot_completed=1
         start mybinary
     ```
4. `harness/scripts/verify.sh`：构建后强制校验
   - 原始 payload 仍为 143,824 字节且 SHA-256 一致
   - payload 在构建出的 `Image` 中逐字节存在
   - `service mybinary /data/adb/autorun` 与 `KernelSU: successfully released autorun binary` 字符串存在于 `Image`
5. 其余原 `.ko` 的 KernelSU 能力（su_compat、kernel_umount、sulog、adb_root、selinux_hide、输入钩子、模块黑名单、allow_shell 等）
   由 SukiSU-Nova builtin 提供；`norc`/`allow_shell` 的运行时参数在本仓库补回。

完整逐项对照见 [`功能对比图.md`](功能对比图.md)。

## 产物

GitHub Actions 成功后会产出（artifact）：

`NX729J-SukiSU-Nova-35207-7-SUSFS-Autorun-AnyKernel3`

主要文件：

- `AK3_NX729J_SukiSU_Nova_35207-7_SUSFS_Autorun_5.15.167.zip` — AnyKernel3 刷入包
- `Image_NX729J_5.15.167_SUKISU_NOVA_SUSFS_AUTORUN.gz` — 备用内核 Image.gz
- `boot_NX729J_Android13_5.15.167_SUKISU_NOVA_SUSFS_AUTORUN.img` — 备用 GKI v4 boot.img
- `SHA256SUMS.txt`、`build_metadata.env`、`built.config`、`build-reports/abi-gate.txt`

> 备用 `boot.img` 使用 AOSP testkey 的 AVB footer；不满足 AVB 校验条件时不能直接 fastboot 刷，优先用 AnyKernel3 zip。

## 自己触发 GitHub Actions

1. 把本仓库推到 GitHub（`main` 分支）；
2. Actions → **Build NX729J SukiSU-Nova 35207-7 + SUSFS + Autorun AnyKernel3** → Run workflow（main）；
3. 等约 30–50 分钟，下载 artifact `NX729J-SukiSU-Nova-35207-7-SUSFS-Autorun-AnyKernel3`。

工作流固定上游：

- NX729J 工程：`Only7rb-coder/android_kernel_nubia_NX729J_KernelSU-Next_SUSFS` @ `ad09be34a5ca720b66a291a7fe534d2c937284bc`
- GKI 源码：`android13-5.15-2024-11_r4`（同步脚本自动拉取）
- SukiSU-Nova：Gitea `shirkneko/SukiSU` `builtin` @ `c776d8abddc2e67a4cfed5f2b6acff0f6869ada1`
- SUSFS：`simonpunk/susfs4ksu` `gki-android13-5.15` @ `938c1b80d8e361e5d0a42fcb2c34bb1769c24aad`（v2.4.0）

## 仓库结构

```text
.github/workflows/build.yml                  # 实际执行的 CI 工作流
README.md                                    # 本文件
功能对比图.md                                # 原 kernelsu.ko 功能 → 本内核实现 对照
harness/scripts/build.sh                     # 构建编排 + 调用 install_autorun.py
harness/scripts/verify.sh                    # 编译后校验（含 payload 逐字节校验）
harness/scripts/package.sh                   # 打包（文件名含 Autorun）
harness/patches/install_autorun.py           # 本次新增：SukiSU-Nova Autorun 自部署补丁
harness/patches/nova_hide_sysfs_module.py    # 上一版已有：隐藏 /sys/module/kernelsu
harness/patches/nova_selinux_hide_susfs_compat.py
harness/patches/harden_susfs_fsnotify.py
harness/autorun/autorun.bin                  # 本次新增：原始 143,824 字节 payload
harness/config/sukisu_nova.fragment          # CONFIG_KSU / KPM / SUSFS 全部子项
harness/anykernel3/anykernel.sh              # AnyKernel3 刷入脚本（只写 boot）
harness/susfs/                               # 固化的 SUSFS v2.4.0 源与补丁
```

## 刷入与回退

1. 保留之前已能正常开机的 SUSFS 版 AK3 zip 和/或原厂 `boot` 备份（作为回退）。
2. 在 SukiSU-Nova 管理器 / Kernel Flasher 的 AnyKernel3 流程刷入本仓库新产出的 zip（只写当前活动槽位 `boot`）。
3. 重启后验证：
   - 能正常开机、SukiSU-Nova 管理器显示内核正常（35207-7）；
   - `/data/adb/autorun` 存在，大小 **143,824** 字节；
   - 已有 `/data/adb/autorun_data` 与配置**未被覆盖/未丢失**；
   - `getprop sys.boot_completed` 为 `1` 后本地管理端点可用；
   - `ls /sys/module/kernelsu` 仍不存在（保留上一版 sysfs 隐藏）。
4. 如需回退，只需刷回之前能开机的 SUSFS AK3 zip（不要动 `/data`）。

## 说明与风险

- 本仓库已验证的是**构建期与静态校验**；新 Autorun 版本仍需真机刷入/开机验证。
- 本次改动在启动路径 `ksud post-fs-data` 中写一个 144 KB 文件并设 SELinux 标签，失败只记录日志不会 panic；但任何内核改动都存在风险，刷前请备份。
- `autorun` 为原二进制（Autorun v3.0.9）原样复用，未重编译、未裁剪；其中的网页控制台、命令执行、游戏任务配置、驱动加载、清理等功能都保留在 ELF 内。
- SukiSU-Nova 额外提供 SUSFS、KPM、AVC spoof、mount hide 等能力；这些不是原 `.ko` 的功能，但本构建保留。
- 只适配 RedMagicOS 10.0.12（Android 15，`5.15.167-android13-8`）NX729J；其它系统/机型请勿混刷。
- 本仓库仅包含构建脚本、补丁、配置与原始 payload；内核源码由 CI 从上游固定 commit 拉取。上游均为 GPL 系列许可证。
