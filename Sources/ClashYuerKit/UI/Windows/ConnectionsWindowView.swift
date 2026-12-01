import AppKit
import SwiftUI

// MARK: - Connections Window with AppKit NSTableView Row Recycling (`[3.1]`, `[4.3]`)

private enum ConnectionStatusFilter: String, CaseIterable {
    case active, ended
}

private enum ConnectionProtocolFilter: String, CaseIterable, Hashable {
    case all, tcp, udp, other

    func matches(_ network: String) -> Bool {
        let n = network.lowercased()
        switch self {
        case .all: return true
        case .tcp: return n == "tcp"
        case .udp: return n == "udp"
        case .other: return n != "tcp" && n != "udp"
        }
    }

    func title(en: Bool) -> String {
        switch self {
        case .all: en ? "All Protocols" : "全部协议"
        case .tcp: "TCP"
        case .udp: "UDP"
        case .other: en ? "Other" : "其他"
        }
    }
}

private enum ConnectionSortOrder: String, CaseIterable, Hashable {
    case original, startTime, duration, totalBytes

    func title(en: Bool) -> String {
        switch self {
        case .original: en ? "Default" : "默认排序"
        case .startTime: en ? "Start Time" : "开始时间"
        case .duration: en ? "Duration" : "持续时长"
        case .totalBytes: en ? "Total Traffic" : "总流量"
        }
    }
}

private struct TrackedConnection: Identifiable, Equatable, Sendable {
    let item: ConnectionItem
    var endedAt: Date?
    var chainText: String { item.chainsText }
    var id: String { item.id }

    init(item: ConnectionItem, endedAt: Date?) {
        self.item = item
        self.endedAt = endedAt
    }
}

public struct ConnectionsWindowView: View {
    private static let rowCellID = NSUserInterfaceItemIdentifier("ConnectionRowCell")

    public let state: AppState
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
        if let active = activeByID[record.id] {
            return TrackedConnection(item: active, endedAt: nil)
        }
        if let ended = closedHistory.first(where: { $0.id == record.id }) {
            return ended
        }
        if record.endedAt == nil {
            return TrackedConnection(item: record.item, endedAt: Date())
        }
        return record
    }

    public init(state: AppState) { self.state = state }

    private var en: Bool { state.language == .english }

    private nonisolated static func filterAndSortRecords(
        base: [TrackedConnection],
        protocolFilter: ConnectionProtocolFilter,
        rawQuery: String,
        sortOrder: ConnectionSortOrder,
        descending: Bool,
        now: Date
    ) -> [TrackedConnection] {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var filtered: [TrackedConnection]
        if protocolFilter == .all && q.isEmpty {
            filtered = base
        } else {
            filtered = base.filter { rec in
                guard protocolFilter.matches(rec.item.network) else { return false }
                guard !q.isEmpty else { return true }
                return rec.item.matchesQuery(q)
            }
        }

        switch sortOrder {
        case .original:
            break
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
                let lt = lhs.item.uploadBytes + lhs.item.downloadBytes
                let rt = rhs.item.uploadBytes + rhs.item.downloadBytes
                return descending ? lt > rt : lt < rt
            }
        }
        return filtered
    }

    private nonisolated static func hasSameRowStructure(
        _ lhs: [TrackedConnection],
        _ rhs: [TrackedConnection]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for idx in lhs.indices {
            let a = lhs[idx]
            let b = rhs[idx]
            if a.id != b.id
                || (a.endedAt == nil) != (b.endedAt == nil)
                || a.chainText != b.chainText
                || a.item.process != b.item.process
                || a.item.processPath != b.item.processPath
            {
                return false
            }
        }
        return true
    }

    /// Offloads large connection filtering/sorting off `@MainActor` (`[4.3]`), updating live byte/duration
    /// cells in place via `durationTick` without `NSTableView.reloadData()` when row order is unchanged.
    private func refreshVisibleRecords(now: Date = Date()) {
        filterGeneration &+= 1
        let gen = filterGeneration
        referenceNow = now
        let base: [TrackedConnection] =
            switch statusFilter {
            case .active:
                activeOrdered.map { TrackedConnection(item: $0, endedAt: nil) }
            case .ended:
                closedHistory
            }
        let pFilter = protocolFilter
        let query = debouncedSearch
        let sOrder = sortOrder
        let desc = descending

        if query.isEmpty && sOrder == .original && pFilter == .all {
            let structuralMatch = Self.hasSameRowStructure(visibleRecords, base)
            visibleRecords = base
            if structuralMatch {
                durationTick &+= 1
            } else {
                listRevision &+= 1
            }
            return
        }

        Task.detached(priority: .userInitiated) {
            let computed = Self.filterAndSortRecords(
                base: base,
                protocolFilter: pFilter,
                rawQuery: query,
                sortOrder: sOrder,
                descending: desc,
                now: now)
            await MainActor.run {
                guard filterGeneration == gen else { return }
                let structuralMatch = Self.hasSameRowStructure(visibleRecords, computed)
                visibleRecords = computed
                if structuralMatch {
                    durationTick &+= 1
                } else {
                    listRevision &+= 1
                }
            }
        }
    }

    public var body: some View {
        let columns = WindowColumns.connections(language: state.language)
        let records = visibleRecords
        VStack(spacing: 0) {
            FeatureHeader(
                title: state.t("window.connections", fallback: en ? "Connections" : "连接"),
                language: state.language,
                spacing: 18
            ) {
                HStack(spacing: 14) {
                    Label(L10n.formatBytes(uploadTotal), systemImage: "arrow.up")
                        .help(en ? "Total Upload" : "总上传")
                    Label(L10n.formatBytes(downloadTotal), systemImage: "arrow.down")
                        .help(en ? "Total Download" : "总下载")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()

                Button {
                    confirmingBulk = true
                } label: {
                    Label(
                        statusFilter == .active
                            ? (en ? "Close All" : "全部关闭")
                            : (en ? "Clear History" : "清空历史"),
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
                .padding(3)
                .frame(height: 32)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))

                WindowSelectionMenu(
                    selection: $protocolFilter,
                    options: ConnectionProtocolFilter.allCases.map { ($0, $0.title(en: en)) },
                    title: en ? "All Protocols" : "全部协议",
                    width: 96,
                    language: state.language)

                WindowSearchField(
                    search: $search,
                    prompt: en ? "Search host, process, rule, or chain" : "搜索目标、进程、规则或链路",
                    clearLabel: en ? "Clear" : "清除")

                WindowSelectionMenu(
                    selection: $sortOrder,
                    options: ConnectionSortOrder.allCases.map { ($0, $0.title(en: en)) },
                    title: en ? "Default" : "默认排序",
                    width: 105,
                    language: state.language)

                WindowIconButton(
                    symbol: descending ? "arrow.down" : "arrow.up",
                    title: en ? "Toggle Sort Direction" : "切换排序方向",
                    size: 32,
                    restingFill: 0.045
                ) {
                    descending.toggle()
                }
                .disabled(sortOrder == .original)
            }

            WindowColumnsHeader(layout: columns, background: Color.primary.opacity(0.015))
            Divider().opacity(0.6)

            if records.isEmpty {
                WindowListEmpty(
                    title: statusFilter == .active
                        ? (state.coreState.isRunning
                            ? (en ? "No Active Connections" : "暂无活动连接")
                            : (en ? "Core Not Running" : "内核未运行"))
                        : (en ? "No Ended Connections" : "暂无已结束连接"),
                    detail: !search.isEmpty || protocolFilter != .all
                        ? (en ? "Try clearing the search or protocol filter." : "尝试清除搜索或协议筛选条件。")
                        : nil)
            } else {
                let isEN = en
                let isDark = colorScheme == .dark
                let nowSnap = referenceNow
                let cache = iconCache
                RecycledTableView(
                    items: records,
                    reloadToken: listRevision &+ (isEN ? 1_000_000 : 0) &+ (isDark ? 2_000_000 : 0),
                    fixedRowHeight: 48,
                    cellIdentifier: { _ in Self.rowCellID },
                    makeCell: { _ in ConnectionCellView() },
                    configureCell: { view, rec, _ in
                        (view as? ConnectionCellView)?.configure(
                            record: rec,
                            iconCache: cache,
                            now: nowSnap,
                            en: isEN,
                            onAction: { handleRowAction(rec) })
                    },
                    contextMenu: { rec, _ in
                        let menu = NSMenu()
                        menu.addItem(
                            ContextMenuBuilder.item(isEN ? "Inspect Details" : "查看详情") {
                                inspectedConnection = rec
                            })
                        let dest = rec.item.displayDestination
                        menu.addItem(
                            ContextMenuBuilder.item(isEN ? "Copy Target" : "复制目标") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(dest, forType: .string)
                            })
                        menu.addItem(
                            ContextMenuBuilder.item(
                                rec.endedAt == nil
                                    ? (isEN ? "Close Connection" : "关闭连接")
                                    : (isEN ? "Remove Record" : "移除记录")
                            ) {
                                handleRowAction(rec)
                            })
                        return menu
                    },
                    onRowClick: { rec, _ in
                        inspectedConnection = rec
                    },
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
                            ? (en ? "\(total) active connections" : "共 \(total) 个活动连接")
                            : (en ? "\(total) ended connections" : "共 \(total) 条历史连接"))
                } else {
                    Text(
                        en
                            ? "Showing \(records.count) of \(total) connections"
                            : "显示 \(records.count) / \(total) 条连接")
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .confirmationDialog(
            statusFilter == .active
                ? (hasActiveFilter
                    ? (en
                        ? "Close all \(activeOrdered.count) active connections (including filtered-out ones)?"
                        : "确认关闭全部 \(activeOrdered.count) 个活动连接（包括未筛选显示的连接）？")
                    : (en ? "Close all active connections?" : "确认关闭全部活动连接？"))
                : (en ? "Clear ended connection history?" : "确认清空已结束连接记录？"),
            isPresented: $confirmingBulk
        ) {
            Button(
                statusFilter == .active ? (en ? "Close All" : "全部关闭") : (en ? "Clear" : "清空"),
                role: .destructive
            ) {
                if statusFilter == .active {
                    Task {
                        if let session = await state.currentSession() {
                            do {
                                try await session.closeAllConnections()
                            } catch {
                                state.reportError(error)
                            }
                        }
                    }
                } else {
                    closedHistory.removeAll()
                    refreshVisibleRecords()
                }
            }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        }
        .sheet(item: $inspectedConnection) { record in
            ConnectionDetailSheet(
                record: liveRecord(for: record),
                iconCache: iconCache,
                language: state.language
            ) { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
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
        .task(id: state.coreState.sessionIdentity) {
            let runningSubID = state.coreState.runningInfo?.subscriptionID
            if let runningSubID, let prevSubID = lastSubscriptionID, prevSubID != runningSubID {
                closedHistory.removeAll()
                refreshVisibleRecords()
            }
            if let runningSubID {
                lastSubscriptionID = runningSubID
            }
            guard await state.currentSession() != nil else {
                uploadTotal = 0
                downloadTotal = 0
                activeOrdered = []
                activeByID = [:]
                if inspectedConnection?.endedAt == nil {
                    inspectedConnection?.endedAt = Date()
                }
                refreshVisibleRecords()
                return
            }
            var consecutiveErrors = 0
            while !Task.isCancelled {
                guard let session = await state.currentSession() else {
                    uploadTotal = 0
                    downloadTotal = 0
                    activeOrdered = []
                    activeByID = [:]
                    if inspectedConnection?.endedAt == nil {
                        inspectedConnection?.endedAt = Date()
                    }
                    refreshVisibleRecords()
                    return
                }
                do {
                    for try await snap in session.streamConnections() {
                        if Task.isCancelled { break }
                        consecutiveErrors = 0
                        let now = Date()
                        var nextActive: [String: ConnectionItem] = [:]
                        nextActive.reserveCapacity(snap.connections.count)
                        for conn in snap.connections {
                            nextActive[conn.id] = conn
                        }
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
                let backoffSeconds = min(15, 1 << min(max(0, consecutiveErrors - 1), 4))
                try? await Task.sleep(for: .seconds(backoffSeconds))
            }
        }
    }

    private func handleRowAction(_ rec: TrackedConnection) {
        if rec.endedAt != nil {
            closedHistory.removeAll { $0.id == rec.id }
            refreshVisibleRecords()
        } else {
            let connID = rec.item.id
            Task {
                if let session = await state.currentSession() {
                    do {
                        try await session.closeConnection(id: connID)
                    } catch {
                        state.reportError(error)
                    }
                }
            }
        }
    }

    private func statusPill(_ status: ConnectionStatusFilter, count: Int) -> some View {
        let selected = statusFilter == status
        let label = status == .active ? (en ? "Active" : "活动中") : (en ? "Ended" : "已结束")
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
                    color: .black.opacity(selected ? (colorScheme == .dark ? 0.18 : 0.06) : 0), radius: 1,
                    y: 1)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

// MARK: - Window-Scoped Process Icon Resolver & Thumbnail Cache

enum ConnectionProcessVisual {
    case appIcon(NSImage)
    case symbol(String)
}

/// Window-owned process icon resolver and downsampled thumbnail cache.
/// Held exclusively by `ConnectionsWindowView` (never a global singleton) so closing the window
/// immediately frees all cached `NSImage` bitmaps back to the system.
@MainActor
final class ConnectionProcessIconCache {
    static let maxCachedEntries = 128
    static let maxCachedBundles = 64

    private nonisolated static let knownCLITools: Set<String> = [
        "curl", "wget", "git", "git-remote-http", "git-remote-https", "ssh", "scp", "sftp", "rsync",
        "node", "bun", "deno", "python", "python3", "pip", "pip3", "uv", "ruby", "go", "cargo",
        "rustc", "swift", "swift-package", "xcodebuild", "xcrun", "npm", "pnpm", "yarn", "brew",
        "docker", "kubectl", "helm", "terraform", "gh", "zsh", "bash", "fish", "sh", "tmux",
        "nvim", "vim", "claude", "codex", "gemini", "aria2c", "ffmpeg", "ffprobe", "yt-dlp",
    ]

    private var visualByKey: [String: ConnectionProcessVisual] = [:]
    private var bundleIconByPath: [String: NSImage] = [:]
    private var symbolImageByKey: [String: NSImage] = [:]
    private var runningAppBundlesByName: [String: String] = [:]
    private var lastRunningAppsScanAt: ContinuousClock.Instant?

    var cachedEntryCount: Int {
        visualByKey.count + bundleIconByPath.count + symbolImageByKey.count + runningAppBundlesByName.count
    }

    init() {}

    func removeAll() {
        visualByKey.removeAll(keepingCapacity: false)
        bundleIconByPath.removeAll(keepingCapacity: false)
        symbolImageByKey.removeAll(keepingCapacity: false)
        runningAppBundlesByName.removeAll(keepingCapacity: false)
        lastRunningAppsScanAt = nil
    }

    func resolve(for item: ConnectionItem) -> ConnectionProcessVisual {
        resolve(process: item.process, processPath: item.processPath)
    }

    func resolve(process: String, processPath: String) -> ConnectionProcessVisual {
        if process.isEmpty && processPath.isEmpty {
            return .symbol("globe")
        }
        let key = !processPath.isEmpty ? "p:\(processPath)" : "n:\(process)"
        if let hit = visualByKey[key] {
            return hit
        }
        if visualByKey.count >= Self.maxCachedEntries {
            visualByKey.removeAll(keepingCapacity: true)
        }

        let candidateBundlePath =
            Self.enclosingAppBundlePath(for: processPath)
            ?? (processPath.isEmpty ? lookupRunningAppBundlePath(forProcessName: process) : nil)

        if let bundlePath = candidateBundlePath, let icon = loadBundleThumbnail(at: bundlePath) {
            let visual = ConnectionProcessVisual.appIcon(icon)
            visualByKey[key] = visual
            return visual
        }

        let visual = ConnectionProcessVisual.symbol(
            Self.fallbackSymbol(process: process, processPath: processPath))
        visualByKey[key] = visual
        return visual
    }

    func symbolImage(named name: String, pointSize: CGFloat = 12) -> NSImage? {
        let key = "\(name):\(Int(pointSize))"
        if let cached = symbolImageByKey[key] {
            return cached
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard
            let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        else {
            return nil
        }
        img.isTemplate = true
        symbolImageByKey[key] = img
        return img
    }

    func loadBundleThumbnail(at bundlePath: String) -> NSImage? {
        if let cached = bundleIconByPath[bundlePath] {
            return cached
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundlePath, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let raw = NSWorkspace.shared.icon(forFile: bundlePath)
        guard let thumb = Self.makeThumbnail(from: raw, pointSize: 32, scale: 2) else {
            return nil
        }
        if bundleIconByPath.count >= Self.maxCachedBundles {
            bundleIconByPath.removeAll(keepingCapacity: true)
        }
        bundleIconByPath[bundlePath] = thumb
        return thumb
    }

    private func lookupRunningAppBundlePath(forProcessName process: String) -> String? {
        let now = ContinuousClock.now
        if lastRunningAppsScanAt == nil || lastRunningAppsScanAt!.duration(to: now) >= .seconds(5) {
            lastRunningAppsScanAt = now
            runningAppBundlesByName.removeAll(keepingCapacity: true)
            for app in NSWorkspace.shared.runningApplications {
                guard let bundleURL = app.bundleURL,
                    let bundlePath = Self.enclosingAppBundlePath(for: bundleURL.path)
                else { continue }
                let stem = bundleURL.deletingPathExtension().lastPathComponent.lowercased()
                if !stem.isEmpty, runningAppBundlesByName[stem] == nil {
                    runningAppBundlesByName[stem] = bundlePath
                }
                if let execName = app.executableURL?.lastPathComponent.lowercased(), !execName.isEmpty,
                    runningAppBundlesByName[execName] == nil
                {
                    runningAppBundlesByName[execName] = bundlePath
                }
                if let locName = app.localizedName?.lowercased(), !locName.isEmpty,
                    runningAppBundlesByName[locName] == nil
                {
                    runningAppBundlesByName[locName] = bundlePath
                }
            }
        }
        let lowered = process.lowercased()
        if let direct = runningAppBundlesByName[lowered] {
            return direct
        }
        if let helperRange = lowered.range(of: " helper") {
            let base = String(lowered[..<helperRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !base.isEmpty, let match = runningAppBundlesByName[base] {
                return match
            }
        }
        return nil
    }

    /// Extracts the outermost `.app` bundle path from an executable path so nested Helper `.app`s
    /// (e.g. `.../Google Chrome.app/Contents/Frameworks/.../Google Chrome Helper.app/...`) resolve
    /// to the host application's icon.
    nonisolated static func enclosingAppBundlePath(for processPath: String) -> String? {
        guard processPath.hasPrefix("/"), !processPath.utf8.contains(0) else { return nil }
        var searchStart = processPath.index(after: processPath.startIndex)
        while searchStart < processPath.endIndex {
            let segEnd = processPath[searchStart...].firstIndex(of: "/") ?? processPath.endIndex
            let segment = processPath[searchStart..<segEnd]
            if segment.count > 4,
                segment.range(of: ".app", options: [.caseInsensitive, .anchored, .backwards]) != nil
            {
                return String(processPath[..<segEnd])
            }
            guard segEnd < processPath.endIndex else { break }
            searchStart = processPath.index(after: segEnd)
        }
        return nil
    }

    nonisolated static func fallbackSymbol(process: String, processPath: String) -> String {
        let fallbackName = processPath.split(separator: "/").last.map(String.init) ?? ""
        let name = (!process.isEmpty ? process : fallbackName).lowercased()
        let path = processPath.lowercased()
        if name.isEmpty && path.isEmpty {
            return "globe"
        }
        if name == "cloudd" || name == "bird" || name.contains("icloud") {
            return "icloud"
        }
        if name == "mdnsresponder" || name == "mdnsresponderhelper" || name == "configd"
            || name == "nehelper" || name == "nesessionmanager" || name == "symptomsd"
            || name == "networkserviceproxy"
        {
            return "network"
        }
        if name == "trustd" || name == "ocspd" || name == "securityd" || name == "transparencyd" {
            return "checkmark.shield"
        }
        if name == "apsd" {
            return "bell"
        }
        if name.contains("webkit.networking") || name.contains("webkit.webcontent") || name.contains("safari")
        {
            return "globe"
        }
        if knownCLITools.contains(name)
            || path.hasPrefix("/usr/bin/")
            || path.hasPrefix("/bin/")
            || path.hasPrefix("/opt/homebrew/")
            || path.hasPrefix("/usr/local/")
            || path.contains("/.cargo/")
            || path.contains("/.nvm/")
            || path.contains("/.pyenv/")
            || path.contains("/cellar/")
        {
            return "terminal"
        }
        if path.hasPrefix("/system/")
            || path.hasPrefix("/usr/libexec/")
            || path.hasPrefix("/usr/sbin/")
            || path.hasPrefix("/library/apple/")
            || name.hasPrefix("com.apple.")
        {
            return "gearshape"
        }
        return "app.dashed"
    }

    static func makeThumbnail(from source: NSImage, pointSize: CGFloat = 32, scale: CGFloat = 2) -> NSImage? {
        let pixelSize = max(16, Int((pointSize * scale).rounded()))
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelSize,
                pixelsHigh: pixelSize,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0),
            let ctx = NSGraphicsContext(bitmapImageRep: rep)
        else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        let canvas = NSRect(x: 0, y: 0, width: CGFloat(pixelSize), height: CGFloat(pixelSize))
        NSColor.clear.set()
        canvas.fill(using: .copy)
        source.draw(
            in: canvas,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )
        NSGraphicsContext.restoreGraphicsState()
        rep.size = NSSize(width: pointSize, height: pointSize)
        let thumbnail = NSImage(size: NSSize(width: pointSize, height: pointSize))
        thumbnail.addRepresentation(rep)
        return thumbnail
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
        setup()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        iconBadgeView.boxType = .custom
        iconBadgeView.borderWidth = 0
        iconBadgeView.cornerRadius = 6
        iconBadgeView.isHidden = true

        iconImageView.imageAlignment = .alignCenter
        iconImageView.isEditable = false

        targetLabel.font = .systemFont(ofSize: 12, weight: .medium)
        targetLabel.textColor = .labelColor
        targetLabel.lineBreakMode = .byTruncatingMiddle

        subtitleLabel.font = .systemFont(ofSize: 10, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        chainLabel.font = .systemFont(ofSize: 11, weight: .regular)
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
        ] {
            addSubview(v)
        }
    }

    private func updateAppearanceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        divider.fillColor = NSColor.labelColor.withAlphaComponent(0.06)
        iconBadgeView.fillColor =
            isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.05)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    @objc private func handleActionClick() {
        onAction?()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onAction = nil
        iconImageView.image = nil
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let inset = WindowListLayout.tableInset
        let gap: CGFloat = 16

        let btnW: CGFloat = 26
        let durW: CGFloat = 64
        let dlW: CGFloat = 96
        let ulW: CGFloat = 96
        let routeW: CGFloat = 130

        var rightX = bounds.width - inset - btnW
        actionButton.frame = NSRect(x: rightX, y: floor((h - 24) * 0.5), width: 24, height: 24)
        rightX -= gap + durW
        durationLabel.frame = NSRect(x: rightX, y: floor((h - 16) * 0.5), width: durW, height: 16)
        rightX -= gap + dlW
        downloadLabel.frame = NSRect(x: rightX, y: floor((h - 16) * 0.5), width: dlW, height: 16)
        rightX -= gap + ulW
        uploadLabel.frame = NSRect(x: rightX, y: floor((h - 16) * 0.5), width: ulW, height: 16)
        rightX -= gap + routeW
        chainLabel.frame = NSRect(x: rightX, y: floor((h - 16) * 0.5), width: routeW, height: 16)

        let iconSlot: CGFloat = 30
        let badgeSize: CGFloat = 24
        let iconGap: CGFloat = 10
        let badgeFrame = NSRect(
            x: inset + floor((iconSlot - badgeSize) * 0.5),
            y: floor((h - badgeSize) * 0.5),
            width: badgeSize,
            height: badgeSize)
        iconBadgeView.frame = badgeFrame
        if isShowingSymbolFallback {
            iconImageView.frame = badgeFrame
        } else {
            iconImageView.frame = NSRect(
                x: inset, y: floor((h - iconSlot) * 0.5), width: iconSlot, height: iconSlot)
        }

        let textX = inset + iconSlot + iconGap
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
        record: TrackedConnection,
        iconCache: ConnectionProcessIconCache,
        now: Date,
        en: Bool,
        onAction: @escaping () -> Void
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
        let procName = conn.displayProcess
        if !procName.isEmpty { subParts.append(procName) }
        if !conn.rule.isEmpty {
            subParts.append(conn.rulePayload.isEmpty ? conn.rule : "\(conn.rule)(\(conn.rulePayload))")
        }
        subtitleLabel.stringValue = subParts.joined(separator: "  ")
        chainLabel.stringValue = record.chainText
        updateLiveMetrics(record: record, now: now)

        let symbol = record.endedAt != nil ? "trash" : "xmark"
        actionButton.image = NSImage(
            systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        actionButton.toolTip = record.endedAt != nil ? (en ? "Remove" : "移除") : (en ? "Close" : "关闭")
    }

    func updateLiveMetrics(record: TrackedConnection, now: Date) {
        uploadLabel.stringValue = L10n.formatBytes(record.item.uploadBytes)
        downloadLabel.stringValue = L10n.formatBytes(record.item.downloadBytes)
        let secs = max(0, Int((record.endedAt ?? now).timeIntervalSince(record.item.startTime)))
        durationLabel.stringValue = Self.formatDuration(secs)
    }
}

// MARK: - Connection Detail Sheet

@MainActor
private struct ConnectionProcessIconBadge: View {
    let item: ConnectionItem
    let iconCache: ConnectionProcessIconCache
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch iconCache.resolve(for: item) {
            case .appIcon(let image):
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 32, height: 32)
            case .symbol(let symbolName):
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                    .frame(width: 26, height: 26)
                    .overlay {
                        Image(systemName: symbolName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 32, height: 32)
            }
        }
        .accessibilityHidden(true)
    }
}

@MainActor
private struct ConnectionDetailSheet: View {
    let record: TrackedConnection
    let iconCache: ConnectionProcessIconCache
    let language: AppLanguage
    let onCopy: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copyFeedback = TransientKeyedFeedback<String>()

    private var en: Bool { language == .english }

    private func triggerCopy(_ text: String, field: String) {
        onCopy(text)
        copyFeedback.trigger(field)
    }

    var body: some View {
        let conn = record.item
        let procName = conn.displayProcess
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ConnectionProcessIconBadge(item: conn, iconCache: iconCache)
                VStack(alignment: .leading, spacing: 4) {
                    Text(en ? "Connection Details" : "连接详情")
                        .font(.system(size: 15, weight: .semibold))
                    Text(conn.displayDestination)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(en ? "Done" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Divider().opacity(0.5)

            Form {
                Section(en ? "Overview" : "概览") {
                    detailField(en ? "ID" : "连接 ID", conn.id)
                    detailField(
                        en ? "State" : "状态",
                        record.endedAt == nil ? (en ? "Active" : "活动中") : (en ? "Ended" : "已结束"))
                    detailField(en ? "Started" : "开始时间", conn.startTime.formatted())
                    if let ended = record.endedAt {
                        detailField(en ? "Ended" : "结束时间", ended.formatted())
                    }
                    detailField(
                        en ? "Protocol" : "协议",
                        [conn.type, conn.network.uppercased()].filter { !$0.isEmpty }.joined(separator: " · ")
                    )
                    detailField(en ? "Upload" : "上传", L10n.formatBytes(conn.uploadBytes))
                    detailField(en ? "Download" : "下载", L10n.formatBytes(conn.downloadBytes))
                }

                Section(en ? "Routing" : "路由") {
                    detailField(
                        en ? "Rule" : "规则",
                        conn.rule,
                        ruleSnippet: conn.rulePayload.isEmpty ? nil : "\(conn.rule),\(conn.rulePayload),PROXY"
                    )
                    if !conn.rulePayload.isEmpty {
                        detailField(en ? "Payload" : "匹配值", conn.rulePayload)
                    }
                    detailField(en ? "Chain" : "链路", record.chainText)
                }

                Section(en ? "Endpoints" : "端点") {
                    detailField(
                        en ? "Host" : "主机",
                        conn.host,
                        ruleSnippet: conn.host.isEmpty ? nil : "DOMAIN,\(conn.host),PROXY")
                    let ipRule: String? = {
                        guard !conn.destinationIP.isEmpty else { return nil }
                        if conn.destinationIP.contains(":") {
                            return "IP-CIDR6,\(conn.destinationIP)/128,PROXY"
                        }
                        return "IP-CIDR,\(conn.destinationIP)/32,PROXY"
                    }()
                    detailField(
                        en ? "Dest IP" : "目标 IP",
                        conn.destinationIP,
                        ruleSnippet: ipRule)
                    detailField(en ? "Dest Port" : "目标端口", conn.destinationPort)
                    detailField(en ? "Source IP" : "来源 IP", conn.sourceIP)
                    detailField(en ? "Source Port" : "来源端口", conn.sourcePort)
                }

                Section(en ? "Process" : "进程") {
                    detailField(
                        en ? "Process" : "进程名",
                        procName,
                        ruleSnippet: procName.isEmpty ? nil : "PROCESS-NAME,\(procName),PROXY")
                    detailField(
                        en ? "Path" : "进程路径",
                        conn.processPath,
                        ruleSnippet: conn.processPath.isEmpty ? nil : "PROCESS-PATH,\(conn.processPath),PROXY"
                    )
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .frame(
            width: NativeSheetGeometry.connectionDetail.width,
            height: NativeSheetGeometry.connectionDetail.height
        )
        .background(Color(nsColor: .textBackgroundColor))
        .onDisappear {
            copyFeedback.cancelAll()
        }
    }

    private func detailField(_ title: String, _ value: String, ruleSnippet: String? = nil) -> some View {
        let isCopied = copyFeedback.isActive(title)
        return HStack(alignment: .top, spacing: 14) {
            Text(title).frame(width: 82, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            AnchoredMenu {
                var items: [NativeMenuEntry] = [
                    .action(en ? "Copy Value" : "复制内容", enabled: !value.isEmpty) {
                        triggerCopy(value, field: title)
                    }
                ]
                if let ruleSnippet {
                    items.append(
                        .action(en ? "Copy as Rule" : "复制为规则") { triggerCopy(ruleSnippet, field: title) })
                }
                return items
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(WindowActionStyle(confirmed: isCopied, minWidth: 26, height: 22, inset: 0))
            .disabled(value.isEmpty)
        }
        .font(.system(size: 12))
    }
}
