import AppKit
import ImageIO
import SwiftUI
import Synchronization

// MARK: - Lightweight Cached Group Icon View

@MainActor
final class GroupIconCache {
    static let shared = GroupIconCache()
    private static let maxCompressedBytes = 512 * 1024
    private static let maxThumbnailPixelSize = 32
    private static let negativeCacheTTL: Duration = .seconds(300)
    private static let maxFailedEntries = 64

    private final class PublicIconRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                let host = url.host, !host.isEmpty,
                !SourceFetcher.isNonPublicHost(host)
            else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private nonisolated static let iconRedirectDelegate = PublicIconRedirectDelegate()

    private nonisolated static func makeIconSession(proxyPort: Int?) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 8
        cfg.httpMaximumConnectionsPerHost = 4
        if let proxyPort, (1...65535).contains(proxyPort) {
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 1,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: proxyPort,
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: proxyPort,
            ]
        }
        return URLSession(configuration: cfg, delegate: iconRedirectDelegate, delegateQueue: nil)
    }

    private let directIconSession: URLSession = GroupIconCache.makeIconSession(proxyPort: nil)
    private var proxiedIconSession: URLSession?
    private var activeProxyPort: Int?
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()
    private var failedAt: [String: ContinuousClock.Instant] = [:]
    private var inFlight: [String: Task<(NSImage, Int)?, Never>] = [:]
    private var inFlightWaiters: [String: Int] = [:]

    private init() {
        MemoryReclamation.shared.register(id: "GroupIconCache") { [weak self] trigger in
            switch trigger {
            case .popoverClosed, .coreStopped, .shutdown:
                self?.purgeMemoryCache()
            case .windowClosed(let allWindowsClosed) where allWindowsClosed:
                self?.purgeMemoryCache()
            default:
                break
            }
        }
    }

    func updateActiveLocalHTTPPort(_ port: Int?) {
        let normalized = port.flatMap { (1...65535).contains($0) ? $0 : nil }
        guard activeProxyPort != normalized else { return }
        proxiedIconSession?.invalidateAndCancel()
        proxiedIconSession = normalized.map { Self.makeIconSession(proxyPort: $0) }
        activeProxyPort = normalized
        failedAt.removeAll(keepingCapacity: false)
    }

    func cached(_ urlString: String) -> NSImage? {
        cache.object(forKey: urlString as NSString)
    }

    func purgeMemoryCache() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll(keepingCapacity: false)
        inFlightWaiters.removeAll(keepingCapacity: false)
        cache.removeAllObjects()
        let now = ContinuousClock.now
        failedAt = failedAt.filter { $0.value.duration(to: now) < Self.negativeCacheTTL }
        if failedAt.isEmpty { failedAt.removeAll(keepingCapacity: false) }
    }

    nonisolated static func decodeDownsampledIcon(_ data: Data, maxPixelSize: Int = 32) -> (NSImage, Int)? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let src = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary),
                cgThumb.width > 0, cgThumb.height > 0
            {
                let img = NSImage(
                    cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
                return (img, max(256, cgThumb.bytesPerRow * cgThumb.height))
            }
        }
        return autoreleasepool {
            guard let vector = NSImage(data: data) else { return nil }
            let srcSize = vector.size
            let aspect = (srcSize.width > 0 && srcSize.height > 0) ? (srcSize.width / srcSize.height) : 1.0
            let maxSide = CGFloat(max(8, maxPixelSize))
            let pxW = aspect >= 1.0 ? Int(maxSide) : max(1, Int((maxSide * aspect).rounded()))
            let pxH = aspect >= 1.0 ? max(1, Int((maxSide / max(0.05, aspect)).rounded())) : Int(maxSide)
            guard
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                let ctx = NSGraphicsContext(bitmapImageRep: rep)
            else { return nil }
            let logicalSize = NSSize(width: pxW, height: pxH)
            rep.size = logicalSize
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            vector.draw(
                in: NSRect(origin: .zero, size: logicalSize), from: .zero, operation: .sourceOver,
                fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            guard let cgImg = rep.cgImage else { return nil }
            return (NSImage(cgImage: cgImg, size: logicalSize), max(256, rep.bytesPerRow * pxH))
        }
    }

    private nonisolated static func fetchBoundedIconData(
        from url: URL,
        session: URLSession,
        maxBytes: Int
    ) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse,
                (200...299).contains(http.statusCode),
                http.expectedContentLength <= Int64(maxBytes)
            else { return nil }
            var buffer = Data()
            if http.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
            }
            for try await byte in bytes {
                if buffer.count >= maxBytes { return nil }
                buffer.append(byte)
            }
            return buffer.isEmpty ? nil : buffer
        } catch {
            return nil
        }
    }

    private func releaseWaiter(for urlString: String, task: Task<(NSImage, Int)?, Never>, cancelIfEmpty: Bool)
    {
        guard inFlight[urlString] == task else { return }
        let remaining = (inFlightWaiters[urlString] ?? 1) - 1
        if remaining <= 0 {
            inFlightWaiters.removeValue(forKey: urlString)
            inFlight.removeValue(forKey: urlString)
            if cancelIfEmpty { task.cancel() }
        } else {
            inFlightWaiters[urlString] = remaining
        }
    }

    func load(_ urlString: String) async -> NSImage? {
        if let existing = cache.object(forKey: urlString as NSString) { return existing }
        if let failedTime = failedAt[urlString] {
            if failedTime.duration(to: .now) < Self.negativeCacheTTL { return nil }
            failedAt.removeValue(forKey: urlString)
        }
        guard let url = URL(string: urlString),
            let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
            let host = url.host, !host.isEmpty,
            !SourceFetcher.isNonPublicHost(host)
        else { return nil }

        let task: Task<(NSImage, Int)?, Never>
        if let existingTask = inFlight[urlString] {
            task = existingTask
            inFlightWaiters[urlString, default: 0] += 1
        } else {
            let maxBytes = Self.maxCompressedBytes
            let maxPx = Self.maxThumbnailPixelSize
            let primarySession = proxiedIconSession ?? directIconSession
            let fallbackSession = proxiedIconSession != nil ? directIconSession : nil
            let created = Task.detached(priority: .utility) { () -> (NSImage, Int)? in
                guard !Task.isCancelled else { return nil }
                var data = await Self.fetchBoundedIconData(
                    from: url, session: primarySession, maxBytes: maxBytes)
                if data == nil, !Task.isCancelled, let fallbackSession {
                    data = await Self.fetchBoundedIconData(
                        from: url, session: fallbackSession, maxBytes: maxBytes)
                }
                guard let data, !Task.isCancelled else { return nil }
                return Self.decodeDownsampledIcon(data, maxPixelSize: maxPx)
            }
            inFlight[urlString] = created
            inFlightWaiters[urlString] = 1
            task = created
        }

        let released = Mutex(false)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [weak self] in
            guard
                released.withLock({ state in
                    defer { state = true }
                    return !state
                })
            else { return }
            Task { @MainActor [weak self] in
                self?.releaseWaiter(for: urlString, task: task, cancelIfEmpty: true)
            }
        }
        if released.withLock({ state in
            defer { state = true }
            return !state
        }) {
            releaseWaiter(for: urlString, task: task, cancelIfEmpty: false)
        }

        if let (img, bytes) = result {
            if !Task.isCancelled {
                cache.setObject(img, forKey: urlString as NSString, cost: bytes)
            }
            return img
        }
        guard !Task.isCancelled && !task.isCancelled else { return nil }
        Self.recordFailure(for: urlString, at: .now, in: &failedAt)
        return nil
    }

    static func recordFailure(
        for key: String, at now: ContinuousClock.Instant, in entries: inout [String: ContinuousClock.Instant]
    ) {
        if entries[key] == nil, entries.count >= maxFailedEntries {
            entries = entries.filter { $0.value.duration(to: now) < negativeCacheTTL }
            if entries.count >= maxFailedEntries, let oldest = entries.min(by: { $0.value < $1.value }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
        entries[key] = now
    }
}

@MainActor
struct DemandIconView: View {
    let urlString: String?
    var size: CGFloat = 14
    @State private var image: NSImage?

    var body: some View {
        let activeImage = image ?? urlString.flatMap { $0.isEmpty ? nil : GroupIconCache.shared.cached($0) }
        Group {
            if let activeImage {
                Image(nsImage: activeImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else if let urlString, !urlString.isEmpty {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.primary.opacity(0.05))
                    .frame(width: size, height: size)
            }
        }
        .task(id: urlString) {
            guard let urlString, !urlString.isEmpty else {
                image = nil
                return
            }
            if let cached = GroupIconCache.shared.cached(urlString) {
                image = cached
            } else {
                image = await GroupIconCache.shared.load(urlString)
            }
        }
    }
}
