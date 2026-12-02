import AppKit
import SwiftUI

// MARK: - Logs Window with AppKit NSTableView Row Recycling & Scrollbar/PageUp Follow Pause (`[3.1]`, `[2.15c]`)

struct LogsWindowView: View {
    private static let rowCellID = NSUserInterfaceItemIdentifier("LogRowCell")

    let state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.featureWindowActions) private var windowActions
    @State private var search = ""
    @State private var debouncedSearch = ""
    @State private var excludedSources: Set<String> = []
    @State private var selectedLevels: Set<LogLevel> = Set(LogLevel.allCases)
    @State private var followsLatest = true
    @State private var frozenLogs: [LogEntry]?
    @State private var hasCompletedInitialFilter = false
    @State private var confirmingClear = false
    @State private var availableSources: [String] = ["core", "app", "helper"]
    @State private var filteredLogs: [LogEntry] = []
    @State private var lastFilterCriteriaSignature: String = ""
    @State private var lastProcessedTailID: UInt64?

    init(state: AppState) { self.state = state }

    private var en: Bool { state.language == .english }

    private nonisolated static let allKnownSources = ["core", "app", "helper"]

    private var selectedSourcesBinding: Binding<Set<String>> {
        Binding(
            get: { Set(availableSources).subtracting(excludedSources) },
            set: { newSelected in excludedSources = Set(availableSources).subtracting(newSelected) }
        )
    }

    private nonisolated static func matchesFilter(
        entry: LogEntry,
        excludedSources: Set<String>,
        selectedLevels: Set<LogLevel>,
        normalizedQuery q: String
    ) -> Bool {
        guard !excludedSources.contains(entry.source) else { return false }
        guard selectedLevels.contains(entry.level) else { return false }
        if !q.isEmpty {
            guard
                entry.message.localizedStandardContains(q)
                    || entry.source.localizedStandardContains(q)
                    || entry.level.rawValue.localizedStandardContains(q)
            else { return false }
        }
        return true
    }

    private nonisolated static func filterLogsFull(
        entries: [LogEntry],
        excludedSources: Set<String>,
        selectedLevels: Set<LogLevel>,
        rawQuery: String
    ) -> ([LogEntry], [String]) {
        var sourceSet = Set(allKnownSources)
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var matched: [LogEntry] = []
        matched.reserveCapacity(min(entries.count, 256))
        for entry in entries {
            sourceSet.insert(entry.source)
            if matchesFilter(
                entry: entry, excludedSources: excludedSources, selectedLevels: selectedLevels,
                normalizedQuery: q)
            {
                matched.append(entry)
            }
        }
        let nextSources = allKnownSources + sourceSet.subtracting(allKnownSources).sorted()
        return (matched, nextSources)
    }

    private var hasFilters: Bool {
        !debouncedSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !excludedSources.isEmpty
            || selectedLevels.count < LogLevel.allCases.count
    }

    var body: some View {
        let columns = WindowColumns.logs(language: state.language)
        let isWindowVisible = windowActions?.isWindowVisible ?? true
        let baseEntries = isWindowVisible ? (frozenLogs ?? state.telemetry.logs) : (frozenLogs ?? [])
        let visible = hasFilters ? filteredLogs : baseEntries
        VStack(spacing: 0) {
            FeatureHeader(
                title: state.t("window.logs", fallback: en ? "Logs" : "日志"),
                language: state.language
            ) {
                Button {
                    let next = !followsLatest
                    followsLatest = next
                    frozenLogs = next ? nil : state.telemetry.logs
                } label: {
                    Label(
                        en ? "Follow" : "自动滚动",
                        systemImage: "arrow.down.to.line")
                }
                .buttonStyle(WindowActionStyle(active: followsLatest))

                CopyIconButton(
                    title: hasFilters
                        ? (en ? "Copy Filtered Logs" : "复制筛选日志")
                        : (en ? "Copy All Logs" : "复制全部日志"),
                    copiedTitle: en ? "Copied" : "已复制"
                ) {
                    let text = visible.map {
                        "[\($0.timeText)] [\($0.source)] [\($0.level.rawValue.uppercased())] \($0.message)"
                    }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(visible.isEmpty)

                WindowIconButton(
                    symbol: "trash",
                    title: en ? "Clear Logs" : "清空日志"
                ) {
                    confirmingClear = true
                }
                .disabled(baseEntries.isEmpty)
            }

            WindowFilterBar {
                WindowSearchField(
                    search: $search,
                    prompt: en ? "Search log messages" : "搜索日志内容",
                    clearLabel: en ? "Clear" : "清除")

                multiSelectMenu(
                    selection: selectedSourcesBinding,
                    values: availableSources,
                    allTitle: en ? "All Sources" : "全部来源",
                    noneTitle: en ? "No Sources" : "未选来源",
                    width: 111,
                    label: sourceLabel)

                multiSelectMenu(
                    selection: $selectedLevels,
                    values: LogLevel.allCases,
                    allTitle: en ? "All Levels" : "全部级别",
                    noneTitle: en ? "No Levels" : "未选级别",
                    width: 115,
                    label: { $0.rawValue.uppercased() })
            }

            WindowColumnsHeader(layout: columns)
            Divider().opacity(0.6)

            let isDark = colorScheme == .dark
            let isEN = en
            let tailID = visible.last?.id ?? 0
            let headID = visible.first?.id ?? 0
            let reloadKey: Int = {
                var hasher = Hasher()
                hasher.combine(visible.count)
                hasher.combine(headID)
                hasher.combine(tailID)
                hasher.combine(lastFilterCriteriaSignature)
                hasher.combine(isDark)
                hasher.combine(isEN)
                if visible.count > 2 {
                    hasher.combine(visible[visible.count / 2].id)
                }
                return hasher.finalize()
            }()

            ZStack {
                RecycledTableView(
                    items: visible,
                    reloadToken: reloadKey,
                    fixedRowHeight: nil,
                    measureHeight: { entry, totalWidth in
                        LogCellView.measureHeight(
                            entryID: entry.id, message: entry.message, totalWidth: totalWidth)
                    },
                    cellIdentifier: { _ in Self.rowCellID },
                    makeCell: { _ in LogCellView() },
                    configureCell: { view, entry, _ in
                        (view as? LogCellView)?.configure(entry: entry, en: isEN, isDark: isDark)
                    },
                    contextMenu: { entry, _ in
                        let menu = NSMenu()
                        let msg = entry.message
                        menu.addItem(
                            ContextMenuBuilder.item(isEN ? "Copy Message" : "复制消息") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(msg, forType: .string)
                            })
                        let fullLine =
                            "[\(entry.timeText)] [\(entry.source)] [\(entry.level.rawValue.uppercased())] \(entry.message)"
                        menu.addItem(
                            ContextMenuBuilder.item(isEN ? "Copy Full Line" : "复制整行") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(fullLine, forType: .string)
                            })
                        return menu
                    },
                    followsBottom: followsLatest,
                    scrollToBottomToken: tailID,
                    onUserScrolledAwayFromBottom: {
                        if followsLatest {
                            followsLatest = false
                            frozenLogs = state.telemetry.logs
                        }
                    }
                )
                .opacity(visible.isEmpty ? 0 : 1)
                .allowsHitTesting(!visible.isEmpty)

                if visible.isEmpty {
                    if hasFilters && !baseEntries.isEmpty && !hasCompletedInitialFilter {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        WindowListEmpty(
                            title: baseEntries.isEmpty
                                ? (en ? "No Logs Yet" : "暂无日志")
                                : (en ? "No Matching Logs" : "没有匹配的日志"),
                            detail: hasFilters
                                ? (en
                                    ? "Try adjusting your search or filter selections."
                                    : "尝试调整搜索或来源/级别筛选。")
                                : nil)
                    }
                }
            }

            Divider().opacity(0.6)
            WindowListFooter {
                if hasFilters {
                    Text(
                        en
                            ? "Showing \(visible.count) of \(baseEntries.count) logs"
                            : "显示 \(visible.count) / \(baseEntries.count) 条日志")
                } else {
                    Text(en ? "\(baseEntries.count) logs" : "共 \(baseEntries.count) 条日志")
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            state.isLogsWindowOpen = true
            state.isLogsWindowVisible = true
            MemoryReclamation.shared.register(id: "LogCellHeightCache") { trigger in
                switch trigger {
                case .coreStopped, .shutdown:
                    LogCellView.purgeHeightCache()
                case .windowClosed(let allWindowsClosed):
                    if allWindowsClosed {
                        LogCellView.purgeHeightCache()
                    }
                case .popoverClosed:
                    break
                }
            }
        }
        .onDisappear {
            if windowActions == nil {
                state.isLogsWindowOpen = false
            }
            frozenLogs = nil
            filteredLogs = []
            LogCellView.purgeHeightCache()
        }
        .task(id: search) {
            if !search.isEmpty {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            debouncedSearch = search
        }
        .task(
            id:
                "\(baseEntries.count)|\(baseEntries.last?.id ?? 0)|\(excludedSources.sorted().joined(separator: ","))|\(selectedLevels.map(\.rawValue).sorted().joined(separator: ","))|\(debouncedSearch)|\(followsLatest)"
        ) {
            let entries = baseEntries
            let excluded = excludedSources
            let levels = selectedLevels
            let query = debouncedSearch
            let criteriaSig =
                "\(excluded.sorted().joined(separator: ","))|\(levels.map(\.rawValue).sorted().joined(separator: ","))|\(query)|\(followsLatest)"
            let needFiltered =
                !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !excluded.isEmpty
                || levels.count < LogLevel.allCases.count

            if !needFiltered {
                if let latestSource = entries.last?.source, !availableSources.contains(latestSource) {
                    availableSources = availableSources + [latestSource]
                }
                if !filteredLogs.isEmpty { filteredLogs = [] }
                lastFilterCriteriaSignature = criteriaSig
                lastProcessedTailID = entries.last?.id
                hasCompletedInitialFilter = true
                return
            }

            if criteriaSig == lastFilterCriteriaSignature,
                let prevTail = lastProcessedTailID,
                let currentTail = entries.last?.id,
                currentTail >= prevTail,
                hasCompletedInitialFilter
            {
                if currentTail == prevTail { return }
                let firstValidID = entries.first?.id ?? 0
                let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let deltaEntries = entries.filter { $0.id > prevTail }
                var newSources = availableSources
                for entry in deltaEntries where !newSources.contains(entry.source) {
                    newSources.append(entry.source)
                }
                let deltaMatches = deltaEntries.filter {
                    Self.matchesFilter(
                        entry: $0,
                        excludedSources: excluded,
                        selectedLevels: levels,
                        normalizedQuery: normalizedQuery)
                }
                var updated = filteredLogs.filter { $0.id >= firstValidID }
                updated.append(contentsOf: deltaMatches)
                if newSources != availableSources { availableSources = newSources }
                filteredLogs = updated
                lastProcessedTailID = currentTail
                return
            }

            let (matched, nextSources) = await Task.detached(priority: .userInitiated) {
                Self.filterLogsFull(
                    entries: entries,
                    excludedSources: excluded,
                    selectedLevels: levels,
                    rawQuery: query)
            }.value
            if !Task.isCancelled {
                if nextSources != availableSources { availableSources = nextSources }
                filteredLogs = matched
                lastFilterCriteriaSignature = criteriaSig
                lastProcessedTailID = entries.last?.id
                hasCompletedInitialFilter = true
            }
        }
        .confirmationDialog(
            en ? "Clear displayed logs?" : "确认清空当前显示的日志？",
            isPresented: $confirmingClear
        ) {
            Button(en ? "Clear" : "清空", role: .destructive) {
                followsLatest = true
                frozenLogs = nil
                filteredLogs = []
                lastProcessedTailID = nil
                state.telemetry.clearDisplayedLogs()
            }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        }
    }

    private func multiSelectMenu<Value: Hashable>(
        selection: Binding<Set<Value>>,
        values: [Value],
        allTitle: String,
        noneTitle: String,
        width: CGFloat,
        label: @escaping (Value) -> String
    ) -> some View {
        let selected = selection.wrappedValue
        let title: String =
            if selected.count >= values.count { allTitle } else if selected.isEmpty {
                noneTitle
            } else if selected.count > 2 { en ? "\(selected.count) selected" : "已选 \(selected.count) 项" } else
            { values.filter { selected.contains($0) }.map(label).joined(separator: ", ") }

        return AnchoredMenu {
            [
                .action(allTitle, selected: selection.wrappedValue.count >= values.count) {
                    selection.wrappedValue = Set(values)
                },
                .separator,
            ]
                + values.map { val in
                    .action(label(val), selected: selection.wrappedValue.contains(val)) {
                        if selection.wrappedValue.contains(val) {
                            selection.wrappedValue.remove(val)
                        } else {
                            selection.wrappedValue.insert(val)
                        }
                    }
                }
        } label: {
            WindowFilterLabel(title: title, width: width, language: state.language)
        }
        .buttonStyle(WindowActionStyle.filter)
    }

    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "core": en ? "Core" : "内核"
        case "app": en ? "App" : "应用"
        case "helper": en ? "Helper" : "助手"
        default: source
        }
    }
}

// MARK: - Reusable AppKit Cell for Logs Table

@MainActor
private final class LogCellView: NSTableCellView {
    private static let messageFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let fixedPrefixWidth: CGFloat =
        WindowListLayout.tableInset * 2 + 88 + 58 + 48 + 14 * 3
    private static var heightCache: [UInt64: CGFloat] = [:]
    private static var previousHeightCache: [UInt64: CGFloat] = [:]

    private let timeLabel = NSTextField(labelWithString: "")
    private let sourceLabel = NSTextField(labelWithString: "")
    private let levelLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let divider = NSBox()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { fatalError() }

    static func purgeHeightCache() {
        heightCache.removeAll(keepingCapacity: false)
        previousHeightCache.removeAll(keepingCapacity: false)
    }

    static func measureHeight(entryID: UInt64, message: String, totalWidth: CGFloat) -> CGFloat {
        let msgW = max(60, floor(totalWidth - fixedPrefixWidth))
        // `NSTextField(wrappingLabelWithString:)` uses `lineFragmentPadding = 2` on both sides (`4pt` total).
        let textWidth = max(52, msgW - 4)
        let widthKey = UInt64(Int(textWidth))
        let cacheKey = (entryID &* 0x9E37_79B9_7F4A_7C15) ^ widthKey
        if let cached = heightCache[cacheKey] {
            return cached
        }
        if let cached = previousHeightCache[cacheKey] {
            if heightCache.count >= 2048 {
                previousHeightCache = heightCache
                heightCache.removeAll(keepingCapacity: true)
            }
            heightCache[cacheKey] = cached
            return cached
        }
        let rect = (message as NSString).boundingRect(
            with: NSSize(width: textWidth, height: 2000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: messageFont])
        let height = max(26, ceil(rect.height) + 10)
        if heightCache.count >= 2048 {
            previousHeightCache = heightCache
            heightCache.removeAll(keepingCapacity: true)
        }
        heightCache[cacheKey] = height
        return height
    }

    private func setup() {
        timeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = .tertiaryLabelColor
        timeLabel.lineBreakMode = .byClipping

        sourceLabel.font = .systemFont(ofSize: 11, weight: .regular)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.lineBreakMode = .byTruncatingTail

        levelLabel.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        levelLabel.lineBreakMode = .byClipping

        messageLabel.font = Self.messageFont
        messageLabel.textColor = .labelColor
        messageLabel.isSelectable = false

        divider.boxType = .custom
        divider.borderWidth = 0
        divider.fillColor = NSColor.labelColor.withAlphaComponent(0.06)

        for v in [timeLabel, sourceLabel, levelLabel, messageLabel, divider] {
            addSubview(v)
        }
    }

    override func layout() {
        super.layout()
        let inset = WindowListLayout.tableInset
        let gap: CGFloat = 14
        let topPad: CGFloat = 5

        var x = inset
        timeLabel.frame = NSRect(x: x, y: topPad, width: 88, height: 16)
        x += 88 + gap
        sourceLabel.frame = NSRect(x: x, y: topPad, width: 58, height: 16)
        x += 58 + gap
        levelLabel.frame = NSRect(x: x, y: topPad + 1, width: 48, height: 15)
        x += 48 + gap
        let msgW = max(60, bounds.width - inset - x)
        messageLabel.preferredMaxLayoutWidth = msgW
        messageLabel.frame = NSRect(x: x, y: topPad, width: msgW, height: max(16, bounds.height - 10))
        divider.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
    }

    func configure(entry: LogEntry, en: Bool, isDark: Bool) {
        timeLabel.stringValue = entry.timeText
        switch entry.source {
        case "core": sourceLabel.stringValue = en ? "Core" : "内核"
        case "app": sourceLabel.stringValue = en ? "App" : "应用"
        case "helper": sourceLabel.stringValue = en ? "Helper" : "助手"
        default: sourceLabel.stringValue = entry.source
        }
        levelLabel.stringValue = entry.level.rawValue.uppercased()
        switch entry.level {
        case .error: levelLabel.textColor = .systemRed
        case .warning: levelLabel.textColor = .systemOrange
        case .info:
            levelLabel.textColor =
                isDark
                ? NSColor(red: 0.44, green: 0.73, blue: 1.0, alpha: 1)
                : NSColor(red: 0.06, green: 0.44, blue: 0.86, alpha: 1)
        case .debug: levelLabel.textColor = .secondaryLabelColor
        case .silent: levelLabel.textColor = .systemGray
        }
        messageLabel.stringValue = entry.message
        needsLayout = true
    }
}
