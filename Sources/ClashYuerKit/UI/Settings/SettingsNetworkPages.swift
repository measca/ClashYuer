import AppKit
import SwiftUI

// MARK: - Reusable Address List Section with Presets Menu

@MainActor
struct AddressListSection: View {
    let title: String
    let itemName: String
    let hint: String
    let presets: [String]
    @Binding var addresses: [String]
    let language: AppLanguage
    var onPendingInputChange: ((Bool) -> Void)? = nil

    private func containsPreset(_ preset: String) -> Bool {
        addresses.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(preset) == .orderedSame
        }
    }

    var body: some View {
        Section {
            AddressListEditor(
                addresses: $addresses, itemName: itemName, language: language,
                onPendingInputChange: onPendingInputChange)
        } header: {
            HStack {
                Text(title)
                Spacer()
                if !presets.isEmpty {
                    AnchoredMenu {
                        presets.map { value in
                            let exists = containsPreset(value)
                            return .action(value, selected: exists, enabled: !exists) {
                                if !containsPreset(value) { addresses.append(value) }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Label(L10n.tr(language, "添加预设", "Add Preset"), systemImage: "plus")
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                    }
                    .buttonStyle(WindowActionStyle.section)
                    .fixedSize()
                }
            }
        } footer: {
            if !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 1. General Settings Page

@MainActor
struct GeneralSettingsPage: View {
    let state: AppState
    @Binding var draft: AppSettings
    @Binding var rawFieldTexts: [SettingsValidationField: String]
    @Binding var rawFieldErrors: [SettingsValidationField: String]
    var conflictingFields: Set<SettingsValidationField> = []

    var body: some View {
        let lang = state.language
        let en = lang == .english
        Form {
            Section(state.tr("启动", "Startup")) {
                Toggle(state.tr("登录时自动启动", "Launch at Login"), isOn: $draft.general.launchAtLogin)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section(state.tr("外观", "Appearance")) {
                Picker(state.tr("主题外观", "Appearance"), selection: $draft.general.appearance) {
                    Text(state.tr("跟随系统", "Follow System")).tag(AppearanceMode.system)
                    Text(state.tr("浅色", "Light")).tag(AppearanceMode.light)
                    Text(state.tr("深色", "Dark")).tag(AppearanceMode.dark)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Picker(state.tr("显示语言", "Language"), selection: $draft.general.language) {
                    Text("简体中文").tag(AppLanguage.simplifiedChinese)
                    Text("English").tag(AppLanguage.english)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Picker(state.tr("菜单栏显示", "Menu Bar Display"), selection: $draft.general.menuDisplay) {
                    Text(state.tr("图标与网速", "Icon & Speed")).tag(MenuDisplayMode.iconAndSpeed)
                    Text(state.tr("仅图标", "Icon Only")).tag(MenuDisplayMode.iconOnly)
                    Text(state.tr("仅网速", "Speed Only")).tag(MenuDisplayMode.speedOnly)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section {
                ListenerPortRow(
                    title: state.tr("混合端口", "Mixed Port"),
                    port: $draft.proxy.listeners.mixed, language: lang,
                    hasConflict: conflictingFields.contains(.mixedPort),
                    rawText: $rawFieldTexts.optionalValue(for: .mixedPort)
                ) { $rawFieldErrors.setOptional($0, for: .mixedPort) }
                ListenerPortRow(
                    title: "HTTP", port: $draft.proxy.listeners.http, language: lang,
                    hasConflict: conflictingFields.contains(.httpPort),
                    rawText: $rawFieldTexts.optionalValue(for: .httpPort)
                ) { $rawFieldErrors.setOptional($0, for: .httpPort) }
                ListenerPortRow(
                    title: "SOCKS", port: $draft.proxy.listeners.socks, language: lang,
                    hasConflict: conflictingFields.contains(.socksPort),
                    rawText: $rawFieldTexts.optionalValue(for: .socksPort)
                ) { $rawFieldErrors.setOptional($0, for: .socksPort) }
            } header: {
                Text(state.tr("入站端口", "Listeners"))
            } footer: {
                Text(
                    state.tr(
                        "所有已启用入站端口与管理接口端口不可冲突。",
                        "Ports must be unique across all enabled listeners and the controller.")
                )
                .font(.caption).foregroundStyle(.secondary)
            }

            Section(state.tr("内核网络", "Core Network")) {
                let hasAnyListener = draft.proxy.listeners.hasProxyListener
                Toggle(state.tr("允许局域网连接", "Allow LAN"), isOn: $draft.proxy.allowLAN)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                    .disabled(!hasAnyListener && !draft.proxy.allowLAN)
                    .help(
                        hasAnyListener
                            ? ""
                            : state.tr("请先启用至少一个入站端口", "Enable at least one inbound listener port first"))
                Toggle("IPv6", isOn: $draft.proxy.ipv6)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Toggle(state.tr("TCP 并发连接", "TCP Concurrent"), isOn: $draft.proxy.tcpConcurrent)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Picker(state.tr("内核日志级别", "Core Log Level"), selection: $draft.proxy.logLevel) {
                    ForEach(LogLevel.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section {
                let urlInvalid = !GeneralSettings.isValidLatencyTestURL(draft.general.latencyTestURL)
                HStack(spacing: 10) {
                    Text(state.tr("测速地址", "Test URL"))
                    Spacer(minLength: 8)
                    TextField(
                        "", text: $draft.general.latencyTestURL,
                        prompt: Text(verbatim: GeneralSettings.defaultLatencyTestURL)
                    )
                    .suppressSystemTextAssistants().labelsHidden().textFieldStyle(.plain)
                    .font(.system(size: 12)).multilineTextAlignment(.trailing)
                    .foregroundStyle(urlInvalid ? Color.red : Color.primary)
                    .frame(maxWidth: 280)
                    .accessibilityLabel(state.tr("测速地址", "Latency Test URL"))
                    .onAppear(perform: syncLatencyURLError)
                    .onChange(of: draft.general.latencyTestURL) { _, _ in syncLatencyURLError() }
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                HStack {
                    Text(state.tr("延迟测试并发数", "Concurrency"))
                    Spacer()
                    ValidatedIntTextField(
                        title: "", labelsHidden: true,
                        value: $draft.general.latencyConcurrency,
                        range: GeneralSettings.latencyConcurrencyRange, width: 56,
                        rawText: $rawFieldTexts.optionalValue(for: .latencyConcurrency),
                        errorMessage: { _ in
                            state.tr("延迟测试并发数需在 1–128 之间", "Latency concurrency must be 1–128")
                        },
                        onErrorChange: { $rawFieldErrors.setOptional($0, for: .latencyConcurrency) })
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                HStack {
                    Text(state.tr("超时时间", "Timeout"))
                    Spacer()
                    ValidatedIntTextField(
                        title: "", labelsHidden: true,
                        value: $draft.general.latencyTimeoutMs, range: 500...30000, width: 56,
                        rawText: $rawFieldTexts.optionalValue(for: .latencyTimeout),
                        errorMessage: { _ in
                            state.tr("测速超时需在 500–30000 ms 之间", "Latency timeout must be 500–30000 ms")
                        },
                        onErrorChange: { $rawFieldErrors.setOptional($0, for: .latencyTimeout) })
                    Text(verbatim: "ms").foregroundStyle(.secondary)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            } header: {
                HStack {
                    Text(state.tr("延迟测速", "Latency Test"))
                    Spacer()
                    let currentTrimmed = draft.general.latencyTestURL.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    AnchoredMenu {
                        GeneralSettings.latencyTestURLPresets.map { preset in
                            let selected = currentTrimmed.caseInsensitiveCompare(preset.url) == .orderedSame
                            return .action("\(preset.label) · \(preset.url)", selected: selected) {
                                draft.general.latencyTestURL = preset.url
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Label(state.tr("预设地址", "Presets"), systemImage: "bolt.horizontal")
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                    }
                    .buttonStyle(WindowActionStyle.section)
                    .fixedSize()
                }
            } footer: {
                Text(
                    state.tr(
                        "用于节点与策略组延迟检测，保存后立即生效且无需重启内核；保持默认值时优先采用订阅策略组自带的测速参数。",
                        "Used for manual node & group latency checks without restarting the core. Default values yield to per-group URL/timeout when specified in the subscription."
                    )
                )
                .font(.caption).foregroundStyle(.secondary)
            }

            Section(state.tr("切换与连接", "Switching & Connections")) {
                HelpToggleRow(
                    title: state.tr("热重载应用配置变更", "Hot Reload on Subscription Switch"),
                    isOn: $draft.general.hotReloadOnSubscriptionSwitch,
                    helpText: state.tr(
                        "启用后切换订阅、刷新当前订阅、保存覆写及兼容的内核设置时优先通过 API 热重载而无需重启进程；若管理接口或 TUN 参数变化将自动回退为安全重启。",
                        "Applies subscription switches, subscription refreshes, override saves, and compatible core settings via the core API without restarting the process; automatically falls back to a clean restart when controller or TUN parameters change."
                    ),
                    en: en)
                HelpToggleRow(
                    title: state.tr("热重载切换订阅时关闭连接", "Close Connections After Hot Reload"),
                    isOn: $draft.general.closeConnectionsOnHotReload,
                    disabled: !draft.general.hotReloadOnSubscriptionSwitch,
                    helpText: state.tr(
                        "仅在启用「切换订阅时热重载配置」后生效，热重载切换订阅成功后关闭所有现有连接。",
                        "Only takes effect when Hot Reload on Subscription Switch is enabled; closes all active connections after switching subscriptions via hot reload."
                    ),
                    en: en)
                HelpToggleRow(
                    title: state.tr("切换代理/模式时关闭连接", "Close Connections on Proxy/Mode Change"),
                    isOn: $draft.general.autoCloseConnections, en: en)
                HelpToggleRow(
                    title: state.tr("仅关闭切换组的连接", "Close Switched Group Connections Only"),
                    isOn: $draft.general.autoCloseGroupConnectionsOnly,
                    disabled: !draft.general.autoCloseConnections,
                    helpText: state.tr(
                        "需开启「切换代理/模式时关闭连接」；切换节点时仅关闭经过该代理组的连接，不影响直连及其他无关策略组的连接。",
                        "Requires Close Connections on Proxy/Mode Change; when switching nodes in a proxy group, only closes connections routed through that group."
                    ),
                    en: en)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func syncLatencyURLError() {
        $rawFieldErrors.setOptional(
            GeneralSettings.isValidLatencyTestURL(draft.general.latencyTestURL)
                ? nil
                : state.tr(
                    "测速地址需为包含有效主机的 http:// 或 https:// 链接。",
                    "Latency test URL must use http:// or https:// with a valid host."),
            for: .latencyTestURL)
    }
}

@MainActor
struct HelpToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var disabled: Bool = false
    var helpText: String? = nil
    var en: Bool = false
    @State private var hoveringHelp = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(disabled ? .tertiary : .primary)
                if let helpText {
                    AnchoredPopoverButton(
                        width: 284,
                        helpText: helpText,
                        accessibilityLabelText: en ? "\(title) Info" : "\(title)说明"
                    ) { isShown in
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(hoveringHelp || isShown ? .primary : .secondary)
                            .frame(width: 20, height: 20).contentShape(Rectangle())
                    } content: {
                        HelpInfoPopoverContent(text: helpText)
                    }
                    .onHover { hoveringHelp = $0 }
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).fixedSize().disabled(disabled)
        }
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }
}

@MainActor
struct HelpInfoPopoverContent: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 12)).foregroundStyle(.primary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(width: 284, alignment: .leading)
    }
}

// MARK: - 2. TUN Settings Page

@MainActor
struct TunSettingsPage: View {
    let state: AppState
    @Binding var draft: TunSettings
    let mtuRange: ClosedRange<Int>
    @Binding var rawFieldTexts: [SettingsValidationField: String]
    @Binding var rawFieldErrors: [SettingsValidationField: String]
    var onPendingInputChange: ((String, Bool) -> Void)? = nil

    private var deviceInvalid: Bool {
        let trimmed = draft.device.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let suffix = trimmed.dropFirst(4)
        return
            !(trimmed.hasPrefix("utun")
            && !suffix.isEmpty
            && suffix.allSatisfy { $0.isASCII && $0.isNumber }
            && (Int16(suffix).map { $0 >= 0 } ?? false))
    }

    private func syncDeviceError() {
        $rawFieldErrors.setOptional(
            deviceInvalid
                ? state.tr(
                    "需留空或为 utun0–utun32767（如 utun1989）",
                    "Must be empty or utun0–utun32767 (e.g., utun1989)")
                : nil,
            for: .tunDevice)
    }

    var body: some View {
        Form {
            Section(state.tr("网络", "Network")) {
                Picker(state.tr("协议栈", "Stack"), selection: $draft.stack) {
                    ForEach([TunStack.gvisor, .mixed, .system], id: \.self) { stack in
                        Text(verbatim: stack == .gvisor ? "gVisor" : stack.rawValue.capitalized).tag(stack)
                    }
                }
                .pickerStyle(.menu).frame(height: SettingsFormMetrics.rowContentHeight)

                TextField(
                    state.tr("网卡设备名", "Device Name"), text: $draft.device, prompt: Text("utun1989")
                )
                .suppressSystemTextAssistants().textFieldStyle(.plain).multilineTextAlignment(.trailing)
                .foregroundStyle(deviceInvalid ? Color.red : Color.primary)
                .frame(height: SettingsFormMetrics.rowContentHeight)
                .onAppear(perform: syncDeviceError)
                .onChange(of: draft.device) { _, _ in syncDeviceError() }

                ValidatedIntTextField(
                    title: "MTU", value: $draft.mtu, range: mtuRange,
                    rawText: $rawFieldTexts.optionalValue(for: .tunMTU),
                    errorMessage: { r in
                        state.tr(
                            "MTU 范围需为 \(r.lowerBound)–65535", "MTU must be \(r.lowerBound)–65535")
                    },
                    onErrorChange: { $rawFieldErrors.setOptional($0, for: .tunMTU) }
                )
                .frame(height: SettingsFormMetrics.rowContentHeight)
                if mtuRange.lowerBound < 1280, draft.mtu < 1280, draft.strictRoute, draft.autoRoute {
                    Text(TunSettings.strictIPv6MTURequirement(state.language))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section(state.tr("路由", "Routing")) {
                Toggle(state.tr("严格路由", "Strict Route"), isOn: $draft.strictRoute)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Toggle(state.tr("自动配置路由", "Auto Route"), isOn: $draft.autoRoute)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Toggle(state.tr("自动检测出口网卡", "Auto Detect Interface"), isOn: $draft.autoDetectInterface)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section("DNS") {
                let hasUDPHijack = draft.dnsHijack.contains {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("tcp://")
                }
                let autoDNSReady = draft.autoRoute && hasUDPHijack
                Toggle(state.tr("自动接管系统 DNS", "Auto System DNS"), isOn: $draft.autoDNS)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                    .opacity(autoDNSReady ? 1 : 0.55)
                    .help(
                        autoDNSReady
                            ? ""
                            : state.tr(
                                "需同时开启「自动配置路由」且包含至少一条 UDP 53 劫持规则（如 any:53）方可生效。",
                                "Requires Auto Route and at least one UDP :53 DNS Hijack rule (e.g. any:53) to take effect."
                            ))
            }

            AddressListSection(
                title: state.tr("DNS 劫持", "DNS Hijack"),
                itemName: state.tr("劫持地址", "hijack address"),
                hint: state.tr(
                    "每行一个地址，例如 any:53、tcp://any:53。拖动条目可调整顺序。",
                    "One address per line, e.g. any:53 or tcp://any:53. Drag items to reorder."),
                presets: ["any:53", "tcp://any:53"], addresses: $draft.dnsHijack,
                language: state.language,
                onPendingInputChange: { onPendingInputChange?("tun.dnsHijack", $0) })

            AddressListSection(
                title: state.tr("排除网段", "Excluded Routes"),
                itemName: state.tr("排除网段", "excluded route"),
                hint: state.tr(
                    "这些网段不经过虚拟网卡，支持 IPv4 与 IPv6 CIDR。",
                    "Traffic to these IPv4 or IPv6 CIDRs bypasses the TUN device."),
                presets: TunSettings.defaultRouteExclude, addresses: $draft.routeExclude,
                language: state.language,
                onPendingInputChange: { onPendingInputChange?("tun.routeExclude", $0) })
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

// MARK: - 3. System Proxy Settings Page

@MainActor
struct SystemProxySettingsPage: View {
    let state: AppState
    @Binding var draft: SystemProxySettings
    let pacDraft: PACScriptDraftModel
    var onPendingInputChange: ((String, Bool) -> Void)? = nil
    @State private var localPACScript: String = ""

    var body: some View {
        Form {
            Section(state.tr("代理设置", "Proxy Mode")) {
                Picker(state.tr("系统代理模式", "System Proxy Mode"), selection: $draft.mode) {
                    Text(state.tr("手动代理", "Manual Proxy")).tag(ProxyMode.manual)
                    Text("PAC").tag(ProxyMode.pac)
                }
                .pickerStyle(.menu).frame(height: SettingsFormMetrics.rowContentHeight)
            }

            if draft.mode == .manual {
                AddressListSection(
                    title: state.tr("绕过系统代理", "Bypass System Proxy"),
                    itemName: state.tr("绕过地址", "bypass address"),
                    hint: state.tr(
                        "这些域名与地址直接连接。拖动条目可调整顺序。",
                        "These domains and addresses connect directly. Drag items to reorder."),
                    presets: SystemProxySettings.defaultBypass, addresses: $draft.bypass,
                    language: state.language,
                    onPendingInputChange: { onPendingInputChange?("systemProxy.bypass", $0) })
            } else {
                Section {
                    if let error = pacDraft.loadError {
                        Text(error).textSelection(.enabled)
                        HStack {
                            Button(state.tr("在访达中显示文件", "Show in Finder")) {
                                NSWorkspace.shared.activateFileViewerSelecting([state.storage.pacFileURL])
                            }
                            Button(state.tr("重新读取", "Reload")) { pacDraft.loadIfNeeded(from: state.storage) }
                        }
                    } else {
                        NativeYAMLEditor(text: $localPACScript, syntax: .javascript, drawsBackground: false)
                            .frame(height: 274).padding(-6)
                    }
                } header: {
                    HStack {
                        Text(state.tr("PAC 脚本", "PAC Script"))
                        Spacer()
                        Button {
                            pacDraft.resetToDefault()
                            localPACScript = pacDraft.currentScript
                        } label: {
                            Label(
                                state.tr("恢复默认", "Reset Default"), systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(WindowActionStyle.section)
                        .disabled(pacDraft.isDefault).fixedSize()
                    }
                } footer: {
                    Text(
                        state.tr(
                            "脚本中的 %proxy-host%、%proxy-chain% 和 %mixed-port% 会自动替换为当前监听端口，点击右上角保存后校验并生效。",
                            "Placeholders %proxy-host%, %proxy-chain%, and %mixed-port% are substituted automatically. Click Save to validate and apply."
                        )
                    )
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            pacDraft.loadIfNeeded(from: state.storage)
            localPACScript = pacDraft.currentScript
        }
        .onChange(of: pacDraft.externalRevision) { _, _ in
            if localPACScript != pacDraft.currentScript { localPACScript = pacDraft.currentScript }
        }
        .onChange(of: localPACScript) { _, newValue in pacDraft.updateFromEditor(newValue) }
    }
}

@MainActor
struct NetworkRecoverySheet: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var restoring = false
    @State private var completed = false
    @State private var errorMessage: String?

    private var helperStatusText: String {
        switch state.helperState.status {
        case .enabled: state.tr("已授权", "Authorized")
        case .needsApproval: state.tr("需在系统设置批准", "Needs Approval")
        case .notInstalled: state.tr("未安装", "Not Installed")
        case .notConfigured: state.tr("不可用", "Unavailable")
        case .error(let detail): detail
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 14) {
                Text(state.tr("系统网络恢复", "System Network Recovery"))
                    .font(.system(size: 16, weight: .semibold))
                Text(
                    state.tr(
                        "如果异常退出后系统代理或虚拟网卡 DNS 仍处于残留状态，可在此一键清理并恢复系统默认网络配置。",
                        "If system proxy or TUN DNS settings remain applied after an unexpected exit, restore them cleanly to macOS defaults."
                    )
                )
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Form {
                    Section(state.tr("当前状态", "Current State")) {
                        LabeledContent(state.tr("系统代理", "System Proxy")) {
                            Text(
                                state.settings.systemProxy.enabled
                                    ? (state.coreState.isRunning
                                        ? state.tr("已开启", "Enabled")
                                        : state.tr("已预设（内核未运行）", "Preset (Core Stopped)"))
                                    : state.tr("已关闭", "Disabled")
                            )
                            .foregroundStyle(.secondary)
                        }
                        LabeledContent("TUN") {
                            Text(
                                (state.coreState.runningInfo?.tunEnabled ?? false)
                                    ? state.tr("已开启", "Enabled")
                                    : (state.settings.tunEnabled
                                        ? state.tr("已预设（内核未运行）", "Preset (Core Stopped)")
                                        : state.tr("已关闭", "Disabled"))
                            )
                            .foregroundStyle(.secondary)
                        }
                        LabeledContent(state.tr("助手状态", "Helper Status")) {
                            Text(helperStatusText)
                                .foregroundStyle(
                                    state.helperState.status == .enabled ? Color.green : Color.secondary
                                )
                                .lineLimit(1)
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)

                if completed {
                    Label(
                        state.tr("已成功恢复系统代理与网络配置。", "System proxy and TUN network state restored."),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.system(size: 12)).foregroundStyle(.green)
                } else if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 12)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 24).padding(.top, 24)

            SheetActionFooter {
                if restoring { ProgressView().controlSize(.small) }
                Spacer()
                SheetCancelButton(title: state.tr("完成", "Done")) { dismiss() }.disabled(restoring)
                Button(role: .destructive) {
                    restoring = true
                    completed = false
                    errorMessage = nil
                    Task {
                        let err = await state.restoreSystemNetwork(
                            showErrorToast: false, showSuccessToast: false)
                        state.refreshHelperStatus()
                        restoring = false
                        if let err, !err.isEmpty { errorMessage = err } else { completed = true }
                    }
                } label: {
                    Text(state.tr("立即恢复网络", "Restore Network"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(restoring || state.isCoreLifecycleBusy || state.helperState.isRecoveryBusy)
            }
        }
        .frame(width: 480, height: 350)
        .background(Color(nsColor: .textBackgroundColor))
        .interactiveDismissDisabled(restoring)
        .onAppear { state.refreshHelperStatus() }
    }
}

// MARK: - 7. Controller Settings Page

@MainActor
struct ControllerSettingsPage: View {
    let state: AppState
    @Binding var draft: ControllerSettings
    @Binding var rawFieldTexts: [SettingsValidationField: String]
    @Binding var rawFieldErrors: [SettingsValidationField: String]
    var hasConflict = false
    var onPendingInputChange: ((String, Bool) -> Void)? = nil
    @State private var confirmingResetSecret = false
    @State private var secretFeedback = TransientFeedback()

    var body: some View {
        Form {
            Section {
                ValidatedIntTextField(
                    title: state.tr("监听端口", "Port"), value: $draft.port, range: 1...65535,
                    hasExternalError: hasConflict,
                    rawText: $rawFieldTexts.optionalValue(for: .controllerPort),
                    errorMessage: { _ in state.tr("端口范围需为 1–65535", "Port must be 1–65535") },
                    onErrorChange: { $rawFieldErrors.setOptional($0, for: .controllerPort) }
                )
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Toggle(state.tr("允许局域网访问接口", "Allow LAN Access"), isOn: $draft.allowLAN)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            } header: {
                Text(state.tr("监听设置", "Listening"))
            } footer: {
                Text(state.tr("修改后点击右上角保存并同步生效。", "Changes apply after saving and restarting the core."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Section(state.tr("身份认证", "Authentication")) {
                HStack(spacing: 8) {
                    Text(state.tr("访问密钥", "Secret"))
                    Spacer(minLength: 4)
                    Text(draft.secret.isEmpty ? state.tr("未设置", "Not Set") : "••••••••••••")
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    WindowIconButton(
                        symbol: "arrow.clockwise",
                        title: secretFeedback.isActive
                            ? state.tr("已重新生成", "Regenerated")
                            : state.tr("重新生成密钥", "Regenerate Secret"),
                        confirmed: secretFeedback.isActive, size: 26
                    ) { confirmingResetSecret = true }
                    CopyIconButton(
                        title: state.tr("复制密钥", "Copy Secret"),
                        copiedTitle: state.tr("已复制", "Copied"), size: 26
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft.secret, forType: .string)
                    }
                    .disabled(draft.secret.isEmpty)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section {
                AddressListEditor(
                    addresses: $draft.allowedOrigins,
                    itemName: state.tr("浏览器来源", "web origin"),
                    language: state.language,
                    onPendingInputChange: { onPendingInputChange?("controller.allowedOrigins", $0) })
            } header: {
                Text(state.tr("允许的浏览器来源", "Allowed Web Origins"))
            } footer: {
                Text(state.tr("用于控制外部 Web 面板跨域访问管理接口。", "Controls CORS access for external web dashboards."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .confirmationDialog(
            state.tr("确认重新生成管理接口密钥？", "Regenerate controller secret?"),
            isPresented: $confirmingResetSecret
        ) {
            Button(state.tr("重新生成", "Regenerate"), role: .destructive) {
                draft.secret = AppStorage.generateSecret()
                secretFeedback.trigger()
            }
            Button(state.tr("取消", "Cancel"), role: .cancel) {}
        }
        .onDisappear { secretFeedback.cancel() }
    }
}
