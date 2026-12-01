<div align="center">
  <img src="./Assets/ClashYuerLogo.png" width="128" height="128" alt="ClashYuer Logo" />
  <h1>ClashYuer</h1>
  <p><strong>原生 Swift 6.2 打造的超轻量 macOS Mihomo 状态栏客户端</strong></p>

  <p>
    <a href="https://github.com/measca/ClashYuer/releases/latest"><img src="https://img.shields.io/github/v/release/measca/ClashYuer?style=flat-square&label=Release" alt="Latest Release" /></a>
    <img src="https://img.shields.io/badge/macOS-15.0%2B-1f7a4c?style=flat-square" alt="macOS 15.0+" />
    <img src="https://img.shields.io/badge/Swift-6.2-F05138?style=flat-square" alt="Swift 6.2" />
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square" alt="GPL-3.0 License" /></a>
    <a href="https://github.com/measca/ClashYuer/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/measca/ClashYuer/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status" /></a>
  </p>

  <p>
    <strong>简体中文</strong> · <a href="./README.en.md">English</a> · <a href="https://measca.github.io/ClashYuer/">官网与使用文档</a> · <a href="https://github.com/measca/ClashYuer/releases/latest">下载安装包</a>
  </p>
</div>

---

## 为什么做 ClashYuer？

主流跨平台代理客户端大多基于 Electron、WebView 或重型跨端渲染框架构建，常驻状态栏往往意味着百兆级安装包与较高的后台内存开销。

**ClashYuer** 专为现代 macOS 设计：使用纯原生 **Swift 6.2 + AppKit/SwiftUI** 从零构建，零第三方远程包依赖，完整应用归档仅约 **5 MB**。同时采用**界面与代理内核完全解耦**的架构——安装包内不包含任何代理内核与规则数据库，首次启动后即可在应用内按需在线拉取或导入本地 `Mihomo` 内核。

## 核心特性

- **纯原生超轻量体验**：常驻 macOS 状态栏，提供 5 种运行态图标指示（空闲 / 仅内核运行 / 已停止 / TUN / TUN+系统代理）与实时上下行速率展示，窗口按需创建与释放。
- **原生流式 `age` 加密订阅**：内置符合 `age-encryption.org/v1`（X25519 + ChaCha20-Poly1305）标准的流式解密器，支持直接拉取加密托管在公开仓库或对象存储上的私有订阅，并以 `0600` 权限原子落盘。
- **4 阶段 YAML 覆写引擎**：内置带语法高亮的 YAML 编辑器与订阅源预览弹窗，完整支持 `key`（深度合并）、`key!`（强制重置替换）、`+key`（头部前置插入）与 `key+`（尾部追加）四阶段合并语义。
- **安全隔离的特权虚拟网卡 (TUN)**：通过独立 `ClashYuerHelper` 服务按需管理 `utun` 设备与路由表快照，具备调用方签名/CDHash 校验、归属感知的代理/DNS 恢复机制以及空闲自动退出能力。
- **系统代理与本地 PAC 服务**：支持标准 HTTP / SOCKS 系统代理（默认混合端口 `7890`）以及内置语法校验的本地回环 PAC 服务（`http://127.0.0.1:<port>/proxy.pac`），支持一键复制 `zsh/bash`、`fish`、`cmd`、`PowerShell` 终端代理环境变量。
- **可观测性与日常维护**：提供网络概览卡片、24 路并发节点延迟测速、带 macOS 应用进程图标的实时连接面板、实时日志流，以及一键清理 DNS / FakeIP 缓存与在线更新 `meta-rules-dat`（GeoIP / GeoSite / ASN）外部资源。

## 下载与安装

系统要求：**macOS 15.0 及以上**（Apple Silicon 原生构建）。

- **推荐下载（拖拽安装镜像）**：[ClashYuer.dmg](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg)
- **归档压缩包**：[ClashYuer.zip](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.zip)

> [!IMPORTANT]
> **首次打开必读（macOS 未公证应用放行）**
>
> 当前公开版本采用开源项目通用的 Ad-hoc 签名（未接入付费 Apple Developer ID 公证）。将 `ClashYuer.app` 拖入 `/Applications`（应用程序）目录后，首次启动若提示**「无法验证开发者」**或**「ClashYuer 已损坏，无法打开」**，请在终端执行一次以下命令移除下载隔离属性即可正常打开：
>
> ```bash
> sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
> ```

## 三步快速上手

1. **安装代理内核**：点击状态栏图标打开 **「内核与维护」** 窗口，点击在线获取最新 `MetaCubeX/mihomo` 内核（或手动导入本地内核可执行文件）。
2. **添加订阅配置**：打开 **「订阅管理」** 窗口，添加远程订阅链接（若是 `age` 加密订阅，同步填入 `AGE-SECRET-KEY-1...` 私钥）或本地 YAML 配置文件并选中。
3. **开启代理接管**：在状态栏菜单启动内核，并按需开启 **「系统代理」** 或 **「虚拟网卡 (TUN)」**（首次开启 TUN 会请求一次系统管理员授权以安装 `com.clashyuer.helper`）。

更详细的进阶说明（包括 `age` 加密订阅制作、4 阶段 YAML 覆写语法示例、TUN 排障与彻底卸载步骤），请访问在线文档站：
👉 **[https://measca.github.io/ClashYuer/](https://measca.github.io/ClashYuer/)**

## 从源码编译与测试

环境要求：Xcode 26+（Swift 6.2 工具链，需 macOS 15.6+）与 Python 3。

```bash
# 1. 运行代码格式检查与全量单元测试
./Scripts/verify.sh

# 2. 编译 Release 并打包生成 dist/ClashYuer.app、ClashYuer.dmg 与 ClashYuer.zip
./Scripts/package.sh

# 3. 校验或同步更新版本号（发版打 Tag 前使用）
python3 Scripts/check_version.py --check
```

## 数据目录与干净卸载

- 用户配置、订阅、覆写与内核存储于：`~/Library/Application Support/ClashYuer/`（目录权限 `0700`）
- 若曾开启过虚拟网卡 (TUN) 并希望彻底卸载系统辅助服务，可在退出应用后执行：
  ```bash
  sudo launchctl bootout system /Library/LaunchDaemons/com.clashyuer.helper.plist 2>/dev/null || true
  sudo rm -rf /Library/LaunchDaemons/com.clashyuer.helper.plist \
              /Library/PrivilegedHelperTools/com.clashyuer.helper \
              "/Library/Application Support/ClashYuerHelper"
  rm -rf ~/Applications/ClashYuer.app /Applications/ClashYuer.app \
         "$HOME/Library/Application Support/ClashYuer"
  ```

## 致谢与开源协议

- 内置 YAML 解析组件基于 `libyaml`（MIT 协议，详见 [Licenses/libyaml-MIT.txt](./Licenses/libyaml-MIT.txt)）。
- 兼容外部内核与规则生态：[MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo) 与 [MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)。
- 本仓库源代码基于 **[GNU General Public License v3.0](./LICENSE)** 协议开源。

## 免责声明

ClashYuer 仅作为本地网络配置与代理内核的图形界面管理工具，**不包含任何代理内核二进制文件，亦不提供任何网络节点或订阅服务**。本项目仅供软件工程学习、企业内网调试与网络技术研究使用；使用者须自行遵守所在地法律法规，开发者不对任何不当使用行为承担责任。
