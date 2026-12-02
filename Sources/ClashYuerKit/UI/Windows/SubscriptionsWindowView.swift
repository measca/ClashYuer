import AppKit
import SwiftUI

// MARK: - Subscription Creation Mode

enum SourceCreateMode: String, Identifiable {
    case remote, yaml
    var id: String { rawValue }
}

// MARK: - Calm Layered Palette & Formatting Helpers

private enum SubscriptionsSurface {
    static func canvas(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: .textBackgroundColor)
            : Color(red: 0.961, green: 0.965, blue: 0.974)
    }

    static func emerald(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.22, green: 0.84, blue: 0.58)
            : Color(red: 0.08, green: 0.62, blue: 0.31)
    }

    static func cleanBytes(_ bytes: Int64) -> String {
        let raw = L10n.formatBytes(bytes)
        guard let spaceIdx = raw.firstIndex(of: " ") else { return raw }
        var num = String(raw[..<spaceIdx])
        let unit = String(raw[spaceIdx...])
        if num.contains(".") {
            while num.last == "0" { num.removeLast() }
            if num.last == "." { num.removeLast() }
        }
        return num + unit
    }

    static func formattedTimestamp(_ date: Date, language: AppLanguage, verb: (zh: String, en: String))
        -> String
    {
        let cal = Calendar.current
        let hm = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        if cal.isDateInToday(date) {
            return L10n.tr(language, "今天 \(hm) \(verb.zh)", "\(verb.en) today \(hm)")
        }
        if cal.isDateInYesterday(date) {
            return L10n.tr(language, "昨天 \(hm) \(verb.zh)", "\(verb.en) yesterday \(hm)")
        }
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let ymd = String(
            format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
        return L10n.tr(language, "\(ymd) \(hm) \(verb.zh)", "\(verb.en) \(ymd) \(hm)")
    }

    static func formattedExpiry(
        _ expireAt: Date?, language: AppLanguage, now: Date = Date()
    ) -> (text: String, color: Color, emphasized: Bool) {
        guard let expireAt else {
            return (L10n.tr(language, "长期有效", "No Expiry"), .secondary.opacity(0.75), false)
        }
        let seconds = expireAt.timeIntervalSince(now)
        if seconds <= 0 {
            return (L10n.tr(language, "已过期", "Expired"), .red, true)
        }
        let days = Int(ceil(seconds / 86_400))
        if days <= 7 {
            return (L10n.tr(language, "剩 \(days) 天", "\(days)d left"), .orange, true)
        }
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: expireAt)
        let ymd = String(
            format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
        return (L10n.tr(language, "\(ymd) 到期", "Exp \(ymd)"), .secondary.opacity(0.82), false)
    }
}

// MARK: - Standalone Subscriptions Window

@MainActor
struct SubscriptionsWindowView: View {
    let state: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var refreshedSubs = TransientKeyedFeedback<UUID>()
    @State private var refreshedAllFeedback = TransientFeedback()
    @State private var createMode: SourceCreateMode?
    @State private var editingSub: Subscription?
    @State private var previewingSub: Subscription?
    @State private var pendingDeleteSub: Subscription?
    @State private var presentedError: String?

    var body: some View {
        let refreshedAll = refreshedAllFeedback.isActive
        let hasRemote = state.subscriptions.contains { $0.kind == .remote }
        let isRefreshingAny = !state.refreshingSubscriptionIDs.isEmpty
        let canvasColor = SubscriptionsSurface.canvas(for: colorScheme)

        ZStack(alignment: .top) {
            Group {
                if state.subscriptions.isEmpty {
                    emptyStateView
                        .safeAreaInset(edge: .top, spacing: 0) {
                            Color.clear.frame(height: WindowTitleMetrics.height)
                        }
                } else {
                    cardStreamScrollView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FeatureHeader(
                title: state.t("window.subscriptions", fallback: state.tr("订阅管理", "Subscriptions")),
                language: state.language,
                spacing: 8,
                showsPinButton: false
            ) {
                if !state.subscriptions.isEmpty {
                    Button {
                        Task {
                            let beforeStamps = Dictionary(
                                uniqueKeysWithValues: state.subscriptions.map { ($0.id, $0.updatedAt) })
                            if let err = await state.refreshAllSubscriptions(
                                notifyError: true, showErrorToast: false, showSuccessToast: false),
                                !err.isEmpty
                            {
                                presentLocalError(err)
                            } else if state.subscriptions.contains(where: {
                                beforeStamps[$0.id] != $0.updatedAt
                            }) {
                                refreshedAllFeedback.trigger()
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isRefreshingAny {
                                ProgressView().controlSize(.mini).scaleEffect(0.82)
                            } else {
                                Image(systemName: refreshedAll ? "checkmark" : "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            Text(
                                isRefreshingAny
                                    ? state.tr("刷新中…", "Refreshing…")
                                    : (refreshedAll
                                        ? state.tr("已刷新", "Refreshed")
                                        : state.tr("全部刷新", "Refresh All")))
                        }
                    }
                    .buttonStyle(SubscriptionsToolbarButtonStyle(prominent: false, confirmed: refreshedAll))
                    .disabled(isRefreshingAny || !hasRemote)
                    .help(state.tr("刷新所有远程订阅", "Refresh all remote subscriptions"))
                }

                AnchoredMenu {
                    [
                        .action(state.tr("远程导入", "Remote Import"), symbol: "link") { createMode = .remote },
                        .action(state.tr("创建 YAML", "Create YAML"), symbol: "doc.badge.plus") {
                            createMode = .yaml
                        },
                    ]
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "plus").font(.system(size: 10.5, weight: .bold))
                        Text(state.tr("添加", "Add"))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .opacity(0.82)
                    }
                }
                .buttonStyle(SubscriptionsToolbarButtonStyle(prominent: true))
                .fixedSize()
                .help(state.tr("远程导入或创建 YAML", "Remote import or create YAML"))
            }
            .background(alignment: .top) {
                SubscriptionsHeaderBackdrop(canvasColor: canvasColor)
                    .frame(height: WindowTitleMetrics.height + 14)
                    .allowsHitTesting(false)
            }
        }
        .background(canvasColor)
        .onDisappear {
            refreshedAllFeedback.cancel()
            refreshedSubs.cancelAll()
        }
        .sheet(item: $createMode) { SourceCreationSheet(state: state, mode: $0) }
        .sheet(item: $editingSub) { SourceEditorSheet(state: state, subscription: $0) }
        .sheet(item: $previewingSub) { SavedTextSheet(state: state, subscription: $0) }
        .alert(
            state.tr("删除订阅", "Delete Subscription"),
            isPresented: Binding(get: { pendingDeleteSub != nil }, set: { if !$0 { pendingDeleteSub = nil } })
        ) {
            Button(state.tr("删除", "Delete"), role: .destructive) {
                if let target = pendingDeleteSub {
                    pendingDeleteSub = nil
                    Task {
                        if let err = await state.deleteSubscription(target.id, showErrorToast: false),
                            !err.isEmpty
                        {
                            presentLocalError(err)
                        }
                    }
                }
            }
            Button(state.tr("取消", "Cancel"), role: .cancel) { pendingDeleteSub = nil }
        } message: {
            if let sub = pendingDeleteSub {
                if state.coreState.runningInfo?.subscriptionID == sub.id {
                    if let nextSub = state.subscriptions.first(where: { $0.id != sub.id }) {
                        Text(
                            state.tr(
                                "确定要删除当前正在使用的订阅“\(sub.name)”吗？删除后将自动切换至“\(nextSub.name)”。",
                                "Delete active subscription \"\(sub.name)\"? Core will automatically switch to \"\(nextSub.name)\"."
                            ))
                    } else {
                        Text(
                            state.tr(
                                "确定要删除最后一条订阅“\(sub.name)”吗？删除后将自动停止内核。",
                                "Delete the last subscription \"\(sub.name)\"? Core will stop automatically.")
                        )
                    }
                } else {
                    Text(
                        state.tr(
                            "确定要删除订阅“\(sub.name)”吗？这将移除已保存的配置。",
                            "Delete \"\(sub.name)\"? This removes the saved configuration."))
                }
            }
        }
        .localErrorAlert(state: state, presentedError: $presentedError)
    }

    // MARK: - Single-Column Card Stream

    private var cardStreamScrollView: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(state.subscriptions) { sub in
                    let isSelected = state.selectedSubscriptionID == sub.id
                    SubscriptionCardView(
                        state: state,
                        sub: sub,
                        selected: isSelected,
                        runningOnSub: state.coreState.runningInfo?.subscriptionID == sub.id,
                        refreshed: refreshedSubs.isActive(sub.id),
                        onActivate: {
                            guard !isSelected, !state.isCoreLifecycleBusy else { return }
                            Task {
                                if let err = await state.selectSubscription(sub.id, showErrorToast: false),
                                    !err.isEmpty
                                {
                                    presentLocalError(err)
                                }
                            }
                        },
                        onEdit: { editingSub = sub },
                        onRefresh: {
                            Task {
                                let beforeStamp = state.subscriptions.first { $0.id == sub.id }?.updatedAt
                                if let err = await state.refreshSubscription(
                                    sub.id, notifyError: true, showErrorToast: false, showSuccessToast: false),
                                    !err.isEmpty
                                {
                                    presentLocalError(err)
                                } else if state.subscriptions.first(where: { $0.id == sub.id })?.updatedAt
                                    != beforeStamp
                                {
                                    refreshedSubs.trigger(sub.id)
                                }
                            }
                        },
                        onPreview: { previewingSub = sub },
                        onDelete: { pendingDeleteSub = sub }
                    )
                }
            }
            .padding(.horizontal, WindowListLayout.edge)
            .padding(.top, 12)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: WindowTitleMetrics.height)
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        let dark = colorScheme == .dark
        return VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(dark ? Color.white.opacity(0.05) : Color.white)
                    .frame(width: 44, height: 44)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(dark ? 0.16 : 0.03), radius: 3, y: 1)

                Image(systemName: "doc.on.doc")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 5) {
                Text(state.tr("尚未添加订阅", "No Subscriptions Yet"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(
                    state.tr(
                        "从远程订阅链接导入，或直接创建 YAML 配置。",
                        "Import from a remote subscription URL, or write YAML directly.")
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            HStack(spacing: 8) {
                Button {
                    createMode = .remote
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: "link").font(.system(size: 11.5, weight: .semibold))
                        Text(state.tr("远程导入", "Remote Import"))
                    }
                }
                .buttonStyle(
                    SubscriptionsToolbarButtonStyle(prominent: true, height: 29, horizontalPadding: 12.5))

                Button {
                    createMode = .yaml
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: "doc.badge.plus").font(.system(size: 11.5, weight: .medium))
                        Text(state.tr("创建 YAML", "Create YAML"))
                    }
                }
                .buttonStyle(
                    SubscriptionsToolbarButtonStyle(prominent: false, height: 29, horizontalPadding: 12.5))
            }
            .padding(.top, 2)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func presentLocalError(_ message: String) {
        if !message.isEmpty { presentedError = message }
    }
}

// MARK: - Subscription Card View

@MainActor
private struct SubscriptionCardView: View {
    let state: AppState
    let sub: Subscription
    let selected: Bool
    let runningOnSub: Bool
    let refreshed: Bool
    let onActivate: () -> Void
    let onEdit: () -> Void
    let onRefresh: () -> Void
    let onPreview: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var cardHovered = false

    private var validWebsiteURL: URL? {
        guard let website = sub.websiteURL,
            let scheme = website.scheme?.lowercased(), scheme == "http" || scheme == "https",
            website.host?.isEmpty == false
        else { return nil }
        return website
    }

    private var trimmedError: String? {
        let err = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return err.isEmpty ? nil : err
    }

    private var effectiveOverrideNames: [String] {
        let nameByID = Dictionary(uniqueKeysWithValues: state.overrides.map { ($0.id, $0.name) })
        var names = state.orderedEnabledOverrideIDs(for: sub).compactMap { nameByID[$0] }
        if !sub.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            names.append(state.tr("行内覆写", "Inline YAML"))
        }
        return names
    }

    private var cardSurfaceFill: Color {
        if colorScheme == .dark {
            return Color.white.opacity(
                selected ? (cardHovered ? 0.088 : 0.076) : (cardHovered ? 0.062 : 0.038))
        }
        return selected ? Color.white : Color.white.opacity(cardHovered ? 1.0 : 0.78)
    }

    private var cardBorderColor: Color {
        let dark = colorScheme == .dark
        if selected {
            return AppTheme.accent(for: colorScheme).opacity(dark ? 0.52 : 0.45)
        }
        if cardHovered {
            return dark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
        }
        return dark ? Color.white.opacity(0.075) : Color.black.opacity(0.058)
    }

    private var cardShadowColor: Color {
        let dark = colorScheme == .dark
        if selected { return Color.black.opacity(dark ? 0.24 : 0.055) }
        return Color.black.opacity(dark ? (cardHovered ? 0.18 : 0.10) : (cardHovered ? 0.042 : 0.014))
    }

    var body: some View {
        let refreshing = state.refreshingSubscriptionIDs.contains(sub.id)
        let showActions = cardHovered || refreshing || refreshed
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(alignment: .leading, spacing: 10) {
            headerRow(refreshing: refreshing, showActions: showActions)
            if sub.kind == .remote, let usage = sub.usage {
                quotaSection(usage: usage)
            }
            if let error = trimmedError {
                errorStrip(error)
            }
            footerMetadataRow
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                cardShape.fill(cardSurfaceFill)
                if selected {
                    cardShape.fill(
                        AppTheme.accent(for: colorScheme).opacity(colorScheme == .dark ? 0.036 : 0.018))
                }
            }
            .shadow(color: cardShadowColor, radius: selected ? 7 : 2.5, x: 0, y: selected ? 2.5 : 1)
        }
        .overlay {
            cardShape.strokeBorder(cardBorderColor, lineWidth: selected ? 1.2 : 1)
        }
        .contentShape(cardShape)
        .onTapGesture {
            if !selected && !state.isCoreLifecycleBusy { onActivate() }
        }
        .nativeContextMenu { menuEntries(includeInlineActions: true, refreshing: refreshing) }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) { cardHovered = hovering }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            selected ? state.tr("当前订阅：\(sub.name)", "Current Subscription: \(sub.name)") : sub.name)
    }

    private func headerRow(refreshing: Bool, showActions: Bool) -> some View {
        let overrideNames = effectiveOverrideNames
        return HStack(spacing: 7) {
            Text(sub.name)
                .font(.system(size: 14, weight: selected ? .semibold : .medium))
                .foregroundStyle(Color.primary.opacity(selected ? 1.0 : 0.92))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)

            if sub.kind == .local { microBadge("YAML") }
            if !overrideNames.isEmpty {
                microBadge(state.tr("覆写 · \(overrideNames.count)", "\(overrideNames.count) Overrides"))
                    .help(
                        state.tr("生效覆写：", "Active overrides: ") + overrideNames.joined(separator: " → "))
            }

            Spacer(minLength: 8)

            ZStack(alignment: .trailing) {
                if selected {
                    activeStatusPill
                        .opacity(showActions ? 0 : 1)
                        .allowsHitTesting(false)
                }
                hoverActionCluster(refreshing: refreshing)
                    .opacity(showActions ? 1 : 0)
                    .allowsHitTesting(showActions)
            }
            .frame(height: 24)
        }
        .frame(height: 24)
    }

    private var activeStatusPill: some View {
        let dotColor =
            runningOnSub
            ? SubscriptionsSurface.emerald(for: colorScheme) : AppTheme.accent(for: colorScheme)
        let label = runningOnSub ? state.tr("运行中", "Active") : state.tr("当前选用", "Selected")
        let dark = colorScheme == .dark

        return HStack(spacing: 5.5) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.84))
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(dark ? 0.075 : 0.042), in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.primary.opacity(dark ? 0.09 : 0.065), lineWidth: 0.5)
        }
        .fixedSize()
    }

    private func microBadge(_ title: String) -> some View {
        let dark = colorScheme == .dark
        return Text(title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Color.primary.opacity(dark ? 0.075 : 0.045),
                in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(dark ? 0.08 : 0.06), lineWidth: 0.5)
            }
            .fixedSize()
    }

    private func hoverActionCluster(refreshing: Bool) -> some View {
        HStack(spacing: 2) {
            Button(action: onRefresh) {
                if refreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: refreshed ? "checkmark" : "arrow.clockwise")
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .buttonStyle(
                WindowActionStyle(
                    confirmed: refreshed && !refreshing, minWidth: 24, height: 24, inset: 0, fontSize: 11.5)
            )
            .disabled(refreshing || state.isCoreLifecycleBusy)
            .help(
                refreshed
                    ? (sub.kind == .remote ? state.tr("已刷新", "Refreshed") : state.tr("已重新加载", "Reloaded"))
                    : (sub.kind == .remote
                        ? state.tr("刷新 \(sub.name)", "Refresh \(sub.name)")
                        : state.tr("重新加载 \(sub.name)", "Reload \(sub.name)")))

            WindowIconButton(
                symbol: "doc.text.magnifyingglass",
                title: state.tr("预览配置", "Preview Config"),
                size: 24,
                action: onPreview)

            WindowIconButton(
                symbol: "slider.horizontal.3",
                title: state.tr("编辑详情", "Edit Details"),
                size: 24,
                action: onEdit)

            AnchoredMenu {
                menuEntries(includeInlineActions: false, refreshing: refreshing)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 11.5, weight: .semibold))
            }
            .buttonStyle(WindowActionStyle(minWidth: 24, height: 24, inset: 0, fontSize: 11.5))
            .help(state.tr("更多操作", "More Actions"))
        }
    }

    private func menuEntries(includeInlineActions: Bool, refreshing: Bool) -> [NativeMenuEntry] {
        var entries: [NativeMenuEntry] = []
        if !selected {
            entries.append(
                .action(
                    state.tr("设为当前订阅", "Set as Current Subscription"),
                    symbol: "checkmark.circle",
                    enabled: !state.isCoreLifecycleBusy
                ) { onActivate() })
            entries.append(.separator)
        }

        if includeInlineActions {
            entries.append(
                .action(
                    sub.kind == .remote
                        ? state.tr("刷新订阅", "Refresh Subscription")
                        : state.tr("重新加载配置", "Reload Profile"),
                    symbol: "arrow.clockwise",
                    enabled: !(refreshing || state.isCoreLifecycleBusy)
                ) { onRefresh() })
            entries.append(
                .action(state.tr("编辑详情…", "Edit Details…"), symbol: "slider.horizontal.3") { onEdit() })
            entries.append(
                .action(
                    state.tr("预览配置…", "Preview Config…"),
                    symbol: "doc.text.magnifyingglass"
                ) { onPreview() })
        }

        if let website = validWebsiteURL {
            entries.append(
                .action(state.tr("打开订阅官网", "Open Website"), symbol: "globe") {
                    NSWorkspace.shared.open(website)
                })
        }
        if sub.kind == .remote, let remoteURL = sub.url {
            entries.append(
                .action(state.tr("复制订阅链接", "Copy Subscription URL"), symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(remoteURL.absoluteString, forType: .string)
                })
        }

        if let last = entries.last {
            if case .separator = last {} else { entries.append(.separator) }
        }
        entries.append(
            .action(
                includeInlineActions
                    ? state.tr("删除订阅", "Delete Subscription")
                    : state.tr("删除订阅…", "Delete Subscription…"),
                symbol: "trash",
                enabled: !(state.isCoreLifecycleBusy && runningOnSub)
            ) { onDelete() })
        return entries
    }

    private func quotaSection(usage: SubscriptionUsage) -> some View {
        let remPct = SubscriptionDisplay.remainingPercent(for: usage)
        let fraction = SubscriptionDisplay.usageFraction(for: usage)
        let usedText = SubscriptionsSurface.cleanBytes(SubscriptionDisplay.clampedUsedBytes(for: usage))

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if usage.totalBytes > 0 {
                    Text(usedText)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.primary.opacity(selected ? 1.0 : 0.88))
                    Text("/ \(SubscriptionsSurface.cleanBytes(usage.totalBytes))")
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text(state.tr("已用 \(usedText)", "Used \(usedText)"))
                        .font(.system(size: 12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary.opacity(0.85))
                }

                Spacer(minLength: 8)

                if let remPct {
                    Text(state.tr("剩余 \(remPct)%", "\(remPct)% left"))
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(
                            remPct <= 5
                                ? Color.red
                                : (remPct <= 20 ? Color.orange : Color.secondary.opacity(0.85)))
                } else if usage.totalBytes <= 0 {
                    Text(state.tr("未提供总额", "Unlimited / Unknown"))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .lineLimit(1)

            if let fraction {
                let barColor = progressFillColor(for: fraction)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.095 : 0.06))
                        if fraction > 0 {
                            Capsule()
                                .fill(barColor)
                                .frame(width: min(geo.size.width, max(6, geo.size.width * fraction)))
                        }
                    }
                }
                .frame(height: 5)
            }
        }
    }

    private func progressFillColor(for fraction: Double) -> Color {
        if fraction >= 0.95 { return .red }
        if fraction >= 0.80 { return .orange }
        let accent = AppTheme.accent(for: colorScheme)
        if selected { return accent }
        if cardHovered { return accent.opacity(0.68) }
        return Color.primary.opacity(colorScheme == .dark ? 0.28 : 0.22)
    }

    private func errorStrip(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(
            Color.orange.opacity(colorScheme == .dark ? 0.12 : 0.08),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .help(message)
    }

    private var footerMetadataRow: some View {
        HStack(spacing: 5) {
            if sub.kind == .remote {
                if let host = sub.url?.host, !host.isEmpty {
                    Text(host).lineLimit(1).truncationMode(.middle)
                    Text("·").foregroundStyle(Color.secondary.opacity(0.55))
                }
                Text(
                    SubscriptionsSurface.formattedTimestamp(
                        sub.updatedAt, language: state.language, verb: (zh: "更新", en: "Updated"))
                )
                .monospacedDigit()
                .lineLimit(1)

                if let schedule = autoUpdateBadgeText {
                    Text("·").foregroundStyle(Color.secondary.opacity(0.55))
                    Text(schedule).lineLimit(1)
                }
                if sub.proxyRoute == .currentCore {
                    Text("·").foregroundStyle(Color.secondary.opacity(0.55))
                    Text(state.tr("代理优先", "Prefer Proxy")).lineLimit(1)
                }

                Spacer(minLength: 8)

                if let usage = sub.usage {
                    let expiry = SubscriptionsSurface.formattedExpiry(
                        usage.expireAt, language: state.language)
                    Text(expiry.text)
                        .font(.system(size: 11, weight: expiry.emphasized ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(expiry.color)
                        .lineLimit(1)
                        .fixedSize()
                }
            } else {
                Text(state.tr("本地 YAML 配置", "Local YAML profile")).lineLimit(1)
                Text("·").foregroundStyle(Color.secondary.opacity(0.55))
                Text(
                    SubscriptionsSurface.formattedTimestamp(
                        sub.updatedAt, language: state.language, verb: (zh: "保存", en: "Saved"))
                )
                .monospacedDigit()
                .lineLimit(1)
                Spacer(minLength: 8)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary.opacity(0.82))
    }

    private var autoUpdateBadgeText: String? {
        guard let mins = sub.effectiveAutoUpdateIntervalMinutes else { return nil }
        if mins >= 60 && mins.isMultiple(of: 60) {
            return state.tr("每 \(mins / 60) 小时自动", "Every \(mins / 60)h")
        }
        return state.tr("每 \(mins) 分钟自动", "Every \(mins)m")
    }
}

// MARK: - Seamless Canvas Header Backdrop & Crisp Toolbar Button Style

@MainActor
private struct SubscriptionsHeaderBackdrop: View {
    let canvasColor: Color

    var body: some View {
        canvasColor
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.78),
                        .init(color: .black.opacity(0.60), location: 0.90),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom)
            )
            .allowsHitTesting(false)
    }
}

@MainActor
private struct SubscriptionsToolbarButtonStyle: ButtonStyle {
    var prominent: Bool
    var confirmed: Bool = false
    var height: CGFloat = 27
    var horizontalPadding: CGFloat = 10.5

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, style: self)
    }

    private struct Face: View {
        let configuration: Configuration
        let style: SubscriptionsToolbarButtonStyle
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            let dark = colorScheme == .dark
            let pressed = enabled && configuration.isPressed
            let hot = enabled && hovered
            let emerald = SubscriptionsSurface.emerald(for: colorScheme)
            let isConfirmed = enabled && style.confirmed

            let fgColor: Color =
                !enabled
                ? .secondary
                : (style.prominent
                    ? .white : (isConfirmed ? emerald : Color.primary.opacity(hot ? 1.0 : 0.85)))

            let bgFill: Color =
                style.prominent
                ? AppTheme.accentFill(for: colorScheme).opacity(pressed ? 0.84 : hot ? 0.93 : 1.0)
                : (isConfirmed
                    ? emerald.opacity(dark ? (pressed ? 0.22 : 0.15) : (pressed ? 0.15 : 0.10))
                    : (dark
                        ? Color.white.opacity(pressed ? 0.13 : hot ? 0.095 : 0.068)
                        : Color.white.opacity(pressed ? 0.86 : 1.0)))

            let borderColor: Color =
                style.prominent
                ? Color.white.opacity(dark ? 0.14 : 0.12)
                : (isConfirmed
                    ? emerald.opacity(0.28)
                    : (dark
                        ? Color.white.opacity(hot ? 0.14 : 0.085)
                        : Color.black.opacity(hot ? 0.13 : 0.08)))

            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

            configuration.label
                .font(.system(size: 12, weight: style.prominent ? .semibold : .medium))
                .foregroundStyle(fgColor)
                .padding(.horizontal, style.horizontalPadding)
                .frame(height: style.height)
                .background(bgFill, in: shape)
                .overlay { shape.strokeBorder(borderColor, lineWidth: style.prominent ? 0.5 : 1) }
                .shadow(
                    color: .black.opacity(!dark && !style.prominent ? 0.025 : 0),
                    radius: 1.5, x: 0, y: 0.5
                )
                .contentShape(shape)
                .focusEffectDisabled()
                .opacity(enabled ? 1 : 0.45)
                .onHover { hovered = $0 }
        }
    }
}
