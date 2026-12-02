import AppKit
import ImageIO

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
        if event.modifierFlags.contains(.control) { onRightClick?() } else { onLeftClick?() }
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
            let lineHeight = ceil(("0 B/s" as NSString).size(withAttributes: sampleAttrs).height)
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
                        * 2.0
                ) / 2.0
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
            coreState: coreState, systemProxyEnabled: systemProxyEnabled,
            tunEnabledFallback: tunEnabledFallback)
        let upText = style == .iconOnly ? "" : L10n.formatCompactRate(traffic.uploadBytesPerSec)
        let downText = style == .iconOnly ? "" : L10n.formatCompactRate(traffic.downloadBytesPerSec)

        let sizeChanged = self.style != style
        let visualChanged =
            sizeChanged || lastRenderedIconName != spec.name || lastRenderedIconAlpha != spec.alpha
            || lastRenderedUpText != upText || lastRenderedDownText != downText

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
        syncHostButtonImage()
    }

    func updateTraffic(_ traffic: TrafficSample) {
        self.traffic = traffic
        guard style != .iconOnly else { return }
        let upText = L10n.formatCompactRate(traffic.uploadBytesPerSec)
        let downText = L10n.formatCompactRate(traffic.downloadBytesPerSec)
        guard lastRenderedUpText != upText || lastRenderedDownText != downText else { return }
        lastRenderedUpText = upText
        lastRenderedDownText = downText
        syncHostButtonImage()
    }

    private func syncHostButtonImage() {
        guard let button = hostStatusButton else { return }
        let spec = Self.iconSpec(
            coreState: coreState, systemProxyEnabled: systemProxyEnabled,
            tunEnabledFallback: tunEnabledFallback)
        let upText =
            style == .iconOnly
            ? "" : (lastRenderedUpText ?? L10n.formatCompactRate(traffic.uploadBytesPerSec))
        let downText =
            style == .iconOnly
            ? "" : (lastRenderedDownText ?? L10n.formatCompactRate(traffic.downloadBytesPerSec))
        button.image = Self.makeTemplateStatusImage(
            style: style, spec: spec, upText: upText, downText: downText)
    }

    static func iconSpec(
        coreState: CoreRunState,
        systemProxyEnabled: Bool,
        tunEnabledFallback: Bool = false
    ) -> (name: String, alpha: CGFloat) {
        let tunOn: Bool
        switch coreState {
        case .running(let info): tunOn = info.tunEnabled
        case .starting: tunOn = tunEnabledFallback
        case .stopped, .stopping, .failed: return ("ClashYuerStopped", 0.50)
        }
        return switch (systemProxyEnabled, tunOn) {
        case (true, true): ("ClashYuerTunProxy", 1.0)
        case (false, true): ("ClashYuerTun", 1.0)
        case (true, false): ("ClashYuerRunning", 1.0)
        case (false, false): ("ClashYuerIdle", 1.0)
        }
    }

    static func makeTemplateStatusImage(
        style: MenuDisplayMode,
        spec: (name: String, alpha: CGFloat),
        upText: String,
        downText: String
    ) -> NSImage {
        let cacheKey =
            "\(style.rawValue)|\(spec.name)|\(Int((spec.alpha * 100).rounded()))|\(upText)|\(downText)"
        if let cached = templateImageCache[cacheKey] { return cached }

        let canvas = templateCanvasSize(for: style)
        let img = NSImage(size: canvas)
        for scale: CGFloat in [1.0, 2.0] {
            if let rep = renderTemplateStatusBitmapRep(
                canvas: canvas, scale: scale, style: style, spec: spec, upText: upText, downText: downText)
            {
                img.addRepresentation(rep)
            }
        }
        img.isTemplate = true

        if templateImageCache.count >= maxTemplateCacheEntries, let oldestKey = templateImageCacheOrder.first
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
                bitmapDataPlanes: nil, pixelsWide: pixelW, pixelsHigh: pixelH,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: pixelW * 4, bitsPerPixel: 32),
            let baseCtx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext
        else { return nil }
        rep.size = canvas
        baseCtx.clear(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        baseCtx.saveGState()
        baseCtx.translateBy(x: 0, y: CGFloat(pixelH))
        baseCtx.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: baseCtx, flipped: true)
        drawStatusCanvas(
            in: NSRect(origin: .zero, size: canvas),
            horizontalPad: 0.5, style: style, spec: spec, upText: upText, downText: downText)
        NSGraphicsContext.restoreGraphicsState()
        baseCtx.restoreGState()
        return rep
    }

    private static func drawStatusCanvas(
        in canvasBounds: NSRect,
        horizontalPad: CGFloat,
        style: MenuDisplayMode,
        spec: (name: String, alpha: CGFloat),
        upText: String,
        downText: String
    ) {
        let iconSlotWidth: CGFloat = 16.0
        var textMinX = horizontalPad
        NSGraphicsContext.current?.imageInterpolation = .high

        if style != .speedOnly {
            if let image = icon(named: spec.name)
                ?? NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            {
                let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1.0
                let drawWidth = min(17.0, 15.0 * aspect)
                let drawHeight = drawWidth / max(aspect, 0.01)
                let iconX =
                    style == .iconOnly
                    ? (canvasBounds.width - drawWidth) / 2.0
                    : horizontalPad + (iconSlotWidth - drawWidth) / 2.0
                let iconY = (canvasBounds.height - drawHeight) / 2.0
                image.draw(
                    in: NSRect(x: iconX, y: iconY, width: drawWidth, height: drawHeight),
                    from: .zero, operation: .sourceOver, fraction: spec.alpha,
                    respectFlipped: true, hints: nil)
            }
            textMinX = horizontalPad + iconSlotWidth + 3.5
        }

        if style != .iconOnly {
            let m = cachedArrowMetrics
            let arrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: NSColor.black.withAlphaComponent(0.72),
            ]
            let valueAttrs: [NSAttributedString.Key: Any] = [
                .font: valueFont,
                .foregroundColor: NSColor.black,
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

        let aspect = CGFloat(cgImg.width) / CGFloat(cgImg.height)
        let drawWidth = min(17.0, 15.0 * aspect)
        let logicalSize = NSSize(width: drawWidth, height: drawWidth / max(aspect, 0.01))
        let out = NSImage(size: logicalSize)

        for scale: CGFloat in [1.0, 2.0] {
            let pxW = max(1, Int(ceil(logicalSize.width * scale)))
            let pxH = max(1, Int(ceil(logicalSize.height * scale)))
            guard
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: pxW * 4, bitsPerPixel: 32),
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

    static func trimTransientCaches() {
        templateImageCache.removeAll(keepingCapacity: false)
        templateImageCacheOrder.removeAll(keepingCapacity: false)
    }

    static func purgeCaches() {
        trimTransientCaches()
        iconCache.removeAll(keepingCapacity: false)
    }
}
