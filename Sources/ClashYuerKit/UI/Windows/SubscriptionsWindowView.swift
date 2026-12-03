import AppKit
import SwiftUI

// MARK: - Subscription Creation Mode

enum SourceCreateMode: String, Identifiable {
    case remote, yaml
    var id: String { rawValue }
}

// MARK: - Airy Minimalist Palette, Metrics & Formatting Helpers

private enum SubscriptionsSurface {
    static let horizontalInset: CGFloat = 20
    static let standbyCardHeight: CGFloat = 56
    static let tagHeight: CGFloat = 18
    static let tagPadX: CGFloat = 5.5
    static let tagRadius: CGFloat = 4.5
    static let tagFont: CGFloat = 10.5

    static func canvas(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(nsColor: .textBackgroundColor) : Color(red: 0.965, green: 0.969, blue: 0.976)
    }

    static func standbyFill(for scheme: ColorScheme, hovered: Bool) -> Color {
        scheme == .dark
            ? Color.white.opacity(hovered ? 0.062 : 0.038) : Color.white.opacity(hovered ? 1.0 : 0.94)
    }

    static func standbyBorder(for scheme: ColorScheme, hovered: Bool) -> Color {
        scheme == .dark
            ? Color.white.opacity(hovered ? 0.16 : 0.072) : Color.black.opacity(hovered ? 0.13 : 0.062)
    }

    static func emerald(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.20, green: 0.83, blue: 0.46) : Color(red: 0.08, green: 0.53, blue: 0.24)
    }

    static func amberText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 1.0, green: 0.70, blue: 0.25) : Color(red: 0.76, green: 0.42, blue: 0.02)
    }

    static func remainingTone(remPct: Int, normal: Color) -> Color {
        remPct <= 5 ? .red : (remPct <= 20 ? .orange : normal)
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

    static func availableBytesText(for usage: SubscriptionUsage) -> String {
        cleanBytes(max(0, usage.totalBytes - SubscriptionDisplay.clampedUsedBytes(for: usage)))
    }

    private static func ymd(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 2026, c.month ?? 1, c.day ?? 1)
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
        return L10n.tr(language, "\(ymd(date)) \(hm) \(verb.zh)", "\(verb.en) \(ymd(date)) \(hm)")
    }

    static func formattedExpiry(
        _ expireAt: Date?, language: AppLanguage, now: Date = Date()
    ) -> (text: String, color: Color, emphasized: Bool) {
        guard let expireAt else {
            return (L10n.tr(language, "长期有效", "No Expiry"), .secondary.opacity(0.84), false)
        }
        let secs = expireAt.timeIntervalSince(now)
        if secs <= 0 { return (L10n.tr(language, "已过期", "Expired"), .red, true) }
        let days = Int(ceil(secs / 86_400))
        if days <= 7 { return (L10n.tr(language, "剩 \(days) 天", "\(days)d left"), .orange, true) }
        return (
            L10n.tr(language, "\(ymd(expireAt)) 到期", "Exp \(ymd(expireAt))"), .secondary.opacity(0.84), false
        )
    }

    @MainActor
    static func activeGlobalOverrideCount(in state: AppState) -> Int {
        let valid = Set(state.overrides.map(\.id))
        return state.resolvedGlobalOverrideIDs.filter { valid.contains($0) }.count
    }

    @MainActor
    static func customOverrideNames(for sub: Subscription, state: AppState) -> [String] {
        let nameByID = Dictionary(uniqueKeysWithValues: state.overrides.map { ($0.id, $0.name) })
        var seen = Set(state.resolvedGlobalOverrideIDs)
        var names = sub.enabledOverrideIDs.compactMap { seen.insert($0).inserted ? nameByID[$0] : nil }
        if !sub.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            names.append(state.tr("行内覆写", "Inline YAML"))
        }
        return names
    }

    static func trimmedError(for sub: Subscription) -> String? {
        let err = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return err.isEmpty ? nil : err
    }

    static func validWebsiteURL(for sub: Subscription) -> URL? {
        guard let w = sub.websiteURL, let s = w.scheme?.lowercased(), s == "http" || s == "https",
            w.host?.isEmpty == false
        else { return nil }
        return w
    }

    static func metadataTooltip(for sub: Subscription, language: AppLanguage) -> String {
        if sub.kind == .local {
            let saved = formattedTimestamp(sub.updatedAt, language: language, verb: (zh: "保存", en: "Saved"))
            return "\(L10n.tr(language, "本地 YAML 配置", "Local YAML profile")) · \(saved)"
        }
        var parts: [String] = []
        if let host = sub.url?.host, !host.isEmpty { parts.append(host) }
        if let usage = sub.usage {
            let used = cleanBytes(SubscriptionDisplay.clampedUsedBytes(for: usage))
            if usage.totalBytes > 0 {
                parts.append("\(used) / \(cleanBytes(usage.totalBytes))")
            } else {
                parts.append(L10n.tr(language, "已用 \(used)", "Used \(used)"))
            }
            parts.append(formattedExpiry(usage.expireAt, language: language).text)
        }
        parts.append(formattedTimestamp(sub.updatedAt, language: language, verb: (zh: "更新", en: "Updated")))
        if sub.proxyRoute == .currentCore {
            parts.append(L10n.tr(language, "代理优先", "Prefer Proxy"))
        }
        return parts.joined(separator: " · ")
    }
}

@MainActor
private struct SubscriptionRowActions {
    let onActivate: @MainActor () -> Void
    let onRefresh: @MainActor () -> Void
    let onPreview: @MainActor () -> Void
    let onEdit: @MainActor () -> Void
    let onDelete: @MainActor () -> Void

    func menuEntries(
        state: AppState, sub: Subscription, selected: Bool, runningOnSub: Bool,
        includeInlineActions: Bool, refreshing: Bool
    ) -> [NativeMenuEntry] {
        var entries: [NativeMenuEntry] = []
        if !selected {
            entries.append(
                .action(
                    state.tr("设为当前订阅", "Set as Current Subscription"),
                    symbol: "checkmark.circle", enabled: !state.isCoreLifecycleBusy, action: onActivate))
            entries.append(.separator)
        }
        if includeInlineActions {
            if sub.kind == .remote {
                entries.append(
                    .action(
                        state.tr("刷新订阅", "Refresh Subscription"), symbol: "arrow.clockwise",
                        enabled: !(refreshing || state.isCoreLifecycleBusy), action: onRefresh))
            }
            entries.append(
                .action(state.tr("编辑详情…", "Edit Details…"), symbol: "slider.horizontal.3", action: onEdit))
            entries.append(
                .action(
                    state.tr("预览配置…", "Preview Config…"), symbol: "doc.text.magnifyingglass",
                    action: onPreview))
        }
        if let website = SubscriptionsSurface.validWebsiteURL(for: sub) {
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
        let deleteTitle =
            includeInlineActions
            ? state.tr("删除订阅", "Delete Subscription") : state.tr("删除订阅…", "Delete Subscription…")
        entries.append(
            .action(
                deleteTitle, symbol: "trash",
                enabled: !(state.isCoreLifecycleBusy && runningOnSub), action: onDelete))
        return entries
    }
}

// MARK: - Standalone Subscriptions Window (496x540 Airy Minimalist Deck)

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

        VStack(spacing: 0) {
            FeatureHeader(
                title: state.t("window.subscriptions", fallback: state.tr("订阅管理", "Subscriptions")),
                language: state.language,
                spacing: 4,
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
                        if isRefreshingAny {
                            ProgressView().controlSize(.mini).scaleEffect(0.82)
                        } else {
                            Image(systemName: refreshedAll ? "checkmark" : "arrow.clockwise")
                                .font(.system(size: 12.5, weight: .medium))
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .buttonStyle(
                        WindowActionStyle(
                            confirmed: refreshedAll && !isRefreshingAny,
                            minWidth: 28, height: 28, inset: 0, fontSize: 12.5)
                    )
                    .disabled(isRefreshingAny || !hasRemote)
                    .help(
                        refreshedAll
                            ? state.tr("已刷新", "Refreshed")
                            : state.tr("刷新所有远程订阅", "Refresh all remote subscriptions")
                    )
                    .accessibilityLabel(state.tr("全部刷新", "Refresh All"))
                }

                AnchoredMenu {
                    [
                        .action(state.tr("远程导入", "Remote Import"), symbol: "link") { createMode = .remote },
                        .action(state.tr("创建 YAML", "Create YAML"), symbol: "doc.badge.plus") {
                            createMode = .yaml
                        },
                    ]
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus").font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .opacity(0.75)
                    }
                }
                .buttonStyle(WindowActionStyle(minWidth: 32, height: 28, inset: 7, fontSize: 12.5))
                .fixedSize()
                .help(state.tr("远程导入或创建 YAML", "Remote import or create YAML"))
                .accessibilityLabel(state.tr("添加订阅", "Add Subscription"))
            }

            Group {
                if state.subscriptions.isEmpty {
                    emptyStateView
                } else {
                    minimalistDeckScrollView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(canvasColor)
        .onDisappear {
            refreshedAllFeedback.cancel()
            refreshedSubs.cancelAll()
            AuxiliaryPopoverController.shared.close()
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
                Text(deleteDialogMessage(for: sub))
            }
        }
        .localErrorAlert(state: state, presentedError: $presentedError)
    }

    private func deleteDialogMessage(for sub: Subscription) -> String {
        guard state.coreState.runningInfo?.subscriptionID == sub.id else {
            return state.tr(
                "确定要删除订阅“\(sub.name)”吗？这将移除已保存的配置。",
                "Delete \"\(sub.name)\"? This removes the saved configuration.")
        }
        if let nextSub = state.subscriptions.first(where: { $0.id != sub.id }) {
            return state.tr(
                "确定要删除当前正在使用的订阅“\(sub.name)”吗？删除后将自动切换至“\(nextSub.name)”。",
                "Delete active subscription \"\(sub.name)\"? Core will automatically switch to \"\(nextSub.name)\"."
            )
        }
        return state.tr(
            "确定要删除最后一条订阅“\(sub.name)”吗？删除后将自动停止内核。",
            "Delete the last subscription \"\(sub.name)\"? Core will stop automatically.")
    }

    // MARK: - Airy Minimalist Deck & Quiet Footer

    private var minimalistDeckScrollView: some View {
        let selectedSub = state.selectedSubscription
        let standbySubs = state.subscriptions.filter { $0.id != selectedSub?.id }
        let globalCount = SubscriptionsSurface.activeGlobalOverrideCount(in: state)
        let canvasColor = SubscriptionsSurface.canvas(for: colorScheme)
        let showsFooter = globalCount > 0 || !standbySubs.isEmpty
        let footerHeight: CGFloat = showsFooter ? 32 : 0

        return ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let selectedSub {
                        ActiveHeroSubscriptionCardView(
                            state: state,
                            sub: selectedSub,
                            runningOnSub: state.coreState.runningInfo?.subscriptionID == selectedSub.id,
                            refreshed: refreshedSubs.isActive(selectedSub.id),
                            actions: makeActions(for: selectedSub.id))
                    }

                    if !standbySubs.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(standbySubs) { sub in
                                StandbyMinimalCardView(
                                    state: state,
                                    sub: sub,
                                    refreshed: refreshedSubs.isActive(sub.id),
                                    actions: makeActions(for: sub.id))
                            }
                        }
                    }
                }
                .padding(.horizontal, SubscriptionsSurface.horizontalInset)
                .padding(.top, 14)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: footerHeight)
            }
            .overlay(alignment: .top) {
                LinearGradient(
                    stops: [
                        .init(color: canvasColor, location: 0),
                        .init(color: canvasColor.opacity(0.58), location: 0.55),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 14)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: canvasColor.opacity(0.58), location: showsFooter ? 0.15 : 0.55),
                        .init(color: canvasColor, location: showsFooter ? 0.30 : 1),
                        .init(color: canvasColor, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: footerHeight + 14)
                .allowsHitTesting(false)
            }

            if showsFooter {
                HStack(spacing: 8) {
                    if globalCount > 0 {
                        Text(
                            state.tr(
                                "已应用 \(globalCount) 项全局覆写",
                                "\(globalCount) global overrides active")
                        )
                        .monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    if !standbySubs.isEmpty {
                        Text(state.tr("单击任意订阅即可切换", "Click any profile to switch"))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary.opacity(0.72))
                .padding(.horizontal, SubscriptionsSurface.horizontalInset + 4)
                .frame(height: footerHeight)
                .allowsHitTesting(false)
            }
        }
    }

    private func makeActions(for id: UUID) -> SubscriptionRowActions {
        SubscriptionRowActions(
            onActivate: {
                guard state.selectedSubscriptionID != id, !state.isCoreLifecycleBusy else { return }
                Task {
                    if let err = await state.selectSubscription(id, showErrorToast: false), !err.isEmpty {
                        presentLocalError(err)
                    }
                }
            },
            onRefresh: {
                Task {
                    let beforeStamp = state.subscriptions.first { $0.id == id }?.updatedAt
                    if let err = await state.refreshSubscription(
                        id, notifyError: true, showErrorToast: false, showSuccessToast: false), !err.isEmpty
                    {
                        presentLocalError(err)
                    } else if state.subscriptions.first(where: { $0.id == id })?.updatedAt != beforeStamp {
                        refreshedSubs.trigger(id)
                    }
                }
            },
            onPreview: { previewingSub = state.subscriptions.first { $0.id == id } },
            onEdit: { editingSub = state.subscriptions.first { $0.id == id } },
            onDelete: { pendingDeleteSub = state.subscriptions.first { $0.id == id } }
        )
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        let dark = colorScheme == .dark
        let iconBox = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return VStack(spacing: 16) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 46, height: 46)
                .background(dark ? Color.white.opacity(0.05) : .white, in: iconBox)
                .overlay {
                    iconBox.strokeBorder(dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07))
                }

            VStack(spacing: 5) {
                Text(state.tr("尚未添加订阅", "No Subscriptions Yet"))
                    .font(.system(size: 14.5, weight: .semibold)).foregroundStyle(.primary)
                Text(
                    state.tr(
                        "从远程订阅链接导入，或直接创建 YAML 配置。",
                        "Import from a remote subscription URL, or write YAML directly.")
                )
                .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }

            HStack(spacing: 8) {
                emptyActionButton(state.tr("远程导入", "Remote Import"), symbol: "link", prominent: true) {
                    createMode = .remote
                }
                emptyActionButton(
                    state.tr("创建 YAML", "Create YAML"), symbol: "doc.badge.plus", prominent: false
                ) { createMode = .yaml }
            }
            .padding(.top, 2)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyActionButton(
        _ title: String, symbol: String, prominent: Bool, action: @escaping () -> Void
    ) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 5.5) {
                Image(systemName: symbol)
                Text(title)
            }
            .font(.system(size: 12, weight: prominent ? .semibold : .medium))
            .foregroundStyle(prominent ? Color.white : Color.primary.opacity(0.88))
            .padding(.horizontal, 13).frame(height: 30)
            .background(
                prominent
                    ? AppTheme.accentFill(for: colorScheme) : (dark ? Color.white.opacity(0.068) : .white),
                in: shape
            )
            .overlay {
                shape.strokeBorder(
                    prominent ? Color.white.opacity(0.14) : Color.primary.opacity(0.085),
                    lineWidth: prominent ? 0.5 : 1)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain).focusEffectDisabled()
    }

    private func presentLocalError(_ message: String) {
        if !message.isEmpty { presentedError = message }
    }
}

// MARK: - Subtle Aurora Active Hero Card

@MainActor
private struct ActiveHeroSubscriptionCardView: View {
    let state: AppState
    let sub: Subscription
    let runningOnSub: Bool
    let refreshed: Bool
    let actions: SubscriptionRowActions
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let refreshing = state.refreshingSubscriptionIDs.contains(sub.id)
        let emerald = SubscriptionsSurface.emerald(for: colorScheme)
        let accent = AppTheme.accent(for: colorScheme)
        let statusColor = runningOnSub ? emerald : accent
        let secondaryGlow = runningOnSub ? accent : emerald
        let cardShape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let remPct =
            (sub.kind == .remote) ? sub.usage.flatMap(SubscriptionDisplay.remainingPercent(for:)) : nil
        let barTone =
            remPct.map { SubscriptionsSurface.remainingTone(remPct: $0, normal: statusColor) } ?? statusColor

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(statusColor.opacity(dark ? 0.22 : 0.14)).frame(width: 13, height: 13)
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                }

                HStack(spacing: 6) {
                    Text(sub.name)
                        .font(.system(size: 15, weight: .semibold)).tracking(-0.15).foregroundStyle(.primary)
                        .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    SubscriptionTagsCluster(state: state, sub: sub)
                }

                Spacer(minLength: 8)

                SubscriptionInlineActions(
                    state: state, sub: sub, selected: true, runningOnSub: runningOnSub,
                    refreshing: refreshing, refreshed: refreshed, buttonSize: 26, actions: actions)
            }
            .frame(height: 26)

            heroMetricsBody(statusColor: statusColor, barTone: barTone, remPct: remPct)
                .padding(.top, 14)

            if let remPct {
                GeometryReader { geo in
                    let clamped = min(1.0, max(0.0, Double(remPct) / 100.0))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(dark ? 0.095 : 0.068))
                        if clamped > 0 {
                            Capsule().fill(barTone)
                                .frame(width: min(geo.size.width, max(6, geo.size.width * clamped)))
                        }
                    }
                }
                .frame(height: 5).padding(.top, 14)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                cardShape.fill(dark ? Color(white: 0.145) : Color.white)
                cardShape.fill(
                    RadialGradient(
                        stops: [
                            .init(color: statusColor.opacity(dark ? 0.14 : 0.085), location: 0.0),
                            .init(color: secondaryGlow.opacity(dark ? 0.05 : 0.03), location: 0.48),
                            .init(color: .clear, location: 1.0),
                        ],
                        center: UnitPoint(x: 0.04, y: 0.0),
                        startRadius: 4,
                        endRadius: 340))
            }
            .shadow(color: statusColor.opacity(dark ? 0 : 0.055), radius: 10, x: 0, y: 3)
            .shadow(color: .black.opacity(dark ? 0.22 : 0.025), radius: 3, x: 0, y: 1)
        }
        .overlay {
            cardShape.strokeBorder(statusColor.opacity(dark ? 0.38 : 0.28), lineWidth: 1)
        }
        .contentShape(cardShape)
        .help(SubscriptionsSurface.metadataTooltip(for: sub, language: state.language))
        .nativeContextMenu {
            actions.menuEntries(
                state: state, sub: sub, selected: true, runningOnSub: runningOnSub,
                includeInlineActions: true, refreshing: refreshing)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(state.tr("当前订阅：\(sub.name)", "Current Subscription: \(sub.name)"))
    }

    private func heroSplitRow(
        headline: String,
        headlineSize: CGFloat = 20,
        headlineColor: Color = .primary,
        subline: String,
        trailingTop: String? = nil,
        trailingTopColor: Color = .secondary,
        trailingBottom: String? = nil,
        trailingBottomColor: Color = .secondary,
        trailingBottomBold: Bool = false
    ) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(headline)
                    .font(.system(size: headlineSize, weight: .semibold))
                    .monospacedDigit()
                    .tracking(headlineSize >= 24 ? -0.5 : -0.2)
                    .foregroundStyle(headlineColor)
                    .lineLimit(1)
                Text(subline)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                if let trailingTop {
                    Text(trailingTop)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(trailingTopColor)
                        .lineLimit(1)
                }
                if let trailingBottom {
                    Text(trailingBottom)
                        .font(.system(size: 11.5, weight: trailingBottomBold ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(trailingBottomColor)
                        .lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder
    private func heroMetricsBody(statusColor: Color, barTone: Color, remPct: Int?) -> some View {
        if sub.kind == .local {
            let saved = SubscriptionsSurface.formattedTimestamp(
                sub.updatedAt, language: state.language, verb: (zh: "保存", en: "Saved"))
            heroSplitRow(
                headline: state.tr("本地配置", "Local Profile"),
                subline: state.tr("直接加载本地 YAML 规则与节点", "Loaded directly from local YAML"),
                trailingBottom: saved)
        } else if let usage = sub.usage {
            let expiry = SubscriptionsSurface.formattedExpiry(usage.expireAt, language: state.language)
            if usage.totalBytes > 0, let remPct {
                let availText = SubscriptionsSurface.availableBytesText(for: usage)
                let totalText = SubscriptionsSurface.cleanBytes(usage.totalBytes)
                let headlineColor: Color = remPct <= 5 ? .red : (remPct <= 20 ? .orange : .primary)
                let statusWord =
                    remPct <= 5
                    ? state.tr("\(remPct)% 告急", "\(remPct)% critical")
                    : (remPct <= 20
                        ? state.tr("\(remPct)% 偏低", "\(remPct)% low")
                        : state.tr("\(remPct)% 充裕", "\(remPct)% left"))
                heroSplitRow(
                    headline: availText, headlineSize: 26, headlineColor: headlineColor,
                    subline: state.tr("剩余可用 · 共 \(totalText)", "Available · \(totalText) total"),
                    trailingTop: statusWord, trailingTopColor: barTone,
                    trailingBottom: expiry.text, trailingBottomColor: expiry.color,
                    trailingBottomBold: expiry.emphasized)
            } else {
                let usedText = SubscriptionsSurface.cleanBytes(
                    SubscriptionDisplay.clampedUsedBytes(for: usage))
                heroSplitRow(
                    headline: usedText, headlineSize: 24,
                    subline: state.tr("累计已用 · 未限制总额", "Total used · Unlimited"),
                    trailingBottom: expiry.text, trailingBottomColor: expiry.color,
                    trailingBottomBold: expiry.emphasized)
            }
        } else {
            let updated = SubscriptionsSurface.formattedTimestamp(
                sub.updatedAt, language: state.language, verb: (zh: "更新", en: "Updated"))
            heroSplitRow(
                headline: sub.url?.host ?? state.tr("远程订阅", "Remote Subscription"),
                headlineSize: 18, subline: updated,
                trailingBottom: sub.proxyRoute == .currentCore ? state.tr("代理优先", "Prefer Proxy") : nil)
        }
    }
}

// MARK: - Fixed-Height Minimalist Standby Card (56pt, Two-Element Clean Layout)

@MainActor
private struct StandbyMinimalCardView: View {
    let state: AppState
    let sub: Subscription
    let refreshed: Bool
    let actions: SubscriptionRowActions

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let refreshing = state.refreshingSubscriptionIDs.contains(sub.id)
        let showActions = hovered || refreshing || refreshed
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(sub.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(hovered ? 1.0 : 0.90))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                SubscriptionTagsCluster(state: state, sub: sub)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack(alignment: .trailing) {
                standbyTrailingQuota
                    .opacity(showActions ? 0 : 1)
                    .allowsHitTesting(false)

                SubscriptionInlineActions(
                    state: state, sub: sub, selected: false, runningOnSub: false,
                    refreshing: refreshing, refreshed: refreshed, buttonSize: 26, actions: actions
                )
                .opacity(showActions ? 1 : 0)
                .allowsHitTesting(showActions)
            }
            .frame(width: 132, height: 26, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: SubscriptionsSurface.standbyCardHeight)
        .background(SubscriptionsSurface.standbyFill(for: colorScheme, hovered: hovered), in: shape)
        .overlay {
            shape.strokeBorder(
                SubscriptionsSurface.standbyBorder(for: colorScheme, hovered: hovered), lineWidth: 1)
        }
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0 : (hovered ? 0.032 : 0.015)),
            radius: hovered ? 4 : 2, x: 0, y: 1
        )
        .contentShape(shape)
        .help(SubscriptionsSurface.metadataTooltip(for: sub, language: state.language))
        .onTapGesture {
            if !state.isCoreLifecycleBusy { actions.onActivate() }
        }
        .nativeContextMenu {
            actions.menuEntries(
                state: state, sub: sub, selected: false, runningOnSub: false,
                includeInlineActions: true, refreshing: refreshing)
        }
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.13)) { hovered = isHovering }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(sub.name)
    }

    @ViewBuilder
    private var standbyTrailingQuota: some View {
        if sub.kind == .local {
            Text(state.tr("本地配置", "Local"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize()
        } else if let usage = sub.usage {
            if usage.totalBytes > 0, let remPct = SubscriptionDisplay.remainingPercent(for: usage) {
                let availText = SubscriptionsSurface.availableBytesText(for: usage)
                let ringTint = SubscriptionsSurface.remainingTone(
                    remPct: remPct, normal: AppTheme.accent(for: colorScheme))
                let textTint = SubscriptionsSurface.remainingTone(remPct: remPct, normal: .secondary)

                let fraction = min(1.0, max(0.0, Double(remPct) / 100.0))
                HStack(spacing: 9) {
                    Text(availText)
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit().foregroundStyle(textTint).lineLimit(1).fixedSize()
                    ZStack {
                        Circle()
                            .stroke(
                                Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.075), lineWidth: 2.4)
                        if fraction > 0 {
                            Circle()
                                .trim(from: 0, to: fraction)
                                .stroke(ringTint, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                    }
                    .frame(width: 18, height: 18)
                }
            } else {
                let usedText = SubscriptionsSurface.cleanBytes(
                    SubscriptionDisplay.clampedUsedBytes(for: usage))
                Text(state.tr("已用 \(usedText)", "Used \(usedText)"))
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        } else {
            Text(sub.url?.host ?? state.tr("远程订阅", "Remote"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Unified 18pt Custom/Issue Tags & Inline Actions

@MainActor
private struct SubscriptionTagsCluster: View {
    let state: AppState
    let sub: Subscription
    @Environment(\.colorScheme) private var colorScheme
    @State private var errorHovered = false

    var body: some View {
        let customNames = SubscriptionsSurface.customOverrideNames(for: sub, state: state)
        let errorText = SubscriptionsSurface.trimmedError(for: sub)

        HStack(spacing: 5) {
            if !customNames.isEmpty {
                neutralTag(state.tr("+\(customNames.count) 覆写", "+\(customNames.count) Custom"))
                    .help(state.tr("专属覆写：", "Custom overrides: ") + customNames.joined(separator: " → "))
            }
            if let errorText { errorTag(errorText) }
        }
    }

    private func neutralTag(_ title: String) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: SubscriptionsSurface.tagRadius, style: .continuous)
        return Text(title)
            .font(.system(size: SubscriptionsSurface.tagFont, weight: .medium))
            .monospacedDigit().foregroundStyle(.secondary)
            .padding(.horizontal, SubscriptionsSurface.tagPadX)
            .frame(height: SubscriptionsSurface.tagHeight)
            .background(Color.primary.opacity(dark ? 0.068 : 0.042), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(dark ? 0.088 : 0.068), lineWidth: 0.5) }
            .fixedSize()
    }

    private func errorTag(_ errorMessage: String) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: SubscriptionsSurface.tagRadius, style: .continuous)
        return AnchoredPopoverButton(
            width: 268, preferredEdge: .bottom, helpText: errorMessage,
            accessibilityLabelText: state.tr("查看订阅异常详情", "View subscription issue details")
        ) { isShown in
            let active = isShown || errorHovered
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 8.5, weight: .semibold))
                Text(state.tr("异常", "Issue")).font(
                    .system(size: SubscriptionsSurface.tagFont, weight: .medium))
            }
            .foregroundStyle(SubscriptionsSurface.amberText(for: colorScheme))
            .padding(.horizontal, SubscriptionsSurface.tagPadX)
            .frame(height: SubscriptionsSurface.tagHeight)
            .background(Color.orange.opacity(active ? (dark ? 0.21 : 0.15) : (dark ? 0.13 : 0.09)), in: shape)
            .overlay { shape.strokeBorder(Color.orange.opacity(dark ? 0.28 : 0.24), lineWidth: 0.5) }
            .fixedSize()
            .onHover { errorHovered = $0 }
        } content: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.orange).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.tr("上次拉取异常", "Last Refresh Failed"))
                        .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.primary)
                    Text(errorMessage)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
    }
}

@MainActor
private struct SubscriptionInlineActions: View {
    let state: AppState
    let sub: Subscription
    let selected: Bool
    let runningOnSub: Bool
    let refreshing: Bool
    let refreshed: Bool
    var buttonSize: CGFloat = 26
    let actions: SubscriptionRowActions

    var body: some View {
        HStack(spacing: 2) {
            if sub.kind == .remote {
                Button(action: actions.onRefresh) {
                    if refreshing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: refreshed ? "checkmark" : "arrow.clockwise")
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .buttonStyle(
                    WindowActionStyle(
                        confirmed: refreshed && !refreshing, minWidth: buttonSize, height: buttonSize,
                        inset: 0, fontSize: 12)
                )
                .disabled(refreshing || state.isCoreLifecycleBusy)
                .help(
                    refreshed
                        ? state.tr("已刷新", "Refreshed") : state.tr("刷新 \(sub.name)", "Refresh \(sub.name)"))
            }

            WindowIconButton(
                symbol: "doc.text.magnifyingglass", title: state.tr("预览配置", "Preview Config"),
                size: buttonSize, action: actions.onPreview)
            WindowIconButton(
                symbol: "slider.horizontal.3", title: state.tr("编辑详情", "Edit Details"),
                size: buttonSize, action: actions.onEdit)

            AnchoredMenu {
                actions.menuEntries(
                    state: state, sub: sub, selected: selected, runningOnSub: runningOnSub,
                    includeInlineActions: false, refreshing: refreshing)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(WindowActionStyle(minWidth: buttonSize, height: buttonSize, inset: 0, fontSize: 12))
            .help(state.tr("更多操作", "More Actions"))
        }
    }
}
