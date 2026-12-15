# Changelog

All notable changes to **DPInForMac** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2026-12-15

### Added
- **120Hz / 144Hz HiDPI Virtual Display**: `CGVirtualDisplay` engine with DCI-P3 D65 primaries, 4 Retina scale tiers, 4-way visual placement stage, and portrait/landscape hot-switching.
- **Extensible DP-IN Device Allowlist**: Built-in `MI DISPLAY` / `Xiaomi` / `Redmi` / `DP-IN` matching plus user-configurable custom device keywords and Generic DP-IN / Custom resolution preset.
- **Bilingual UI & Documentation**: System-auto, English, and Simplified Chinese UI localization (`AppLocalization.swift`) and bilingual `README.md` / `README.zh-CN.md`.
- **Cross-Screen Window Manager & Global Shortcuts**: Carbon `RegisterEventHotKey` shortcuts (`⌃⌥→`, `⌃⌥←`, `⌃⌥M`, `⌃⌥P`), safe window reclaim on unplug, and 64-bit FNV-1a snapshot auto-restore.
- **60 FPS Zero-Copy Floating PiP**: `ScreenCaptureKit` (`SCStream`) `IOSurfaceRef` direct layer rendering with zero main-thread wakeups.
- **Lock-Free Mouse Barrier & Audio Guard**: C11 SeqLock `CGEventTap` mouse edge barrier (`Option` to pass through) and `CoreAudio` DP-IN audio hijack guard.
- **Optional Wireless Touch (`RemoComp`) & USB-ADB**: Runtime `remocomp-host` discovery for multi-finger wireless touch, plus zero-subprocess `127.0.0.1:5037` ADB SmartSocket for battery, hardware backlight, and sleep/wake sync.
- **Three-Round Performance Optimization**: ~7.3 MB idle physical memory, 0.0% idle CPU, BSD `sysctl` kernel ARP (`0.045 ms`), C `-O3` touch/log/barrier hot paths.
- **Release & CI Automation**: Standard `Sources/` + `Resources/` + `Tests/` layout, `release.sh` (`.zip` + `.dmg` + `SHA256SUMS.txt`), and GitHub Actions CI/Release workflows.
