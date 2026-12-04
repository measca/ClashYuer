# Installation & Quick Start

Get ClashYuer installed and running on macOS in under three minutes.

## Requirements

- **Operating System**: macOS 15.0 (Sequoia) or later
- **Architecture**: Apple Silicon (`arm64`)

## Install & Allow First Launch

1. Download **[ClashYuer.dmg](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg)** (or **[ClashYuer.zip](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.zip)**).
2. Drag `ClashYuer.app` into `/Applications`.
3. Clear the download quarantine flag once in Terminal (required for ad-hoc signed open-source releases):

```bash
sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
```

Launch ClashYuer from Applications or Spotlight; its icon will appear in the macOS menu bar.

---

## 3-Step Initial Setup

ClashYuer decouples its GUI from the proxy engine and ships without bundled core binaries:

1. **Install Mihomo Core**: Click the menu bar icon → **Core → Core & Maintenance**, then download the latest `MetaCubeX/mihomo` binary directly or import an existing local executable.
2. **Add a Subscription**: Open **Subscriptions**, add a remote URL (optionally supplying an `AGE-SECRET-KEY-1...` private key for `age`-encrypted configs) or local YAML file, and mark it active.
3. **Start Routing**: The core starts automatically once you install it and select a subscription. Enable **System Proxy** (default mixed port `7890`) or **TUN** from the menu bar. Both use the privileged helper. ClashYuer requests macOS authorization when needed and continues after approval.

---

## Data Directory & Clean Uninstall

All user state, subscriptions (`0600`), overrides, cores, and logs live in `~/Library/Application Support/ClashYuer/`.

To completely remove ClashYuer (including the privileged TUN helper if installed), quit the app first and run:

```bash
sudo launchctl bootout system /Library/LaunchDaemons/com.clashyuer.helper.plist 2>/dev/null || true
sudo rm -rf /Library/LaunchDaemons/com.clashyuer.helper.plist \
            /Library/PrivilegedHelperTools/com.clashyuer.helper \
            "/Library/Application Support/ClashYuerHelper"
rm -rf /Applications/ClashYuer.app ~/Applications/ClashYuer.app \
       "$HOME/Library/Application Support/ClashYuer"
```
