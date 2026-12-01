---
layout: home

hero:
  name: ClashYuer
  text: Native Swift Menu Bar Client for Mihomo
  tagline: ~5 MB pure Swift 6.2 build · Zero Electron bloat · Decoupled core · Streaming age decryption, 4-stage YAML overrides & isolated TUN
  image:
    src: /logo.png
    alt: ClashYuer
  actions:
    - theme: brand
      text: Download for macOS (.dmg)
      link: https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg
    - theme: alt
      text: Quick Start
      link: /en/guide/getting-started
    - theme: alt
      text: GitHub
      link: https://github.com/measca/ClashYuer

features:
  - icon: 🪶
    title: ~5 MB Pure Swift 6.2
    details: Built natively with AppKit and SwiftUI for macOS 15+. Zero WebView containers and careful window lifecycle memory management.
  - icon: 🛡️
    title: Isolated Privileged TUN
    details: Dedicated ClashYuerHelper MachService manages utun routing with caller CDHash verification, route snapshots, and ownership-aware restoration.
  - icon: 🔐
    title: Native age Subscription Decryption
    details: Streaming X25519 + ChaCha20-Poly1305 decryptor unlocks encrypted remote subscriptions directly into private 0600 files on disk.
  - icon: 🧩
    title: 4-Stage YAML Overrides
    details: Built-in syntax-highlighted editor supporting deterministic key, key!, +key, and key+ merge stages with live preview.
  - icon: 🔍
    title: Process Icons & Fast Latency Pool
    details: Inspect active connections with macOS app icons alongside 24-way concurrent latency testing and live log streaming.
  - icon: 🌐
    title: System Proxy & Local PAC Server
    details: Configure HTTP/SOCKS system proxies, serve validated PAC scripts on 127.0.0.1, and copy shell export snippets in one click.
---

<div class="cy-install-box">
  <h3>First-Launch Note (macOS 15.0+ · Apple Silicon)</h3>
  <p>Open <code>ClashYuer.dmg</code> and drag <code>ClashYuer.app</code> to <code>Applications</code>. Because open-source builds are ad-hoc signed, clear the macOS quarantine attribute once in Terminal before first launch:</p>

```bash
sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
```

  <p>Next, open <strong>Core &amp; Maintenance</strong> from the menu bar to install <code>Mihomo</code>, add a subscription, and enable routing. Read the <a href="./guide/getting-started.html">Quick Start Guide</a> for details.</p>
</div>
