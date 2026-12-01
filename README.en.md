<div align="center">
  <img src="./Assets/ClashYuerLogo.png" width="128" height="128" alt="ClashYuer Logo" />
  <h1>ClashYuer</h1>
  <p><strong>Ultra-lightweight native Swift 6.2 macOS menu bar client for Mihomo</strong></p>

  <p>
    <a href="https://github.com/measca/ClashYuer/releases/latest"><img src="https://img.shields.io/github/v/release/measca/ClashYuer?style=flat-square&label=Release" alt="Latest Release" /></a>
    <img src="https://img.shields.io/badge/macOS-15.0%2B-1f7a4c?style=flat-square" alt="macOS 15.0+" />
    <img src="https://img.shields.io/badge/Swift-6.2-F05138?style=flat-square" alt="Swift 6.2" />
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square" alt="GPL-3.0 License" /></a>
    <a href="https://github.com/measca/ClashYuer/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/measca/ClashYuer/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status" /></a>
  </p>

  <p>
    <a href="./README.md">简体中文</a> · <strong>English</strong> · <a href="https://measca.github.io/ClashYuer/en/">Website &amp; Docs</a> · <a href="https://github.com/measca/ClashYuer/releases/latest">Download</a>
  </p>
</div>

---

## Overview

Most desktop proxy managers rely on Electron or heavy cross-platform web containers, often shipping 100 MB+ bundles for a utility that lives in your menu bar all day.

**ClashYuer** is built from scratch in pure **Swift 6.2** for modern macOS with zero external remote SwiftPM dependencies (~5 MB packaged archive). The GUI and proxy engine are cleanly decoupled: ClashYuer ships no bundled proxy core or GeoIP databases, allowing you to download or import `Mihomo` on demand inside **Core & Maintenance**.

## Highlights

- **Pure Native macOS Menu Bar UX**: Five distinct menu bar state icons (`Idle`, `Running`, `Stopped`, `TUN`, `TUN + System Proxy`), live throughput display, and careful window memory lifecycle management.
- **Native Streaming `age` Subscription Decryption**: Built-in `age-encryption.org/v1` (X25519 + ChaCha20-Poly1305) streaming decryptor (`AgeDecryptor`) that unlocks encrypted subscriptions directly into atomic `0600` private files.
- **4-Stage YAML Override Pipeline**: Built-in syntax-highlighted YAML editor and diff preview supporting `key` (deep merge), `key!` (replace from blank base), `+key` (prepend sequence items), and `key+` (append sequence items).
- **Isolated Privileged Helper for TUN**: Dedicated `ClashYuerHelper` MachService managing `utun` interfaces with caller signature/CDHash verification, route-table snapshots, ownership-aware DNS/proxy restoration, and idle auto-exit.
- **System Proxy & Validated Local PAC Server**: HTTP/SOCKS system proxy control (default mixed port `7890`), loopback PAC server (`http://127.0.0.1:<port>/proxy.pac`), and one-click terminal export (`zsh/bash`, `fish`, `cmd`, `PowerShell`).
- **Diagnostics & Core Maintenance**: Network dashboard card, 24-way concurrent latency testing, live connection inspector with macOS app icons, real-time logs, DNS/FakeIP cache flush, and one-click `meta-rules-dat` updates.

## Download & Installation

Requirements: **macOS 15.0 or later** (Apple Silicon).

- **Disk Image (Recommended)**: [ClashYuer.dmg](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg)
- **ZIP Archive**: [ClashYuer.zip](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.zip)

> [!IMPORTANT]
> **First Launch on macOS (Ad-hoc Signed Build)**
>
> Public releases are ad-hoc signed without paid Apple Developer ID notarization. After dragging `ClashYuer.app` into `/Applications`, run the following command once in Terminal if macOS Gatekeeper blocks launch:
>
> ```bash
> sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
> ```

## Quick Start in 3 Steps

1. **Install Core**: Open **Core & Maintenance** from the menu bar and download the latest `MetaCubeX/mihomo` binary (or import a local binary).
2. **Add Subscription**: Open **Subscriptions**, add a remote URL (with optional `AGE-SECRET-KEY-1...` identity key) or local YAML file, and select it.
3. **Enable Routing**: Start the core from the menu bar and toggle **System Proxy** or **TUN** (enabling TUN for the first time prompts administrator authorization to install `com.clashyuer.helper`).

Full documentation is available at **[https://measca.github.io/ClashYuer/en/](https://measca.github.io/ClashYuer/en/)**.

## Build from Source

Requires Xcode 26+ (Swift 6.2 toolchain, macOS 15.6+) and Python 3:

```bash
# Run formatting checks and full test suite
./Scripts/verify.sh

# Build release binaries and package ClashYuer.app, ClashYuer.dmg, and ClashYuer.zip into dist/
./Scripts/package.sh
```

## License & Disclaimer

- Embedded YAML parser derived from `libyaml` under the MIT License ([Licenses/libyaml-MIT.txt](./Licenses/libyaml-MIT.txt)).
- Source code licensed under **[GNU General Public License v3.0](./LICENSE)**.
- **Disclaimer**: ClashYuer is strictly a local GUI frontend and ships no proxy core binaries, servers, or subscription services. It is intended solely for network debugging, software engineering education, and research in compliance with applicable local laws.
