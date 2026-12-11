import AppKit
import Observation
import SwiftUI

// MARK: - Latency Resolution & Signal Bar Badge

enum ProxyLatencyStatus: Equatable {
    case measured(Int)
    case timeout
    case untested

    static func isBuiltIn(_ node: ProxyNode) -> Bool {
        node.isBuiltInPolicy
    }

    static func resolve(for node: ProxyNode) -> ProxyLatencyStatus {
        if let delay = node.delayMs, delay >= 0 {
            return .measured(delay)
        }
        if isBuiltIn(node) {
            return .untested
        }
        if node.timedOut || !node.alive {
            return .timeout
        }
        return .untested
    }

    static func resolve(
        for group: ProxyGroup,
        groupsByName: [String: ProxyGroup],
        visited: Set<String> = []
    ) -> ProxyLatencyStatus {
        guard !visited.contains(group.name), let selectedName = group.selected else {
            return .untested
        }
        if let member = group.nodes.first(where: { $0.name == selectedName }) {
            let direct = resolve(for: member)
            if case .measured = direct { return direct }
            if let nested = groupsByName[selectedName] {
                var nextVisited = visited
                nextVisited.insert(group.name)
                let nestedStatus = resolve(for: nested, groupsByName: groupsByName, visited: nextVisited)
                if nestedStatus != .untested { return nestedStatus }
            }
            return direct
        }
        if let nested = groupsByName[selectedName] {
            var nextVisited = visited
            nextVisited.insert(group.name)
            return resolve(for: nested, groupsByName: groupsByName, visited: nextVisited)
        }
        return .untested
    }
}

@MainActor
struct LatencyBarBadge: View {
    let status: ProxyLatencyStatus
    let language: AppLanguage

    private var en: Bool { language == .english }

    private var barColor: Color {
        switch status {
        case .measured(let ms):
            if ms < 200 { return .green }
            if ms < 500 { return .orange }
            return .red
        case .timeout:
            return .red
        case .untested:
            return .clear
        }
    }

    var body: some View {
        switch status {
        case .measured(let ms):
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(barColor)
                    .frame(width: 2, height: 11)
                Text(verbatim: "\(ms)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .fixedSize()
        case .timeout:
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(barColor)
                    .frame(width: 2, height: 11)
                Text(en ? "Timeout" : "超时")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .fixedSize()
        case .untested:
            Text("—")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }
}

// MARK: - Inline Proxy Group Drill-Down Controller (`[6.4]`)

@Observable
@MainActor
final class ProxyGroupSidePanelController {
    private(set) var activeGroupName: String?
    private let subscriptionMenu = SubscriptionMenuController()

    var isSubscriptionMenuOpen: Bool {
        subscriptionMenu.isOpen
    }

    var isPresented: Bool {
        activeGroupName != nil
    }

    var isTrackingNativeMenu: Bool {
        subscriptionMenu.isTracking
    }

    internal var hasLiveSubscriptionAnchorForTesting: Bool {
        subscriptionMenu.hasLiveAnchorForTesting
    }

    @ObservationIgnored var onDismissOutsidePopover: (@MainActor () -> Void)?

    init() {}

    func registerSubscriptionAnchor(_ view: NSView) {
        subscriptionMenu.registerAnchor(view)
    }

    func presentSubscriptionMenu(state: AppState) {
        subscriptionMenu.present(
            state: state,
            onBeforePresent: { [weak self] in self?.close() },
            onDismissOutsidePopover: onDismissOutsidePopover)
    }

    func toggleGroup(_ groupName: String) {
        if activeGroupName == groupName {
            activeGroupName = nil
        } else {
            activeGroupName = groupName
        }
    }

    func close() {
        subscriptionMenu.cancelTracking()
        activeGroupName = nil
    }
}

// MARK: - Inline Group Nodes Drill-Down Content (`[6.4]`)

@MainActor
struct ProxyGroupSidePanelContent: View {
    let state: AppState
    let groupName: String
    let groupsByName: [String: ProxyGroup]
    let canUseSession: Bool
    var maxListHeight: CGFloat = 520
    var showLifecycleBusyDimming = false
    let onDismiss: @MainActor () -> Void

    private let rowHeight: CGFloat = 26
    private let rowSpacing: CGFloat = 1

    @Environment(\.colorScheme) private var colorScheme
    @State private var isBackHovered = false
    @State private var isHeaderTestHovered = false

    private var en: Bool { state.language == .english }

    var body: some View {
        let session = state.proxySession
        VStack(alignment: .leading, spacing: 3) {
            if let group = groupsByName[groupName] {
                header(group)

                if group.nodes.isEmpty {
                    Text(en ? "No Nodes" : "暂无节点")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(12)
                        .padding(.bottom, NodesPanelView.listBottomPadding)
                } else {
                    let totalHeight =
                        rowHeight * CGFloat(group.nodes.count)
                        + CGFloat(max(0, group.nodes.count - 1)) * rowSpacing
                    let listHeight = min(maxListHeight, totalHeight)
                    let groupSelected = group.selected
                    let groupSelectable = group.isSelectable
                    let groupTestURL = group.testURL
                    let groupTimeoutMs = group.timeoutMs
                    ScrollView(.vertical) {
                        LazyVStack(spacing: rowSpacing) {
                            ForEach(Array(group.nodes.enumerated()), id: \.offset) { _, node in
                                let nodeName = node.name
                                let status: ProxyLatencyStatus = {
                                    let direct = ProxyLatencyStatus.resolve(for: node)
                                    if case .measured = direct { return direct }
                                    if let nested = groupsByName[nodeName] {
                                        let resolved = ProxyLatencyStatus.resolve(
                                            for: nested, groupsByName: groupsByName)
                                        if resolved != .untested { return resolved }
                                    }
                                    return direct
                                }()
                                let isBuiltIn = ProxyLatencyStatus.isBuiltIn(node)
                                let isNestedGroup = groupsByName[nodeName] != nil
                                let nodeTesting =
                                    !isBuiltIn
                                    && (session.testingProxies.contains(nodeName)
                                        || (isNestedGroup
                                            && (session.isTestingAllGroups
                                                || session.testingProxies.contains(groupName))))
                                ProxySidePanelNodeRow(
                                    node: node,
                                    selected: groupSelected == nodeName,
                                    selectable: groupSelectable && canUseSession,
                                    canTestLatency: canUseSession
                                        && !session.isTestingAllGroups
                                        && !nodeTesting
                                        && !isBuiltIn,
                                    dimTestButton: !state.isCoreVisuallyActive
                                        || showLifecycleBusyDimming
                                        || session.isTestingAllGroups
                                        || nodeTesting
                                        || isBuiltIn,
                                    latencyStatus: status,
                                    isTesting: nodeTesting,
                                    language: state.language,
                                    onSelect: {
                                        state.proxySession.triggerSelectProxy(
                                            group: groupName, proxy: nodeName)
                                        onDismiss()
                                    },
                                    onTestLatency: {
                                        Task {
                                            await state.proxySession.testLatency(
                                                proxy: nodeName,
                                                testURL: groupTestURL,
                                                timeoutMs: groupTimeoutMs)
                                        }
                                    }
                                )
                                .frame(height: rowHeight)
                            }
                        }
                        .padding(.bottom, NodesPanelView.listBottomPadding)
                    }
                    .scrollIndicators(.hidden)
                    .frame(height: listHeight + NodesPanelView.listBottomPadding)
                    .modifier(ProxyNodeScrollTopFade())
                    .id(groupName)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func header(_ group: ProxyGroup) -> some View {
        let session = state.proxySession
        let groupName = group.name
        let hasTestableNodes = group.nodes.contains { !$0.isBuiltInPolicy }
        let testing = session.isTestingAllGroups || session.testingProxies.contains(groupName)
        let accent = AppTheme.accent(for: colorScheme)
        let canTestGroup = hasTestableNodes && canUseSession && !testing
        let dimGroupTest =
            !hasTestableNodes || !state.isCoreVisuallyActive || showLifecycleBusyDimming || testing
        return HStack(spacing: 5) {
            Button(action: onDismiss) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(isBackHovered ? accent : .secondary)
                    if let icon = group.icon, !icon.isEmpty {
                        DemandIconView(urlString: icon, size: 13)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }
                    Text(group.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isBackHovered ? .primary : .secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isBackHovered ? Color.primary.opacity(0.06) : .clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.undimmedPlain)
            .focusEffectDisabled()
            .onHover { isBackHovered = $0 }
            .help(en ? "Back to Proxy Groups" : "返回代理组列表")
            .accessibilityLabel(en ? "Back to Proxy Groups" : "返回代理组列表")

            Text("\(group.nodes.count)")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.06), in: Capsule())
            Spacer(minLength: 4)
            if testing {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 20, height: 20)
            } else {
                Button {
                    Task {
                        guard
                            let latest = state.proxySession.groups.first(where: { $0.name == groupName })
                        else {
                            return
                        }
                        await state.proxySession.testGroupLatency(group: latest)
                    }
                } label: {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            (canTestGroup && isHeaderTestHovered) ? accent : .secondary
                        )
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.undimmedPlain)
                .focusEffectDisabled()
                .disabled(!canTestGroup)
                .opacity(dimGroupTest ? 0.35 : 1)
                .help(en ? "Test Group Latency" : "测速该代理组")
                .accessibilityLabel(en ? "Test Group Latency" : "测速该代理组")
                .onHover { isHeaderTestHovered = $0 }
            }
        }
        .padding(.leading, 1)
        .padding(.trailing, 5)
        .padding(.top, 1)
        .onChange(of: testing) { _, _ in
            isHeaderTestHovered = false
        }
    }
}

private struct ProxyNodeScrollTopFade: ViewModifier {
    @State private var fadeHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                guard geometry.contentSize.height > geometry.containerSize.height else { return 0 }
                return min(12, max(0, geometry.contentOffset.y + geometry.contentInsets.top))
            } action: { _, height in
                fadeHeight = height
            }
            .mask(alignment: .top) {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: fadeHeight)
                    Rectangle()
                }
            }
    }
}

@MainActor
private struct ProxySidePanelNodeRow: View {
    let node: ProxyNode
    let selected: Bool
    let selectable: Bool
    let canTestLatency: Bool
    let dimTestButton: Bool
    let latencyStatus: ProxyLatencyStatus
    let isTesting: Bool
    let language: AppLanguage
    let onSelect: @MainActor () -> Void
    let onTestLatency: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isMainHovered = false
    @State private var isTestHovered = false

    private var en: Bool { language == .english }

    private var typeBadge: String? {
        let t = node.type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != "Unknown" else { return nil }
        switch t.lowercased() {
        case "shadowsocks": return "SS"
        case "shadowsocksr": return "SSR"
        case "hysteria2": return "HY2"
        case "wireguard": return "WG"
        case "loadbalance": return "LB"
        default: return t
        }
    }

    private var rowBackgroundFill: Color {
        if selected {
            return AppTheme.accentFill(for: colorScheme).opacity(colorScheme == .dark ? 0.30 : 0.20)
        }
        let hovered = (selectable && isMainHovered) || (canTestLatency && isTestHovered)
        return hovered ? Color.primary.opacity(0.06) : .clear
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                guard selectable else { return }
                onSelect()
            } label: {
                HStack(spacing: 5) {
                    ZStack {
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(AppTheme.accent(for: colorScheme))
                        }
                    }
                    .frame(width: 13, height: 13)

                    Text(node.name)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    if let typeBadge {
                        Text(typeBadge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                Color.primary.opacity(selected ? 0.08 : 0.06),
                                in: Capsule()
                            )
                            .fixedSize()
                    }

                    Spacer(minLength: 4)

                    LatencyBarBadge(status: latencyStatus, language: language)
                        .frame(width: 48, alignment: .trailing)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.undimmedPlain)
            .focusEffectDisabled()
            .help(selectable ? "" : (en ? "Auto-managed proxy group" : "自动测速 / 故障转移组，不可手动切换"))
            .accessibilityLabel(node.name)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onHover { isMainHovered = $0 }

            if isTesting {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 18, height: 18)
            } else {
                Button(action: onTestLatency) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(
                            (canTestLatency && isTestHovered)
                                ? AppTheme.accent(for: colorScheme) : .secondary
                        )
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.undimmedPlain)
                .focusEffectDisabled()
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
                .fill(rowBackgroundFill)
        )
        .onChange(of: isTesting) { _, _ in
            isTestHovered = false
        }
    }
}
