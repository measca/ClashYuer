import AppKit
import SwiftUI

// MARK: - Subscription Display Helpers

struct SubscriptionExpiryTag {
    static let height: CGFloat = 14
    static let horizontalPadding: CGFloat = 5
    static let spacing: CGFloat = 6
    static let fillOpacity: CGFloat = 0.12
    static var font: NSFont { .monospacedDigitSystemFont(ofSize: 9.5, weight: .medium) }

    let text: String
    let color: NSColor
    var spokenText: String? = nil

    var accessibilityLabel: String { spokenText ?? text }
    var width: CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: Self.font]).width) + 2 * Self.horizontalPadding
    }
}

enum SubscriptionDisplay {
    static func clampedUsedBytes(for usage: SubscriptionUsage) -> Int64 {
        let upload = max(0, usage.uploadBytes)
        let download = max(0, usage.downloadBytes)
        let (sum, overflow) = upload.addingReportingOverflow(download)
        return overflow ? Int64.max : sum
    }

    static func usageText(for usage: SubscriptionUsage, english en: Bool) -> String {
        let used = clampedUsedBytes(for: usage)
        if usage.totalBytes > 0 {
            return "\(L10n.formatBytes(used)) / \(L10n.formatBytes(usage.totalBytes))"
        }
        return (en ? "Used " : "已用 ") + L10n.formatBytes(used)
    }

    static func usageFraction(for usage: SubscriptionUsage) -> Double? {
        guard usage.totalBytes > 0 else { return nil }
        let used = clampedUsedBytes(for: usage)
        return min(1.0, max(0.0, Double(used) / Double(usage.totalBytes)))
    }

    static func remainingFraction(for usage: SubscriptionUsage) -> Double? {
        guard let used = usageFraction(for: usage) else { return nil }
        return min(1.0, max(0.0, 1.0 - used))
    }

    /// Integer remaining percentage (0...100), clamped to 1...99 whenever partially used so
    /// small usage never reads a misleading "100%" and near-full never reads "0%" before exhaustion.
    static func remainingPercent(for usage: SubscriptionUsage) -> Int? {
        guard usage.totalBytes > 0 else { return nil }
        let used = clampedUsedBytes(for: usage)
        if used <= 0 { return 100 }
        if used >= usage.totalBytes { return 0 }
        let rem = Double(usage.totalBytes - used) / Double(usage.totalBytes)
        return min(99, max(1, Int((rem * 100).rounded())))
    }

    static func expiryTag(
        for usage: SubscriptionUsage?, language: AppLanguage, now: Date = Date()
    ) -> SubscriptionExpiryTag? {
        guard let usage else { return nil }
        guard let expireAt = usage.expireAt else {
            guard usage.neverExpires else { return nil }
            return SubscriptionExpiryTag(
                text: "∞", color: .secondaryLabelColor,
                spokenText: L10n.tr(language, "长期有效", "No Expiry"))
        }
        let seconds = expireAt.timeIntervalSince(now)
        guard seconds.isFinite else { return nil }
        if seconds <= 0 {
            return SubscriptionExpiryTag(text: L10n.tr(language, "已过期", "Expired"), color: .systemRed)
        }
        let day: TimeInterval = 86_400
        guard let days = Int(exactly: (seconds / day).rounded(.down)) else { return nil }
        let text =
            days == 0
            ? L10n.tr(language, "<1 天", "<1d left")
            : L10n.tr(language, "剩 \(days) 天", "\(days)d left")
        return SubscriptionExpiryTag(
            text: text, color: seconds <= 7 * day ? .systemOrange : .secondaryLabelColor)
    }

    /// Integer-only relative elapsed time across 6 units (sec / min / hour / day / month / year).
    static func compactUpdatedAgoText(
        for date: Date,
        english en: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard now > date else {
            return en ? "0s ago" : "0秒前"
        }
        let comps = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date, to: now)
        if let years = comps.year, years >= 1 {
            return en ? "\(years)y ago" : "\(years)年前"
        }
        if let months = comps.month, months >= 1 {
            return en ? "\(months)mo ago" : "\(months)个月前"
        }
        if let days = comps.day, days >= 1 {
            return en ? "\(days)d ago" : "\(days)天前"
        }
        if let hours = comps.hour, hours >= 1 {
            return en ? "\(hours)h ago" : "\(hours)小时前"
        }
        if let minutes = comps.minute, minutes >= 1 {
            return en ? "\(minutes)m ago" : "\(minutes)分钟前"
        }
        let seconds = max(0, comps.second ?? 0)
        return en ? "\(seconds)s ago" : "\(seconds)秒前"
    }

    static func relativeUpdatedText(for date: Date, english en: Bool, now: Date = Date()) -> String {
        let ago = compactUpdatedAgoText(for: date, english: en, now: now)
        return en ? "Updated \(ago)" : "\(ago)更新"
    }
}

// MARK: - Subscription Card Anchor & Native Dropdown Menu Controller (`[6.2]`)

final class PassthroughAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct SubscriptionCardAnchor: NSViewRepresentable {
    let controller: ProxyGroupSidePanelController

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughAnchorView()
        controller.registerSubscriptionAnchor(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        controller.registerSubscriptionAnchor(nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {}
}

@Observable
@MainActor
final class SubscriptionMenuController {
    private(set) var isOpen = false
    @ObservationIgnored private(set) var isTracking = false
    @ObservationIgnored private weak var anchorView: NSView?
    @ObservationIgnored private var nativeMenuTarget: SubscriptionMenuTarget?
    @ObservationIgnored private var activeMenu: NSMenu?

    internal var hasLiveAnchorForTesting: Bool {
        anchorView != nil
    }

    func registerAnchor(_ view: NSView) {
        anchorView = view
    }

    func cancelTracking() {
        activeMenu?.cancelTracking()
        activeMenu = nil
        nativeMenuTarget = nil
    }

    /// Builds a spacious native `NSMenu` with custom-padded `SubscriptionMenuItemView` rows.
    func buildMenu(state: AppState) -> NSMenu {
        let language = state.language
        let now = Date()
        let target = SubscriptionMenuTarget()
        nativeMenuTarget = target

        let appearance =
            state.resolvedAppearance ?? anchorView?.window?.effectiveAppearance ?? NSApp.effectiveAppearance

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = appearance

        let selectedID = state.selectedSubscriptionID
        let rowSpecs = state.subscriptions.map { sub in
            let isRemote = sub.kind == .remote
            let trimmedErr = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (
                id: sub.id, title: sub.name,
                subtitle: Self.subtitle(for: sub, english: language == .english),
                expiryTag: isRemote
                    ? SubscriptionDisplay.expiryTag(for: sub.usage, language: language, now: now) : nil,
                hasError: !trimmedErr.isEmpty,
                isSelected: sub.id == selectedID
            )
        }

        let unifiedWidth = SubscriptionMenuItemView.preferredMenuWidth(
            items: rowSpecs.map {
                (title: $0.title, subtitle: $0.subtitle, expiryTag: $0.expiryTag, isSelected: $0.isSelected)
            }
        )
        menu.minimumWidth = unifiedWidth

        for spec in rowSpecs {
            let subID = spec.id
            let item = NSMenuItem(
                title: spec.title,
                action: #selector(SubscriptionMenuTarget.handle(_:)),
                keyEquivalent: "")
            item.target = target
            item.isEnabled = !state.isCoreLifecycleBusy
            item.state = spec.isSelected ? .on : .off
            item.subtitle = spec.subtitle
            target.handlers[ObjectIdentifier(item)] = { [weak target] in
                guard target?.didTriggerSelection == false else { return }
                target?.didTriggerSelection = true
                if subID != selectedID {
                    Task { await state.selectSubscription(subID) }
                }
            }
            let rowView = SubscriptionMenuItemView(
                title: spec.title,
                subtitle: spec.subtitle,
                expiryTag: spec.expiryTag,
                hasError: spec.hasError,
                isSelected: spec.isSelected,
                isEnabled: item.isEnabled,
                width: unifiedWidth
            )
            rowView.appearance = appearance
            item.view = rowView
            menu.addItem(item)
        }
        return menu
    }

    func present(
        state: AppState,
        onBeforePresent: @MainActor () -> Void,
        onDismissOutsidePopover: (@MainActor () -> Void)?
    ) {
        guard !isTracking,
            !state.subscriptions.isEmpty,
            let anchorView,
            let parentWindow = anchorView.window,
            parentWindow.isVisible
        else { return }

        onBeforePresent()
        isTracking = true
        isOpen = true

        DispatchQueue.main.async { [weak self, weak anchorView, weak parentWindow] in
            guard let self else { return }
            guard let anchorView, let parentWindow, parentWindow.isVisible else {
                self.isTracking = false
                self.isOpen = false
                return
            }

            if !NSApp.isActive {
                WindowManager.activateCurrentApplication()
            }
            if !parentWindow.isKeyWindow {
                parentWindow.makeKey()
            }
            anchorView.layoutSubtreeIfNeeded()

            let menu = self.buildMenu(state: state)
            menu.appearance = state.resolvedAppearance ?? parentWindow.effectiveAppearance
            self.activeMenu = menu

            let preMenuEventTime = NSApp.currentEvent?.timestamp ?? 0
            var selectedAny = false
            defer {
                self.activeMenu = nil
                self.nativeMenuTarget = nil
                self.isOpen = false
                let dismissedOutside: Bool = {
                    if selectedAny { return false }
                    if !NSApp.isActive { return true }
                    if let ev = NSApp.currentEvent,
                        ev.timestamp > preMenuEventTime,
                        [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(ev.type)
                    {
                        return !parentWindow.frame.contains(NSEvent.mouseLocation)
                    }
                    return false
                }()
                if dismissedOutside {
                    self.isTracking = false
                    onDismissOutsidePopover?()
                } else {
                    if parentWindow.isVisible {
                        parentWindow.makeKey()
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.isTracking = false
                    }
                }
            }

            let origin = NSPoint(x: 0, y: anchorView.isFlipped ? anchorView.bounds.maxY + 5 : -5)
            let poppedSelection = menu.popUp(positioning: nil, at: origin, in: anchorView)
            selectedAny = poppedSelection || (self.nativeMenuTarget?.didTriggerSelection == true)
        }
    }

    private static func subtitle(for sub: Subscription, english en: Bool) -> String {
        if let err = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return "⚠ \(err)"
        }
        if sub.kind == .remote {
            if let usage = sub.usage {
                var parts = [SubscriptionDisplay.usageText(for: usage, english: en)]
                if let remPct = SubscriptionDisplay.remainingPercent(for: usage) {
                    parts.append(en ? "\(remPct)% left" : "剩 \(remPct)%")
                }
                return parts.joined(separator: " · ")
            }
            let ago = SubscriptionDisplay.compactUpdatedAgoText(for: sub.updatedAt, english: en)
            return (en ? "Remote · " : "远程订阅 · ") + ago
        }
        return en ? "Local Config" : "本地配置"
    }
}

@MainActor
private final class SubscriptionMenuTarget: NSObject {
    var handlers: [ObjectIdentifier: @MainActor () -> Void] = [:]
    var didTriggerSelection = false

    @objc func handle(_ sender: NSMenuItem) {
        handlers[ObjectIdentifier(sender)]?()
    }
}

// MARK: - Custom Spacious Subscription Menu Item View

enum SubscriptionMenuMetrics {
    static let minMenuWidth: CGFloat = 252
    static let maxMenuWidth: CGFloat = 332
    static let outerHorizontalInset: CGFloat = 6
    static let outerVerticalInset: CGFloat = 3
    static let cardCornerRadius: CGFloat = 8
    static let cardLeadingPadding: CGFloat = 11
    static let cardTrailingPadding: CGFloat = 14
    static let cardVerticalPadding: CGFloat = 8.5
    static let checkmarkSlotWidth: CGFloat = 14
    static let checkmarkToTextSpacing: CGFloat = 10
    static let titleToSubtitleSpacing: CGFloat = 3.5
}

@MainActor
final class SubscriptionMenuItemView: NSView {
    let itemTitle: String
    let itemSubtitle: String
    let expiryTag: SubscriptionExpiryTag?
    let hasError: Bool
    let isSelected: Bool
    let isItemEnabled: Bool

    private var highlightObservation: NSKeyValueObservation?
    private var trackingAreaRef: NSTrackingArea?
    private var isPointerInside = false

    init(
        title: String,
        subtitle: String,
        expiryTag: SubscriptionExpiryTag?,
        hasError: Bool,
        isSelected: Bool,
        isEnabled: Bool,
        width: CGFloat
    ) {
        self.itemTitle = title
        self.itemSubtitle = subtitle
        self.expiryTag = expiryTag
        self.hasError = hasError
        self.isSelected = isSelected
        self.isItemEnabled = isEnabled
        let height = Self.measuredRowHeight(isSelected: isSelected)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(
            [title, expiryTag?.accessibilityLabel, subtitle].compactMap { $0 }.joined(separator: ", "))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: bounds.width, height: bounds.height)
    }

    private static func titleFont(isSelected: Bool) -> NSFont {
        .systemFont(ofSize: 13, weight: isSelected ? .semibold : .medium)
    }

    private static func subtitleFont() -> NSFont {
        .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    }

    private static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    static func measuredRowHeight(isSelected: Bool) -> CGFloat {
        let titleH = lineHeight(for: titleFont(isSelected: isSelected))
        let subH = lineHeight(for: subtitleFont())
        let cardH =
            SubscriptionMenuMetrics.cardVerticalPadding * 2
            + titleH
            + SubscriptionMenuMetrics.titleToSubtitleSpacing
            + subH
        return ceil(cardH + SubscriptionMenuMetrics.outerVerticalInset * 2)
    }

    static func preferredMenuWidth(
        items: [(title: String, subtitle: String, expiryTag: SubscriptionExpiryTag?, isSelected: Bool)]
    ) -> CGFloat {
        let subFont = subtitleFont()
        let chromeWidth =
            SubscriptionMenuMetrics.outerHorizontalInset * 2
            + SubscriptionMenuMetrics.cardLeadingPadding
            + SubscriptionMenuMetrics.checkmarkSlotWidth
            + SubscriptionMenuMetrics.checkmarkToTextSpacing
            + SubscriptionMenuMetrics.cardTrailingPadding
            + 4
        var widestText: CGFloat = 0
        for item in items {
            let tWidth = (item.title as NSString).size(
                withAttributes: [.font: titleFont(isSelected: item.isSelected)]
            ).width
            let sWidth = (item.subtitle as NSString).size(
                withAttributes: [.font: subFont]
            ).width
            let tagWidth = item.expiryTag.map { $0.width + SubscriptionExpiryTag.spacing } ?? 0
            widestText = max(widestText, tWidth + tagWidth, sWidth)
        }
        let proposed = ceil(chromeWidth + widestText)
        return min(
            SubscriptionMenuMetrics.maxMenuWidth,
            max(SubscriptionMenuMetrics.minMenuWidth, proposed)
        )
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        highlightObservation = enclosingMenuItem?.observe(\.isHighlighted, options: [.new]) {
            [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.needsDisplay = true
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isItemEnabled,
            let menuItem = enclosingMenuItem,
            let menu = menuItem.menu
        else { return }
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        _ = menuItem.target?.perform(menuItem.action, with: menuItem)
        menu.cancelTracking()
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let isHighlighted =
            isItemEnabled && ((enclosingMenuItem?.isHighlighted == true) || isPointerInside)

        let cardRect = bounds.insetBy(
            dx: SubscriptionMenuMetrics.outerHorizontalInset,
            dy: SubscriptionMenuMetrics.outerVerticalInset
        )
        let cardPath = NSBezierPath(
            roundedRect: cardRect,
            xRadius: SubscriptionMenuMetrics.cardCornerRadius,
            yRadius: SubscriptionMenuMetrics.cardCornerRadius
        )

        if isHighlighted {
            let hoverFill =
                isDark
                ? NSColor.white.withAlphaComponent(0.13)
                : NSColor(red: 0.06, green: 0.44, blue: 0.86, alpha: 0.09)
            hoverFill.setFill()
            cardPath.fill()
        } else if isSelected {
            let selectedFill =
                isDark
                ? NSColor.white.withAlphaComponent(0.075)
                : NSColor.black.withAlphaComponent(0.042)
            selectedFill.setFill()
            cardPath.fill()
        }

        let contentAlpha: CGFloat = isItemEnabled ? 1.0 : 0.45

        if isSelected {
            let accentColor =
                (isDark
                    ? NSColor(red: 0.44, green: 0.73, blue: 1.0, alpha: contentAlpha)
                    : NSColor(red: 0.06, green: 0.44, blue: 0.86, alpha: contentAlpha))
            if let baseSymbol = NSImage(
                systemSymbolName: "checkmark",
                accessibilityDescription: nil
            ),
                let configured = baseSymbol.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                        .applying(.init(hierarchicalColor: accentColor))
                )
            {
                let imgSize = configured.size
                let slotOriginX = cardRect.minX + SubscriptionMenuMetrics.cardLeadingPadding
                let iconRect = NSRect(
                    x: round(slotOriginX + (SubscriptionMenuMetrics.checkmarkSlotWidth - imgSize.width) / 2),
                    y: round(cardRect.midY - imgSize.height / 2),
                    width: imgSize.width,
                    height: imgSize.height
                )
                configured.draw(in: iconRect)
            }
        }

        let textX =
            cardRect.minX
            + SubscriptionMenuMetrics.cardLeadingPadding
            + SubscriptionMenuMetrics.checkmarkSlotWidth
            + SubscriptionMenuMetrics.checkmarkToTextSpacing
        let textMaxWidth = max(
            40,
            cardRect.maxX - SubscriptionMenuMetrics.cardTrailingPadding - textX
        )

        let tFont = Self.titleFont(isSelected: isSelected)
        let sFont = Self.subtitleFont()
        let titleH = Self.lineHeight(for: tFont)
        let subH = Self.lineHeight(for: sFont)
        let totalTextH = titleH + SubscriptionMenuMetrics.titleToSubtitleSpacing + subH
        let textTopY = round(cardRect.midY - totalTextH / 2)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let titleColor =
            isDark
            ? NSColor.white.withAlphaComponent(0.94 * contentAlpha)
            : NSColor.black.withAlphaComponent(0.88 * contentAlpha)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: tFont,
            .foregroundColor: titleColor,
            .paragraphStyle: paragraph,
        ]
        let tagWidth = expiryTag?.width ?? 0
        let titleWidth =
            expiryTag == nil
            ? textMaxWidth
            : min(
                ceil((itemTitle as NSString).size(withAttributes: titleAttrs).width),
                max(0, textMaxWidth - tagWidth - SubscriptionExpiryTag.spacing))
        (itemTitle as NSString).draw(
            in: NSRect(x: textX, y: textTopY, width: titleWidth, height: titleH),
            withAttributes: titleAttrs
        )
        if let expiryTag {
            let tagRect = NSRect(
                x: textX + titleWidth + SubscriptionExpiryTag.spacing,
                y: round(textTopY + (titleH - SubscriptionExpiryTag.height) / 2),
                width: tagWidth, height: SubscriptionExpiryTag.height)
            drawExpiryTag(expiryTag, in: tagRect, opacity: contentAlpha)
        }

        let subtitleColor: NSColor
        if hasError {
            subtitleColor =
                (isDark
                    ? NSColor(red: 1.0, green: 0.45, blue: 0.42, alpha: contentAlpha)
                    : NSColor(red: 0.84, green: 0.22, blue: 0.20, alpha: contentAlpha))
        } else {
            subtitleColor =
                isDark
                ? NSColor.white.withAlphaComponent(0.54 * contentAlpha)
                : NSColor.black.withAlphaComponent(0.48 * contentAlpha)
        }
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: sFont,
            .foregroundColor: subtitleColor,
            .paragraphStyle: paragraph,
        ]
        (itemSubtitle as NSString).draw(
            in: NSRect(
                x: textX,
                y: textTopY + titleH + SubscriptionMenuMetrics.titleToSubtitleSpacing,
                width: textMaxWidth,
                height: subH
            ),
            withAttributes: subAttrs
        )
    }

    private func drawExpiryTag(_ tag: SubscriptionExpiryTag, in rect: NSRect, opacity: CGFloat) {
        let radius = rect.height / 2
        tag.color.withAlphaComponent(SubscriptionExpiryTag.fillOpacity * opacity).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()

        let font = SubscriptionExpiryTag.font
        let textOrigin = NSPoint(
            x: rect.minX + SubscriptionExpiryTag.horizontalPadding,
            y: rect.minY + (rect.height - Self.lineHeight(for: font)) / 2)
        let textColor = isItemEnabled ? tag.color : tag.color.withAlphaComponent(opacity)
        (tag.text as NSString).draw(
            at: textOrigin, withAttributes: [.font: font, .foregroundColor: textColor])
    }
}
