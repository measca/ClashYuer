import AppKit
import QuartzCore
import SwiftUI

enum ToastStyle: Equatable, Sendable {
    case success, info, warning, error
}

struct StatusToast: Equatable, Sendable {
    var id = UUID()
    var message: String
    var style: ToastStyle = .success
}

enum FloatingToastMetrics {
    static let topMarginBelowMenuBar: CGFloat = 12
    static let screenHorizontalMargin: CGFloat = 16
    static let maxPillWidth: CGFloat = 560
    static let minPillWidth: CGFloat = 132
    static let pillHeight: CGFloat = 36
    static let horizontalShadowPad: CGFloat = 22
    static let topShadowPad: CGFloat = 14
    static let bottomShadowPad: CGFloat = 24
    static let entranceOffsetY: CGFloat = 6
    static let exitOffsetY: CGFloat = 4
}

/// Global window-independent non-activating HUD toast controller.
/// Presents `AppState.statusToast` at the top-center of the active cursor screen without requiring
/// any open `FeatureWindow` or `NSPopover`, without stealing key focus, and without changing
/// `NSApp.activationPolicy()`.
@MainActor
final class FloatingToastController: NSObject {
    private struct ObservedToastState: Equatable {
        let id: UUID
        let message: String?
        let style: ToastStyle
        let appearance: AppearanceMode
    }

    private let state: AppState
    private var panel: FloatingToastPanel?
    private var containerView: FloatingToastContainerView?
    private var hostingController: NSHostingController<FloatingToastBanner>?

    private var active = false
    private var observeGeneration: UInt64 = 0
    private var transitionGeneration: UInt64 = 0
    private var displayedToastID: UUID?
    private var displayedMessage: String?
    private var displayedStyle: ToastStyle?
    private var lastAppliedAppearance: AppearanceMode?
    private var isPresentingToast = false

    /// Returns the underlying `NSWindow` while a toast is actively shown on screen.
    var panelWindow: NSWindow? {
        guard isPresentingToast, let panel, panel.isVisible else { return nil }
        return panel
    }

    internal var hasRetainedPanelHierarchyForTesting: Bool {
        panel != nil || hostingController != nil || containerView != nil
    }

    init(state: AppState) {
        self.state = state
        super.init()
    }

    func install() {
        guard !active else { return }
        active = true
        observeGeneration &+= 1
        observeToastState(generation: observeGeneration)
    }

    func shutdown() {
        active = false
        observeGeneration &+= 1
        transitionGeneration &+= 1
        isPresentingToast = false
        displayedToastID = nil
        displayedMessage = nil
        displayedStyle = nil
        tearDownPanelHierarchy()
    }

    private func tearDownPanelHierarchy() {
        lastAppliedAppearance = nil
        containerView?.onInteractionStateChange = nil
        if let hostingController {
            hostingController.view.removeFromSuperview()
        }
        if let panel {
            panel.animationBehavior = .none
            panel.orderOut(nil)
            panel.contentView = nil
        }
        hostingController = nil
        containerView = nil
        panel = nil
    }

    /// Computes the panel frame on a given display so the visible top edge of the pill sits
    /// `topMarginBelowMenuBar` below both the menu bar and any hardware Notch safe-area cutout.
    static func targetPanelFrame(
        panelSize: NSSize,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        topSafeInset: CGFloat = 0
    ) -> NSRect {
        let safeTopY = min(visibleFrame.maxY, screenFrame.maxY - max(0, topSafeInset))
        let rawOriginX = visibleFrame.midX - panelSize.width / 2
        let minOriginX =
            visibleFrame.minX + FloatingToastMetrics.screenHorizontalMargin
            - FloatingToastMetrics.horizontalShadowPad
        let maxOriginX =
            visibleFrame.maxX - FloatingToastMetrics.screenHorizontalMargin
            + FloatingToastMetrics.horizontalShadowPad - panelSize.width
        let clampedOriginX: CGFloat
        if minOriginX <= maxOriginX {
            clampedOriginX = min(max(rawOriginX, minOriginX), maxOriginX)
        } else {
            clampedOriginX = rawOriginX
        }
        let targetOriginY =
            safeTopY
            - FloatingToastMetrics.topMarginBelowMenuBar
            + FloatingToastMetrics.topShadowPad
            - panelSize.height
        return NSRect(
            x: round(clampedOriginX),
            y: round(targetOriginY),
            width: ceil(panelSize.width),
            height: ceil(panelSize.height)
        )
    }

    /// Selects the screen currently containing the mouse pointer (using inclusive edges so clicks
    /// on the top pixel of the menu bar stay on that display), falling back to key/main screen.
    static func preferredTargetScreen(
        mouseLocation: NSPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens
    ) -> NSScreen? {
        if let cursorScreen = screens.first(where: { screen in
            let f = screen.frame
            return mouseLocation.x >= f.minX && mouseLocation.x <= f.maxX
                && mouseLocation.y >= f.minY && mouseLocation.y <= f.maxY
        }) {
            return cursorScreen
        }
        return NSApp.keyWindow?.screen ?? NSScreen.main ?? screens.first
    }

    private func observeToastState(generation: UInt64) {
        guard active, observeGeneration == generation else { return }
        let observed = withObservationTracking {
            ObservedToastState(
                id: state.activeToast?.id ?? UUID(),
                message: state.activeToast?.message,
                style: state.activeToast?.style ?? .success,
                appearance: state.settings.general.appearance
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeToastState(generation: generation)
            }
        }
        applyObservedState(observed)
    }

    private func applyObservedState(_ observed: ObservedToastState) {
        let trimmed = FloatingToastBanner.singleLineMessage(observed.message ?? "")
        guard !trimmed.isEmpty else {
            dismissPresentedToast()
            return
        }

        if lastAppliedAppearance != observed.appearance {
            lastAppliedAppearance = observed.appearance
            syncAppearance()
        }

        if isPresentingToast,
            displayedToastID == observed.id,
            displayedMessage == trimmed,
            displayedStyle == observed.style
        {
            return
        }

        presentOrUpdateToast(id: observed.id, message: trimmed, style: observed.style)
    }

    private func ensurePanelHierarchy(initialBanner: FloatingToastBanner) -> (
        panel: FloatingToastPanel,
        container: FloatingToastContainerView,
        hosting: NSHostingController<FloatingToastBanner>
    ) {
        if let panel, let containerView, let hostingController {
            hostingController.rootView = initialBanner
            return (panel, containerView, hostingController)
        }

        let hosting = NSHostingController(rootView: initialBanner)
        hosting.sceneBridgingOptions = []
        hosting.sizingOptions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor

        let container = FloatingToastContainerView(hostedView: hosting.view) { [weak self] in
            self?.state.dismissToast()
        }
        container.onInteractionStateChange = { [weak self] isHovered, isPressed in
            self?.refreshBannerInteractionState(isHovered: isHovered, isPressed: isPressed)
        }

        let newPanel = FloatingToastPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        newPanel.animationBehavior = .none
        newPanel.isFloatingPanel = true
        newPanel.level = .popUpMenu
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = false
        newPanel.isMovable = false
        newPanel.tabbingMode = .disallowed
        newPanel.isRestorable = false
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
        ]
        newPanel.contentView = container

        self.hostingController = hosting
        self.containerView = container
        self.panel = newPanel
        syncAppearance()

        return (newPanel, container, hosting)
    }

    private func syncAppearance() {
        let resolved = state.resolvedAppearance
        panel?.appearance = resolved
        containerView?.appearance = resolved
        hostingController?.view.appearance = resolved
    }

    private func refreshBannerInteractionState(isHovered: Bool, isPressed: Bool) {
        guard isPresentingToast,
            let message = displayedMessage,
            let style = displayedStyle,
            let hostingController
        else { return }
        hostingController.rootView = FloatingToastBanner(
            message: message,
            style: style,
            isHovered: isHovered,
            isPressed: isPressed
        )
    }

    private func presentOrUpdateToast(id: UUID, message: String, style: ToastStyle) {
        let wasAlreadyPresenting = isPresentingToast && (panel?.isVisible == true)
        displayedToastID = id
        displayedMessage = message
        displayedStyle = style
        isPresentingToast = true

        let banner = FloatingToastBanner(
            message: message,
            style: style,
            isHovered: containerView?.isPointerHovered ?? false,
            isPressed: false
        )
        let (panel, container, hosting) = ensurePanelHierarchy(initialBanner: banner)
        syncAppearance()
        panel.ignoresMouseEvents = false
        container.updateAccessibility(message: message)

        let targetScreen = Self.preferredTargetScreen()
        let screenFrame = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
        let topSafeInset = targetScreen?.safeAreaInsets.top ?? 0

        let effectiveMaxPillWidth = min(
            FloatingToastMetrics.maxPillWidth,
            max(220, visibleFrame.width - FloatingToastMetrics.screenHorizontalMargin * 2)
        )
        let maxPanelWidth = effectiveMaxPillWidth + FloatingToastMetrics.horizontalShadowPad * 2
        let minPanelWidth =
            FloatingToastMetrics.minPillWidth + FloatingToastMetrics.horizontalShadowPad * 2
        let idealSingleLine = hosting.sizeThatFits(in: NSSize(width: 4096, height: 96))
        let fixedPanelHeight =
            FloatingToastMetrics.pillHeight
            + FloatingToastMetrics.topShadowPad
            + FloatingToastMetrics.bottomShadowPad
        let panelSize = NSSize(
            width: min(maxPanelWidth, max(minPanelWidth, ceil(idealSingleLine.width) + 4)),
            height: fixedPanelHeight
        )

        let targetFrame = Self.targetPanelFrame(
            panelSize: panelSize,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            topSafeInset: topSafeInset
        )

        transitionGeneration &+= 1
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !wasAlreadyPresenting {
            let startFrame =
                reduceMotion
                ? targetFrame
                : targetFrame.offsetBy(dx: 0, dy: FloatingToastMetrics.entranceOffsetY)
            panel.alphaValue = 0
            panel.setFrame(startFrame, display: false)
            container.frame = NSRect(origin: .zero, size: startFrame.size)
            hosting.view.frame = container.bounds
            container.layoutSubtreeIfNeeded()
            container.updateTrackingAreas()
            panel.displayIfNeeded()
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.0, 1.0)
                panel.animator().alphaValue = 1
                if !reduceMotion {
                    panel.animator().setFrame(targetFrame, display: true)
                }
            }
        } else {
            container.frame = NSRect(origin: .zero, size: targetFrame.size)
            hosting.view.frame = container.bounds
            container.layoutSubtreeIfNeeded()
            container.updateTrackingAreas()
            panel.displayIfNeeded()
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.0, 1.0)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(targetFrame, display: true)
            }
        }
    }

    private func dismissPresentedToast() {
        guard isPresentingToast else { return }
        isPresentingToast = false
        displayedToastID = nil
        displayedMessage = nil
        displayedStyle = nil
        containerView?.resetInteractionState()

        guard let panel, panel.isVisible else {
            tearDownPanelHierarchy()
            return
        }
        panel.ignoresMouseEvents = true

        transitionGeneration &+= 1
        let dismissGen = transitionGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let exitFrame =
            reduceMotion
            ? panel.frame
            : panel.frame.offsetBy(dx: 0, dy: FloatingToastMetrics.exitOffsetY)

        let exitDuration: TimeInterval = 0.14
        NSAnimationContext.runAnimationGroup { context in
            context.duration = exitDuration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.0, 1.0, 1.0)
            panel.animator().alphaValue = 0
            if !reduceMotion {
                panel.animator().setFrame(exitFrame, display: true)
            }
        }
        // Window animations can pause when the display sleeps. Release the host on the main queue
        // after the exit interval even if AppKit has not delivered an animation completion.
        DispatchQueue.main.asyncAfter(deadline: .now() + exitDuration) { [weak self] in
            guard let self, self.transitionGeneration == dismissGen, !self.isPresentingToast else { return }
            self.tearDownPanelHierarchy()
        }
    }
}

// MARK: - Non-Activating NSPanel & Hit-Filtered Container

@MainActor
private final class FloatingToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FloatingToastContainerView: NSView {
    private let hostedView: NSView
    private let onDismiss: @MainActor () -> Void
    var onInteractionStateChange: (@MainActor (_ isHovered: Bool, _ isPressed: Bool) -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private(set) var isPointerHovered = false
    private var isPointerPressed = false

    init(hostedView: NSView, onDismiss: @escaping @MainActor () -> Void) {
        self.hostedView = hostedView
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        hostedView.translatesAutoresizingMaskIntoConstraints = true
        hostedView.autoresizingMask = [.width, .height]
        addSubview(hostedView)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var pillHitRect: NSRect {
        let width = max(0, bounds.width - FloatingToastMetrics.horizontalShadowPad * 2)
        let height = max(
            0,
            bounds.height - FloatingToastMetrics.topShadowPad - FloatingToastMetrics.bottomShadowPad
        )
        return NSRect(
            x: FloatingToastMetrics.horizontalShadowPad,
            y: FloatingToastMetrics.bottomShadowPad,
            width: width,
            height: height
        )
    }

    func updateAccessibility(message: String) {
        setAccessibilityLabel(message)
    }

    func resetInteractionState() {
        isPointerHovered = false
        isPointerPressed = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview != nil ? convert(point, from: superview) : point
        return pillHitRect.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: pillHitRect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isPointerHovered else { return }
        isPointerHovered = true
        onInteractionStateChange?(isPointerHovered, isPointerPressed)
    }

    override func mouseExited(with event: NSEvent) {
        guard isPointerHovered || isPointerPressed else { return }
        isPointerHovered = false
        isPointerPressed = false
        onInteractionStateChange?(false, false)
    }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        guard pillHitRect.contains(loc) else { return }
        isPointerPressed = true
        onInteractionStateChange?(isPointerHovered, true)
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let inside = pillHitRect.contains(loc)
        if inside != isPointerPressed {
            isPointerPressed = inside
            onInteractionStateChange?(isPointerHovered, isPointerPressed)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPointerPressed
        isPointerPressed = false
        onInteractionStateChange?(isPointerHovered, false)
        let loc = convert(event.locationInWindow, from: nil)
        if wasPressed && pillHitRect.contains(loc) {
            onDismiss()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onDismiss()
        return true
    }
}

// MARK: - SwiftUI Floating Toast Pill View

@MainActor
struct FloatingToastBanner: View {
    let message: String
    let style: ToastStyle
    var isHovered: Bool = false
    var isPressed: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    init(
        message: String,
        style: ToastStyle,
        isHovered: Bool = false,
        isPressed: Bool = false
    ) {
        self.message = Self.singleLineMessage(message)
        self.style = style
        self.isHovered = isHovered
        self.isPressed = isPressed
    }

    static func singleLineMessage(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private var iconSpec: (symbol: String, color: Color) {
        switch style {
        case .success:
            return (
                "checkmark.circle.fill",
                colorScheme == .dark
                    ? Color(red: 0.25, green: 0.85, blue: 0.56)
                    : Color(red: 0.11, green: 0.65, blue: 0.33)
            )
        case .info:
            return ("info.circle.fill", AppTheme.accent(for: colorScheme))
        case .warning:
            return (
                "exclamationmark.triangle.fill",
                colorScheme == .dark
                    ? Color(red: 1.0, green: 0.71, blue: 0.26)
                    : Color(red: 0.88, green: 0.51, blue: 0.05)
            )
        case .error:
            return (
                "xmark.circle.fill",
                colorScheme == .dark
                    ? Color(red: 1.0, green: 0.39, blue: 0.39)
                    : Color(red: 0.86, green: 0.20, blue: 0.20)
            )
        }
    }

    private var surfaceOverlayTint: Color {
        if colorScheme == .dark {
            return Color(white: isHovered ? 0.19 : 0.15).opacity(0.78)
        } else {
            return Color.white.opacity(isHovered ? 0.88 : 0.82)
        }
    }

    private var borderStrokeColor: Color {
        switch style {
        case .error:
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.42, blue: 0.42).opacity(0.32)
                : Color(red: 0.86, green: 0.20, blue: 0.20).opacity(0.20)
        case .warning:
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.72, blue: 0.28).opacity(0.28)
                : Color(red: 0.88, green: 0.51, blue: 0.05).opacity(0.18)
        case .success, .info:
            return colorScheme == .dark
                ? Color.white.opacity(isHovered ? 0.20 : 0.14)
                : Color.black.opacity(isHovered ? 0.12 : 0.08)
        }
    }

    var body: some View {
        let icon = iconSpec
        let outerShape = Capsule(style: .continuous)
        let innerShape = Capsule(style: .continuous)

        HStack(spacing: 8) {
            Image(systemName: icon.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(icon.color)
            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, 13)
        .padding(.trailing, 15)
        .frame(height: FloatingToastMetrics.pillHeight)
        .background {
            outerShape
                .fill(borderStrokeColor)
                .overlay {
                    innerShape
                        .fill(.regularMaterial)
                        .overlay {
                            innerShape.fill(surfaceOverlayTint)
                        }
                        .padding(1)
                }
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.42 : 0.12),
                    radius: 12,
                    x: 0,
                    y: 5
                )
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.22 : 0.05),
                    radius: 2.5,
                    x: 0,
                    y: 1
                )
        }
        .scaleEffect(isPressed ? 0.98 : 1.0)
        .animation(.easeOut(duration: 0.10), value: isPressed)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .padding(.horizontal, FloatingToastMetrics.horizontalShadowPad)
        .padding(.top, FloatingToastMetrics.topShadowPad)
        .padding(.bottom, FloatingToastMetrics.bottomShadowPad)
    }
}
