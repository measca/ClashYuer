# 安装与三步快速配置

本指南帮助你在 3 分钟内完成 ClashYuer 的安装、首次放行以及代理内核与订阅初始化。

## 系统要求

- **操作系统**：macOS 15.0（Sequoia）及以上版本
- **处理器架构**：Apple Silicon（M 系列芯片）原生构建

## 下载与首次打开放行

1. 前往下载最新镜像 **[ClashYuer.dmg](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg)**（或压缩包 **[ClashYuer.zip](https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.zip)**）。
2. 双击挂载 `.dmg`，将 `ClashYuer.app` 拖入右侧的 `Applications`（应用程序）文件夹。
3. **解除 macOS Gatekeeper 下载隔离提示**：

::: warning 为什么会提示“无法验证开发者”或“已损坏”？
ClashYuer 开源构建采用 Ad-hoc 签名，未绑定付费 Apple Developer ID 公证证书。macOS 会默认拦截带有浏览器下载隔离标记（`com.apple.quarantine`）的应用。
:::

打开系统自带的「终端（Terminal）」，执行一次以下命令（需输入开机密码）：

```bash
sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
```

执行完成后，即可在「应用程序」或聚焦搜索中正常启动 ClashYuer，屏幕右上角菜单栏会出现猫咪状态栏图标。

---

## 首次配置三步走

ClashYuer 采用**界面与代理内核解耦**的设计，应用安装包内不预置任何代理内核二进制文件，首次使用请按顺序完成以下三步：

### 第一步：安装 Mihomo 内核

1. 点击菜单栏 ClashYuer 图标，选择 **「内核 → 内核与维护」**。
2. 在内核管理区域点击在线获取最新稳定版 `MetaCubeX/mihomo` 内核（应用会自动匹配当前芯片架构并校验可执行权限）；如果你本地已有编译好的 `mihomo` 二进制文件，也可以直接点击本地导入。
3. （可选）在同一窗口的外部资源区域，可按需一键拉取或更新 `geoip.dat`、`geosite.dat`、`country.mmdb` 与 `GeoLite2-ASN.mmdb`。

### 第二步：添加并选中订阅

1. 点击菜单栏图标，选择 **「订阅 → 订阅管理」**。
2. 点击新建订阅：
   - **远程订阅**：填入 `http://` 或 `https://` 订阅链接（若该订阅使用 `age` 加密，同时在解密密钥栏填入 `AGE-SECRET-KEY-1...` 私钥）。
   - **本地配置**：导入或粘贴本地 Clash / Mihomo YAML 配置文件。
3. 拉取成功后，将该订阅设为**当前激活订阅**。

### 第三步：启动内核并选择接管方式

回到菜单栏快捷菜单启动内核，然后根据使用场景选择流量接管方式：

- **日常浏览器与常规桌面应用**：开启 **「系统代理」** 即可（默认混合监听端口 `7890`，无需管理员权限）。
- **命令行工具、游戏或不支持系统代理的应用**：开启 **「虚拟网卡 (TUN)」**（首次开启会弹出一次 macOS 管理员密码窗口，用于注册安装特权辅助服务 `com.clashyuer.helper`）。
- **分流模式切换**：可在菜单栏或「分流」窗口随时切换 **规则（Rule）**、**全局（Global）** 与 **直连（Direct）** 模式。
