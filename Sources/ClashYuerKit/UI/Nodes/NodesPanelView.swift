import AppKit
import SwiftUI

public struct NodesPanelView: View {
    public let state: AppState
    public let sidePanel: ProxyGroupSidePanelController
    public let maxGroupsHeight: CGFloat
    public let openWindow: @MainActor (FeatureWindowKind) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showLifecycleBusyDimming = false
    @State private var busyDimmingTask: Task<Void, Never>?

    public init(
        state: AppState,
        sidePanel: ProxyGroupSidePanelController = ProxyGroupSidePanelController(),
        maxGroupsHeight: CGFloat = 520,
        openWindow: @escaping @MainActor (FeatureWindowKind) -> Void = { _ in }
    ) {
        self.state = state
        self.sidePanel = sidePanel
        self.maxGroupsHeight = maxGroupsHeight
        self.openWindow = openWindow
    }

    private var en: Bool { state.language == .english }

    private var hasHeroError: Bool {
        if case .failed(let msg) = state.coreState,
            !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return true
        }
        if let err = state.selectedSubscription?.lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
            !err.isEmpty
        {
            return true
        }
        return false
    }

    public var body: some View {
        VStack(spacing: 0) {
            NetworkDashboardHeroCard(
                state: state,
                sidePanel: sidePanel,
                showLifecycleBusyDimming: showLifecycleBusyDimming,
                openWindow: openWindow)

            controlDockRow
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 9)

            LinearGradient(
                colors: [
                    .clear,
                    Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.075),
                    .clear,
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 0.5)
            .padding(.horizontal, 12)

            VStack(spacing: 7) {
                if state.selectedInstallation == nil {
                    noCorePrompt
                } else if state.activeMode == .direct {
                    directModeNotice
                } else {
                    NodesGroupsListView(
                        state: state,
                        sidePanel: sidePanel,
                        maxListHeight: maxGroupsHeight,
                        showLifecycleBusyDimming: showLifecycleBusyDimming)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 7)
            .padding(.bottom, 8)
        }
        .frame(width: 356)
        .fixedSize(horizontal: true, vertical: true)
        .background(alignment: .top) {
            PopoverAuroraBackdrop(
                isRunning: state.isCoreVisuallyActive,
                isTunEnabled: state.displayTunEnabled,
                hasError: hasHeroError
            )
            .frame(height: 240)
        }
        .onChange(of: state.isCoreLifecycleBusy, initial: true) { _, isBusy in
            busyDimmingTask?.cancel()
            busyDimmingTask = nil
            if isBusy {
                busyDimmingTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    showLifecycleBusyDimming = true
                }
            } else {
                showLifecycleBusyDimming = false
            }
        }
        .onChange(of: state.activeMode) { _, _ in
            sidePanel.close()
        }
        .onDisappear {
            busyDimmingTask?.cancel()
            busyDimmingTask = nil
            showLifecycleBusyDimming = false
            sidePanel.close()
        }
    }

    private var controlDockRow: some View {
        let emerald =
            colorScheme == .dark
            ? Color(red: 0.21, green: 0.83, blue: 0.60)
            : Color(red: 0.09, green: 0.64, blue: 0.29)

        return HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(CoreMode.allCases, id: \.self) { mode in
                    let selected = state.activeMode == mode
                    let symbol =
                        switch mode {
                        case .rule: "shield.lefthalf.filled"
                        case .global: "globe"
                        case .direct: "bolt.fill"
                        }
                    let title =
                        switch mode {
                        case .rule: state.t("mode.rule", fallback: en ? "Rule" : "规则")
                        case .global: state.t("mode.global", fallback: en ? "Global" : "全局")
                        case .direct: state.t("mode.direct", fallback: en ? "Direct" : "直连")
                        }
                    ModeSegmentButton(
                        title: title,
                        symbol: symbol,
                        selected: selected,
                        disabled: state.isCoreLifecycleBusy || !state.coreState.isRunning,
                        dimmed: showLifecycleBusyDimming || !state.coreState.isRunning
                    ) {
                        Task { await state.setMode(mode) }
                    }
                }
            }

            Spacer(minLength: 2)

            HStack(spacing: 5) {
                let proxyAvailable = state.hasProxyListener
                let proxyOn = state.systemProxySettings.enabled
                ControlPillButton(
                    title: en ? "Proxy" : "代理",
                    dotColor: AppTheme.accent(for: colorScheme),
                    tintFill: AppTheme.accentFill(for: colorScheme),
                    isOn: proxyOn,
                    disabled: state.isCoreLifecycleBusy || state.isNetworkRecoveryBusy
                        || (!proxyOn && !proxyAvailable),
                    dimmed: showLifecycleBusyDimming || state.isNetworkRecoveryBusy
                        || (!proxyOn && !proxyAvailable),
                    tooltip: proxyAvailable
                        ? state.t("settings.systemProxy", fallback: en ? "System Proxy" : "系统代理")
                        : (en
                            ? "Enable Mixed, HTTP, or SOCKS port in General Settings first"
                            : "请先在通用设置启用混合 / HTTP / SOCKS 入站端口")
                ) {
                    let next = !proxyOn
                    Task { await state.setSystemProxyEnabled(next) }
                }

                let tunOn = state.displayTunEnabled
                let tunPreferenceOn = state.tunEnabledPreference
                ControlPillButton(
                    title: "TUN",
                    dotColor: emerald,
                    tintFill: AppTheme.greenFill(for: colorScheme),
                    isOn: tunOn,
                    disabled: state.isCoreLifecycleBusy || state.isNetworkRecoveryBusy,
                    dimmed: showLifecycleBusyDimming || state.isNetworkRecoveryBusy,
                    tooltip: state.coreState.isRunning
                        ? (en ? "TUN Virtual Interface" : "TUN 虚拟网卡接管")
                        : (tunPreferenceOn
                            ? (en ? "TUN enabled (will apply when core starts)" : "TUN 已预设开启（内核启动后生效）")
                            : (en ? "TUN Virtual Interface (core stopped)" : "TUN 虚拟网卡接管（内核未运行）"))
                ) {
                    let next = !state.activeTunEnabled
                    Task { await state.setTunEnabled(next) }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var directModeNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(en ? "Direct mode — all traffic connects directly." : "当前为直连模式，所有流量直接连接。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    private var noCorePrompt: some View {
        NoCoreEmptyPrompt(
            isDownloading: state.isDownloadingCore,
            en: en,
            onOpenCore: { openWindow(.core) }
        )
    }
}

@MainActor
private struct NoCoreEmptyPrompt: View {
    let isDownloading: Bool
    let en: Bool
    let onOpenCore: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let dark = colorScheme == .dark
        let accent = AppTheme.accent(for: colorScheme)
        let buttonShape = RoundedRectangle(cornerRadius: 7.5, style: .continuous)

        VStack(spacing: 12) {
            Image(systemName: "cpu")
                .font(.system(size: 23, weight: .light))
                .foregroundStyle(.tertiary)

            VStack(spacing: 4) {
                Text(en ? "No Core Installed" : "尚未安装内核")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(
                    isDownloading
                        ? (en ? "Downloading proxy core in background…" : "正在后台下载代理内核…")
                        : (en ? "Download Mihomo core to start proxying." : "下载代理内核后即可启动连接")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            Button(action: onOpenCore) {
                HStack(spacing: 5) {
                    if isDownloading {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text(
                        isDownloading
                            ? (en ? "View Progress" : "查看进度")
                            : (en ? "Download Core" : "下载内核")
                    )
                    .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(accent)
                .padding(.horizontal, 14)
                .frame(height: 29)
                .background(
                    accent.opacity(
                        dark
                            ? (isHovered ? 0.22 : 0.16)
                            : (isHovered ? 0.145 : 0.105)
                    ),
                    in: buttonShape
                )
                .contentShape(buttonShape)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { isHovered = $0 }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 18)
        .padding(.bottom, 28)
        .padding(.horizontal, 16)
    }
}

// MARK: - Control Dock Controls

@MainActor
private struct ModeSegmentButton: View {
    let title: String
    let symbol: String
    let selected: Bool
    let disabled: Bool
    let dimmed: Bool
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let accent = AppTheme.accent(for: colorScheme)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(selected ? accent : (isHovered ? Color.primary : Color.secondary))
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary : (isHovered ? Color.primary : Color.secondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background {
                if selected {
                    Capsule()
                        .fill(AppTheme.segmentThumbFill(for: colorScheme))
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.09), radius: 3, y: 1)
                } else if isHovered && !disabled {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055))
                }
            }
            .overlay {
                if selected {
                    Capsule()
                        .strokeBorder(AppTheme.segmentThumbBorder(for: colorScheme), lineWidth: 0.5)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(dimmed ? 0.45 : 1)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { isHovered = $0 }
    }
}

@MainActor
private struct ControlPillButton: View {
    let title: String
    let dotColor: Color
    let tintFill: Color
    let isOn: Bool
    let disabled: Bool
    let dimmed: Bool
    let tooltip: String
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let offBg =
            colorScheme == .dark
            ? Color.white.opacity(isHovered ? 0.11 : 0.065)
            : Color.primary.opacity(isHovered ? 0.08 : 0.048)
        let onBg =
            colorScheme == .dark
            ? tintFill.opacity(isHovered ? 0.34 : 0.26)
            : tintFill.opacity(isHovered ? 0.18 : 0.13)
        let border =
            isOn
            ? tintFill.opacity(colorScheme == .dark ? 0.56 : 0.42)
            : (colorScheme == .dark
                ? Color.white.opacity(isHovered ? 0.18 : 0.10)
                : Color.primary.opacity(isHovered ? 0.14 : 0.08))

        Button(action: action) {
            HStack(spacing: 5.5) {
                ZStack {
                    if isOn {
                        Circle()
                            .fill(dotColor.opacity(0.32))
                            .frame(width: 10, height: 10)
                    }
                    Circle()
                        .fill(isOn ? dotColor : Color.primary.opacity(colorScheme == .dark ? 0.28 : 0.25))
                        .frame(width: 5.5, height: 5.5)
                }
                .frame(width: 8, height: 8)

                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isOn ? .primary : (isHovered ? .primary : .secondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9.5)
            .frame(height: 26)
            .background(isOn ? onBg : offBg, in: Capsule())
            .overlay(Capsule().strokeBorder(border, lineWidth: 0.6))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(dimmed ? 0.45 : 1)
        .help(tooltip)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .onHover { isHovered = $0 }
    }
}

// MARK: - Inline Proxy Groups List & Drill-Down (`[4.4]`, `[6.4]`)

@MainActor
private struct NodesGroupsListView: View {
    let state: AppState
    let sidePanel: ProxyGroupSidePanelController
    let maxListHeight: CGFloat
    let showLifecycleBusyDimming: Bool
    private let groupHeight: CGFloat = 26
    private let rowSpacing: CGFloat = 1

    private var en: Bool { state.language == .english }

    private var visibleGroups: [ProxyGroup] {
        switch state.activeMode {
        case .direct:
            return []
        case .global:
            return state.proxyGroups.filter { $0.name.caseInsensitiveCompare("GLOBAL") == .orderedSame }
        case .rule:
            return state.proxyGroups.filter {
                !$0.hidden && $0.name.caseInsensitiveCompare("GLOBAL") != .orderedSame
            }
        }
    }

    var body: some View {
        let groups = visibleGroups
        let activeGroupName = sidePanel.activeGroupName

        Group {
            if let activeGroupName, groups.contains(where: { $0.name == activeGroupName }) {
                ProxyGroupSidePanelContent(
                    state: state,
                    groupName: activeGroupName,
                    maxListHeight: maxListHeight,
                    onDismiss: { sidePanel.close() }
                )
            } else {
                let groupsByName = Dictionary(
                    state.proxyGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
                VStack(alignment: .leading, spacing: 3) {
                    sectionHeader(count: groups.count)

                    if groups.isEmpty {
                        if state.isRefreshingProxyGroups && state.coreState.isRunning {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(en ? "Loading proxy groups…" : "正在读取代理组…")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(12)
                        } else {
                            Text(state.t("ui.noProxyGroups", fallback: en ? "No Proxy Groups" : "暂无代理组"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(12)
                        }
                    } else {
                        let totalHeight =
                            groupHeight * CGFloat(groups.count)
                            + CGFloat(max(0, groups.count - 1)) * rowSpacing
                        let listHeight = min(maxListHeight, totalHeight)
                        ScrollView {
                            LazyVStack(spacing: rowSpacing) {
                                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                                    ProxyGroupInlineRow(
                                        group: group,
                                        isHighlighted: activeGroupName == group.name,
                                        latencyStatus: ProxyLatencyStatus.resolve(
                                            for: group, groupsByName: groupsByName),
                                        isTesting: state.isTestingAllGroups
                                            || state.testingProxies.contains(group.name),
                                        canTestLatency: state.coreState.isRunning
                                            && !state.isCoreLifecycleBusy
                                            && !state.isTestingAllGroups
                                            && !state.testingProxies.contains(group.name),
                                        dimTestButton: !state.coreState.isRunning
                                            || showLifecycleBusyDimming
                                            || state.isTestingAllGroups
                                            || state.testingProxies.contains(group.name),
                                        language: state.language,
                                        onToggle: { sidePanel.toggleGroup(group.name) },
                                        onTestLatency: { Task { await state.testGroupLatency(group: group) } }
                                    )
                                    .frame(height: groupHeight)
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                        .frame(height: listHeight)
                    }
                }
            }
        }
        .onChange(of: groups.map(\.name)) { _, names in
            if let active = sidePanel.activeGroupName, !names.contains(active) {
                sidePanel.close()
            }
        }
    }

    private func sectionHeader(count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(en ? "Proxy Groups" : "代理组")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.06), in: Capsule())
            Spacer(minLength: 4)
            if state.isTestingAllGroups {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 20, height: 20)
            } else {
                Button {
                    Task { await state.testAllGroupsLatency() }
                } label: {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(
                    !state.coreState.isRunning || count == 0 || state.isCoreLifecycleBusy
                        || !state.testingProxies.isEmpty
                )
                .opacity(
                    (!state.coreState.isRunning || count == 0 || showLifecycleBusyDimming
                        || !state.testingProxies.isEmpty) ? 0.35 : 1
                )
                .help(en ? "Test All Latency" : "全部测速")
                .accessibilityLabel(en ? "Test All Latency" : "全部测速")
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 1)
    }
}

@MainActor
private struct ProxyGroupInlineRow: View {
    let group: ProxyGroup
    let isHighlighted: Bool
    let latencyStatus: ProxyLatencyStatus
    let isTesting: Bool
    let canTestLatency: Bool
    let dimTestButton: Bool
    let language: AppLanguage
    let onToggle: @MainActor () -> Void
    let onTestLatency: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isMainHovered = false
    @State private var isTestHovered = false

    private var en: Bool { language == .english }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 5) {
                    if let icon = group.icon, !icon.isEmpty {
                        DemandIconView(urlString: icon, size: 14)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }

                    Text(group.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 52, maxWidth: 102, alignment: .leading)

                    Text(group.selected ?? "—")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                        .frame(maxWidth: .infinity, alignment: .leading)

                    LatencyBarBadge(status: latencyStatus, language: language)
                        .frame(width: 48, alignment: .trailing)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(group.name), \(group.selected ?? "—")")
            .onHover { isMainHovered = $0 }

            if isTesting {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 18, height: 18)
            } else {
                Button(action: onTestLatency) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isTestHovered ? AppTheme.accent(for: colorScheme) : .secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canTestLatency)
                .opacity(dimTestButton ? 0.35 : 1)
                .help(en ? "Test Latency" : "测速")
                .onHover { isTestHovered = $0 }
            }
        }
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    (isMainHovered || isTestHovered || isHighlighted)
                        ? Color.primary.opacity(0.06) : .clear)
        )
        .onChange(of: isTesting) { _, _ in
            isTestHovered = false
        }
    }
}
