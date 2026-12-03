import AppKit
import SwiftUI

// MARK: - Routing Window with AppKit NSTableView Row Recycling (`[3.1]`)

private enum RoutingCategoryFilter: String, CaseIterable, Hashable {
    case all, domain, ip, geo, process, other

    init(ruleCategory: RoutingRuleCategory) {
        switch ruleCategory {
        case .domain: self = .domain
        case .ip: self = .ip
        case .geo: self = .geo
        case .process: self = .process
        case .other: self = .other
        }
    }

    func matches(_ ruleCategory: RoutingRuleCategory) -> Bool {
        switch self {
        case .all: true
        case .domain: ruleCategory == .domain
        case .ip: ruleCategory == .ip
        case .geo: ruleCategory == .geo
        case .process: ruleCategory == .process
        case .other: ruleCategory == .other
        }
    }

    func title(en: Bool) -> String {
        switch self {
        case .all: en ? "All Types" : "全部类型"
        case .domain: en ? "Domain" : "域名"
        case .ip: "IP"
        case .geo: "GEO"
        case .process: en ? "Process" : "进程"
        case .other: en ? "Other" : "其他"
        }
    }
}

private enum RoutingDisplayRow {
    case header(policy: String, count: Int, collapsed: Bool)
    case rule(RoutingRule)
}

struct RoutingWindowView: View {
    private static let ruleCellID = NSUserInterfaceItemIdentifier("RoutingRuleCell")
    private static let headerCellID = NSUserInterfaceItemIdentifier("RoutingHeaderCell")

    let state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var allRules: [RoutingRule] = []
    @State private var filteredSubset: [RoutingRule]? = nil
    @State private var displayRows: [RoutingDisplayRow] = []
    @State private var groupCount = 0
    @State private var categoryCounts: [RoutingCategoryFilter: Int] = [:]
    @State private var policies: [String] = []
    @State private var rulesRevision = 0
    @State private var displayRevision = 0
    @State private var search = ""
    @State private var category: RoutingCategoryFilter = .all
    @State private var selectedPolicy: String? = nil
    @State private var groupByPolicy = false
    @State private var collapsedPolicies: Set<String> = []
    @State private var loading = false
    @State private var hasCompletedInitialFilter = false
    @State private var loadError: String?
    @State private var loadGeneration: UInt64 = 0
    @State private var rulesIdentity: CoreRunState.RoutingIdentity?

    init(state: AppState) { self.state = state }

    private var en: Bool { state.language == .english }

    private var activeRules: [RoutingRule] {
        filteredSubset ?? allRules
    }

    var body: some View {
        let columns = WindowColumns.routing(language: state.language)
        VStack(spacing: 0) {
            FeatureHeader(
                title: state.t("window.routing", fallback: en ? "Routing" : "分流"),
                language: state.language
            ) {
                Text(
                    groupByPolicy
                        ? (en ? "Grouped by Policy" : "按出站策略分组")
                        : (en ? "Priority Order" : "按优先顺序匹配")
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

                WindowIconButton(
                    symbol: "arrow.clockwise",
                    title: en ? "Refresh" : "刷新"
                ) {
                    Task { await reloadRules() }
                }
                .disabled(loading || !state.coreState.isRunning)

                AnchoredMenu {
                    listActionEntries()
                } label: {
                    Image(systemName: "ellipsis")
                }
                .buttonStyle(WindowActionStyle(minWidth: 28, inset: 0))
                .accessibilityLabel(en ? "List Actions" : "列表操作")
            }

            WindowFilterBar {
                WindowSearchField(
                    search: $search,
                    prompt: en ? "Search rule type, match, or policy" : "搜索规则类型、匹配内容或策略",
                    clearLabel: en ? "Clear" : "清除")
                WindowSelectionMenu(
                    selection: $category,
                    options: RoutingCategoryFilter.allCases.map { ($0, $0.title(en: en)) },
                    title: en ? "Type" : "类型",
                    width: 114,
                    language: state.language,
                    counts: { categoryCounts })
                WindowSelectionMenu(
                    selection: $selectedPolicy,
                    options: [(nil, en ? "All Policies" : "全部策略")] + policies.map { (Optional($0), $0) },
                    title: en ? "Policy" : "出站策略",
                    width: 114,
                    language: state.language)
            }

            WindowColumnsHeader(layout: columns)
            Divider().opacity(0.6)

            ZStack {
                if !displayRows.isEmpty {
                    let isDark = colorScheme == .dark
                    let isEN = en
                    RecycledTableView(
                        items: displayRows,
                        reloadToken: displayRevision &+ (isDark ? 1_000_000 : 0) &+ (isEN ? 2_000_000 : 0),
                        fixedRowHeight: 30,
                        cellIdentifier: { row in
                            switch row {
                            case .header: Self.headerCellID
                            case .rule: Self.ruleCellID
                            }
                        },
                        makeCell: { id in
                            if id == Self.headerCellID {
                                return RoutingPolicyHeaderCellView()
                            }
                            return RoutingRuleCellView()
                        },
                        configureCell: { view, row, _ in
                            switch row {
                            case .header(let policy, let count, let collapsed):
                                (view as? RoutingPolicyHeaderCellView)?.configure(
                                    policy: policy, count: count, collapsed: collapsed)
                            case .rule(let rule):
                                (view as? RoutingRuleCellView)?.configure(rule: rule, isDark: isDark)
                            }
                        },
                        contextMenu: { row, _ in
                            guard case .rule(let rule) = row else { return nil }
                            let menu = NSMenu()
                            let full = formatRule(rule)
                            menu.addItem(
                                ContextMenuBuilder.item(isEN ? "Copy Rule" : "复制完整规则") {
                                    copyText(full)
                                })
                            if !rule.payload.isEmpty {
                                let payload = rule.payload
                                menu.addItem(
                                    ContextMenuBuilder.item(isEN ? "Copy Match" : "复制匹配内容") {
                                        copyText(payload)
                                    })
                            }
                            let proxy = rule.proxy
                            menu.addItem(
                                ContextMenuBuilder.item(isEN ? "Copy Policy" : "复制出站策略") {
                                    copyText(proxy)
                                })
                            return menu
                        },
                        onRowClick: { row, _ in
                            if case .header(let policy, _, let collapsed) = row {
                                if collapsed {
                                    collapsedPolicies.remove(policy)
                                } else {
                                    collapsedPolicies.insert(policy)
                                }
                            }
                        }
                    )
                } else if (loading && allRules.isEmpty) || (!hasCompletedInitialFilter && !allRules.isEmpty) {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(en ? "Loading routing rules…" : "正在读取分流规则…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError, allRules.isEmpty {
                    VStack(spacing: 10) {
                        WindowListEmpty(
                            title: en ? "Failed to Load Routing Rules" : "加载分流规则失败",
                            detail: loadError)
                        Button(en ? "Retry" : "重试") {
                            Task { await reloadRules() }
                        }
                        .buttonStyle(WindowActionStyle(active: true))
                        .padding(.bottom, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !state.coreState.isRunning && allRules.isEmpty {
                    WindowListEmpty(
                        title: en ? "Core Not Running" : "内核未运行",
                        detail: en ? "Start the core to inspect active routing rules." : "启动内核后可查看当前生效的分流规则。")
                } else {
                    WindowListEmpty(
                        title: allRules.isEmpty
                            ? (en ? "No Routing Rules" : "暂无分流规则")
                            : (en ? "No Matching Rules" : "没有匹配的规则"),
                        detail: allRules.isEmpty
                            ? nil
                            : (en ? "Try adjusting your search or filter conditions." : "尝试调整搜索关键词或筛选条件。"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.6)
            WindowListFooter {
                Text(footerText)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onDisappear {
            loadGeneration &+= 1
            allRules.removeAll(keepingCapacity: false)
            filteredSubset = nil
            displayRows.removeAll(keepingCapacity: false)
            policies.removeAll(keepingCapacity: false)
            categoryCounts.removeAll(keepingCapacity: false)
            collapsedPolicies.removeAll(keepingCapacity: false)
        }
        .task(id: state.coreState.routingIdentity) { await reloadRules() }
        .task(
            id:
                "\(rulesRevision)|\(search)|\(category.rawValue)|\(selectedPolicy ?? "")|\(groupByPolicy)|\(collapsedPolicies.sorted().joined(separator: ","))"
        ) {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let cat = category
            let pol = selectedPolicy
            let buildGroups = groupByPolicy
            let collapsed = collapsedPolicies
            let snapshot = allRules
            let identity = rulesIdentity
            if !query.isEmpty {
                try? await Task.sleep(for: .milliseconds(120))
                if Task.isCancelled { return }
            }
            let computed = await Task.detached(priority: .userInitiated) {
                () -> ([RoutingRule]?, [RoutingDisplayRow], Int, [RoutingCategoryFilter: Int]) in
                var counts: [RoutingCategoryFilter: Int] = [:]
                for c in RoutingCategoryFilter.allCases { counts[c] = 0 }
                let isUnfiltered = query.isEmpty && cat == .all && pol == nil
                var matched: [RoutingRule] = []
                if !isUnfiltered {
                    matched.reserveCapacity(min(snapshot.count, 512))
                }
                var groupOrder: [String] = []
                var groupBuckets: [String: [RoutingRule]] = [:]

                for rule in snapshot {
                    if let pol, rule.proxy != pol { continue }
                    if !query.isEmpty && !rule.matchesQuery(query) {
                        continue
                    }
                    counts[.all, default: 0] += 1
                    counts[RoutingCategoryFilter(ruleCategory: rule.category), default: 0] += 1
                    guard cat.matches(rule.category) else { continue }
                    if !isUnfiltered {
                        matched.append(rule)
                    }
                    if buildGroups {
                        if groupBuckets[rule.proxy] == nil { groupOrder.append(rule.proxy) }
                        groupBuckets[rule.proxy, default: []].append(rule)
                    }
                }
                var rows: [RoutingDisplayRow] = []
                if buildGroups {
                    for p in groupOrder {
                        let bucket = groupBuckets[p] ?? []
                        let isCol = collapsed.contains(p)
                        rows.append(.header(policy: p, count: bucket.count, collapsed: isCol))
                        if !isCol {
                            rows.append(contentsOf: bucket.map(RoutingDisplayRow.rule))
                        }
                    }
                } else {
                    let source = isUnfiltered ? snapshot : matched
                    rows = source.map(RoutingDisplayRow.rule)
                }
                return (isUnfiltered ? nil : matched, rows, groupOrder.count, counts)
            }.value
            if !Task.isCancelled, rulesIdentity == identity {
                filteredSubset = computed.0
                displayRows = computed.1
                groupCount = computed.2
                categoryCounts = computed.3
                hasCompletedInitialFilter = true
                displayRevision &+= 1
            }
        }
    }

    private func formatRule(_ rule: RoutingRule) -> String {
        rule.payload.isEmpty ? "\(rule.type),\(rule.proxy)" : "\(rule.type),\(rule.payload),\(rule.proxy)"
    }

    private var footerText: String {
        let shownCount = activeRules.count
        let base: String
        if shownCount == allRules.count {
            base = en ? "\(allRules.count) rules" : "共 \(allRules.count) 条规则"
        } else {
            base =
                en
                ? "Showing \(shownCount) of \(allRules.count) rules"
                : "显示 \(shownCount) / \(allRules.count) 条规则"
        }
        if groupByPolicy {
            return base + (en ? " · \(groupCount) groups" : " · \(groupCount) 个分组")
        }
        return base
    }

    private func listActionEntries() -> [NativeMenuEntry] {
        let shown = activeRules
        var entries: [NativeMenuEntry] = [
            .action(en ? "Group by Policy" : "按出站策略分组", selected: groupByPolicy) {
                groupByPolicy.toggle()
            }
        ]
        if groupByPolicy {
            entries.append(.action(en ? "Expand All" : "展开全部分组") { collapsedPolicies.removeAll() })
            entries.append(.action(en ? "Collapse All" : "折叠全部分组") { collapsedPolicies = Set(policies) })
        }
        entries.append(.separator)
        entries.append(
            .action(
                en ? "Copy Current List" : "复制当前列表",
                symbol: "doc.on.doc",
                enabled: !shown.isEmpty
            ) {
                let text = shown.map(formatRule).joined(separator: "\n")
                copyText(text)
                state.showToast(en ? "Copied \(shown.count) rules" : "已复制 \(shown.count) 条规则")
            })
        entries.append(
            .action(
                en ? "Reset Filters" : "重置筛选",
                symbol: "line.3.horizontal.decrease"
            ) {
                search = ""
                category = .all
                selectedPolicy = nil
            })
        return entries
    }

    private func reloadRules() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        let identity = state.coreState.routingIdentity
        if rulesIdentity != identity {
            rulesIdentity = identity
            loading = false
            allRules = []
            filteredSubset = nil
            displayRows = []
            groupCount = 0
            policies = []
            categoryCounts = [:]
            collapsedPolicies = []
            selectedPolicy = nil
            loadError = nil
            hasCompletedInitialFilter = true
            rulesRevision &+= 1
            displayRevision &+= 1
        }
        guard let identity, let session = await state.coreManager.session(),
            loadGeneration == gen, state.coreState.routingIdentity == identity, !Task.isCancelled
        else { return }
        loading = true
        loadError = nil
        defer {
            if loadGeneration == gen {
                loading = false
            }
        }
        do {
            let fetched = try await session.routingRules()
            guard loadGeneration == gen, state.coreState.routingIdentity == identity, !Task.isCancelled else {
                return
            }
            allRules = fetched
            if fetched.isEmpty {
                filteredSubset = nil
                displayRows = []
                groupCount = 0
                hasCompletedInitialFilter = true
                displayRevision &+= 1
            } else if displayRows.isEmpty {
                hasCompletedInitialFilter = false
            }
            policies = Array(Set(fetched.map(\.proxy))).sorted()
            if let selected = selectedPolicy, !policies.contains(selected) {
                selectedPolicy = nil
            }
            rulesRevision &+= 1
        } catch {
            guard loadGeneration == gen, state.coreState.routingIdentity == identity, !Task.isCancelled else {
                return
            }
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            loadError = msg
            if !allRules.isEmpty {
                state.reportError(error, showToast: true)
            }
        }
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Reusable AppKit Cells for Routing Table

@MainActor
private final class RoutingRuleCellView: NSTableCellView {
    private let indexLabel = NSTextField(labelWithString: "")
    private let typeLabel = NSTextField(labelWithString: "")
    private let payloadLabel = NSTextField(labelWithString: "")
    private let policyLabel = NSTextField(labelWithString: "")
    private let divider = NSBox()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        indexLabel.textColor = .tertiaryLabelColor
        indexLabel.alignment = .right
        indexLabel.lineBreakMode = .byClipping

        typeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        typeLabel.textColor = .secondaryLabelColor
        typeLabel.lineBreakMode = .byTruncatingTail

        payloadLabel.font = .systemFont(ofSize: 12, weight: .regular)
        payloadLabel.textColor = .labelColor
        payloadLabel.lineBreakMode = .byTruncatingMiddle

        policyLabel.font = .systemFont(ofSize: 11, weight: .medium)
        policyLabel.lineBreakMode = .byTruncatingMiddle

        divider.boxType = .custom
        divider.borderWidth = 0
        divider.fillColor = NSColor.labelColor.withAlphaComponent(0.06)

        for v in [indexLabel, typeLabel, payloadLabel, policyLabel, divider] {
            addSubview(v)
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let inset = WindowListLayout.tableInset
        let gap: CGFloat = 14
        let yText = floor((h - 16) * 0.5)

        let idxW: CGFloat = 34
        let typeW: CGFloat = 147
        let polW: CGFloat = 112

        var x = inset
        indexLabel.frame = NSRect(x: x, y: yText, width: idxW, height: 16)
        x += idxW + gap
        typeLabel.frame = NSRect(x: x, y: yText, width: typeW, height: 16)
        x += typeW + gap
        let policyX = max(x + 40, bounds.width - inset - polW)
        let payloadW = max(20, policyX - gap - x)
        payloadLabel.frame = NSRect(x: x, y: yText, width: payloadW, height: 17)
        policyLabel.frame = NSRect(x: policyX, y: yText, width: polW, height: 16)
        divider.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
    }

    func configure(rule: RoutingRule, isDark: Bool) {
        indexLabel.stringValue = "\(rule.id + 1)"
        typeLabel.stringValue = rule.type
        payloadLabel.stringValue = rule.payload.isEmpty ? "—" : rule.payload
        policyLabel.stringValue = rule.proxy
        switch rule.proxy.uppercased() {
        case "DIRECT":
            policyLabel.textColor = .systemGreen
        case "REJECT", "REJECT-DROP":
            policyLabel.textColor = .systemRed
        default:
            policyLabel.textColor =
                isDark
                ? NSColor(red: 0.44, green: 0.73, blue: 1.0, alpha: 1)
                : NSColor(red: 0.06, green: 0.44, blue: 0.86, alpha: 1)
        }
    }
}

@MainActor
private final class RoutingPolicyHeaderCellView: NSTableCellView {
    private let chevronView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let divider = NSBox()

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        chevronView.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        chevronView.contentTintColor = .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        countLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        countLabel.textColor = .secondaryLabelColor
        divider.boxType = .custom
        divider.borderWidth = 0
        divider.fillColor = NSColor.labelColor.withAlphaComponent(0.06)

        for v in [chevronView, titleLabel, countLabel, divider] {
            addSubview(v)
        }
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.03).cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = bounds.height
        let inset = WindowListLayout.tableInset
        chevronView.frame = NSRect(x: inset, y: floor((h - 12) * 0.5), width: 12, height: 12)
        titleLabel.sizeToFit()
        let titleW = min(bounds.width - inset * 2 - 70, titleLabel.frame.width)
        titleLabel.frame = NSRect(
            x: inset + 18, y: floor((h - titleLabel.frame.height) * 0.5), width: titleW,
            height: titleLabel.frame.height)
        countLabel.sizeToFit()
        countLabel.frame = NSRect(
            x: titleLabel.frame.maxX + 8,
            y: floor((h - countLabel.frame.height) * 0.5),
            width: countLabel.frame.width + 4,
            height: countLabel.frame.height)
        divider.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
    }

    func configure(policy: String, count: Int, collapsed: Bool) {
        chevronView.image = NSImage(
            systemSymbolName: collapsed ? "chevron.right" : "chevron.down",
            accessibilityDescription: nil)
        titleLabel.stringValue = policy
        countLabel.stringValue = "(\(count))"
        needsLayout = true
    }
}
