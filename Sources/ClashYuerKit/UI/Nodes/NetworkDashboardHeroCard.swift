import AppKit
import SwiftUI

// MARK: - Full-Bleed Aurora Ambient Header Backdrop

@MainActor
struct PopoverAuroraBackdrop: View {
    let isRunning: Bool
    let isTunEnabled: Bool
    let hasError: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let emerald =
            dark
            ? Color(red: 0.21, green: 0.83, blue: 0.60)
            : Color(red: 0.09, green: 0.64, blue: 0.29)
        let accent = AppTheme.accent(for: colorScheme)
        let active = isRunning || hasError
        let primaryGlow: Color =
            hasError ? .orange : (isRunning ? (isTunEnabled ? emerald : accent) : Color.primary.opacity(0.20))
        let secondaryGlow: Color =
            hasError ? .red : (isRunning ? (isTunEnabled ? accent : emerald) : Color.primary.opacity(0.14))

        ZStack {
            radialGlow(
                color: primaryGlow,
                peak: dark ? (active ? 0.18 : 0.04) : (active ? 0.13 : 0.025),
                mid: dark ? (active ? 0.07 : 0.015) : (active ? 0.05 : 0.01),
                midLocation: 0.45, center: UnitPoint(x: 0.12, y: 0.12), endRadius: 195)
            radialGlow(
                color: secondaryGlow,
                peak: dark ? (active ? 0.13 : 0.03) : (active ? 0.09 : 0.02),
                mid: dark ? (active ? 0.05 : 0.01) : (active ? 0.035 : 0.008),
                midLocation: 0.48, center: UnitPoint(x: 0.88, y: 0.24), endRadius: 185)
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.28), location: 0.0),
                    .init(color: .black, location: 0.16),
                    .init(color: .black.opacity(0.45), location: 0.68),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top, endPoint: .bottom)
        )
        .allowsHitTesting(false)
    }

    private func radialGlow(
        color: Color, peak: Double, mid: Double, midLocation: CGFloat, center: UnitPoint, endRadius: CGFloat
    ) -> RadialGradient {
        RadialGradient(
            stops: [
                .init(color: color.opacity(peak), location: 0.0),
                .init(color: color.opacity(mid), location: midLocation),
                .init(color: .clear, location: 1.0),
            ],
            center: center, startRadius: 2, endRadius: endRadius)
    }
}

// MARK: - Aurora Glass Spectrum Hero Section

@MainActor
struct NetworkDashboardHeroCard: View {
    let state: AppState
    let sidePanel: ProxyGroupSidePanelController
    var showLifecycleBusyDimming = false
    let openWindow: @MainActor (FeatureWindowKind) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isTitleHovered = false
    @State private var isRefreshHovered = false
    @State private var refreshedSubIDs = TransientKeyedFeedback<UUID>()

    private var en: Bool { state.language == .english }

    private var emeraldColor: Color {
        colorScheme == .dark
            ? Color(red: 0.21, green: 0.83, blue: 0.60)
            : Color(red: 0.09, green: 0.64, blue: 0.29)
    }

    private var coreFailureMessage: String? {
        guard let msg = state.coreState.failureMessage else { return nil }
        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        let subscriptions = state.subscriptions
        let isActive = sidePanel.isSubscriptionMenuOpen
        let running = state.isCoreVisuallyActive
        let failure = coreFailureMessage

        VStack(alignment: .leading, spacing: 16) {
            Group {
                if subscriptions.isEmpty {
                    emptySubscriptionHeader(coreFailure: failure)
                } else if let selected = state.selectedSubscription {
                    selectedSubscriptionHeader(
                        selected, isActive: isActive, running: running, coreFailure: failure)
                } else {
                    unselectedSubscriptionHeader(
                        count: subscriptions.count, isActive: isActive, running: running,
                        coreFailure: failure)
                }
            }

            HeroTelemetryMetricsStrip(
                state: state, running: running, emeraldColor: emeraldColor)
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            HeroSpectrumOverlay(
                state: state, isRunning: running, emerald: emeraldColor,
                accent: AppTheme.accent(for: colorScheme)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onDisappear { refreshedSubIDs.cancelAll() }
    }

    private func emptySubscriptionHeader(coreFailure: String?) -> some View {
        Button {
            openWindow(.subscriptions)
        } label: {
            HStack(spacing: 8) {
                statusPulseDot(
                    running: false, hasError: coreFailure != nil, accent: AppTheme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.tr("添加订阅配置", "Add Subscription"))
                        .font(.system(size: 13.5, weight: .bold)).foregroundStyle(.primary)
                    if let coreFailure {
                        Text(coreFailure)
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(.orange)
                            .lineLimit(1).help(coreFailure)
                    } else {
                        Text(state.tr("从远程订阅链接导入，或直接创建 YAML", "Import a remote URL or create YAML"))
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AppTheme.accent(for: colorScheme))
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.undimmedPlain).focusEffectDisabled()
    }

    private func subscriptionSwitcherButton<Leading: View>(
        title: String, expiryTag: SubscriptionExpiryTag? = nil, isActive: Bool, leadingOffset: CGFloat,
        @ViewBuilder leading: () -> Leading
    ) -> some View {
        let accent = AppTheme.accent(for: colorScheme)
        let highlighted = isActive || isTitleHovered
        return Button {
            guard !state.isCoreLifecycleBusy else { return }
            sidePanel.presentSubscriptionMenu(state: state)
        } label: {
            HStack(spacing: 6) {
                leading()
                Text(title)
                    .font(.system(size: 13.5, weight: .bold)).foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.middle)
                if let expiryTag {
                    Text(expiryTag.text)
                        .font(Font(SubscriptionExpiryTag.font))
                        .foregroundStyle(Color(nsColor: expiryTag.color))
                        .padding(.horizontal, SubscriptionExpiryTag.horizontalPadding)
                        .frame(height: SubscriptionExpiryTag.height)
                        .background(
                            Color(
                                nsColor: expiryTag.color.withAlphaComponent(SubscriptionExpiryTag.fillOpacity)
                            ),
                            in: Capsule()
                        )
                        .fixedSize().layoutPriority(1)
                        .accessibilityLabel(expiryTag.accessibilityLabel)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(highlighted ? accent : .secondary.opacity(0.65))
                    .fixedSize().layoutPriority(1)
            }
            .padding(.horizontal, 8.5).padding(.vertical, 3.5)
            .background(
                Capsule().fill(
                    highlighted
                        ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.065) : .clear)
            )
            .background(SubscriptionCardAnchor(controller: sidePanel))
            .padding(.leading, leadingOffset).padding(.vertical, -3.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.undimmedPlain).focusEffectDisabled()
        .disabled(state.isCoreLifecycleBusy)
        .opacity(showLifecycleBusyDimming ? 0.45 : 1)
        .onHover { isTitleHovered = $0 }
    }

    private func errorSubline(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
            Text(message).font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.tail)
        }
        .foregroundStyle(.orange).help(message)
    }

    private func unselectedSubscriptionHeader(
        count: Int, isActive: Bool, running: Bool, coreFailure: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                subscriptionSwitcherButton(
                    title: state.tr("选择订阅配置（\(count)）", "Select Subscription (\(count))"),
                    isActive: isActive, leadingOffset: -5.5
                ) {
                    statusPulseDot(running: running, hasError: coreFailure != nil, accent: emeraldColor)
                }
                Spacer(minLength: 4)
            }
            .frame(height: 24)
            if let coreFailure { errorSubline(coreFailure) }
        }
    }

    private func selectedSubscriptionHeader(
        _ sub: Subscription, isActive: Bool, running: Bool, coreFailure: String?
    ) -> some View {
        let isRefreshing = state.refreshingSubscriptionIDs.contains(sub.id)
        let subError = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayError = coreFailure ?? (subError?.isEmpty == false ? subError : nil)
        let hasError = displayError != nil
        let remainingFrac: Double? =
            (sub.kind == .remote && !hasError)
            ? sub.usage.flatMap(SubscriptionDisplay.remainingFraction(for:)) : nil
        let expiryTag =
            sub.kind == .remote
            ? SubscriptionDisplay.expiryTag(for: sub.usage, language: state.language) : nil

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                subscriptionSwitcherButton(
                    title: sub.name, expiryTag: expiryTag, isActive: isActive, leadingOffset: -6
                ) {
                    if let remainingFrac, let usage = sub.usage {
                        SolidPieQuotaBadge(
                            remainingFraction: remainingFrac, isRunning: running, emerald: emeraldColor
                        )
                        .help(quotaTooltip(for: usage))
                    } else {
                        statusPulseDot(running: running, hasError: hasError, accent: emeraldColor)
                    }
                }
                .help(state.tr("点击切换订阅", "Switch Subscription"))

                Spacer(minLength: 2)

                if sub.kind == .remote {
                    refreshIconButton(
                        sub: sub, isRefreshing: isRefreshing, accent: AppTheme.accent(for: colorScheme))
                }
            }
            .frame(height: 24)

            Group {
                if let error = displayError {
                    errorSubline(error)
                } else if sub.kind == .remote, let usage = sub.usage {
                    HStack(spacing: 4.5) {
                        Text(SubscriptionDisplay.usageText(for: usage, english: en))
                            .font(.system(size: 10, weight: .medium)).monospacedDigit()
                            .foregroundStyle(.secondary).lineLimit(1)
                        Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
                        AdaptiveRelativeUpdatedText(date: sub.updatedAt, english: en)
                    }
                    .help(updatedTooltip(for: sub.updatedAt))
                } else {
                    HStack(spacing: 4.5) {
                        Text(
                            sub.kind == .local
                                ? state.tr("本地配置", "Local Config") : state.tr("远程订阅", "Remote")
                        )
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                        Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
                        AdaptiveRelativeUpdatedText(date: sub.updatedAt, english: en)
                    }
                    .help(updatedTooltip(for: sub.updatedAt))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 14, maxHeight: 14, alignment: .leading)
        }
    }

    private func refreshIconButton(sub: Subscription, isRefreshing: Bool, accent: Color) -> some View {
        let refreshSucceeded = refreshedSubIDs.isActive(sub.id)
        return Button {
            Task {
                await NativeErrorContext.$window.withValue(WeakWindowBox()) {
                    switch await state.refreshSubscription(sub.id) {
                    case .updated: refreshedSubIDs.trigger(sub.id)
                    case .failed(let message):
                        if !state.isPresentedCoreFailure(message) { state.presentNativeError(message) }
                    case .skipped, .cancelled: break
                    }
                }
            }
        } label: {
            Group {
                if isRefreshing {
                    ProgressView().controlSize(.mini).scaleEffect(0.76)
                } else {
                    Image(systemName: refreshSucceeded ? "checkmark" : "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(
                            refreshSucceeded ? emeraldColor : (isRefreshHovered ? accent : .secondary)
                        )
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 24, height: 24)
            .background(
                Circle().fill(
                    isRefreshHovered
                        ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.065) : .clear)
            )
            .contentShape(Circle())
        }
        .buttonStyle(.undimmedPlain).focusEffectDisabled()
        .disabled(state.isCoreLifecycleBusy || isRefreshing)
        .opacity(showLifecycleBusyDimming && !isRefreshing ? 0.40 : 1)
        .fixedSize()
        .help(
            state.tr("点击刷新订阅 · 上次更新：", "Click to refresh · Last updated: ")
                + sub.updatedAt.formatted(
                    .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
        )
        .accessibilityLabel(state.tr("刷新当前订阅", "Refresh Subscription"))
        .onHover { isRefreshHovered = $0 }
    }

    private func updatedTooltip(for date: Date) -> String {
        state.tr("上次更新：", "Last Updated: ")
            + date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
    }

    private func quotaTooltip(for usage: SubscriptionUsage) -> String {
        let remPct = SubscriptionDisplay.remainingPercent(for: usage) ?? 0
        let text = SubscriptionDisplay.usageText(for: usage, english: en)
        return state.tr("\(text)（剩余 \(remPct)%）", "\(text) (\(remPct)% remaining)")
    }

    private func statusPulseDot(running: Bool, hasError: Bool, accent: Color) -> some View {
        let dotColor: Color = hasError ? .orange : (running ? accent : Color.secondary.opacity(0.45))
        return ZStack {
            if running || hasError {
                Circle().fill(dotColor.opacity(0.26)).frame(width: 9.5, height: 9.5)
            }
            Circle().fill(dotColor).frame(width: 6, height: 6)
        }
        .frame(width: 10, height: 10)
    }
}

// MARK: - Isolated Live Telemetry Subviews & Adaptive Relative Timestamp

private struct AdaptiveRelativeTimelineSchedule: TimelineSchedule {
    let referenceDate: Date

    struct Entries: Sequence, IteratorProtocol {
        let referenceDate: Date
        var current: Date

        mutating func next() -> Date? {
            let result = current
            let elapsed = Swift.max(0, current.timeIntervalSince(referenceDate))
            let step: TimeInterval =
                if elapsed < 60 {
                    Swift.max(5, 15 - elapsed.truncatingRemainder(dividingBy: 15))
                } else if elapsed < 3600 {
                    Swift.max(1, 60 - elapsed.truncatingRemainder(dividingBy: 60))
                } else {
                    Swift.max(60, 3600 - elapsed.truncatingRemainder(dividingBy: 3600))
                }
            current = current.addingTimeInterval(step)
            return result
        }
    }

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(referenceDate: referenceDate, current: startDate)
    }
}

@MainActor
private struct AdaptiveRelativeUpdatedText: View {
    let date: Date
    let english: Bool

    var body: some View {
        TimelineView(AdaptiveRelativeTimelineSchedule(referenceDate: date)) { context in
            Text(SubscriptionDisplay.relativeUpdatedText(for: date, english: english, now: context.date))
                .font(.system(size: 10, weight: .medium)).monospacedDigit()
                .foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

@MainActor
private struct HeroSpectrumOverlay: View {
    let state: AppState
    let isRunning: Bool
    let emerald: Color
    let accent: Color

    var body: some View {
        AuroraSpectrumView(
            history: state.telemetry.trafficHistory, isRunning: isRunning, emerald: emerald, accent: accent)
    }
}

@MainActor
private struct HeroTelemetryMetricsStrip: View {
    let state: AppState
    let running: Bool
    let emeraldColor: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = AppTheme.accent(for: colorScheme)
        let hasLiveMemory = running && state.telemetry.memory.inUseBytes > 0

        HStack(alignment: .bottom, spacing: 6) {
            rateColumn(
                title: state.tr("下载", "Download"),
                dot: running ? emeraldColor : Color.secondary.opacity(0.42),
                value: running ? L10n.formatRate(state.telemetry.traffic.downloadBytesPerSec) : "—")
            rateColumn(
                title: state.tr("上传", "Upload"),
                dot: running ? accent : Color.secondary.opacity(0.42),
                value: running ? L10n.formatRate(state.telemetry.traffic.uploadBytesPerSec) : "—")
            VStack(alignment: .trailing, spacing: 1.5) {
                Text(state.tr("内核内存", "Core Memory"))
                    .font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
                Text(
                    hasLiveMemory ? L10n.formatBytes(Int64(clamping: state.telemetry.memory.inUseBytes)) : "—"
                )
                .font(.system(size: 13, weight: .bold)).monospacedDigit()
                .foregroundStyle(hasLiveMemory ? .primary : .secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.top, 3)
    }

    private func rateColumn(title: String, dot: Color, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack(spacing: 4) {
                Circle().fill(dot).frame(width: 5, height: 5)
                Text(title).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 13, weight: .bold)).monospacedDigit()
                .foregroundStyle(running ? .primary : .secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Minimalist Solid Pie Quota Badge

private struct PieWedgeShape: Shape {
    let fraction: Double

    func path(in rect: CGRect) -> Path {
        let clamped = min(1.0, max(0.0, fraction))
        var path = Path()
        if clamped <= 0.001 { return path }
        if clamped >= 0.999 {
            path.addEllipse(in: rect)
            return path
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        path.move(to: center)
        path.addArc(
            center: center, radius: min(rect.width, rect.height) * 0.5,
            startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * clamped), clockwise: false)
        path.closeSubpath()
        return path
    }
}

@MainActor
private struct SolidPieQuotaBadge: View {
    let remainingFraction: Double
    let isRunning: Bool
    let emerald: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let clamped = min(1.0, max(0.0, remainingFraction))
        let fillColor: Color =
            clamped <= 0.05
            ? .red : (clamped <= 0.20 ? .orange : (isRunning ? emerald : Color.secondary.opacity(0.60)))

        ZStack {
            Circle().fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.11))
            PieWedgeShape(fraction: clamped).fill(fillColor)
        }
        .frame(width: 9.5, height: 9.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Int((clamped * 100).rounded()))%")
    }
}

// MARK: - Full-Bleed Aurora Spectrum Waveform

@MainActor
private struct AuroraSpectrumView: View {
    private static let slotCount = 32
    private static let topFraction: CGFloat = 0.46

    let history: [TrafficSample]
    let isRunning: Bool
    let emerald: Color
    let accent: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Shape views avoid initializing the separate Canvas rendering path for these short curves.
        GeometryReader { geometry in
            let size = geometry.size
            if size.width > 12, size.height > 24 {
                let samples = history.suffix(Self.slotCount)
                let peak = samples.reduce(Int64(0)) { max($0, $1.downloadBytesPerSec, $1.uploadBytesPerSec) }
                if isRunning, samples.count >= 2, peak > 0 {
                    let scale = Double(max(peak, 2048)) * 1.18
                    ZStack {
                        series(
                            in: size, samples: samples, scale: scale, rate: \.uploadBytesPerSec,
                            color: accent, lineWidth: 1.15, fillOpacity: colorScheme == .dark ? 0.11 : 0.08)
                        series(
                            in: size, samples: samples, scale: scale, rate: \.downloadBytesPerSec,
                            color: emerald, lineWidth: 1.5, fillOpacity: colorScheme == .dark ? 0.18 : 0.14)
                    }
                } else {
                    horizon(in: size)
                }
            }
        }
    }

    private func horizon(in size: CGSize) -> some View {
        let y = size.height - 3
        let tint = isRunning ? emerald : Color.secondary
        let path = Path { path in
            path.move(to: CGPoint(x: 0, y: y))
            path.addCurve(
                to: CGPoint(x: size.width, y: y),
                control1: CGPoint(x: size.width * 0.34, y: y - 2),
                control2: CGPoint(x: size.width * 0.68, y: y + 1.4))
        }
        return path.stroke(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: tint.opacity(isRunning ? 0.24 : 0.08), location: 0.22),
                    .init(color: tint.opacity(isRunning ? 0.48 : 0.14), location: 0.78),
                    .init(color: .clear, location: 1),
                ], startPoint: .leading, endPoint: .trailing),
            style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
    }

    private func series(
        in size: CGSize, samples: ArraySlice<TrafficSample>, scale: Double,
        rate: KeyPath<TrafficSample, Int64>, color: Color, lineWidth: CGFloat, fillOpacity: Double
    ) -> some View {
        let baseline = size.height - 2
        let drawHeight = max(8, baseline - size.height * Self.topFraction)
        let slotWidth = size.width / CGFloat(Self.slotCount - 1)
        let firstIndex = samples.endIndex - Self.slotCount

        func point(at slot: Int) -> CGPoint {
            let index = firstIndex + slot
            let value = index < samples.startIndex ? 0 : samples[index][keyPath: rate]
            let normalized = min(1.0, Double(max(0, value)) / scale)
            return CGPoint(x: CGFloat(slot) * slotWidth, y: baseline - CGFloat(sqrt(normalized)) * drawHeight)
        }

        let line = Path { path in
            var previous = point(at: 0)
            path.move(to: previous)
            for slot in 1..<Self.slotCount {
                let next = point(at: slot)
                let middle = CGPoint(x: (previous.x + next.x) * 0.5, y: (previous.y + next.y) * 0.5)
                if slot == 1 {
                    path.addLine(to: middle)
                } else {
                    path.addQuadCurve(to: middle, control: previous)
                }
                previous = next
            }
            path.addLine(to: previous)
        }
        var area = line
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()

        return ZStack {
            area.fill(
                LinearGradient(
                    colors: [color.opacity(fillOpacity), .clear],
                    startPoint: UnitPoint(x: 0, y: Self.topFraction), endPoint: .bottomLeading))
            line.stroke(
                LinearGradient(
                    stops: [
                        .init(color: color.opacity(0.08), location: 0),
                        .init(color: color.opacity(0.55), location: 0.55),
                        .init(color: color.opacity(0.84), location: 0.94),
                        .init(color: color.opacity(0.45), location: 1),
                    ], startPoint: .leading, endPoint: .trailing),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        }
    }
}
