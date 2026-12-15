<p align="center">
  <img src="Resources/Assets/AppIcon.png" width="128" height="128" alt="DPInForMac App Icon" />
</p>

<h1 align="center">DPInForMac</h1>

<p align="center">
  <strong>专为 macOS 与 USB-C DP-IN 平板/便携屏打造的 120Hz 视网膜副屏控制中心</strong>
</p>

<p align="center">
  <a href="README.md">English</a> | <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-11.0%2B-000000?logo=apple" alt="macOS 11.0+" />
  <img src="https://img.shields.io/badge/Swift%20%2B%20ObjC%2FC-O3%20%2B%20WMO-F05138?logo=swift" alt="Swift + ObjC/C" />
  <img src="https://img.shields.io/badge/Display-HiDPI%20120Hz%2F144Hz-0A84FF" alt="HiDPI 120Hz/144Hz" />
  <img src="https://img.shields.io/badge/Tests-127%2F127%20Passing-34C759" alt="Tests 127/127 Passing" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
</p>

---

## 📖 项目简介

**DPInForMac**（原 *PadDisplayBar*）是一款极致轻量（待机物理内存 **~7.3 MB**，CPU **0.0%**）的 macOS 菜单栏常驻应用，专为将 **小米平板（Pad 9 Pro Max / Pad 6 / 7 / 6S Pro / 6 Max）** 及 **任意自定义白名单 DP-IN 平板/便携屏** 通过 **USB-C DP-IN 有线直连**（或可选 **RemoComp 无线推流**）变为 Mac 视网膜高刷副屏而设计。

它直接基于 macOS 底层 `CoreGraphics`、`CGVirtualDisplay`、`ScreenCaptureKit`、`CoreAudio`、`IOKit (IOHIDManager)`、Carbon `RegisterEventHotKey`、BSD 内核 `sysctl` 与原生 ADB SmartSocket 协议构建，彻底解决 macOS 外接平板/DP-IN 屏幕时常见的 **模糊 LoDPI、降频 60Hz、拔线窗口丢失、DP 音频被抢占、菜单栏卡顿** 等痛点。

---

## ✨ 核心功能

### 1. 视网膜 HiDPI 虚拟副屏与 120Hz/144Hz 物理链路锁定
- **精准预设与通用可扩展**：内置小米平板 9 Pro Max (`3408×2272` 3:2)、11 寸 (`2880×1800`)、12.4 寸 (`3200×2136`)、14 寸以及 **通用 DP-IN / 自定义分辨率** 预设，注入 DCI-P3 D65 广色域基色坐标。
- **物理 DP-IN 自动对齐**：插线自动识别白名单设备、匹配物理 `2× HiDPI @ 120Hz` 模式并建立虚拟屏镜像；若链路被系统降频至 60Hz，菜单栏图标与主面板会实时弹出降频告警并提供一键 **「锁定高刷」**。
- **可扩展多显示器白名单保护**：内置安全匹配 `MI DISPLAY` / `Xiaomi` / `Redmi` / `DP-IN`，并支持在 **设置 → 显示** 添加 **自定义设备关键词**（如 `Lenovo`、`Huawei`、`Portable`、`ASUS` 等），轻松适配未来更多 DP-IN 外接设备，同时绝不误劫持桌面 4K 显示器。
- **零黑屏热切换**：支持 4 档视网膜缩放（更多空间 / 标准 / 大字 / 超大）、4 方位可视化摆放（右 / 左 / 下 / 上）、横竖屏切换与刷新率切换（60 / 90 / 120 / 144Hz）。

### 2. macOS 控制中心风格菜单与中英双语支持
- **可视化双屏排布舞台**：主面板直观呈现 Mac 与副屏的相对位置，点击四周槽位即可实时调整方位。
- **完整中英双语界面**：默认跟随 macOS 系统语言，也可在 **设置 → 联动 → 界面语言** 随时切换 `English` / `简体中文`。
- **动态矢量菜单栏图标**：纯 CoreGraphics 模板图标，自动适配浅色/深色菜单栏，实时反映横/竖屏、点亮/待机、60Hz 降频告警点与无线推流波纹；**右键菜单栏图标**可一键开关镜像、旋转、扔窗口、画中画与阻尼墙。

### 3. 窗口跨屏速递、断联记忆恢复与全局快捷键
- **Carbon 零 CPU 全局快捷键**：
  - `⌃⌥→`：将当前聚焦窗口一键移至副屏
  - `⌃⌥←`：将当前聚焦窗口一键收回 Mac 主屏
  - `⌃⌥M`：主副屏中央瞬移光标
  - `⌃⌥P`：开关 60fps 悬浮画中画（PiP）
- **断联无缝回收与重连自动还原**：拔线自动释放虚拟屏，将副屏窗口全部安全收回 Mac 主屏；后台基于单次 `CGWindowListCopyWindowInfo` + 64-bit 指纹去重记录副屏窗口布局，下次插线自动送回原位。

### 4. 独立显示调节、音频防抢占与 60fps 零拷贝画中画
- **硬件背光 + 软件护眼双模式**：支持通过 USB-ADB 直接调节平板物理背光，或使用 `CGSetDisplayTransferByFormula` 对副屏独立调节软件亮度与护眼暖色温（3000K–6500K），不误伤 Mac 主屏。
- **DP-IN 音频防抢占守护**：基于 `CoreAudio` 监听默认音频输出设备变化，插线时自动保持 Mac 本机扬声器/耳机输出，防止声音被切到外接屏喇叭。
- **60 FPS 零拷贝悬浮画中画（PiP）**：macOS 12.3+ 使用 `ScreenCaptureKit` (`SCStream`) 在采集队列直接将 GPU `IOSurfaceRef` 写入 `CALayer.contents` 并 `CATransaction.flush()`，**0 CPU 像素拷贝、稳态 0 主线程唤醒**。

### 5. 无锁鼠标阻尼墙、触控与可选无线副屏（RemoComp）
- **C11 SeqLock 无锁鼠标边缘阻尼墙**：防止光标误滑入副屏，按住 `Option` 键即可平滑穿透；纯 C `CGEventTap` 内联判定，单次耗时 **4.97 ns**。
- **可选无线副屏模式（引用 `RemoComp`）**：零编译依赖。若本机安装了 `remocomp-host`（或在 **设置 → 交互** 指定路径），即可一键开启无线推流并获得完整的多点手指触控；未安装时主面板自动提示为可选扩展，完全不影响有线 DP-IN 使用。
- **USB-ADB 生态联动**：优先走 `127.0.0.1:5037` SmartSocket 零子进程通信，免填 IP 即可查询电量/温度、Mac 锁屏/唤醒联动平板息屏/亮屏（`KEYCODE_SLEEP 223` / `KEYCODE_WAKEUP 224`）及屏幕常亮。
- **`kqueue` 零 CPU 崩溃自愈守护**：监听主进程 `EVFILT_PROC | NOTE_EXIT`，异常退出时自动清理残留状态与子进程。

---

## 🛠 编译、测试与安装

```bash
# 1. 运行全部回归测试（127/127 断言）
./test.sh

# 2. 编译打包 Release 版本（生成 DPInForMac.app，优先使用 RemoCompDev 证书签名）
./build.sh

# 3. 安装到 /Applications 并启动
./install.sh

# 4. 打包规范 Release 产物（.zip、.dmg 与 SHA256SUMS.txt）
./release.sh v1.0.0
```

---

## 📄 开源协议 (License)

本项目基于 [MIT License](LICENSE) 开源。
