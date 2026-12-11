import AppKit
import SwiftUI

struct NodesPanelView: View {
    static let busyDimmingDelay: Duration = .milliseconds(300)
    static let listBottomPadding: CGFloat = 8

    let state: AppState
    let sidePanel: ProxyGroupSidePanelController
    let maxGroupsHeight: CGFloat
    let openWindow: @MainActor (FeatureWindowKind) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showLifecycleBusyDimming = false
    @State private var busyDimmingTask: Task<Void, Never>?

    init(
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

    private var hasHeroError: Bool {
        if let msg = state.coreState.failureMessage,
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

    var body: some View {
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

            Group {
                if state.selectedInstallation == nil {
                    NoCoreEmptyPrompt(
                        isDownloading: state.coreUpgrader.isDownloading,
                        language: state.language,
                        onOpenCore: { openWindow(.core) }
                    )
                    .padding(.bottom, Self.listBottomPadding)
                } else if state.activeMode == .direct {
                    directModeNotice
                        .padding(.bottom, Self.listBottomPadding)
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
                    try? await Task.sleep(for: Self.busyDimmingDelay)
                    guard !Task.isCancelled else { return }
                    showLifecycleBusyDimming = true
                }
            } else {
                showLifecycleBusyDimming = false
            }
        }
        .onChange(of: state.activeMode) { _, _ in sidePanel.close() }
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
                    let (symbol, title): (String, String) =
                        switch mode {
                        case .rule:
                            ("shield.lefthalf.filled", state.t("mode.rule", fallback: state.tr("规则", "Rule")))
                        case .global:
                            ("globe", state.t("mode.global", fallback: state.tr("全局", "Global")))
                        case .direct:
                            ("bolt.fill", state.t("mode.direct", fallback: state.tr("直连", "Direct")))
                        }
                    ModeSegmentButton(
                        title: title,
                        symbol: symbol,
                        selected: state.activeMode == mode,
                        disabled: state.isCoreLifecycleBusy || !state.coreState.isRunning,
                        dimmed: showLifecycleBusyDimming || !state.isCoreVisuallyActive
                    ) {
                        Task { await state.setMode(mode) }
                    }
                }
            }

            Spacer(minLength: 2)

            HStack(spacing: 5) {
                let proxyAvailable = state.hasProxyListener
                let proxyPrefOn = state.settings.systemProxy.enabled
                let recoveryBusy = state.helperState.isRecoveryBusy
                ControlPillButton(
                    title: state.tr("代理", "Proxy"),
                    dotColor: AppTheme.accent(for: colorScheme),
                    tintFill: AppTheme.accentFill(for: colorScheme),
                    isOn: proxyPrefOn && state.coreState.isRunning,
                    disabled: state.isCoreLifecycleBusy || recoveryBusy
                        || (!proxyPrefOn && !proxyAvailable),
                    dimmed: showLifecycleBusyDimming || recoveryBusy
                        || (!proxyPrefOn && !proxyAvailable),
                    tooltip: !proxyAvailable
                        ? state.tr(
                            "请先在通用设置启用混合 / HTTP / SOCKS 入站端口",
                            "Enable Mixed, HTTP, or SOCKS port in General Settings first")
                        : (state.coreState.isRunning || !proxyPrefOn
                            ? state.t("settings.systemProxy", fallback: state.tr("系统代理", "System Proxy"))
                            : state.tr(
                                "系统代理已预设开启（内核启动后生效）",
                                "System Proxy enabled (will apply when core starts)"))
                ) {
                    Task { await state.setSystemProxyEnabled(!proxyPrefOn) }
                }

                let tunPrefOn = state.settings.tunEnabled
                let tunActiveOn =
                    state.isCoreLifecycleBusy ? tunPrefOn : (state.coreState.runningInfo?.tunEnabled ?? false)
                ControlPillButton(
                    title: "TUN",
                    dotColor: emerald,
                    tintFill: AppTheme.greenFill(for: colorScheme),
                    isOn: tunActiveOn,
                    disabled: state.isCoreLifecycleBusy || recoveryBusy,
                    dimmed: showLifecycleBusyDimming || recoveryBusy,
                    tooltip: state.coreState.isRunning
                        ? state.tr("TUN 虚拟网卡接管", "TUN Virtual Interface")
                        : (tunPrefOn
                            ? state.tr("TUN 已预设开启（内核启动后生效）", "TUN enabled (will apply when core starts)")
                            : state.tr("TUN 虚拟网卡接管（内核未运行）", "TUN Virtual Interface (core stopped)"))
                ) {
                    let next = !(state.coreState.runningInfo?.tunEnabled ?? tunPrefOn)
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
            Text(state.tr("当前为直连模式，所有流量直接连接。", "Direct mode — all traffic connects directly."))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }
}

@MainActor
private struct NoCoreEmptyPrompt: View {
    let isDownloading: Bool
    let language: AppLanguage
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
                Text(L10n.tr(language, "尚未安装内核", "No Core Installed"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(
                    isDownloading
                        ? L10n.tr(language, "正在后台下载代理内核…", "Downloading proxy core in background…")
                        : L10n.tr(language, "下载代理内核后即可启动连接", "Download Mihomo core to start proxying.")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            Button(action: onOpenCore) {
                HStack(spacing: 5) {
                    if isDownloading {
                        ProgressView().controlSize(.mini).scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text(
                        isDownloading
                            ? L10n.tr(language, "查看进度", "View Progress")
                            : L10n.tr(language, "下载内核", "Download Core")
                    )
                    .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(accent)
                .padding(.horizontal, 14)
                .frame(height: 29)
                .background(
                    accent.opacity(dark ? (isHovered ? 0.22 : 0.16) : (isHovered ? 0.145 : 0.105)),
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
        let dark = colorScheme == .dark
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
                        .fill(dark ? AppTheme.segmentThumbFill(for: colorScheme) : accent.opacity(0.16))
                        .shadow(color: .black.opacity(dark ? 0.22 : 0.09), radius: 3, y: 1)
                } else if isHovered && !disabled {
                    Capsule().fill(Color.primary.opacity(dark ? 0.08 : 0.055))
                }
            }
            .overlay {
                if selected {
                    Capsule().strokeBorder(
                        dark ? AppTheme.segmentThumbBorder(for: colorScheme) : accent.opacity(0.30),
                        lineWidth: 0.5)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.undimmedPlain)
        .focusEffectDisabled()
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
        let dark = colorScheme == .dark
        let offBg =
            dark
            ? Color.white.opacity(isHovered ? 0.11 : 0.065)
            : Color.primary.opacity(isHovered ? 0.08 : 0.048)
        let onBg =
            dark ? tintFill.opacity(isHovered ? 0.34 : 0.26) : tintFill.opacity(isHovered ? 0.18 : 0.13)
        let border =
            isOn
            ? tintFill.opacity(dark ? 0.56 : 0.42)
            : (dark
                ? Color.white.opacity(isHovered ? 0.18 : 0.10)
                : Color.primary.opacity(isHovered ? 0.14 : 0.08))

        Button(action: action) {
            HStack(spacing: 5.5) {
                ZStack {
                    if isOn {
                        Circle().fill(dotColor.opacity(0.32)).frame(width: 10, height: 10)
                    }
                    Circle()
                        .fill(isOn ? dotColor : Color.primary.opacity(dark ? 0.28 : 0.25))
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
        .buttonStyle(.undimmedPlain)
        .focusEffectDisabled()
        .disabled(disabled)
        .opacity(dimmed ? 0.45 : 1)
        .help(tooltip)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .onHover { isHovered = $0 }
    }
}

// MARK: - Inline Proxy Groups List & Drill-Down

@MainActor
private struct NodesGroupsListView: View {
    private struct GroupPresentation: Equatable {
        let subscriptionID: UUID
        let mode: CoreMode
        let groups: [ProxyGroup]
    }

    let state: AppState
    let sidePanel: ProxyGroupSidePanelController
    let maxListHeight: CGFloat
    let showLifecycleBusyDimming: Bool
    @State private var lastShownGroups: GroupPresentation?
    private let groupHeight: CGFloat = 26
    private let rowSpacing: CGFloat = 1

    private func presentation(for groups: [ProxyGroup], mode: CoreMode) -> GroupPresentation? {
        guard state.isCoreVisuallyActive, !state.coreOps.stopRequested,
            let subscriptionID = state.selectedSubscriptionID,
            (state.coreState.runningInfo?.subscriptionID ?? subscriptionID) == subscriptionID
        else { return nil }
        if !groups.isEmpty {
            return GroupPresentation(subscriptionID: subscriptionID, mode: mode, groups: groups)
        }
        // The running session clears its catalog before the refreshed one is ready to publish.
        guard state.refreshingSubscriptionIDs.contains(subscriptionID), let lastShownGroups,
            lastShownGroups.subscriptionID == subscriptionID, lastShownGroups.mode == mode
        else { return nil }
        return lastShownGroups
    }

    private func visibleGroups(_ allGroups: [ProxyGroup], mode: CoreMode) -> [ProxyGroup] {
        switch mode {
        case .direct:
            return []
        case .global:
            return allGroups.filter { $0.name.caseInsensitiveCompare("GLOBAL") == .orderedSame }
        case .rule:
            return allGroups.filter {
                !$0.hidden && $0.name.caseInsensitiveCompare("GLOBAL") != .orderedSame
            }
        }
    }

    var body: some View {
        let session = state.proxySession
        let mode = state.activeMode
        let presentation = presentation(for: session.groups, mode: mode)
        let allGroups = presentation?.groups ?? session.groups
        let groups = visibleGroups(allGroups, mode: mode)
        let groupsByName = Dictionary(
            allGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let canUseSession = state.coreState.isRunning && !state.isCoreLifecycleBusy && !session.groups.isEmpty
        let activeGroupName = sidePanel.activeGroupName

        Group {
            if let activeGroupName, groups.contains(where: { $0.name == activeGroupName }) {
                ProxyGroupSidePanelContent(
                    state: state,
                    groupName: activeGroupName,
                    groupsByName: groupsByName,
                    canUseSession: canUseSession,
                    maxListHeight: maxListHeight,
                    showLifecycleBusyDimming: showLifecycleBusyDimming,
                    onDismiss: { sidePanel.close() }
                )
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    sectionHeader(count: groups.count, canUseSession: canUseSession)

                    if groups.isEmpty {
                        if session.isRefreshing && state.coreState.isRunning {
                            let expectedCount =
                                state.activeMode == .global
                                ? (session.cachedHasGlobalGroup ? 1 : 0) : session.cachedRuleGroupCount
                            let reservedHeight =
                                expectedCount > 0
                                ? min(
                                    maxListHeight,
                                    groupHeight * CGFloat(expectedCount)
                                        + CGFloat(max(0, expectedCount - 1)) * rowSpacing)
                                : nil
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(state.tr("正在读取代理组…", "Loading proxy groups…"))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: reservedHeight)
                            .padding(expectedCount > 0 ? 0 : 12)
                        } else {
                            Text(state.t("ui.noProxyGroups", fallback: state.tr("暂无代理组", "No Proxy Groups")))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(12)
                        }
                    } else {
                        let totalHeight =
                            groupHeight * CGFloat(groups.count)
                            + CGFloat(max(0, groups.count - 1)) * rowSpacing
                        ScrollView {
                            LazyVStack(spacing: rowSpacing) {
                                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                                    let groupName = group.name
                                    let hasTestableNodes = group.nodes.contains { !$0.isBuiltInPolicy }
                                    let isTesting =
                                        session.isTestingAllGroups
                                        || session.testingProxies.contains(groupName)
                                    ProxyGroupInlineRow(
                                        groupName: groupName,
                                        selectedNode: group.selected,
                                        iconURL: group.icon,
                                        isHighlighted: activeGroupName == groupName,
                                        latencyStatus: ProxyLatencyStatus.resolve(
                                            for: group, groupsByName: groupsByName),
                                        isTesting: isTesting,
                                        canTestLatency: hasTestableNodes && canUseSession && !isTesting,
                                        dimTestButton: !hasTestableNodes
                                            || !state.isCoreVisuallyActive
                                            || showLifecycleBusyDimming
                                            || isTesting,
                                        language: state.language,
                                        onToggle: { sidePanel.toggleGroup(groupName) },
                                        onTestLatency: {
                                            Task {
                                                guard
                                                    let latest = state.proxySession.groups.first(where: {
                                                        $0.name == groupName
                                                    })
                                                else { return }
                                                await state.proxySession.testGroupLatency(group: latest)
                                            }
                                        }
                                    )
                                    .frame(height: groupHeight)
                                }
                            }
                            .padding(.bottom, NodesPanelView.listBottomPadding)
                        }
                        .scrollIndicators(.hidden)
                        .frame(height: min(maxListHeight, totalHeight) + NodesPanelView.listBottomPadding)
                    }
                }
                .padding(.bottom, groups.isEmpty ? NodesPanelView.listBottomPadding : 0)
            }
        }
        .transaction(value: allGroups) { $0.animation = nil }
        .onChange(of: presentation, initial: true) { _, presentation in
            lastShownGroups = presentation
        }
        .onChange(of: groups.map(\.name)) { _, names in
            if let active = sidePanel.activeGroupName, !names.contains(active) {
                sidePanel.close()
            }
        }
        .onDisappear { lastShownGroups = nil }
    }

    private func sectionHeader(count: Int, canUseSession: Bool) -> some View {
        let session = state.proxySession
        let testAllLabel = state.tr("全部测速", "Test All Latency")
        return HStack(spacing: 5) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(state.tr("代理组", "Proxy Groups"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.06), in: Capsule())
            Spacer(minLength: 4)
            if session.isTestingAllGroups {
                ProgressView().controlSize(.mini).frame(width: 20, height: 20)
            } else {
                Button {
                    Task { await state.proxySession.testAllGroupsLatency() }
                } label: {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.undimmedPlain)
                .focusEffectDisabled()
                .disabled(!canUseSession || count == 0 || !session.testingProxies.isEmpty)
                .opacity(
                    (!state.isCoreVisuallyActive || count == 0 || showLifecycleBusyDimming
                        || !session.testingProxies.isEmpty) ? 0.35 : 1
                )
                .help(testAllLabel)
                .accessibilityLabel(testAllLabel)
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 1)
    }
}

@MainActor
private struct ProxyGroupInlineRow: View {
    let groupName: String
    let selectedNode: String?
    let iconURL: String?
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

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 5) {
                    if let icon = iconURL, !icon.isEmpty {
                        DemandIconView(urlString: icon, size: 14)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }
                    Text(groupName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 52, maxWidth: 102, alignment: .leading)
                    Text(selectedNode ?? "—")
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
            .buttonStyle(.undimmedPlain)
            .focusEffectDisabled()
            .accessibilityLabel("\(groupName), \(selectedNode ?? "—")")
            .onHover { isMainHovered = $0 }

            if isTesting {
                ProgressView().controlSize(.mini).frame(width: 18, height: 18)
            } else {
                Button(action: onTestLatency) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isTestHovered ? AppTheme.accent(for: colorScheme) : .secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.undimmedPlain)
                .focusEffectDisabled()
                .disabled(!canTestLatency)
                .opacity(dimTestButton ? 0.35 : 1)
                .help(L10n.tr(language, "测速", "Test Latency"))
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
        .onChange(of: isTesting) { _, _ in isTestHovered = false }
    }
}
