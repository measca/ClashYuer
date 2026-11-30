# 常见问题与彻底卸载

## 1. 首次打开提示“无法验证开发者”或“ClashYuer 已损坏，无法打开”？

这是 macOS Gatekeeper 对未付费公证（Ad-hoc 签名）下载应用的标准拦截提示，并非安装包损坏。将 `ClashYuer.app` 拖入 `/Applications` 后，在终端执行一次以下命令即可解决：

```bash
sudo xattr -rd com.apple.quarantine /Applications/ClashYuer.app
```

---

## 2. 点击启动提示“请先下载或导入代理内核”？

ClashYuer 安装包仅包含纯原生图形界面与网络辅助工具，不内置代理内核。请点击菜单栏图标打开 **「内核 → 内核与维护」**，点击在线下载最新 `Mihomo` 内核（或导入本地已有的 `mihomo` 可执行文件）后再启动。

---

## 3. 开启虚拟网卡 (TUN) 失败，或者升级版本后提示重新授权？

- 首次开启 TUN 需要安装系统特权服务 `/Library/PrivilegedHelperTools/com.clashyuer.helper`。
- 对于 Ad-hoc 签名版本，为了防止其他恶意软件冒用特权接口，`ClashYuerHelper` 会绑定当前 `ClashYuer.app` 的代码签名哈希（`CDHash`）。**当你替换升级了新版 `ClashYuer.app` 后，系统重新请求一次管理员密码来更新安全哈希基线属于正常的安全设计**。
- 若遇到网络异常，可先在菜单栏关闭「虚拟网卡」与「系统代理」，并在「内核与维护」中点击「清理 DNS 缓存」与「清理 FakeIP 缓存」后重试。

---

## 4. 终端里的 `git`、`curl`、`brew` 怎么走代理？

有两种推荐方式：

1. **开启虚拟网卡 (TUN) 模式（最省心）**：所有命令行工具自动透明分流，无需设置环境变量。
2. **使用环境变量（仅开启系统代理时）**：点击状态栏菜单中的 **「复制终端代理命令」**，在当前终端窗口粘贴回车即可自动配置 `http_proxy`、`https_proxy` 与 `all_proxy`（默认指向 `127.0.0.1:7890`）。

---

## 5. 配置文件和日志存在哪里？

ClashYuer 遵循 macOS 标准目录规范，所有用户态数据均收敛在单一私有目录（权限 `0700`）：

```text
~/Library/Application Support/ClashYuer/
├── state.json          # 应用设置与状态（自动维护 state.json.bak 备份）
├── proxy.pac           # 本地自定义 PAC 脚本
├── subscriptions/      # 已下载或解密后的订阅配置（权限 0600）
├── overrides/          # 自定义 YAML 覆写文件
├── cores/              # 已安装或导入的 Mihomo 内核二进制
├── runtime/            # 编译合并后的运行时配置与 PID
└── logs/               # 应用运行日志与内核标准错误日志
```

---

## 6. 如何干净、彻底地卸载 ClashYuer？

1. 先在状态栏菜单中关闭「系统代理」与「虚拟网卡」，然后点击 **「退出」**。
2. 如果从未开启过 TUN 模式，直接删除 `/Applications/ClashYuer.app` 与用户数据目录即可。
3. 如果曾开启过 TUN 模式，在终端执行以下命令即可一键移除特权辅助服务与全部本地数据：

```bash
sudo launchctl bootout system /Library/LaunchDaemons/com.clashyuer.helper.plist 2>/dev/null || true
sudo rm -rf /Library/LaunchDaemons/com.clashyuer.helper.plist \
            /Library/PrivilegedHelperTools/com.clashyuer.helper \
            "/Library/Application Support/ClashYuerHelper"
rm -rf /Applications/ClashYuer.app ~/Applications/ClashYuer.app \
       "$HOME/Library/Application Support/ClashYuer"
```
