# 4 阶段 YAML 覆写详解

更新远程订阅时，如果直接手动修改订阅原文件，下次拉取更新就会把你的自定义规则、自建节点或 DNS 配置全部冲掉。

ClashYuer 在 **「设置 → 覆写」** 中提供了内置语法高亮编辑器、草稿统一保存校验，以及基于 `CYaml` 构建的 **4 阶段确定性 YAML 合并引擎**。

## 四阶段执行顺序与修饰符语法

当你启用一份或多份覆写配置时，ClashYuer 会针对目标键名（`key`）严格按照以下 4 个阶段依次结算：

| 阶段 | 键名语法 | 作用行为 | 典型适用场景 |
| :---: | :--- | :--- | :--- |
| **Stage 1** | `key` | **标准深度合并**：与订阅基底映射递归合并（标量与数组按标准覆盖规则处理；若任意覆写声明了 `key!`，则自动跳过 Stage 1）。 | 修改 `sniffer`、局部调整 `dns.fallback` 等字典子项。 |
| **Stage 2** | `key!` | **强制重置替换**：完全丢弃原订阅中的 `key` 及 Stage 1 的所有同名项，从空白基底重新合并所有 `key!` 定义。 | 彻底推翻原订阅混乱的 `dns!` 或 `rule-providers!`，换用自己的干净配置。 |
| **Stage 3** | `+key` | **头部前置插入**：将数组元素按顺序插入到 Stage 1 / Stage 2 结算结果的最顶部（最高匹配优先级）。 | 使用 `+rules` 将自己的内网直连规则或高频域名规则插到所有订阅规则最前面。 |
| **Stage 4** | `key+` | **尾部追加**：将数组元素按顺序追加到结算数组的最底部（兜底或扩展列表）。 | 使用 `proxies+` 追加自建落地节点，或在 `proxy-groups+` 追加自定义策略组。 |

::: info 空值安全语义
在 `+key` 与 `key+` 阶段中，如果传入值为 `null`（空值），引擎会将其视为安全的无操作（No-op），不会报错或清空原数组。
:::

---

## 实战覆写示例

下面是一份常见的个人覆写配置片段，同时演示了强制替换 DNS（`dns!`）、前置高优先级分流规则（`+rules`）以及尾部追加自建节点（`proxies+`）：

```yaml
# Stage 2: 彻底替换订阅自带的 DNS 配置
dns!:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  nameserver:
    - https://dns.alidns.com/dns-query
    - https://doh.pub/dns-query

# Stage 3: 插入到规则列表最顶部，优先匹配直连或指定策略组
+rules:
  - DOMAIN-SUFFIX,local,DIRECT
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - DOMAIN-SUFFIX,openai.com,Proxy

# Stage 4: 在订阅节点列表末尾追加自建节点
proxies+:
  - name: "Home-WireGuard"
    type: wireguard
    server: 203.0.113.10
    port: 51820
```

## 内置编辑器与预览技巧

- **统一草稿校验**：编辑覆写 YAML 时支持标准 `Cmd+Z` 撤销重做与保存前语法校验；若缩进或键名语法有误，保存时会直接给出定位提示而不会写入损坏配置。
- **合并结果预览**：不确定多条覆写叠加后的最终配置长什么样？可在订阅预览窗口直接对照查看编译后的运行时 YAML。
