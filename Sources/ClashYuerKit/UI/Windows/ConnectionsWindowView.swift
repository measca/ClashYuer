import AppKit
import SwiftUI

// MARK: - Connections Window with AppKit NSTableView Row Recycling

private enum ConnectionStatusFilter: String, CaseIterable { case active, ended }

private enum ConnectionProtocolFilter: String, CaseIterable, Hashable {
    case all, tcp, udp, other

    func matches(_ network: String) -> Bool {
        let n = network.lowercased()
        return switch self {
        case .all: true
        case .tcp: n == "tcp"
        case .udp: n == "udp"
        case .other: n != "tcp" && n != "udp"
        }
    }

    func title(language: AppLanguage) -> String {
        switch self {
        case .all: L10n.tr(language, "全部协议", "All Protocols")
        case .tcp: "TCP"
        case .udp: "UDP"
        case .other: L10n.tr(language, "其他", "Other")
        }
    }
}

private enum ConnectionSortOrder: String, CaseIterable, Hashable {
    case original, startTime, duration, totalBytes

    func title(language: AppLanguage) -> String {
        switch self {
        case .original: L10n.tr(language, "默认排序", "Default")
        case .startTime: L10n.tr(language, "开始时间", "Start Time")
        case .duration: L10n.tr(language, "持续时长", "Duration")
        case .totalBytes: L10n.tr(language, "总流量", "Total Traffic")
        }
    }
}

struct TrackedConnection: Identifiable, Equatable, Sendable {
    let item: ConnectionItem
    var endedAt: Date?
    var chainText: String { item.chainsText }
    var id: String { item.id }
}

struct ConnectionsWindowView: View {
    private static let rowCellID = NSUserInterfaceItemIdentifier("ConnectionRowCell")

    let state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.featureWindowActions) private var windowActions
    @State private var uploadTotal: Int64 = 0
    @State private var downloadTotal: Int64 = 0
    @State private var activeOrdered: [ConnectionItem] = []
    @State private var activeByID: [String: ConnectionItem] = [:]
    @State private var closedHistory: [TrackedConnection] = []
    @State private var statusFilter: ConnectionStatusFilter = .active
    @State private var protocolFilter: ConnectionProtocolFilter = .all
    @State private var search = ""
    @State private var debouncedSearch = ""
    @State private var sortOrder: ConnectionSortOrder = .original
    @State private var descending = true
    @State private var inspectedConnection: TrackedConnection?
    @State private var confirmingBulk = false
    @State private var pendingBulkSequence: UInt64?
    @State private var recordsSequence: UInt64?
    @State private var visibleRecords: [TrackedConnection] = []
    @State private var listRevision = 0
    @State private var durationTick = 0
    @State private var referenceNow = Date()
    @State private var filterGeneration: UInt64 = 0
    @State private var lastSubscriptionID: UUID?
    @State private var pendingRefreshWhileOccluded = false
    @State private var iconCache = ConnectionProcessIconCache()

    private var hasActiveFilter: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || protocolFilter != .all
    }

    private func liveRecord(for record: TrackedConnection) -> TrackedConnection {
        if let active = activeByID[record.id] { return TrackedConnection(item: active, endedAt: nil) }
        if let ended = closedHistory.first(where: { $0.id == record.id }) { return ended }
        return record.endedAt == nil ? TrackedConnection(item: record.item, endedAt: Date()) : record
    }

    private nonisolated static func filterAndSortRecords(
        base: [TrackedConnection], protocolFilter: ConnectionProtocolFilter, rawQuery: String,
        sortOrder: ConnectionSortOrder, descending: Bool, now: Date
    ) -> [TrackedConnection] {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var filtered =
            (protocolFilter == .all && q.isEmpty)
            ? base
            : base.filter {
                protocolFilter.matches($0.item.network) && (q.isEmpty || $0.item.matchesQuery(q))
            }

        switch sortOrder {
        case .original: break
        case .startTime:
            filtered.sort {
                descending ? $0.item.startTime > $1.item.startTime : $0.item.startTime < $1.item.startTime
            }
        case .duration:
            filtered.sort { lhs, rhs in
                let ld = (lhs.endedAt ?? now).timeIntervalSince(lhs.item.startTime)
                let rd = (rhs.endedAt ?? now).timeIntervalSince(rhs.item.startTime)
                return descending ? ld > rd : ld < rd
            }
        case .totalBytes:
            filtered.sort { lhs, rhs in
                let (lsum, lov) = max(0, lhs.item.uploadBytes).addingReportingOverflow(
                    max(0, lhs.item.downloadBytes))
                let (rsum, rov) = max(0, rhs.item.uploadBytes).addingReportingOverflow(
                    max(0, rhs.item.downloadBytes))
                let lt = lov ? Int64.max : lsum
                let rt = rov ? Int64.max : rsum
                return descending ? lt > rt : lt < rt
            }
        }
        return filtered
    }

    private nonisolated static func hasSameRowStructure(
        _ lhs: [TrackedConnection], _ rhs: [TrackedConnection]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for idx in lhs.indices {
            let (a, b) = (lhs[idx], rhs[idx])
            if a.id != b.id || (a.endedAt == nil) != (b.endedAt == nil) || a.chainText != b.chainText
                || a.item.process != b.item.process || a.item.processPath != b.item.processPath
            {
                return false
            }
        }
        return true
    }

    private func applyUpdatedRecords(_ updated: [TrackedConnection]) {
        let structuralMatch = Self.hasSameRowStructure(visibleRecords, updated)
        visibleRecords = updated
        if structuralMatch { durationTick &+= 1 } else { listRevision &+= 1 }
    }

    private func refreshVisibleRecords(now: Date = Date()) {
        filterGeneration &+= 1
        let gen = filterGeneration
        referenceNow = now
        let base: [TrackedConnection] =
            statusFilter == .active
            ? activeOrdered.map { TrackedConnection(item: $0, endedAt: nil) }
            : closedHistory
        let (pFilter, query, sOrder, desc) = (protocolFilter, debouncedSearch, sortOrder, descending)
        if query.isEmpty && sOrder == .original && pFilter == .all {
            applyUpdatedRecords(base)
            return
        }
        Task.detached(priority: .userInitiated) {
            let computed = Self.filterAndSortRecords(
                base: base, protocolFilter: pFilter, rawQuery: query,
                sortOrder: sOrder, descending: desc, now: now)
            await MainActor.run {
                if filterGeneration == gen { applyUpdatedRecords(computed) }
            }
        }
    }

    private func resetStoppedSessionState() {
        recordsSequence = nil
        uploadTotal = 0
        downloadTotal = 0
        activeOrdered = []
        activeByID = [:]
        if inspectedConnection?.endedAt == nil { inspectedConnection?.endedAt = Date() }
        refreshVisibleRecords()
    }

    var body: some View {
        let lang = state.language
        let records = visibleRecords
        let sequence = recordsSequence
        VStack(spacing: 0) {
            FeatureHeader(
                title: state.t("window.connections", fallback: state.tr("连接", "Connections")),
                language: lang, spacing: 18
            ) {
                HStack(spacing: 14) {
                    Label(L10n.formatBytes(uploadTotal), systemImage: "arrow.up")
                        .help(state.tr("总上传", "Total Upload"))
                    Label(L10n.formatBytes(downloadTotal), systemImage: "arrow.down")
                        .help(state.tr("总下载", "Total Download"))
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()

                Button {
                    pendingBulkSequence = statusFilter == .active ? sequence : nil
                    confirmingBulk = true
                } label: {
                    Label(
                        statusFilter == .active
                            ? state.tr("全部关闭", "Close All") : state.tr("清空历史", "Clear History"),
                        systemImage: statusFilter == .active ? "xmark.circle" : "trash")
                }
                .buttonStyle(WindowActionStyle(destructive: true))
                .disabled(records.isEmpty || (statusFilter == .active && !state.coreState.isRunning))
            }

            WindowFilterBar {
                HStack(spacing: 2) {
                    statusPill(.active, count: activeOrdered.count)
                    statusPill(.ended, count: closedHistory.count)
                }
                .padding(3).frame(height: 32)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))

                WindowSelectionMenu(
                    selection: $protocolFilter,
                    options: ConnectionProtocolFilter.allCases.map { ($0, $0.title(language: lang)) },
                    title: state.tr("全部协议", "All Protocols"), width: 96, language: lang)

                WindowSearchField(
                    search: $search,
                    prompt: state.tr("搜索目标、进程、规则或链路", "Search host, process, rule, or chain"),
                    clearLabel: state.tr("清除", "Clear"))

                WindowSelectionMenu(
                    selection: $sortOrder,
                    options: ConnectionSortOrder.allCases.map { ($0, $0.title(language: lang)) },
                    title: state.tr("默认排序", "Default"), width: 105, language: lang)

                WindowIconButton(
                    symbol: descending ? "arrow.down" : "arrow.up",
                    title: state.tr("切换排序方向", "Toggle Sort Direction"), size: 32, restingFill: 0.045
                ) { descending.toggle() }
                .disabled(sortOrder == .original)
            }

            WindowColumnsHeader(
                layout: WindowColumns.connections(language: lang),
                background: Color.primary.opacity(0.015))
            Divider().opacity(0.6)

            if records.isEmpty {
                WindowListEmpty(
                    title: statusFilter == .active
                        ? (state.coreState.isRunning
                            ? state.tr("暂无活动连接", "No Active Connections")
                            : state.tr("内核未运行", "Core Not Running"))
                        : state.tr("暂无已结束连接", "No Ended Connections"),
                    detail: hasActiveFilter
                        ? state.tr("尝试清除搜索或协议筛选条件。", "Try clearing the search or protocol filter.")
                        : nil)
            } else {
                let (isEN, isDark, nowSnap, cache) = (
                    lang == .english, colorScheme == .dark, referenceNow, iconCache
                )
                RecycledTableView(
                    items: records,
                    reloadToken: listRevision &+ (isEN ? 1_000_000 : 0) &+ (isDark ? 2_000_000 : 0),
                    fixedRowHeight: 48,
                    cellIdentifier: { _ in Self.rowCellID },
                    makeCell: { _ in ConnectionCellView() },
                    configureCell: { view, rec, _ in
                        (view as? ConnectionCellView)?.configure(
                            record: rec, iconCache: cache, now: nowSnap, language: lang,
                            onAction: { handleRowAction(rec, sequence: sequence) })
                    },
                    contextMenu: { rec, _ in
                        let menu = NSMenu()
                        menu.addItem(
                            ContextMenuBuilder.item(L10n.tr(lang, "查看详情", "Inspect Details")) {
                                inspectedConnection = rec
                            })
                        let dest = rec.item.displayDestination
                        menu.addItem(
                            ContextMenuBuilder.item(L10n.tr(lang, "复制目标", "Copy Target")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(dest, forType: .string)
                            })
                        menu.addItem(
                            ContextMenuBuilder.item(
                                rec.endedAt == nil
                                    ? L10n.tr(lang, "关闭连接", "Close Connection")
                                    : L10n.tr(lang, "移除记录", "Remove Record")
                            ) { handleRowAction(rec, sequence: sequence) })
                        return menu
                    },
                    onRowClick: { rec, _ in inspectedConnection = rec },
                    visibleTickToken: durationTick,
                    updateVisibleCellOnTick: { view, rec, _ in
                        (view as? ConnectionCellView)?.updateLiveMetrics(record: rec, now: nowSnap)
                    }
                )
            }

            Divider().opacity(0.6)
            WindowListFooter {
                let total = statusFilter == .active ? activeOrdered.count : closedHistory.count
                if records.count == total {
                    Text(
                        statusFilter == .active
                            ? state.tr("共 \(total) 个活动连接", "\(total) active connections")
                            : state.tr("共 \(total) 条历史连接", "\(total) ended connections"))
                } else {
                    Text(
                        state.tr(
                            "显示 \(records.count) / \(total) 条连接",
                            "Showing \(records.count) of \(total) connections"))
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .confirmationDialog(bulkConfirmationTitle, isPresented: $confirmingBulk) {
            Button(
                statusFilter == .active ? state.tr("全部关闭", "Close All") : state.tr("清空", "Clear"),
                role: .destructive, action: performBulkAction)
            Button(state.tr("取消", "Cancel"), role: .cancel) {}
        }
        .sheet(item: $inspectedConnection) { record in
            ConnectionDetailSheet(record: liveRecord(for: record), iconCache: iconCache, language: lang) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString($0, forType: .string)
            }
        }
        .onDisappear {
            inspectedConnection = nil
            activeOrdered.removeAll(keepingCapacity: false)
            activeByID.removeAll(keepingCapacity: false)
            closedHistory.removeAll(keepingCapacity: false)
            visibleRecords.removeAll(keepingCapacity: false)
            iconCache.removeAll()
        }
        .task(id: search) {
            if !search.isEmpty {
                try? await Task.sleep(for: .milliseconds(80))
                if Task.isCancelled { return }
            }
            debouncedSearch = search
            refreshVisibleRecords()
        }
        .onChange(of: statusFilter) { _, _ in refreshVisibleRecords() }
        .onChange(of: protocolFilter) { _, _ in refreshVisibleRecords() }
        .onChange(of: sortOrder) { _, _ in refreshVisibleRecords() }
        .onChange(of: descending) { _, _ in refreshVisibleRecords() }
        .onChange(of: windowActions?.isWindowVisible) { _, isVisible in
            if isVisible == true, pendingRefreshWhileOccluded {
                pendingRefreshWhileOccluded = false
                refreshVisibleRecords()
            }
        }
        .task(id: state.coreState.sessionIdentity) { await runConnectionsStreamLoop() }
    }

    private var bulkConfirmationTitle: String {
        guard statusFilter == .active else {
            return state.tr("确认清空已结束连接记录？", "Clear ended connection history?")
        }
        return hasActiveFilter
            ? state.tr(
                "确认关闭全部 \(activeOrdered.count) 个活动连接（包括未筛选显示的连接）？",
                "Close all \(activeOrdered.count) active connections (including filtered-out ones)?")
            : state.tr("确认关闭全部活动连接？", "Close all active connections?")
    }

    private func performBulkAction() {
        if statusFilter == .active {
            if let sequence = pendingBulkSequence { closeConnections(sequence: sequence) }
        } else {
            closedHistory.removeAll()
            refreshVisibleRecords()
        }
    }

    private func runConnectionsStreamLoop() async {
        let identity = state.coreState.sessionIdentity
        let runningSubID = state.coreState.runningInfo?.subscriptionID
        if let runningSubID, let prevSubID = lastSubscriptionID, prevSubID != runningSubID {
            activeOrdered = []
            activeByID = [:]
            closedHistory.removeAll()
            refreshVisibleRecords()
        }
        if let runningSubID { lastSubscriptionID = runningSubID }
        guard await state.coreManager.session() != nil else {
            resetStoppedSessionState()
            return
        }
        var consecutiveErrors = 0
        while !Task.isCancelled {
            guard let session = await state.coreManager.session() else {
                resetStoppedSessionState()
                return
            }
            do {
                for try await snap in session.streamConnections() {
                    guard !Task.isCancelled, state.coreState.sessionIdentity == identity else { return }
                    consecutiveErrors = 0
                    let now = Date()
                    var nextActive = Dictionary(
                        uniqueKeysWithValues: snap.connections.map { ($0.id, $0) })
                    nextActive.reserveCapacity(snap.connections.count)
                    let newlyClosed = activeByID.values
                        .filter { nextActive[$0.id] == nil }
                        .map { TrackedConnection(item: $0, endedAt: now) }
                    if !newlyClosed.isEmpty {
                        if let inspectedID = inspectedConnection?.id,
                            let closedMatch = newlyClosed.first(where: { $0.id == inspectedID })
                        {
                            inspectedConnection = closedMatch
                        }
                        closedHistory.insert(contentsOf: newlyClosed, at: 0)
                        if closedHistory.count > 300 {
                            closedHistory.removeLast(closedHistory.count - 300)
                        }
                    }
                    uploadTotal = snap.uploadTotal
                    downloadTotal = snap.downloadTotal
                    if recordsSequence != state.coreOps.lastStateSequence {
                        recordsSequence = state.coreOps.lastStateSequence
                        listRevision &+= 1
                    }
                    activeOrdered = snap.connections
                    activeByID = nextActive
                    if statusFilter == .active || !newlyClosed.isEmpty {
                        if windowActions?.isWindowVisible == false {
                            pendingRefreshWhileOccluded = true
                        } else {
                            pendingRefreshWhileOccluded = false
                            refreshVisibleRecords(now: now)
                        }
                    }
                }
            } catch {
                if let status = (error as? AppError)?.httpStatusCode, status == 401 || status == 403 {
                    break
                }
                consecutiveErrors += 1
            }
            if Task.isCancelled || !state.coreState.isRunning { break }
            try? await Task.sleep(for: .seconds(min(15, 1 << min(max(0, consecutiveErrors - 1), 4))))
        }
    }

    private func handleRowAction(_ rec: TrackedConnection, sequence: UInt64?) {
        if rec.endedAt != nil {
            closedHistory.removeAll { $0.id == rec.id }
            refreshVisibleRecords()
        } else if let sequence, activeByID[rec.id] != nil {
            closeConnections(sequence: sequence, id: rec.id)
        }
    }

    private func closeConnections(sequence: UInt64, id: String? = nil) {
        Task {
            do {
                try await state.coreManager.closeConnectionsIfCurrent(expectedSequence: sequence, id: id)
            } catch AppError.cancelled { return } catch { state.reportError(error) }
        }
    }

    private func statusPill(_ status: ConnectionStatusFilter, count: Int) -> some View {
        let selected = statusFilter == status
        let label = status == .active ? state.tr("活动中", "Active") : state.tr("已结束", "Ended")
        return Button {
            statusFilter = status
        } label: {
            Text("\(label) \(count)")
                .font(.system(size: 11, weight: selected ? .medium : .regular))
                .lineLimit(1)
                .foregroundStyle(selected ? .primary : .secondary)
                .frame(minWidth: 76, maxHeight: 26)
                .padding(.horizontal, 6)
                .background(
                    selected ? AppTheme.segmentThumbFill(for: colorScheme) : .clear,
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(AppTheme.segmentThumbBorder(for: colorScheme), lineWidth: 0.5)
                    }
                }
                .shadow(
                    color: .black.opacity(selected ? (colorScheme == .dark ? 0.18 : 0.06) : 0),
                    radius: 1, y: 1)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

// MARK: - Reusable AppKit Cell for Connections Table

@MainActor
private final class ConnectionCellView: NSTableCellView {
    private let iconBadgeView = NSBox()
    private let iconImageView = NSImageView()
    private let targetLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let chainLabel = NSTextField(labelWithString: "")
    private let uploadLabel = NSTextField(labelWithString: "")
    private let downloadLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton()
    private let divider = NSBox()
    private var isShowingSymbolFallback = false
    private var onAction: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconBadgeView.boxType = .custom
        iconBadgeView.borderWidth = 0
        iconBadgeView.cornerRadius = 6
        iconBadgeView.isHidden = true
        iconImageView.imageAlignment = .alignCenter
        iconImageView.isEditable = false

        targetLabel.font = .systemFont(ofSize: 12, weight: .medium)
        targetLabel.textColor = .labelColor
        targetLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.font = .systemFont(ofSize: 10)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        chainLabel.font = .systemFont(ofSize: 11)
        chainLabel.textColor = .secondaryLabelColor
        chainLabel.lineBreakMode = .byTruncatingMiddle

        for lbl in [uploadLabel, downloadLabel, durationLabel] {
            lbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            lbl.textColor = .secondaryLabelColor
            lbl.alignment = .right
            lbl.lineBreakMode = .byClipping
        }

        actionButton.isBordered = false
        actionButton.bezelStyle = .inline
        actionButton.imagePosition = .imageOnly
        actionButton.contentTintColor = .secondaryLabelColor
        actionButton.target = self
        actionButton.action = #selector(handleActionClick)
        divider.boxType = .custom
        divider.borderWidth = 0
        updateAppearanceColors()

        for v in [
            iconBadgeView, iconImageView, targetLabel, subtitleLabel, chainLabel, uploadLabel, downloadLabel,
            durationLabel, actionButton, divider,
        ] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateAppearanceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        divider.fillColor = NSColor.labelColor.withAlphaComponent(0.06)
        iconBadgeView.fillColor =
            isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.05)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    @objc private func handleActionClick() { onAction?() }

    override func prepareForReuse() {
        super.prepareForReuse()
        onAction = nil
        iconImageView.image = nil
    }

    override func layout() {
        super.layout()
        let (h, inset, gap) = (bounds.height, WindowListLayout.tableInset, CGFloat(16))
        var rightX = bounds.width - inset - 26
        actionButton.frame = NSRect(x: rightX, y: floor((h - 24) * 0.5), width: 24, height: 24)
        for (lbl, width) in [
            (durationLabel, CGFloat(64)), (downloadLabel, CGFloat(96)),
            (uploadLabel, CGFloat(96)), (chainLabel, CGFloat(130)),
        ] {
            rightX -= gap + width
            lbl.frame = NSRect(x: rightX, y: floor((h - 16) * 0.5), width: width, height: 16)
        }

        let badgeFrame = NSRect(x: inset + 3, y: floor((h - 24) * 0.5), width: 24, height: 24)
        iconBadgeView.frame = badgeFrame
        iconImageView.frame =
            isShowingSymbolFallback
            ? badgeFrame : NSRect(x: inset, y: floor((h - 30) * 0.5), width: 30, height: 30)

        let textX = inset + 40
        let targetW = max(40, rightX - gap - textX)
        targetLabel.frame = NSRect(x: textX, y: h - 24, width: targetW, height: 16)
        subtitleLabel.frame = NSRect(x: textX, y: 8, width: targetW, height: 14)
        divider.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
    }

    static func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }

    func configure(
        record: TrackedConnection, iconCache: ConnectionProcessIconCache, now: Date,
        language: AppLanguage, onAction: @escaping () -> Void
    ) {
        self.onAction = onAction
        let conn = record.item

        switch iconCache.resolve(for: conn) {
        case .appIcon(let appIcon):
            if isShowingSymbolFallback {
                isShowingSymbolFallback = false
                needsLayout = true
            }
            iconBadgeView.isHidden = true
            iconImageView.imageScaling = .scaleProportionallyUpOrDown
            iconImageView.contentTintColor = nil
            iconImageView.image = appIcon
        case .symbol(let symbolName):
            if !isShowingSymbolFallback {
                isShowingSymbolFallback = true
                needsLayout = true
            }
            iconBadgeView.isHidden = false
            iconImageView.imageScaling = .scaleNone
            iconImageView.contentTintColor = .secondaryLabelColor
            iconImageView.image = iconCache.symbolImage(named: symbolName, pointSize: 12)
        }

        targetLabel.stringValue = conn.displayDestination
        var subParts: [String] = []
        if !conn.network.isEmpty { subParts.append(conn.network.uppercased()) }
        if !conn.displayProcess.isEmpty { subParts.append(conn.displayProcess) }
        if !conn.rule.isEmpty {
            subParts.append(conn.rulePayload.isEmpty ? conn.rule : "\(conn.rule)(\(conn.rulePayload))")
        }
        subtitleLabel.stringValue = subParts.joined(separator: "  ")
        chainLabel.stringValue = record.chainText
        updateLiveMetrics(record: record, now: now)

        let symbol = record.endedAt != nil ? "trash" : "xmark"
        actionButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        actionButton.toolTip =
            record.endedAt != nil ? L10n.tr(language, "移除", "Remove") : L10n.tr(language, "关闭", "Close")
    }

    func updateLiveMetrics(record: TrackedConnection, now: Date) {
        uploadLabel.stringValue = L10n.formatBytes(record.item.uploadBytes)
        downloadLabel.stringValue = L10n.formatBytes(record.item.downloadBytes)
        let secs = max(0, Int((record.endedAt ?? now).timeIntervalSince(record.item.startTime)))
        durationLabel.stringValue = Self.formatDuration(secs)
    }
}
