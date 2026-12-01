import AppKit
import ImageIO
import Observation
import SwiftUI

@MainActor
final class StatusItemContentView: NSView {
    private var style: MenuDisplayMode = .iconAndSpeed
    private var coreState: CoreRunState = .stopped
    private var systemProxyEnabled = false
    private var tunEnabledFallback = false
    private var traffic: TrafficSample = .zero

    var onLeftClick: (@MainActor () -> Void)?
    var onRightClick: (@MainActor () -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { toolTip ?? "ClashYuer" }

    override func accessibilityPerformPress() -> Bool {
        onLeftClick?()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?()
        } else {
            onLeftClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    private var lastRenderedIconName: String?
    private var lastRenderedIconAlpha: CGFloat = -1
    private var lastRenderedUpText: String?
    private var lastRenderedDownText: String?
    private weak var hostStatusButton: NSStatusBarButton?

    private static let templateCanvasHeight: CGFloat = 18.0
    private static let maxTemplateCacheEntries = 32
    private static var iconCache: [String: NSImage] = [:]
    private static var templateImageCache: [String: NSImage] = [:]
    private static var templateImageCacheOrder: [String] = []
    private static var tintedIconCache: [String: NSImage] = [:]
    private static let arrowFont = NSFont.systemFont(ofSize: 7.5, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 8.2, weight: .medium)
    private static let rightAlignedStyle: NSMutableParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .right
        p.lineBreakMode = .byTruncatingTail
        return p
    }()
    private static let cachedArrowMetrics:
        (
            width: CGFloat, lineHeight: CGFloat, lineStep: CGFloat, valueTopInset: CGFloat,
            visibleInkHeight: CGFloat, arrowOffsetY: CGFloat
        ) = {
            let sampleAttrs: [NSAttributedString.Key: Any] = [
                .font: valueFont, .paragraphStyle: rightAlignedStyle,
            ]
            let arrowAttrs: [NSAttributedString.Key: Any] = [.font: arrowFont]
            let sampleH = ("0 B/s" as NSString).size(withAttributes: sampleAttrs).height
            let lineHeight = ceil(sampleH)
            let lineStep = lineHeight - 1.5
            let valueTopInset = valueFont.ascender - valueFont.capHeight
            let visibleInkHeight = lineStep + valueFont.capHeight
            let upArrow = "↑" as NSString
            let arrowBounds = upArrow.boundingRect(
                with: NSSize(width: 20, height: 20), options: [.usesLineFragmentOrigin],
                attributes: arrowAttrs)
            let arrowSize = upArrow.size(withAttributes: arrowAttrs)
            let arrowTopInset =
                arrowFont.ascender - (arrowBounds.maxY > 0 ? arrowBounds.maxY : arrowFont.capHeight)
            let arrowVisibleH = arrowBounds.height > 0 ? arrowBounds.height : arrowFont.capHeight
            let valueLineInkMid = valueTopInset + valueFont.capHeight / 2.0
            let arrowLineInkMid = max(0, arrowTopInset) + arrowVisibleH / 2.0
            let arrowOffsetY =
                round(
                    (valueLineInkMid - arrowLineInkMid + (arrowSize.height - arrowVisibleH) * 0.15 + 0.5)
                        * 2.0) / 2.0
            return (
                ceil(arrowSize.width), lineHeight, lineStep, valueTopInset, visibleInkHeight, arrowOffsetY
            )
        }()

    override var intrinsicContentSize: NSSize {
        switch style {
        case .speedOnly: NSSize(width: 52, height: NSStatusBar.system.thickness)
        case .iconAndSpeed: NSSize(width: 72, height: NSStatusBar.system.thickness)
        case .iconOnly: NSSize(width: 24, height: NSStatusBar.system.thickness)
        }
    }

    static func templateCanvasSize(for style: MenuDisplayMode) -> NSSize {
        switch style {
        case .speedOnly: NSSize(width: 46, height: templateCanvasHeight)
        case .iconAndSpeed: NSSize(width: 66, height: templateCanvasHeight)
        case .iconOnly: NSSize(width: 18, height: templateCanvasHeight)
        }
    }

    func attachToStatusBarButton(_ button: NSStatusBarButton) {
        hostStatusButton = button
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        syncHostButtonImage()
        needsDisplay = false
    }

    func detachFromStatusBarButton() {
        hostStatusButton?.image = nil
        hostStatusButton = nil
    }

    func update(
        style: MenuDisplayMode,
        coreState: CoreRunState,
        systemProxyEnabled: Bool = false,
        tunEnabledFallback: Bool = false,
        traffic: TrafficSample
    ) {
        let spec = Self.iconSpec(
            coreState: coreState,
            systemProxyEnabled: systemProxyEnabled,
            tunEnabledFallback: tunEnabledFallback)
        let upText = style == .iconOnly ? "" : L10n.formatCompactRate(traffic.uploadBytesPerSec)
        let downText = style == .iconOnly ? "" : L10n.formatCompactRate(traffic.downloadBytesPerSec)

        let sizeChanged = self.style != style
        let visualChanged =
            sizeChanged
            || lastRenderedIconName != spec.name
            || lastRenderedIconAlpha != spec.alpha
            || lastRenderedUpText != upText
            || lastRenderedDownText != downText

        self.style = style
        self.coreState = coreState
        self.systemProxyEnabled = systemProxyEnabled
        self.tunEnabledFallback = tunEnabledFallback
        self.traffic = traffic
        guard visualChanged else { return }

        lastRenderedIconName = spec.name
        lastRenderedIconAlpha = spec.alpha
        lastRenderedUpText = upText
        lastRenderedDownText = downText
        if sizeChanged { invalidateIntrinsicContentSize() }
        if hostStatusButton != nil {
            syncHostButtonImage()
        } else {
            needsDisplay = true
        }
    }

    func updateTraffic(_ traffic: TrafficSample) {
        self.traffic = traffic
        guard style != .iconOnly else { return }
        let upText = L10n.formatCompactRate(traffic.uploadBytesPerSec)
        let downText = L10n.formatCompactRate(traffic.downloadBytesPerSec)
        guard lastRenderedUpText != upText || lastRenderedDownText != downText else { return }
        lastRenderedUpText = upText
        lastRenderedDownText = downText
        if hostStatusButton != nil {
            syncHostButtonImage()
        } else {
            needsDisplay = true
        }
    }

    private func syncHostButtonImage() {
        guard let button = hostStatusButton else { return }
        let spec = Self.iconSpec(
            coreState: coreState,
            systemProxyEnabled: systemProxyEnabled,
            tunEnabledFallback: tunEnabledFallback)
        let upText =
            style == .iconOnly
            ? ""
            : (lastRenderedUpText ?? L10n.formatCompactRate(traffic.uploadBytesPerSec))
        let downText =
            style == .iconOnly
            ? ""
            : (lastRenderedDownText ?? L10n.formatCompactRate(traffic.downloadBytesPerSec))
        button.image = Self.makeTemplateStatusImage(
            style: style,
            spec: spec,
            upText: upText,
            downText: downText)
    }

    /// Resolves the 5-state monochrome Curly Cocoa icon asset and opacity:
    /// - Stopped/Failed: sleeping hollow outline (0.50 alpha)
    /// - Running Idle (neither Proxy nor TUN): awake hollow outline (1.0 alpha)
    /// - System Proxy Only: solid silhouette
    /// - TUN Only: solid silhouette + hollow cutout "T" badge
    /// - System Proxy + TUN Both: solid silhouette + hollow cutout "T+" badge
    static func iconSpec(
        coreState: CoreRunState,
        systemProxyEnabled: Bool,
        tunEnabledFallback: Bool = false
    ) -> (name: String, alpha: CGFloat) {
        let tunOn: Bool
        switch coreState {
        case .running(let info):
            tunOn = info.tunEnabled
        case .starting:
            tunOn = tunEnabledFallback
        case .stopped, .stopping, .failed:
            return ("ClashYuerStopped", 0.50)
        }
        switch (systemProxyEnabled, tunOn) {
        case (true, true): return ("ClashYuerTunProxy", 1.0)
        case (false, true): return ("ClashYuerTun", 1.0)
        case (true, false): return ("ClashYuerRunning", 1.0)
        case (false, false): return ("ClashYuerIdle", 1.0)
        }
    }

    /// Builds a scale-independent native `isTemplate = true` `NSImage` backed by explicit `1x` + `2x`
    /// `deviceRGB` bitmaps (without `NSCustomImageRep` closures or `sRGB` ICC `ColorSyncTransform` churn)
    /// so switching focus across mixed-DPI (`2x` Retina Notch + `1x` 1080p) displays never shifts coordinates.
    static func makeTemplateStatusImage(
        style: MenuDisplayMode,
        spec: (name: String, alpha: CGFloat),
        upText: String,
        downText: String
    ) -> NSImage {
        let cacheKey =
            "\(style.rawValue)|\(spec.name)|\(Int((spec.alpha * 100).rounded()))|\(upText)|\(downText)"
        if let cached = templateImageCache[cacheKey] {
            return cached
        }

        let canvas = templateCanvasSize(for: style)
        let img = NSImage(size: canvas)
        for scale: CGFloat in [1.0, 2.0] {
            if let rep = renderTemplateStatusBitmapRep(
                canvas: canvas,
                scale: scale,
                style: style,
                spec: spec,
                upText: upText,
                downText: downText)
            {
                img.addRepresentation(rep)
            }
        }
        img.isTemplate = true

        if templateImageCache.count >= maxTemplateCacheEntries,
            let oldestKey = templateImageCacheOrder.first
        {
            templateImageCacheOrder.removeFirst()
            templateImageCache.removeValue(forKey: oldestKey)
        }
        templateImageCache[cacheKey] = img
        templateImageCacheOrder.append(cacheKey)
        return img
    }

    private static func renderTemplateStatusBitmapRep(
        canvas: NSSize,
        scale: CGFloat,
        style: MenuDisplayMode,
        spec: (name: String, alpha: CGFloat),
        upText: String,
        downText: String
    ) -> NSBitmapImageRep? {
        let pixelW = max(1, Int(ceil(canvas.width * scale)))
        let pixelH = max(1, Int(ceil(canvas.height * scale)))
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelW,
                pixelsHigh: pixelH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: pixelW * 4,
                bitsPerPixel: 32
            ),
            let baseCtx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext
        else { return nil }
        rep.size = canvas
        baseCtx.clear(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        baseCtx.saveGState()
        baseCtx.translateBy(x: 0, y: CGFloat(pixelH))
        baseCtx.scaleBy(x: scale, y: -scale)
        let flippedCtx = NSGraphicsContext(cgContext: baseCtx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flippedCtx
        drawStatusCanvas(
            in: NSRect(origin: .zero, size: canvas),
            horizontalPad: 0.5,
            style: style,
            spec: spec,
            upText: upText,
            downText: downText,
            foregroundColor: .black,
            scaleHint: nil)
        NSGraphicsContext.restoreGraphicsState()
        baseCtx.restoreGState()
        return rep
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // Live `NSStatusItem` renders natively through `statusItem.button?.image` (`hostStatusButton != nil`).
        // Standalone `StatusItemContentView` instances (e.g. offscreen snapshot tests) draw directly here.
        guard hostStatusButton == nil else { return }
        let spec = Self.iconSpec(
            coreState: coreState,
            systemProxyEnabled: systemProxyEnabled,
            tunEnabledFallback: tunEnabledFallback)
        let upText =
            style == .iconOnly
            ? ""
            : (lastRenderedUpText ?? L10n.formatCompactRate(traffic.uploadBytesPerSec))
        let downText =
            style == .iconOnly
            ? ""
            : (lastRenderedDownText ?? L10n.formatCompactRate(traffic.downloadBytesPerSec))
        let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        Self.drawStatusCanvas(
            in: bounds,
            horizontalPad: 3.5,
            style: style,
            spec: spec,
            upText: upText,
            downText: downText,
            foregroundColor: .labelColor,
            scaleHint: scale)
    }

    private static func drawStatusCanvas(
        in canvasBounds: NSRect,
        horizontalPad: CGFloat,
        style: MenuDisplayMode,
        spec: (name: String, alpha: CGFloat),
        upText: String,
        downText: String,
        foregroundColor: NSColor,
        scaleHint: CGFloat?
    ) {
        let iconSlotWidth: CGFloat = 16.0
        var textMinX = horizontalPad
        NSGraphicsContext.current?.imageInterpolation = .high

        if style != .speedOnly {
            if let image = icon(named: spec.name)
                ?? NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            {
                let targetHeight: CGFloat = 15.0
                let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1.0
                let drawWidth = min(17.0, targetHeight * aspect)
                let drawHeight = drawWidth / max(aspect, 0.01)
                // Scale-invariant point coordinates: never branch on `backingScaleFactor` so
                // `1x` and `2x` displays render at identical logical positions.
                let iconX =
                    style == .iconOnly
                    ? (canvasBounds.width - drawWidth) / 2.0
                    : horizontalPad + (iconSlotWidth - drawWidth) / 2.0
                let iconY = (canvasBounds.height - drawHeight) / 2.0
                let iconRect = NSRect(x: iconX, y: iconY, width: drawWidth, height: drawHeight)

                if let scale = scaleHint {
                    let isDark =
                        NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    let tintKey =
                        "\(spec.name)-\(isDark ? "d" : "l")-\(Int(spec.alpha * 100))-\(Int((scale * 100).rounded()))-\(Int(drawWidth * 10))x\(Int(drawHeight * 10))"
                    let tinted: NSImage
                    if let cached = tintedIconCache[tintKey] {
                        tinted = cached
                    } else if let rendered = renderTintedBitmap(
                        source: image,
                        size: NSSize(width: drawWidth, height: drawHeight),
                        scale: scale,
                        tint: foregroundColor.withAlphaComponent(spec.alpha))
                    {
                        if tintedIconCache.count >= 10 {
                            tintedIconCache.removeAll(keepingCapacity: false)
                        }
                        tintedIconCache[tintKey] = rendered
                        tinted = rendered
                    } else {
                        tinted = image
                    }
                    tinted.draw(in: iconRect)
                } else {
                    image.draw(
                        in: iconRect,
                        from: .zero,
                        operation: .sourceOver,
                        fraction: spec.alpha,
                        respectFlipped: true,
                        hints: nil)
                }
            }
            textMinX = horizontalPad + iconSlotWidth + 3.5
        }

        if style != .iconOnly {
            let m = cachedArrowMetrics
            let arrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: foregroundColor.withAlphaComponent(0.72),
            ]
            let valueAttrs: [NSAttributedString.Key: Any] = [
                .font: valueFont,
                .foregroundColor: foregroundColor,
                .paragraphStyle: rightAlignedStyle,
            ]
            let rightEdge = canvasBounds.width - horizontalPad
            let topY =
                round((((canvasBounds.height - m.visibleInkHeight) / 2.0) - m.valueTopInset) * 2.0) / 2.0

            ("↑" as NSString).draw(
                at: NSPoint(x: textMinX, y: topY + m.arrowOffsetY), withAttributes: arrowAttrs)
            ("↓" as NSString).draw(
                at: NSPoint(x: textMinX, y: topY + m.lineStep + m.arrowOffsetY), withAttributes: arrowAttrs)

            let valueMinX = textMinX + m.width + 1.5
            let maxValueWidth = max(14, rightEdge - valueMinX)

            (upText as NSString).draw(
                in: NSRect(x: valueMinX, y: topY, width: maxValueWidth, height: m.lineHeight),
                withAttributes: valueAttrs)
            (downText as NSString).draw(
                in: NSRect(x: valueMinX, y: topY + m.lineStep, width: maxValueWidth, height: m.lineHeight),
                withAttributes: valueAttrs)
        }
    }

    private static func renderTintedBitmap(source: NSImage, size: NSSize, scale: CGFloat, tint: NSColor)
        -> NSImage?
    {
        let pixelW = max(1, Int(ceil(size.width * scale)))
        let pixelH = max(1, Int(ceil(size.height * scale)))
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelW,
                pixelsHigh: pixelH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        else { return nil }
        rep.size = size
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        let rect = NSRect(origin: .zero, size: size)
        source.draw(in: rect)
        tint.set()
        rect.fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        return img
    }

    /// Loads and pre-rasterizes bundled status bar PNGs once at target `1x` + `2x` sizes in `deviceRGB`,
    /// stripping embedded `sRGB` ICC profiles and releasing `ImageIO` full-size readers immediately.
    private static func icon(named name: String) -> NSImage? {
        if let cached = iconCache[name] { return cached }
        guard let prebaked = loadPrebakedDeviceRGBIcon(named: name) else { return nil }
        iconCache[name] = prebaked
        return prebaked
    }

    private static func loadPrebakedDeviceRGBIcon(named name: String) -> NSImage? {
        let noCacheOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        var rawCGImage: CGImage?
        if let url = AppResources.bundle.url(forResource: name, withExtension: "png"),
            let src = CGImageSourceCreateWithURL(url as CFURL, noCacheOpts as CFDictionary)
        {
            rawCGImage = CGImageSourceCreateImageAtIndex(src, 0, noCacheOpts as CFDictionary)
        }
        if rawCGImage == nil, let fallback = L10n.image(named: name) {
            rawCGImage = fallback.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let cgImg = rawCGImage, cgImg.width > 0, cgImg.height > 0 else {
            return L10n.image(named: name)
        }

        let targetHeight: CGFloat = 15.0
        let aspect = CGFloat(cgImg.width) / CGFloat(cgImg.height)
        let drawWidth = min(17.0, targetHeight * aspect)
        let drawHeight = drawWidth / max(aspect, 0.01)
        let logicalSize = NSSize(width: drawWidth, height: drawHeight)

        let out = NSImage(size: logicalSize)
        for scale: CGFloat in [1.0, 2.0] {
            let pxW = max(1, Int(ceil(logicalSize.width * scale)))
            let pxH = max(1, Int(ceil(logicalSize.height * scale)))
            guard
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: pxW,
                    pixelsHigh: pxH,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: pxW * 4,
                    bitsPerPixel: 32
                ),
                let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext
            else { continue }
            rep.size = logicalSize
            ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.interpolationQuality = .high
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: CGFloat(pxW), height: CGFloat(pxH)))
            out.addRepresentation(rep)
        }
        return out.representations.isEmpty ? L10n.image(named: name) : out
    }

    static func purgeCaches() {
        templateImageCache.removeAll(keepingCapacity: false)
        templateImageCacheOrder.removeAll(keepingCapacity: false)
        tintedIconCache.removeAll(keepingCapacity: false)
        iconCache.removeAll(keepingCapacity: false)
    }
}

@MainActor
private struct PopoverRootContainerView: View {
    let isPresented: Bool
    let content: NodesPanelView?

    var body: some View {
        if isPresented, let content {
            content
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }
}

@MainActor
public final class StatusBarController: NSObject, NSPopoverDelegate, NSMenuDelegate {
    private let state: AppState
    private let windows: WindowManager
    private let auxiliaryWindowsProvider: (@MainActor () -> [NSWindow])?
    private let onQuit: @MainActor () -> Void

    private var statusItem: NSStatusItem?
    private let contentView = StatusItemContentView()
    private var popover: NSPopover?
    private var hostingController: NSHostingController<PopoverRootContainerView>?
    private let sidePanel = ProxyGroupSidePanelController()
    private var popoverOpenedAt: ContinuousClock.Instant?
    private var globalDismissMonitor: Any?
    private var localDismissMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var resignRecheckTask: Task<Void, Never>?
    private var openPopoverTask: Task<Void, Never>?
    private var openGeneration: UInt64 = 0
    private var isTrackingContextMenu = false
    private var active = false
    private var chromeObserveGeneration: UInt64 = 0
    private var lastObservedMenuDisplay: MenuDisplayMode?
    private var lastObservedAppearance: AppearanceMode?

    public init(
        state: AppState,
        windows: WindowManager,
        auxiliaryWindowsProvider: (@MainActor () -> [NSWindow])? = nil,
        onQuit: @escaping @MainActor () -> Void
    ) {
        self.state = state
        self.windows = windows
        self.auxiliaryWindowsProvider = auxiliaryWindowsProvider
        self.onQuit = onQuit
        super.init()
    }

    public func install() {
        guard statusItem == nil else { return }
        contentView.update(
            style: state.generalSettings.menuDisplay,
            coreState: state.coreState,
            systemProxyEnabled: state.systemProxySettings.enabled,
            tunEnabledFallback: state.tunEnabledPreference,
            traffic: state.traffic)
        contentView.onLeftClick = { [weak self] in
            self?.togglePopover()
        }
        contentView.onRightClick = { [weak self] in
            self?.showContextMenu()
        }
        let item = NSStatusBar.system.statusItem(withLength: contentView.intrinsicContentSize.width)
        if let button = item.button {
            contentView.attachToStatusBarButton(button)
            contentView.frame = button.bounds
            contentView.autoresizingMask = [.width, .height]
            button.addSubview(contentView)
            // StatusItemContentView acts as a transparent mouseDown / rightMouseDown hit overlay while
            // `button.image` (`isTemplate = true`) is rendered natively by `NSStatusBarButtonCell`.
            button.target = nil
            button.action = nil
        }
        statusItem = item
        active = true
        state.releaseIdlePopoverDataWhenHidden = true
        chromeObserveGeneration &+= 1
        state.telemetry.onTrafficChanged = { [weak self] sample in
            guard let self, self.active else { return }
            if self.state.generalSettings.menuDisplay != .iconOnly {
                self.contentView.updateTraffic(sample)
            }
        }
        observeChromeState(generation: chromeObserveGeneration)
    }

    public func shutdown() {
        active = false
        state.releaseIdlePopoverDataWhenHidden = false
        chromeObserveGeneration &+= 1
        state.telemetry.onTrafficChanged = nil
        contentView.onLeftClick = nil
        contentView.onRightClick = nil
        contentView.detachFromStatusBarButton()
        StatusItemContentView.purgeCaches()
        closePopover()
        state.releasePopoverTransientData()
        if let pop = popover {
            let popWindow = pop.contentViewController?.view.window
            popWindow?.animationBehavior = .none
            popWindow?.orderOut(nil)
            pop.contentViewController = nil
            pop.delegate = nil
        }
        hostingController = nil
        popover = nil
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    public func closePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
        }
        resetPopoverState()
    }

    public func popoverDidClose(_ notification: Notification) {
        resetPopoverState()
    }

    private func resetPopoverState() {
        openGeneration &+= 1
        openPopoverTask?.cancel()
        openPopoverTask = nil
        sidePanel.close()
        removeDismissMonitors()
        popoverOpenedAt = nil
        let wasVisible = state.isPopoverVisible
        state.isPopoverVisible = false
        statusItem?.button?.highlight(false)
        // Reuse the single `NSPopover` + `NSHostingController` shell across clicks so macOS 26 never
        // accumulates orphaned `NSGlassView` / `RenderBox` `IOSurface` buffers, while unmounting
        // `NodesPanelView` and purging transient `proxyGroups` / group icons immediately on close.
        if hostingController?.rootView.isPresented == true {
            hostingController?.rootView = PopoverRootContainerView(isPresented: false, content: nil)
        }
        if wasVisible {
            state.releasePopoverTransientData()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]) { [weak self] _ in
            let mouseLoc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.isPopoverShown, !self.sidePanel.isTrackingNativeMenu else { return }
                if let btnFrame = self.statusItem?.button?.window?.frame, btnFrame.contains(mouseLoc) {
                    return
                }
                if let popFrame = self.popover?.contentViewController?.view.window?.frame,
                    popFrame.contains(mouseLoc)
                {
                    return
                }
                let auxWins = self.auxiliaryWindowsProvider?() ?? []
                if auxWins.contains(where: { win in
                    guard win.frame.contains(mouseLoc) else { return false }
                    let winPt = win.convertPoint(fromScreen: mouseLoc)
                    return win.contentView?.hitTest(winPt) != nil
                }) {
                    return
                }
                self.closePopover()
            }
        }

        localDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown,
        ]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalPopoverEvent(event)
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleResignSignal()
            }
        }
    }

    private func handleResignSignal() {
        guard !sidePanel.isTrackingNativeMenu, let openedAt = popoverOpenedAt else {
            return
        }
        let auxWins = auxiliaryWindowsProvider?() ?? []
        if auxWins.contains(where: { $0.isVisible && $0.isKeyWindow }) {
            return
        }
        if openedAt.duration(to: .now) >= .milliseconds(200) {
            closePopover()
        } else {
            resignRecheckTask?.cancel()
            resignRecheckTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self, self.isPopoverShown,
                    !self.sidePanel.isTrackingNativeMenu
                else { return }
                let recheckedAuxWins = self.auxiliaryWindowsProvider?() ?? []
                if recheckedAuxWins.contains(where: { $0.isVisible && $0.isKeyWindow }) {
                    return
                }
                let popWin = self.popover?.contentViewController?.view.window
                if !NSApp.isActive || popWin?.isKeyWindow == false {
                    self.closePopover()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        resignRecheckTask?.cancel()
        resignRecheckTask = nil
        if let globalDismissMonitor {
            NSEvent.removeMonitor(globalDismissMonitor)
            self.globalDismissMonitor = nil
        }
        if let localDismissMonitor {
            NSEvent.removeMonitor(localDismissMonitor)
            self.localDismissMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    private func statusBarTooltip(
        language: AppLanguage,
        coreState: CoreRunState,
        hasCoreInstallation: Bool,
        mode: CoreMode,
        proxyOn: Bool,
        tunEnabledFallback: Bool
    ) -> String {
        let en = language == .english
        let tunOn: Bool
        switch coreState {
        case .running(let info):
            tunOn = info.tunEnabled
        case .starting:
            tunOn = tunEnabledFallback
        case .stopped, .stopping, .failed:
            if !hasCoreInstallation {
                return en ? "ClashYuer · No Core Installed" : "ClashYuer · 未安装内核"
            }
            return en ? "ClashYuer · Stopped" : "ClashYuer · 未运行"
        }
        let modeText: String =
            switch mode {
            case .rule: en ? "Rule" : "规则"
            case .global: en ? "Global" : "全局"
            case .direct: en ? "Direct" : "直连"
            }
        let takeover: String =
            switch (proxyOn, tunOn) {
            case (true, true): en ? "System Proxy + TUN" : "系统代理 + TUN"
            case (false, true): "TUN"
            case (true, false): en ? "System Proxy" : "系统代理"
            case (false, false): en ? "Standby" : "待机（未接管）"
            }
        return "ClashYuer · \(modeText) · \(takeover)"
    }

    /// Observes low-frequency chrome properties (language, appearance, mode, core/proxy state)
    /// completely decoupled from 1Hz network speed updates.
    private func observeChromeState(generation: UInt64) {
        guard active, chromeObserveGeneration == generation else { return }
        let observed = withObservationTracking {
            let general = state.generalSettings
            let currentCoreState = state.coreState
            let currentProxyOn = state.systemProxySettings.enabled
            let currentMode = state.activeMode
            let currentTunFallback = state.tunEnabledPreference
            let hasCore = state.selectedInstallation != nil
            return (
                general.menuDisplay, general.language, general.appearance, currentCoreState, currentProxyOn,
                currentMode, currentTunFallback, hasCore
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeChromeState(generation: generation)
            }
        }
        contentView.update(
            style: observed.0,
            coreState: observed.3,
            systemProxyEnabled: observed.4,
            tunEnabledFallback: observed.6,
            traffic: observed.0 == .iconOnly ? .zero : state.traffic)

        let tip = statusBarTooltip(
            language: observed.1,
            coreState: observed.3,
            hasCoreInstallation: observed.7,
            mode: observed.5,
            proxyOn: observed.4,
            tunEnabledFallback: observed.6)
        if statusItem?.button?.toolTip != tip {
            statusItem?.button?.toolTip = tip
        }
        if lastObservedMenuDisplay != observed.0 {
            lastObservedMenuDisplay = observed.0
            statusItem?.length = contentView.intrinsicContentSize.width
        }
        if lastObservedAppearance != observed.2 {
            lastObservedAppearance = observed.2
            let resolved = state.resolvedAppearance
            popover?.appearance = resolved
            popover?.contentViewController?.view.appearance = resolved
            popover?.contentViewController?.view.window?.appearance = resolved
        }
    }

    var activePopoverWindowFrame: NSRect? { popover?.contentViewController?.view.window?.frame }
    var activePopoverWindow: NSWindow? { popover?.contentViewController?.view.window }
    var statusButtonWindowFrame: NSRect? { statusItem?.button?.window?.frame }
    var isPopoverShown: Bool { popover?.isShown == true }
    var sidePanelController: ProxyGroupSidePanelController { sidePanel }
    internal var activePopoverIdentifierForTesting: ObjectIdentifier? { popover.map(ObjectIdentifier.init) }
    internal var isPopoverContentMountedForTesting: Bool { hostingController?.rootView.isPresented == true }

    func handleLocalPopoverEvent(_ event: NSEvent) -> NSEvent? {
        guard let popover = self.popover, popover.isShown else { return event }
        let auxWins = self.auxiliaryWindowsProvider?() ?? []
        if let win = event.window, auxWins.contains(where: { $0 === win }) {
            return event
        }
        if event.type == .keyDown {
            if event.keyCode == 53 {  // Escape
                if let textView = event.window?.firstResponder as? NSTextView, textView.hasMarkedText() {
                    return event
                }
                if self.sidePanel.isTrackingNativeMenu {
                    return event
                }
                if self.sidePanel.isPresented {
                    self.sidePanel.close()
                } else {
                    self.closePopover()
                }
                return nil
            }
            return event
        }
        let popWin = popover.contentViewController?.view.window
        let btnWin = self.statusItem?.button?.window
        if !self.sidePanel.isTrackingNativeMenu,
            let win = event.window,
            win !== popWin,
            win !== btnWin,
            win.level != .popUpMenu
        {
            self.closePopover()
        }
        return event
    }

    func togglePopover() {
        guard !isTrackingContextMenu else { return }
        if (popover?.isShown == true) || openPopoverTask != nil {
            closePopover()
            return
        }
        openPopover()
    }

    private var menuBarAnchorView: NSView? {
        statusItem?.button?.window?.contentView ?? statusItem?.button
    }

    private func openPopover() {
        guard let button = statusItem?.button, menuBarAnchorView != nil else { return }
        if let popover, popover.isShown { return }

        if state.coreState.isRunning && state.proxyGroups.isEmpty {
            openGeneration &+= 1
            let gen = openGeneration
            button.highlight(true)
            openPopoverTask = Task { @MainActor [weak self] in
                guard let self, self.active, self.openGeneration == gen else { return }
                let refreshTask = Task { @MainActor [weak self] in
                    await self?.state.refreshProxyGroups()
                }
                let finishedBeforeDeadline = await withTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        await refreshTask.value
                        return true
                    }
                    group.addTask {
                        try? await Task.sleep(for: .milliseconds(75))
                        return false
                    }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
                guard self.active, self.openGeneration == gen, !Task.isCancelled else { return }
                self.openPopoverTask = nil
                self.presentPopoverWindowNow(alreadyRefreshedGroups: finishedBeforeDeadline)
            }
            return
        }

        presentPopoverWindowNow(alreadyRefreshedGroups: false)
    }

    private func presentPopoverWindowNow(alreadyRefreshedGroups: Bool) {
        guard let button = statusItem?.button, let anchor = menuBarAnchorView else { return }
        if let popover, popover.isShown { return }

        let visibleHeight = (button.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 860
        let adaptiveGroupsHeight = max(240, visibleHeight - 250)
        let resolvedAppearance = state.resolvedAppearance

        // Synchronize `isPopoverVisible` BEFORE constructing `NSHostingController` so Frame 0
        // evaluates with fresh `trafficHistory` and any stale `iconOnly` traffic already expired.
        popoverOpenedAt = .now
        state.isPopoverVisible = true

        let rootView = NodesPanelView(
            state: state,
            sidePanel: sidePanel,
            maxGroupsHeight: adaptiveGroupsHeight,
            openWindow: { [weak self] kind in
                self?.closePopover()
                DispatchQueue.main.async { [weak self] in
                    self?.windows.show(kind)
                }
            })
        let containerView = PopoverRootContainerView(isPresented: true, content: rootView)

        let pop: NSPopover
        let host: NSHostingController<PopoverRootContainerView>
        if let existingPop = popover, let existingHost = hostingController {
            existingHost.rootView = containerView
            pop = existingPop
            host = existingHost
        } else {
            let createdPop = NSPopover()
            createdPop.behavior = .applicationDefined
            createdPop.animates = false
            createdPop.delegate = self
            let createdHost = NSHostingController(rootView: containerView)
            createdHost.sceneBridgingOptions = []
            createdHost.sizingOptions = [.preferredContentSize]
            createdPop.contentViewController = createdHost
            popover = createdPop
            hostingController = createdHost
            pop = createdPop
            host = createdHost
        }

        pop.appearance = resolvedAppearance
        host.view.appearance = resolvedAppearance
        let fitted = host.sizeThatFits(
            in: NSSize(width: 356, height: adaptiveGroupsHeight + 280)
        )
        let initialSize = NSSize(width: 356, height: max(180, ceil(fitted.height)))
        host.view.frame = NSRect(origin: .zero, size: initialSize)
        host.view.layoutSubtreeIfNeeded()
        host.view.displayIfNeeded()
        pop.contentSize = initialSize

        sidePanel.onDismissOutsidePopover = { [weak self] in
            guard let self else { return }
            if let btnFrame = self.statusButtonWindowFrame, btnFrame.contains(NSEvent.mouseLocation) {
                return
            }
            self.closePopover()
        }

        NSRunningApplication.current.activate(options: [])
        let preferredEdge: NSRectEdge = anchor.isFlipped ? .maxY : .minY
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: preferredEdge)
        pop.contentViewController?.view.window?.appearance = resolvedAppearance
        pop.contentViewController?.view.window?.makeKey()
        button.highlight(true)
        installDismissMonitors()
        if !alreadyRefreshedGroups && !state.isTestingAllGroups && state.testingProxies.isEmpty {
            Task { await state.refreshProxyGroups() }
        }
    }

    // MARK: - Status Icon Right-Click Context Menu

    func buildContextMenu() -> NSMenu {
        let resolvedAppearance = state.resolvedAppearance
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = resolvedAppearance
        let en = state.language == .english
        let running = state.coreState.isRunning
        let busy = state.isCoreLifecycleBusy || state.isNetworkRecoveryBusy

        let featureItems: [(String, String, String, Selector)] = [
            ("window.routing", en ? "Routing" : "分流", "arrow.triangle.branch", #selector(menuOpenRouting)),
            (
                "window.connections", en ? "Connections" : "连接", "point.3.connected.trianglepath.dotted",
                #selector(menuOpenConnections)
            ),
            ("window.logs", en ? "Logs" : "日志", "doc.text", #selector(menuOpenLogs)),
        ]
        for (key, fallback, symbol, sel) in featureItems {
            let item = NSMenuItem(title: state.t(key, fallback: fallback), action: sel, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let subscriptionsItem = NSMenuItem(
            title: state.t("menu.subscriptions", fallback: en ? "Subscriptions" : "订阅"),
            action: #selector(menuOpenSubscriptions), keyEquivalent: "")
        subscriptionsItem.target = self
        subscriptionsItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(subscriptionsItem)

        let settingsItem = NSMenuItem(
            title: state.t("window.settings", fallback: en ? "Settings" : "设置"),
            action: #selector(menuOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let listeners = state.coreState.runningInfo?.listeners ?? state.proxySettings.listeners
        let hasProxyPort = !AppSettings.terminalProxyCommand(for: listeners).isEmpty
        let copyEnv = NSMenuItem(
            title: state.t("ui.copyTerminalProxy", fallback: en ? "Copy Terminal Proxy Command" : "复制终端代理命令"),
            action: nil, keyEquivalent: "")
        copyEnv.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        copyEnv.isEnabled = hasProxyPort
        if hasProxyPort {
            let hostSubmenu = NSMenu()
            hostSubmenu.autoenablesItems = false
            hostSubmenu.appearance = resolvedAppearance
            for host in AppSettings.localProxyHosts() {
                let hostItem = NSMenuItem(title: host, action: nil, keyEquivalent: "")
                hostItem.image = NSImage(
                    systemSymbolName: host == "127.0.0.1" ? "laptopcomputer" : "network",
                    accessibilityDescription: nil)
                let shellSubmenu = NSMenu()
                shellSubmenu.autoenablesItems = false
                shellSubmenu.appearance = resolvedAppearance
                for shell in TerminalProxyShell.shells(forHost: host) {
                    let shellItem = NSMenuItem(
                        title: shell.displayTitle,
                        action: #selector(menuCopyTerminalProxy(_:)),
                        keyEquivalent: "")
                    shellItem.target = self
                    shellItem.representedObject = TerminalProxyMenuChoice(host: host, shell: shell)
                    shellSubmenu.addItem(shellItem)
                }
                hostItem.submenu = shellSubmenu
                hostSubmenu.addItem(hostItem)
            }
            copyEnv.submenu = hostSubmenu
        }
        menu.addItem(copyEnv)

        let cacheItem = NSMenuItem(
            title: en ? "Clear Cache" : "清理缓存",
            action: nil, keyEquivalent: "")
        cacheItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        cacheItem.isEnabled = running && !busy
        let cacheSubmenu = NSMenu()
        cacheSubmenu.autoenablesItems = false
        cacheSubmenu.appearance = resolvedAppearance

        let dnsItem = NSMenuItem(
            title: en ? "Clear DNS Cache" : "清理 DNS 缓存",
            action: #selector(menuClearDNSCache), keyEquivalent: "")
        dnsItem.target = self
        dnsItem.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
        dnsItem.isEnabled = running && !busy
        cacheSubmenu.addItem(dnsItem)

        let fakeIPItem = NSMenuItem(
            title: en ? "Clear FakeIP Cache" : "清理 FakeIP 缓存",
            action: #selector(menuClearFakeIPCache), keyEquivalent: "")
        fakeIPItem.target = self
        fakeIPItem.image = NSImage(
            systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        fakeIPItem.isEnabled = running && !busy
        cacheSubmenu.addItem(fakeIPItem)

        cacheItem.submenu = cacheSubmenu
        menu.addItem(cacheItem)

        menu.addItem(.separator())

        let coreItem = NSMenuItem(
            title: state.t("menu.core", fallback: en ? "Core" : "内核"),
            action: #selector(menuOpenCore), keyEquivalent: "")
        coreItem.target = self
        coreItem.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)
        menu.addItem(coreItem)

        let hasCore = state.selectedInstallation != nil
        let restartTitle: String
        let restartSymbol: String
        if !hasCore {
            if state.isDownloadingCore {
                restartTitle = en ? "Downloading Core…" : "正在下载内核…"
                restartSymbol = "arrow.down.circle"
            } else {
                restartTitle = en ? "No Core Installed" : "未安装内核"
                restartSymbol = "exclamationmark.circle"
            }
        } else if running {
            restartTitle = en ? "Restart Core" : "重启内核"
            restartSymbol = "arrow.clockwise"
        } else {
            restartTitle = en ? "Start Core" : "启动内核"
            restartSymbol = "play"
        }
        let restartItem = NSMenuItem(
            title: restartTitle,
            action: #selector(menuRestartCore), keyEquivalent: "")
        restartItem.target = self
        restartItem.image = NSImage(
            systemSymbolName: restartSymbol,
            accessibilityDescription: nil)
        restartItem.isEnabled = hasCore && state.selectedSubscription != nil && !busy
        menu.addItem(restartItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: state.t("action.quit", fallback: en ? "Quit" : "退出"),
            action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quitItem)

        return menu
    }

    public func menuDidClose(_ menu: NSMenu) {
        if statusItem?.menu === menu {
            statusItem?.menu = nil
        }
    }

    private func showContextMenu() {
        guard !isTrackingContextMenu else { return }
        closePopover()
        guard let statusItem, let button = statusItem.button else { return }

        isTrackingContextMenu = true
        let menu = buildContextMenu()
        menu.delegate = self
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
        button.highlight(false)
        isTrackingContextMenu = false

        // Seamless UX: if the user dismissed the right-click menu by left-clicking directly on
        // our status bar icon, open the left-click popover immediately in the same click!
        if let dismissEvent = NSApp.currentEvent,
            dismissEvent.type == .leftMouseDown,
            !dismissEvent.modifierFlags.contains(.control),
            let btnFrame = button.window?.frame,
            btnFrame.contains(NSEvent.mouseLocation)
        {
            DispatchQueue.main.async { [weak self] in
                self?.openPopover()
            }
        }
    }

    @objc private func menuCopyTerminalProxy(_ sender: NSMenuItem) {
        if let choice = sender.representedObject as? TerminalProxyMenuChoice {
            state.copyTerminalProxyCommand(host: choice.host, shell: choice.shell)
        } else {
            state.copyTerminalProxyCommand()
        }
    }
    @objc private func menuClearDNSCache() {
        Task { await state.clearDNSCache() }
    }
    @objc private func menuClearFakeIPCache() {
        Task { await state.clearFakeIPCache() }
    }
    @objc private func menuRestartCore() {
        Task { await state.restartCore() }
    }
    @objc private func menuOpenRouting() {
        presentWindowAfterMenuDismiss { $0.show(.routing) }
    }
    @objc private func menuOpenConnections() {
        presentWindowAfterMenuDismiss { $0.show(.connections) }
    }
    @objc private func menuOpenLogs() {
        presentWindowAfterMenuDismiss { $0.show(.logs) }
    }
    @objc private func menuOpenSubscriptions() {
        presentWindowAfterMenuDismiss { $0.show(.subscriptions) }
    }
    @objc private func menuOpenCore() {
        presentWindowAfterMenuDismiss { $0.show(.core) }
    }
    @objc private func menuOpenSettings() {
        presentWindowAfterMenuDismiss { $0.showSettings(tab: .general) }
    }

    /// Defer window presentation to the next runloop turn so `NSMenu.popUp` finishes tearing down
    /// its modal menu tracking session first and WindowServer never restores the previous app on top.
    private func presentWindowAfterMenuDismiss(_ open: @escaping @MainActor (WindowManager) -> Void) {
        closePopover()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            open(self.windows)
        }
    }
    @objc private func menuQuit() {
        closePopover()
        DispatchQueue.main.async { [weak self] in
            self?.onQuit()
        }
    }
}

private final class TerminalProxyMenuChoice: NSObject {
    let host: String
    let shell: TerminalProxyShell

    init(host: String, shell: TerminalProxyShell) {
        self.host = host
        self.shell = shell
    }
}
