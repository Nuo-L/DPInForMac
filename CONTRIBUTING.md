# Contributing to DPInForMac

Thank you for your interest in contributing to **DPInForMac**!

## Project Structure

```text
DPInForMac/
├── Sources/
│   ├── Core/        # Low-level C/ObjC & system engines (CGVirtualDisplay, IOKit, CoreAudio, SCStream)
│   └── App/         # SwiftUI Control Center UI, AppViewModel, AppDelegate, main
├── Resources/       # Info.plist and AppIcon assets
├── Tests/           # Automated regression test suite
├── .github/         # GitHub Actions CI & automated Release workflows
├── build.sh         # Release build & code-signing script
├── test.sh          # Regression test runner
├── install.sh       # Install DPInForMac.app to /Applications
└── release.sh       # Package .zip, .dmg, and SHA256SUMS.txt
```

## Development Workflow

1. Fork the repository and create a feature branch:
   ```bash
   git checkout -b feat/your-feature
   ```
2. Make your changes while preserving macOS 11.0+ compatibility (`@available` guards for newer APIs like `ScreenCaptureKit`).
3. Run the full regression test suite and verify zero compiler warnings:
   ```bash
   ./test.sh && ./build.sh
   ```
4. Submit a Pull Request with a clear description and test results.
