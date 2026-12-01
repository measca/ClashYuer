---
layout: home

hero:
  name: ClashYuer
  text: 原生 Swift 打造的超轻量 macOS 状态栏客户端
  tagline: 仅约 5 MB · 零 Electron 依赖 · 内核解耦架构 · 原生支持 age 加密订阅、4 阶段 YAML 覆写与安全隔离 TUN
  image:
    src: /logo.png
    alt: ClashYuer
  actions:
    - theme: brand
      text: 下载 macOS 版 (.dmg)
      link: https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg
    - theme: alt
      text: 快速开始指南
      link: /guide/getting-started
    - theme: alt
      text: GitHub 仓库
      link: https://github.com/measca/ClashYuer

features:
  - icon: 🪶
    title: 5 MB 纯原生 Swift 6.2
    details: 告别百兆级跨端 Web 容器，使用纯原生 AppKit / SwiftUI 构建，窗口按需驻留与释放，常驻状态栏轻量省电。
  - icon: 🛡️
    title: 安全隔离的特权 TUN
    details: 独立 ClashYuerHelper 服务按需管理 utun 虚拟网卡，具备客户端 CDHash 校验、路由快照、归属感知恢复与空闲自动退出。
  - icon: 🔐
    title: 原生流式 age 加密订阅
    details: 内置 X25519 + ChaCha20-Poly1305 流式解密器，可直接拉取托管在公开仓库的加密订阅并以 0600 权限原子落盘。
  - icon: 🧩
    title: 4 阶段 YAML 覆写引擎
    details: 内置语法高亮编辑器与源预览对比，完整支持 key、key!、+key、key+ 四阶段确定性合并语义。
  - icon: 🔍
    title: 进程级连接洞察与并发测速
    details: 实时识别连接所属的 macOS 应用图标，配合网络概览仪表盘、24 路并发延迟测速与实时日志流定位分流行为。
  - icon: 🌐
    title: 系统代理与本地校验 PAC
    details: 支持 HTTP / SOCKS 系统代理与内置语法校验的本地回环 PAC 服务，一键复制 zsh / bash / fish / PowerShell 代理命令。
---

<div class="cy-install-box">
  <h3>安装与首次打开说明（macOS 15.0+ · Apple Silicon）</h3>
  <p>打开下载的 <code>ClashYuer.dmg</code> 并将应用拖入 <code>Applications</code> 文件夹。由于开源版本采用 Ad-hoc 签名（未接入付费公证），首次启动前请在终端执行一次以下命令解除下载隔离属性：</p>

```bash
sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
```

  <p>随后点击右上角状态栏图标，依次完成 <strong>「内核与维护 → 下载 Mihomo 内核」</strong> 与 <strong>「订阅管理 → 添加订阅」</strong> 即可使用。详见 <a href="./guide/getting-started.html">三步快速配置指南</a>。</p>
</div>
