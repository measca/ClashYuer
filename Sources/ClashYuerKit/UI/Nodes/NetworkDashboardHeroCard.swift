import AppKit
import SwiftUI

// MARK: - Full-Bleed Aurora Ambient Header Backdrop (Shared Across Hero + Control Dock)

@MainActor
struct PopoverAuroraBackdrop: View {
    let isRunning: Bool
    let isTunEnabled: Bool
    let hasError: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var emeraldColor: Color {
        colorScheme == .dark
            ? Color(red: 0.21, green: 0.83, blue: 0.60)
            : Color(red: 0.09, green: 0.64, blue: 0.29)
    }

    var body: some View {
        let accent = AppTheme.accent(for: colorScheme)
        let primaryGlow: Color =
            if hasError {
                .orange
            } else if isRunning {
                isTunEnabled ? emeraldColor : accent
            } else {
                Color.primary.opacity(0.20)
            }
        let secondaryGlow: Color =
            if hasError {
                .red
            } else if isRunning {
                isTunEnabled ? accent : emeraldColor
            } else {
                Color.primary.opacity(0.14)
            }

        ZStack {
            // Top-left silky radial aurora tint (NO opaque dark base wash so NSPopover arrow matches seamlessly)
            RadialGradient(
                gradient: Gradient(stops: [
                    .init(
                        color: primaryGlow.opacity(
                            colorScheme == .dark
                                ? (isRunning || hasError ? 0.18 : 0.04)
                                : (isRunning || hasError ? 0.13 : 0.025)
                        ), location: 0.0),
                    .init(
                        color: primaryGlow.opacity(
                            colorScheme == .dark
                                ? (isRunning || hasError ? 0.07 : 0.015)
                                : (isRunning || hasError ? 0.05 : 0.01)
                        ), location: 0.45),
                    .init(color: .clear, location: 1.0),
                ]),
                center: UnitPoint(x: 0.12, y: 0.12),
                startRadius: 2,
                endRadius: 195)

            // Top-right / mid secondary silky radial aurora tint
            RadialGradient(
                gradient: Gradient(stops: [
                    .init(
                        color: secondaryGlow.opacity(
                            colorScheme == .dark
                                ? (isRunning || hasError ? 0.13 : 0.03)
                                : (isRunning || hasError ? 0.09 : 0.02)
                        ), location: 0.0),
                    .init(
                        color: secondaryGlow.opacity(
                            colorScheme == .dark
                                ? (isRunning || hasError ? 0.05 : 0.01)
                                : (isRunning || hasError ? 0.035 : 0.008)
                        ), location: 0.48),
                    .init(color: .clear, location: 1.0),
                ]),
                center: UnitPoint(x: 0.88, y: 0.24),
                startRadius: 2,
                endRadius: 185)
        }
        .mask(
            LinearGradient(
                gradient: Gradient(stops: [
                    .init(color: .black.opacity(0.28), location: 0.0),
                    .init(color: .black, location: 0.16),
                    .init(color: .black.opacity(0.45), location: 0.68),
                    .init(color: .clear, location: 1.0),
                ]),
                startPoint: .top,
                endPoint: .bottom)
        )
        .allowsHitTesting(false)
    }
}

// MARK: - Aurora Glass Spectrum Hero Section (Way A: Title Switcher + Refresh-Time Pill + Quota Ring)

@MainActor
struct NetworkDashboardHeroCard: View {
    let state: AppState
    let sidePanel: ProxyGroupSidePanelController
    var showLifecycleBusyDimming = false
    let openWindow: @MainActor (FeatureWindowKind) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isTitleHovered = false
    @State private var isRefreshHovered = false
    @State private var refreshFeedback = TransientFeedback()

    private var en: Bool { state.language == .english }

    private var emeraldColor: Color {
        colorScheme == .dark
            ? Color(red: 0.21, green: 0.83, blue: 0.60)
            : Color(red: 0.09, green: 0.64, blue: 0.29)
    }

    private var coreFailureMessage: String? {
        if case .failed(let msg) = state.coreState {
            let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    var body: some View {
        let subscriptions = state.subscriptions
        let selected = state.selectedSubscription
        let isActive = sidePanel.isSubscriptionMenuOpen
        let running = state.isCoreVisuallyActive
        let failure = coreFailureMessage

        ZStack(alignment: .bottom) {
            // Isolated subview reads `state.trafficHistory` so 1Hz waveform updates never re-evaluate header controls.
            HeroSpectrumOverlay(
                state: state,
                isRunning: running,
                emerald: emeraldColor,
                accent: AppTheme.accent(for: colorScheme)
            )
            .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 16) {
                Group {
                    if subscriptions.isEmpty {
                        emptySubscriptionHeader(coreFailure: failure)
                    } else if let selected {
                        selectedSubscriptionHeader(
                            selected, isActive: isActive, running: running, coreFailure: failure)
                    } else {
                        unselectedSubscriptionHeader(
                            count: subscriptions.count, isActive: isActive, running: running,
                            coreFailure: failure)
                    }
                }

                // Isolated subview reads `state.traffic` / `state.memory` so 1Hz ticks don't re-diff the header above.
                HeroTelemetryMetricsStrip(
                    state: state,
                    running: running,
                    en: en,
                    emeraldColor: emeraldColor)
            }
            .padding(.horizontal, 12)
            .padding(.top, 11)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear {
            refreshFeedback.cancel()
        }
    }

    // MARK: - Top Subscription Headers (Way A: Title Switcher + Refresh/Time Pill)

    private func emptySubscriptionHeader(coreFailure: String?) -> some View {
        Button {
            openWindow(.subscriptions)
        } label: {
            HStack(spacing: 8) {
                statusPulseDot(
                    running: false, hasError: coreFailure != nil, accent: AppTheme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(en ? "Add Subscription" : "添加订阅配置")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.primary)
                    if let coreFailure {
                        Text(coreFailure)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .help(coreFailure)
                    } else {
                        Text(en ? "Import a remote URL or create YAML" : "从远程订阅链接导入，或直接创建 YAML")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AppTheme.accent(for: colorScheme))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func unselectedSubscriptionHeader(count: Int, isActive: Bool, running: Bool, coreFailure: String?)
        -> some View
    {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                sidePanel.presentSubscriptionMenu(state: state)
            } label: {
                HStack(spacing: 6) {
                    statusPulseDot(running: running, hasError: coreFailure != nil, accent: emeraldColor)
                    Text(en ? "Select Subscription (\(count))" : "选择订阅配置（\(count)）")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(
                            (isActive || isTitleHovered)
                                ? AppTheme.accent(for: colorScheme) : .secondary.opacity(0.65))
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8.5)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(
                            (isActive || isTitleHovered)
                                ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.065) : .clear)
                )
                .background(SubscriptionCardAnchor(controller: sidePanel))
                .padding(.leading, -5.5)
                .padding(.vertical, -3.5)
                .frame(height: 24)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(state.isCoreLifecycleBusy)
            .onHover { isTitleHovered = $0 }

            if let coreFailure {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text(coreFailure)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(.orange)
                .help(coreFailure)
            }
        }
    }

    private func selectedSubscriptionHeader(
        _ sub: Subscription,
        isActive: Bool,
        running: Bool,
        coreFailure: String?
    ) -> some View {
        let isRefreshing = state.refreshingSubscriptionIDs.contains(sub.id)
        let subError = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Prioritize active core failure over stale subscription refresh errors so broken core state is never hidden.
        let displayError = coreFailure ?? (subError?.isEmpty == false ? subError : nil)
        let hasError = displayError != nil
        let accent = AppTheme.accent(for: colorScheme)
        let remainingFrac: Double? =
            (sub.kind == .remote && !hasError)
            ? sub.usage.flatMap { SubscriptionDisplay.remainingFraction(for: $0) } : nil

        return VStack(alignment: .leading, spacing: 5) {
            // Row 1: Title-as-Native-Dropdown (Compact Pie or Status Dot + Name + ⌄)  |  Refresh·Time Pill
            HStack(spacing: 8) {
                Button {
                    guard !state.isCoreLifecycleBusy else { return }
                    sidePanel.presentSubscriptionMenu(state: state)
                } label: {
                    HStack(spacing: 6) {
                        if let remainingFrac, let usage = sub.usage {
                            SolidPieQuotaBadge(
                                remainingFraction: remainingFrac,
                                isRunning: running,
                                emerald: emeraldColor
                            )
                            .help(quotaTooltip(for: usage))
                        } else {
                            statusPulseDot(running: running, hasError: hasError, accent: emeraldColor)
                        }

                        Text(sub.name)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle((isActive || isTitleHovered) ? accent : .secondary.opacity(0.65))
                    }
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(
                                (isActive || isTitleHovered)
                                    ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.065) : .clear)
                    )
                    .background(SubscriptionCardAnchor(controller: sidePanel))
                    .padding(.leading, -6)
                    .padding(.vertical, -3.5)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(state.isCoreLifecycleBusy)
                .help(en ? "Switch Subscription" : "点击切换订阅")
                .onHover { isTitleHovered = $0 }

                Spacer(minLength: 2)

                // Top-right borderless ghost Refresh icon button (remote subscriptions only)
                if sub.kind == .remote {
                    refreshIconButton(sub: sub, isRefreshing: isRefreshing, accent: accent)
                }
            }
            .frame(height: 24)

            // Row 2: Clean Metadata Row (Usage · Updated Ago · Expiry)
            Group {
                if let error = displayError {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                        Text(error)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(.orange)
                    .help(error)
                } else if sub.kind == .remote, let usage = sub.usage {
                    let expiry = SubscriptionDisplay.expiryInfo(for: usage.expireAt, english: en)
                    HStack(spacing: 4.5) {
                        Text(SubscriptionDisplay.usageText(for: usage, english: en))
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)

                        AdaptiveRelativeUpdatedText(date: sub.updatedAt, english: en)

                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)

                        Text(expiry.text)
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(expiry.color)
                            .lineLimit(1)
                    }
                    .help(updatedTooltip(for: sub.updatedAt))
                } else {
                    HStack(spacing: 4.5) {
                        Text(sub.kind == .local ? (en ? "Local Config" : "本地配置") : (en ? "Remote" : "远程订阅"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        AdaptiveRelativeUpdatedText(date: sub.updatedAt, english: en)
                    }
                    .help(updatedTooltip(for: sub.updatedAt))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 14, maxHeight: 14, alignment: .leading)
        }
    }

    private func refreshIconButton(sub: Subscription, isRefreshing: Bool, accent: Color) -> some View {
        let refreshSucceeded = refreshFeedback.isActive
        return Button {
            Task {
                let err = await state.refreshSubscription(
                    sub.id,
                    notifyError: false,
                    showErrorToast: false,
                    showSuccessToast: false)
                if err == nil {
                    refreshFeedback.trigger()
                }
            }
        } label: {
            Group {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.76)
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
                Circle()
                    .fill(
                        isRefreshHovered
                            ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.065)
                            : .clear
                    )
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(state.isCoreLifecycleBusy || isRefreshing)
        .opacity(showLifecycleBusyDimming && !isRefreshing ? 0.40 : 1)
        .fixedSize()
        .help(
            (en ? "Click to refresh · Last updated: " : "点击刷新订阅 · 上次更新：")
                + sub.updatedAt.formatted(
                    .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
        )
        .accessibilityLabel(en ? "Refresh Subscription" : "刷新当前订阅")
        .onHover { isRefreshHovered = $0 }
    }

    private func updatedTooltip(for date: Date) -> String {
        (en ? "Last Updated: " : "上次更新：")
            + date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
    }

    private func quotaTooltip(for usage: SubscriptionUsage) -> String {
        let remPct = SubscriptionDisplay.remainingPercent(for: usage) ?? 0
        let text = SubscriptionDisplay.usageText(for: usage, english: en)
        return en ? "\(text) (\(remPct)% remaining)" : "\(text)（剩余 \(remPct)%）"
    }

    private func statusPulseDot(running: Bool, hasError: Bool, accent: Color) -> some View {
        let dotColor: Color = hasError ? .orange : (running ? accent : Color.secondary.opacity(0.45))
        return ZStack {
            if running || hasError {
                Circle()
                    .fill(dotColor.opacity(0.26))
                    .frame(width: 9.5, height: 9.5)
            }
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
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
            let step: TimeInterval
            if elapsed < 60 {
                step = Swift.max(5, 15 - elapsed.truncatingRemainder(dividingBy: 15))
            } else if elapsed < 3600 {
                step = Swift.max(1, 60 - elapsed.truncatingRemainder(dividingBy: 60))
            } else {
                step = Swift.max(60, 3600 - elapsed.truncatingRemainder(dividingBy: 3600))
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
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
        AuroraSpectrumCanvas(
            history: state.trafficHistory,
            isRunning: isRunning,
            emerald: emerald,
            accent: accent)
    }
}

@MainActor
private struct HeroTelemetryMetricsStrip: View {
    let state: AppState
    let running: Bool
    let en: Bool
    let emeraldColor: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = AppTheme.accent(for: colorScheme)
        let downDot = running ? emeraldColor : Color.secondary.opacity(0.42)
        let upDot = running ? accent : Color.secondary.opacity(0.42)

        HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(downDot)
                        .frame(width: 5, height: 5)
                    Text(en ? "Download" : "下载")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(running ? L10n.formatRate(state.traffic.downloadBytesPerSec) : "—")
                    .font(.system(size: 13, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(running ? .primary : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(upDot)
                        .frame(width: 5, height: 5)
                    Text(en ? "Upload" : "上传")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(running ? L10n.formatRate(state.traffic.uploadBytesPerSec) : "—")
                    .font(.system(size: 13, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(running ? .primary : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 1.5) {
                let hasLiveMemory = running && state.memory.inUseBytes > 0
                Text(en ? "Core Memory" : "内核内存")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(
                    hasLiveMemory
                        ? L10n.formatBytes(Int64(clamping: state.memory.inUseBytes))
                        : "—"
                )
                .font(.system(size: 13, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(hasLiveMemory ? .primary : .secondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.top, 3)
    }
}

// MARK: - Minimalist Solid Pie Quota Badge (Swiss-Clean Single-Tone Wedge)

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
        let radius = min(rect.width, rect.height) * 0.5
        path.move(to: center)
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90),
            endAngle: .degrees(-90 + 360 * clamped),
            clockwise: false)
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
            if clamped <= 0.05 {
                .red
            } else if clamped <= 0.20 {
                .orange
            } else if isRunning {
                emerald
            } else {
                Color.secondary.opacity(0.60)
            }

        ZStack {
            Circle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.11))
            PieWedgeShape(fraction: clamped)
                .fill(fillColor)
        }
        .frame(width: 9.5, height: 9.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Int((clamped * 100).rounded()))%")
    }
}

// MARK: - Full-Bleed Aurora Spectrum Waveform Canvas (Feathered Edge Fade)

@MainActor
private struct AuroraSpectrumCanvas: View {
    let history: [TrafficSample]
    let isRunning: Bool
    let emerald: Color
    let accent: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 12, h > 24 else { return }

            let topY = h * 0.46
            let baselineY = h - 2
            let drawH = max(8, baselineY - topY)

            let totalSlots = 32
            let sliceStart = max(0, history.count - totalSlots)
            let sampleCount = history.count - sliceStart
            var peak: Int64 = 0
            for idx in sliceStart..<history.count {
                let s = history[idx]
                if s.downloadBytesPerSec > peak { peak = s.downloadBytesPerSec }
                if s.uploadBytesPerSec > peak { peak = s.uploadBytesPerSec }
            }

            guard isRunning, sampleCount >= 2, peak > 0 else {
                // Idle / Standby: feathered emerald horizon shimmer that melts cleanly at both edges
                let horizonY = h - 3
                let tint = isRunning ? emerald : Color.secondary
                var horizon = Path()
                horizon.move(to: CGPoint(x: 0, y: horizonY))
                horizon.addCurve(
                    to: CGPoint(x: w, y: horizonY),
                    control1: CGPoint(x: w * 0.34, y: horizonY - 2.0),
                    control2: CGPoint(x: w * 0.68, y: horizonY + 1.4))

                context.stroke(
                    horizon,
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: tint.opacity(isRunning ? 0.24 : 0.08), location: 0.22),
                            .init(color: tint.opacity(isRunning ? 0.48 : 0.14), location: 0.78),
                            .init(color: .clear, location: 1.0),
                        ]),
                        startPoint: CGPoint(x: 0, y: horizonY),
                        endPoint: CGPoint(x: w, y: horizonY)),
                    style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                return
            }

            let scaleMax = Double(max(peak, 2048)) * 1.18
            let paddedCount = totalSlots - sampleCount
            let denom = CGFloat(totalSlots - 1)

            func samplePoint(slot: Int, extract: (TrafficSample) -> Int64) -> CGPoint {
                let val: Int64 = slot < paddedCount ? 0 : extract(history[sliceStart + (slot - paddedCount)])
                let x = CGFloat(slot) / denom * w
                let norm = min(1.0, max(0.0, Double(max(0, val)) / scaleMax))
                let y = baselineY - CGFloat(sqrt(norm)) * drawH
                return CGPoint(x: x, y: y)
            }

            func drawSeries(
                extract: (TrafficSample) -> Int64,
                color: Color,
                lineWidth: CGFloat,
                fillTopOpacity: Double,
                drawTip: Bool
            ) {
                let first = samplePoint(slot: 0, extract: extract)
                var prev = first
                var line = Path()
                line.move(to: first)
                for i in 1..<totalSlots {
                    let curr = samplePoint(slot: i, extract: extract)
                    let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
                    if i == 1 {
                        line.addLine(to: mid)
                    } else {
                        line.addQuadCurve(to: mid, control: prev)
                    }
                    if i == totalSlots - 1 {
                        line.addLine(to: curr)
                    }
                    prev = curr
                }
                let last = prev

                var area = line
                area.addLine(to: CGPoint(x: last.x, y: h))
                area.addLine(to: CGPoint(x: first.x, y: h))
                area.closeSubpath()

                context.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [color.opacity(fillTopOpacity), color.opacity(0.0)]),
                        startPoint: CGPoint(x: 0, y: topY),
                        endPoint: CGPoint(x: 0, y: h)))

                context.stroke(
                    line,
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: color.opacity(0.08), location: 0.0),
                            .init(color: color.opacity(0.55), location: 0.55),
                            .init(color: color.opacity(0.84), location: 0.94),
                            .init(color: color.opacity(0.45), location: 1.0),
                        ]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: w, y: 0)),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))

                if drawTip {
                    let tipX = max(4, last.x - 4)
                    let halo = CGRect(x: tipX - 4.5, y: last.y - 4.5, width: 9, height: 9)
                    context.fill(Path(ellipseIn: halo), with: .color(color.opacity(0.20)))
                    let dot = CGRect(x: tipX - 2.0, y: last.y - 2.0, width: 4.0, height: 4.0)
                    context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.90)))
                }
            }

            drawSeries(
                extract: { $0.uploadBytesPerSec },
                color: accent,
                lineWidth: 1.15,
                fillTopOpacity: colorScheme == .dark ? 0.11 : 0.08,
                drawTip: false)
            drawSeries(
                extract: { $0.downloadBytesPerSec },
                color: emerald,
                lineWidth: 1.5,
                fillTopOpacity: colorScheme == .dark ? 0.18 : 0.14,
                drawTip: true)
        }
    }
}
