# 订阅管理与 `age` 加密订阅

在 **「订阅管理」** 窗口中，ClashYuer 支持远程 HTTP(S) 订阅、本地 YAML 配置以及**原生 `age` 私钥加密订阅**。

## 远程与本地订阅能力

- **Meta UA 与流量信息解析**：拉取远程订阅时兼容 Mihomo / Clash.Meta 响应头，自动解析已用流量、总配额、到期时间及订阅门户链接。
- **源内容预览与校验**：保存或更新订阅后，可通过源预览弹窗直接查看原始 YAML 内容与覆写合并后的最终产物对比。
- **自定义状态栏订阅菜单**：当订阅数量较多时，可按需勾选仅将常用订阅展示在状态栏快捷菜单中。
- **私有权限存储**：所有下载或解密后的订阅文件均以原子写入方式存储在 `~/Library/Application Support/ClashYuer/subscriptions/` 下，目录权限严格锁定为 `0700`、文件权限锁定为 `0600`。

---

## 特色亮点：原生 `age` 加密订阅

许多进阶用户习惯自己维护完整的 Mihomo YAML 配置，并希望托管在 GitHub 公开仓库、Cloudflare R2、Gist 或静态托管服务上实现多台 Mac 同步——但直接上传明文 YAML 会导致节点密码和服务器 IP 瞬间泄露。

ClashYuer 在应用层直接内置了符合 `age-encryption.org/v1` 规范的流式解密器（基于 Apple `CryptoKit` 原生实现 `X25519 + HKDF-SHA256 + STREAM ChaCha20-Poly1305`），**无需在系统上额外安装 `age` 命令行即可自动拉取并流式解密**。

### 第一步：在发布端生成 `age` 密钥对并加密配置

在你维护配置文件的电脑或 CI 环境安装标准 `age` 工具（例如 `brew install age`），生成一对密钥：

```bash
age-keygen -o clashyuer-key.txt
```

输出的 `clashyuer-key.txt` 形如：

```text
# public key: age1vmvmdyxnacnnh6czyxhe66n6g3ltfdl5ftc6hjg5zn89rhcuap9qclhk6k
AGE-SECRET-KEY-1...（你的私钥，请妥善保管）
```

使用公钥将你的明文 `config.yaml` 加密为二进制或 ASCII Armor（`-a`）格式均可（ClashYuer 同时支持两种格式）：

```bash
age -a -r age1vmvmdyxnacnnh6czyxhe66n6g3ltfdl5ftc6hjg5zn89rhcuap9qclhk6k \
  -o config.yaml.age config.yaml
```

现在你可以放心地把 `config.yaml.age` 上传到任意公开静态链接（如 GitHub Raw / Pages / 对象存储）。

### 第二步：在 ClashYuer 中配置自动解密

1. 打开 **「订阅管理 → 添加远程订阅」**。
2. **订阅地址**：填入 `config.yaml.age` 的公开 `https://` 直链。
3. **解密私钥（Identity Key）**：填入刚才生成的 `AGE-SECRET-KEY-1...` 私钥字符串（支持多行注释与多把备用私钥）。
4. 点击保存并更新：ClashYuer 检测到加密头后会自动以 64 KB 分块流式验证并解密，直接写入本地受保护的 `0600` 订阅文件，全程不在磁盘产生未加密临时副本。

::: tip 安全边界限制
为防止恶意构造的超大型加密载荷耗尽内存，`AgeDecryptor` 默认对单份解密后配置施加 16 MB 上限，并在任意分块 Poly1305 认证标签不匹配时立即中止并销毁未完成的临时文件。
:::
