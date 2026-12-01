import AppKit
import SwiftUI

// MARK: - Reusable Address List Section with Presets Menu (+ 添加预设 ⌄)

@MainActor
struct AddressListSection: View {
    let title: String
    let itemName: String
    let hint: String
    let presets: [String]
    @Binding var addresses: [String]
    let language: AppLanguage
    var onPendingInputChange: ((Bool) -> Void)? = nil

    private var en: Bool { language == .english }

    private func containsPreset(_ preset: String) -> Bool {
        addresses.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(preset) == .orderedSame
        }
    }

    var body: some View {
        Section {
            AddressListEditor(
                addresses: $addresses,
                itemName: itemName,
                language: language,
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
                            Label(en ? "Add Preset" : "添加预设", systemImage: "plus")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                    }
                    .buttonStyle(WindowActionStyle.section)
                    .fixedSize()
                }
            }
        } footer: {
            if !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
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

    private var en: Bool { state.language == .english }

    private func rawTextBinding(for field: SettingsValidationField) -> Binding<String?> {
        Binding(
            get: { rawFieldTexts[field] },
            set: { newVal in
                if let newVal {
                    rawFieldTexts[field] = newVal
                } else {
                    rawFieldTexts.removeValue(forKey: field)
                }
            })
    }

    private func updateFieldError(_ field: SettingsValidationField, _ message: String?) {
        if let message {
            rawFieldErrors[field] = message
        } else {
            rawFieldErrors.removeValue(forKey: field)
        }
    }

    var body: some View {
        Form {
            Section(en ? "Startup" : "启动") {
                Toggle(en ? "Launch at Login" : "登录时自动启动", isOn: $draft.general.launchAtLogin)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section(en ? "Appearance" : "外观") {
                Picker(en ? "Appearance" : "主题外观", selection: $draft.general.appearance) {
                    Text(en ? "Follow System" : "跟随系统").tag(AppearanceMode.system)
                    Text(en ? "Light" : "浅色").tag(AppearanceMode.light)
                    Text(en ? "Dark" : "深色").tag(AppearanceMode.dark)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Picker(en ? "Language" : "显示语言", selection: $draft.general.language) {
                    Text("简体中文").tag(AppLanguage.simplifiedChinese)
                    Text("English").tag(AppLanguage.english)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Picker(en ? "Menu Bar Display" : "菜单栏显示", selection: $draft.general.menuDisplay) {
                    Text(en ? "Icon & Speed" : "图标与网速").tag(MenuDisplayMode.iconAndSpeed)
                    Text(en ? "Icon Only" : "仅图标").tag(MenuDisplayMode.iconOnly)
                    Text(en ? "Speed Only" : "仅网速").tag(MenuDisplayMode.speedOnly)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section {
                ListenerPortRow(
                    title: en ? "Mixed Port" : "混合端口",
                    port: $draft.proxy.listeners.mixed,
                    language: state.language,
                    hasConflict: conflictingFields.contains(.mixedPort),
                    rawText: rawTextBinding(for: .mixedPort)
                ) { updateFieldError(.mixedPort, $0) }
                ListenerPortRow(
                    title: "HTTP",
                    port: $draft.proxy.listeners.http,
                    language: state.language,
                    hasConflict: conflictingFields.contains(.httpPort),
                    rawText: rawTextBinding(for: .httpPort)
                ) { updateFieldError(.httpPort, $0) }
                ListenerPortRow(
                    title: "SOCKS",
                    port: $draft.proxy.listeners.socks,
                    language: state.language,
                    hasConflict: conflictingFields.contains(.socksPort),
                    rawText: rawTextBinding(for: .socksPort)
                ) { updateFieldError(.socksPort, $0) }
            } header: {
                Text(en ? "Listeners" : "入站端口")
            } footer: {
                Text(
                    en
                        ? "Ports must be unique across all enabled listeners and the controller."
                        : "所有已启用入站端口与管理接口端口不可冲突。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section(en ? "Core Network" : "内核网络") {
                let hasAnyListener = draft.proxy.listeners.hasProxyListener
                Toggle(en ? "Allow LAN" : "允许局域网连接", isOn: $draft.proxy.allowLAN)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                    .disabled(!hasAnyListener)
                    .help(
                        hasAnyListener
                            ? ""
                            : (en ? "Enable at least one inbound listener port first" : "请先启用至少一个入站端口"))
                Toggle("IPv6", isOn: $draft.proxy.ipv6)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Toggle(en ? "TCP Concurrent" : "TCP 并发连接", isOn: $draft.proxy.tcpConcurrent)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Picker(en ? "Core Log Level" : "内核日志级别", selection: $draft.proxy.logLevel) {
                    ForEach(LogLevel.allCases, id: \.self) { level in
                        Text(level.rawValue.uppercased()).tag(level)
                    }
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section {
                let urlInvalid = !GeneralSettings.isValidLatencyTestURL(draft.general.latencyTestURL)
                HStack(spacing: 10) {
                    Text(en ? "Test URL" : "测速地址")
                    Spacer(minLength: 8)
                    TextField(
                        "",
                        text: $draft.general.latencyTestURL,
                        prompt: Text(verbatim: GeneralSettings.defaultLatencyTestURL)
                    )
                    .suppressSystemTextAssistants()
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(urlInvalid ? Color.red : Color.primary)
                    .frame(maxWidth: 280)
                    .accessibilityLabel(en ? "Latency Test URL" : "测速地址")
                    .onAppear { syncLatencyURLError() }
                    .onChange(of: draft.general.latencyTestURL) { _, _ in syncLatencyURLError() }
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                HStack {
                    Text(en ? "Concurrency" : "延迟测试并发数")
                    Spacer()
                    ValidatedIntTextField(
                        title: "",
                        labelsHidden: true,
                        value: $draft.general.latencyConcurrency,
                        range: GeneralSettings.latencyConcurrencyRange,
                        width: 56,
                        rawText: rawTextBinding(for: .latencyConcurrency),
                        errorMessage: { _ in
                            en
                                ? "Latency concurrency must be 1–128"
                                : "延迟测试并发数需在 1–128 之间"
                        },
                        onErrorChange: { updateFieldError(.latencyConcurrency, $0) })
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                HStack {
                    Text(en ? "Timeout" : "超时时间")
                    Spacer()
                    ValidatedIntTextField(
                        title: "",
                        labelsHidden: true,
                        value: $draft.general.latencyTimeoutMs,
                        range: 500...30000,
                        width: 56,
                        rawText: rawTextBinding(for: .latencyTimeout),
                        errorMessage: { _ in
                            en ? "Latency timeout must be 500–30000 ms" : "测速超时需在 500–30000 ms 之间"
                        },
                        onErrorChange: { updateFieldError(.latencyTimeout, $0) })
                    Text(verbatim: "ms").foregroundStyle(.secondary)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            } header: {
                HStack {
                    Text(en ? "Latency Test" : "延迟测速")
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
                            Label(en ? "Presets" : "预设地址", systemImage: "bolt.horizontal")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                    }
                    .buttonStyle(WindowActionStyle.section)
                    .fixedSize()
                }
            } footer: {
                Text(
                    en
                        ? "Used for manual node & group latency checks without restarting the core."
                        : "用于节点与策略组延迟检测，保存后立即生效且无需重启内核。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section(en ? "Switching & Connections" : "切换与连接") {
                HelpToggleRow(
                    title: en ? "Hot Reload on Subscription Switch" : "切换订阅时热重载配置",
                    isOn: $draft.general.hotReloadOnSubscriptionSwitch,
                    helpText: en
                        ? "Applies subscription switches, subscription refreshes, and override saves via the core API without restarting the process; automatically falls back to a clean restart if TUN parameters change."
                        : "启用后切换订阅、刷新当前订阅或保存覆写时优先通过 API 热重载配置而无需重启内核；若 TUN 网络参数发生变化将自动回退为安全重启。",
                    en: en
                )

                HelpToggleRow(
                    title: en ? "Close Connections After Hot Reload" : "热重载切换订阅时关闭连接",
                    isOn: $draft.general.closeConnectionsOnHotReload,
                    disabled: !draft.general.hotReloadOnSubscriptionSwitch,
                    helpText: en
                        ? "Only takes effect when Hot Reload on Subscription Switch is enabled; closes all active connections after switching subscriptions via hot reload."
                        : "仅在启用「切换订阅时热重载配置」后生效，热重载切换订阅成功后关闭所有现有连接。",
                    en: en
                )

                HelpToggleRow(
                    title: en ? "Close Connections on Proxy/Mode Change" : "切换代理/模式时关闭连接",
                    isOn: $draft.general.autoCloseConnections,
                    en: en
                )

                HelpToggleRow(
                    title: en ? "Close Switched Group Connections Only" : "仅关闭切换组的连接",
                    isOn: $draft.general.autoCloseGroupConnectionsOnly,
                    disabled: !draft.general.autoCloseConnections,
                    helpText: en
                        ? "Requires Close Connections on Proxy/Mode Change; when switching nodes in a proxy group, only closes connections routed through that group."
                        : "需开启「切换代理/模式时关闭连接」；切换节点时仅关闭经过该代理组的连接，不影响直连及其他无关策略组的连接。",
                    en: en
                )
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func syncLatencyURLError() {
        if GeneralSettings.isValidLatencyTestURL(draft.general.latencyTestURL) {
            updateFieldError(.latencyTestURL, nil)
        } else {
            updateFieldError(
                .latencyTestURL,
                en
                    ? "Latency test URL must use http:// or https:// with a valid host."
                    : "测速地址需为包含有效主机的 http:// 或 https:// 链接。")
        }
    }
}

@MainActor
struct HelpToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var disabled: Bool = false
    var helpText: String? = nil
    var en: Bool = false

    @State private var showingHelp = false
    @State private var hoveringHelp = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text(title)
                    .foregroundStyle(disabled ? .tertiary : .primary)

                if let helpText {
                    Button {
                        showingHelp.toggle()
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(hoveringHelp || showingHelp ? .primary : .secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .onHover { hoveringHelp = $0 }
                    .help(helpText)
                    .accessibilityLabel(en ? "\(title) Info" : "\(title)说明")
                    .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                        HelpInfoPopoverContent(text: helpText)
                    }
                }
            }

            Spacer(minLength: 8)

            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
                .disabled(disabled)
        }
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }
}

@MainActor
struct HelpInfoPopoverContent: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 260, alignment: .leading)
            .padding(12)
    }
}

// MARK: - 2. TUN Settings Page

@MainActor
struct TunSettingsPage: View {
    let state: AppState
    @Binding var draft: TunSettings
    var ipv6Enabled: Bool = false
    @Binding var rawFieldTexts: [SettingsValidationField: String]
    @Binding var rawFieldErrors: [SettingsValidationField: String]
    var onPendingInputChange: ((String, Bool) -> Void)? = nil

    private var en: Bool { state.language == .english }
    private var minMTU: Int { ipv6Enabled ? 1280 : 576 }

    private func rawTextBinding(for field: SettingsValidationField) -> Binding<String?> {
        Binding(
            get: { rawFieldTexts[field] },
            set: { newVal in
                if let newVal {
                    rawFieldTexts[field] = newVal
                } else {
                    rawFieldTexts.removeValue(forKey: field)
                }
            })
    }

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
        if deviceInvalid {
            rawFieldErrors[.tunDevice] =
                en ? "Must be empty or utun0–utun32767 (e.g., utun1989)" : "需留空或为 utun0–utun32767（如 utun1989）"
        } else {
            rawFieldErrors.removeValue(forKey: .tunDevice)
        }
    }

    var body: some View {
        Form {
            Section(en ? "Network" : "网络") {
                Picker(en ? "Stack" : "协议栈", selection: $draft.stack) {
                    ForEach([TunStack.gvisor, .mixed, .system], id: \.self) { stack in
                        Text(verbatim: stack == .gvisor ? "gVisor" : stack.rawValue.capitalized).tag(stack)
                    }
                }
                .pickerStyle(.menu)
                .frame(height: SettingsFormMetrics.rowContentHeight)

                TextField(en ? "Device Name" : "网卡设备名", text: $draft.device, prompt: Text("utun1989"))
                    .suppressSystemTextAssistants()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(deviceInvalid ? Color.red : Color.primary)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                    .onAppear { syncDeviceError() }
                    .onChange(of: draft.device) { _, _ in syncDeviceError() }

                ValidatedIntTextField(
                    title: "MTU",
                    value: $draft.mtu,
                    range: minMTU...65535,
                    rawText: rawTextBinding(for: .tunMTU),
                    errorMessage: { r in
                        en ? "MTU must be \(r.lowerBound)–65535" : "MTU 范围需为 \(r.lowerBound)–65535"
                    },
                    onErrorChange: { msg in
                        if let msg {
                            rawFieldErrors[.tunMTU] = msg
                        } else {
                            rawFieldErrors.removeValue(forKey: .tunMTU)
                        }
                    }
                )
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section(en ? "Routing" : "路由") {
                Toggle(en ? "Strict Route" : "严格路由", isOn: $draft.strictRoute)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Toggle(en ? "Auto Route" : "自动配置路由", isOn: $draft.autoRoute)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                Toggle(en ? "Auto Detect Interface" : "自动检测出口网卡", isOn: $draft.autoDetectInterface)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            Section("DNS") {
                Toggle(en ? "Auto System DNS" : "自动接管系统 DNS", isOn: $draft.autoDNS)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            AddressListSection(
                title: en ? "DNS Hijack" : "DNS 劫持",
                itemName: en ? "hijack address" : "劫持地址",
                hint: en
                    ? "One address per line, e.g. any:53 or tcp://any:53. Drag items to reorder."
                    : "每行一个地址，例如 any:53、tcp://any:53。拖动条目可调整顺序。",
                presets: ["any:53", "tcp://any:53"],
                addresses: $draft.dnsHijack,
                language: state.language,
                onPendingInputChange: { onPendingInputChange?("tun.dnsHijack", $0) })

            AddressListSection(
                title: en ? "Excluded Routes" : "排除网段",
                itemName: en ? "excluded route" : "排除网段",
                hint: en
                    ? "Traffic to these IPv4 or IPv6 CIDRs bypasses the TUN device."
                    : "这些网段不经过虚拟网卡，支持 IPv4 与 IPv6 CIDR。",
                presets: TunSettings.defaultRouteExclude,
                addresses: $draft.routeExclude,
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

    private var en: Bool { state.language == .english }

    var body: some View {
        Form {
            Section(en ? "Proxy Mode" : "代理设置") {
                Picker(en ? "System Proxy Mode" : "系统代理模式", selection: $draft.mode) {
                    Text(en ? "Manual Proxy" : "手动代理").tag(ProxyMode.manual)
                    Text("PAC").tag(ProxyMode.pac)
                }
                .pickerStyle(.menu)
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }

            if draft.mode == .manual {
                AddressListSection(
                    title: en ? "Bypass System Proxy" : "绕过系统代理",
                    itemName: en ? "bypass address" : "绕过地址",
                    hint: en
                        ? "These domains and addresses connect directly. Drag items to reorder."
                        : "这些域名与地址直接连接。拖动条目可调整顺序。",
                    presets: SystemProxySettings.defaultBypass,
                    addresses: $draft.bypass,
                    language: state.language,
                    onPendingInputChange: { onPendingInputChange?("systemProxy.bypass", $0) })
            } else {
                Section {
                    NativeYAMLEditor(text: $localPACScript, syntax: .javascript, drawsBackground: false)
                        .frame(height: 274)
                        .padding(.horizontal, -6)
                        .padding(.vertical, -6)
                } header: {
                    HStack {
                        Text(en ? "PAC Script" : "PAC 脚本")
                        Spacer()
                        Button {
                            pacDraft.resetToDefault()
                            localPACScript = pacDraft.currentScript
                        } label: {
                            Label(en ? "Reset Default" : "恢复默认", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(WindowActionStyle.section)
                        .disabled(pacDraft.isDefault)
                        .fixedSize()
                    }
                } footer: {
                    Text(
                        en
                            ? "Placeholders %proxy-host%, %proxy-chain%, and %mixed-port% are substituted automatically. Click Save to validate and apply."
                            : "脚本中的 %proxy-host%、%proxy-chain% 和 %mixed-port% 会自动替换为当前监听端口，点击右上角保存后校验并生效。"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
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
            if localPACScript != pacDraft.currentScript {
                localPACScript = pacDraft.currentScript
            }
        }
        .onChange(of: localPACScript) { _, newValue in
            pacDraft.updateFromEditor(newValue)
        }
    }
}

@MainActor
struct NetworkRecoverySheet: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var restoring = false
    @State private var completed = false
    @State private var errorMessage: String?

    private var en: Bool { state.language == .english }

    private var helperStatusText: String {
        switch state.helperAuthStatus {
        case .enabled: en ? "Authorized" : "已授权"
        case .needsApproval: en ? "Needs Approval" : "需在系统设置批准"
        case .notInstalled: en ? "Not Installed" : "未安装"
        case .notConfigured: en ? "Unavailable" : "不可用"
        case .error(let detail): detail
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 14) {
                Text(en ? "System Network Recovery" : "系统网络恢复")
                    .font(.system(size: 16, weight: .semibold))
                Text(
                    en
                        ? "If system proxy or TUN DNS settings remain applied after an unexpected exit, restore them cleanly to macOS defaults."
                        : "如果异常退出后系统代理或虚拟网卡 DNS 仍处于残留状态，可在此一键清理并恢复系统默认网络配置。"
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Form {
                    Section(en ? "Current State" : "当前状态") {
                        LabeledContent(en ? "System Proxy" : "系统代理") {
                            Text(
                                state.systemProxySettings.enabled
                                    ? (en ? "Enabled" : "已开启") : (en ? "Disabled" : "已关闭")
                            )
                            .foregroundStyle(.secondary)
                        }
                        LabeledContent("TUN") {
                            Text(
                                state.activeTunEnabled ? (en ? "Enabled" : "已开启") : (en ? "Disabled" : "已关闭")
                            )
                            .foregroundStyle(.secondary)
                        }
                        LabeledContent(en ? "Helper Status" : "助手状态") {
                            Text(helperStatusText)
                                .foregroundStyle(
                                    state.helperAuthStatus == .enabled ? Color.green : Color.secondary
                                )
                                .lineLimit(1)
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)

                if completed {
                    Label(
                        en ? "System proxy and TUN network state restored." : "已成功恢复系统代理与网络配置。",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.green)
                } else if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)

            SheetActionFooter {
                if restoring { ProgressView().controlSize(.small) }
                Spacer()
                SheetCancelButton(title: en ? "Done" : "完成") { dismiss() }
                    .disabled(restoring)
                Button(role: .destructive) {
                    restoring = true
                    completed = false
                    errorMessage = nil
                    Task {
                        let err = await state.restoreSystemNetwork(
                            showErrorToast: false, showSuccessToast: false)
                        state.refreshHelperStatus()
                        restoring = false
                        if let err, !err.isEmpty {
                            errorMessage = err
                            completed = false
                        } else {
                            completed = true
                        }
                    }
                } label: {
                    Text(en ? "Restore Network" : "立即恢复网络")
                }
                .buttonStyle(.borderedProminent)
                .disabled(restoring || state.isCoreLifecycleBusy || state.isNetworkRecoveryBusy)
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

    private var en: Bool { state.language == .english }

    private var controllerPortRawText: Binding<String?> {
        Binding(
            get: { rawFieldTexts[.controllerPort] },
            set: { newVal in
                if let newVal {
                    rawFieldTexts[.controllerPort] = newVal
                } else {
                    rawFieldTexts.removeValue(forKey: .controllerPort)
                }
            })
    }

    var body: some View {
        Form {
            Section {
                ValidatedIntTextField(
                    title: en ? "Port" : "监听端口",
                    value: $draft.port,
                    range: 1...65535,
                    hasExternalError: hasConflict,
                    rawText: controllerPortRawText,
                    errorMessage: { _ in en ? "Port must be 1–65535" : "端口范围需为 1–65535" },
                    onErrorChange: { msg in
                        if let msg {
                            rawFieldErrors[.controllerPort] = msg
                        } else {
                            rawFieldErrors.removeValue(forKey: .controllerPort)
                        }
                    }
                )
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Toggle(en ? "Allow LAN Access" : "允许局域网访问接口", isOn: $draft.allowLAN)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            } header: {
                Text(en ? "Listening" : "监听设置")
            } footer: {
                Text(en ? "Changes apply after saving and restarting the core." : "修改后点击右上角保存并同步生效。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(spacing: 8) {
                    Text(en ? "Secret" : "访问密钥")
                    Spacer(minLength: 4)
                    Text(draft.secret.isEmpty ? (en ? "Not Set" : "未设置") : "••••••••••••")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                    WindowIconButton(
                        symbol: "arrow.clockwise",
                        title: secretFeedback.isActive
                            ? (en ? "Regenerated" : "已重新生成")
                            : (en ? "Regenerate Secret" : "重新生成密钥"),
                        confirmed: secretFeedback.isActive,
                        size: 26
                    ) {
                        confirmingResetSecret = true
                    }
                    CopyIconButton(
                        title: en ? "Copy Secret" : "复制密钥",
                        copiedTitle: en ? "Copied" : "已复制",
                        size: 26
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft.secret, forType: .string)
                    }
                    .disabled(draft.secret.isEmpty)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            } header: {
                Text(en ? "Authentication" : "身份认证")
            }

            Section {
                AddressListEditor(
                    addresses: $draft.allowedOrigins,
                    itemName: en ? "web origin" : "浏览器来源",
                    language: state.language,
                    onPendingInputChange: { onPendingInputChange?("controller.allowedOrigins", $0) })
            } header: {
                Text(en ? "Allowed Web Origins" : "允许的浏览器来源")
            } footer: {
                Text(en ? "Controls CORS access for external web dashboards." : "用于控制外部 Web 面板跨域访问管理接口。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .confirmationDialog(
            en ? "Regenerate controller secret?" : "确认重新生成管理接口密钥？",
            isPresented: $confirmingResetSecret
        ) {
            Button(en ? "Regenerate" : "重新生成", role: .destructive) {
                draft.secret = AppStorage.generateSecret()
                secretFeedback.trigger()
            }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        }
        .onDisappear {
            secretFeedback.cancel()
        }
    }
}
