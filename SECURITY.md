# 安全策略 (Security Policy)

ClashYuer 包含与 macOS 系统网络配置和虚拟网卡交互的特权辅助组件（`ClashYuerHelper`），我们高度重视任何潜在的权限边界、配置解析或命令注入风险。

## 受支持的版本

| 版本 | 支持状态 |
| :--- | :--- |
| `1.0.x` | 持续维护与接收修复 |

## 报告安全问题

如果你在以下模块发现了潜在的安全问题，请**不要**直接在公开 Issues 中披露利用细节：

- `ClashYuerHelper` 调用方签名/CDHash 校验与 MachService 通信边界
- `AgeDecryptor` 流式解密与订阅拉取边界限制
- 本地 PAC 服务与 YAML 解析器（`CYaml`）输入处理
- 本地存储权限（`~/Library/Application Support/ClashYuer` 的 `0700` / `0600` 隔离）

请优先通过 GitHub 仓库的 **Security → Report a vulnerability（私密安全通告）** 提交复现步骤与影响范围说明，我们会尽快响应并在修复版本发布后致谢。
