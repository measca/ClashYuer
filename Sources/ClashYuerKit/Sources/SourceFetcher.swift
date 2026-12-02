import ClashYuerHelperProtocol
import Foundation
import Synchronization

struct FetchedSubscription: Sendable {
    let yaml: String
    let parsedMapping: YAMLMapping?
    let suggestedName: String?
    let usage: SubscriptionUsage?
    let websiteURL: URL?
    let recommendedIntervalMinutes: Int?

    init(
        yaml: String,
        parsedMapping: YAMLMapping? = nil,
        suggestedName: String?,
        usage: SubscriptionUsage?,
        websiteURL: URL? = nil,
        recommendedIntervalMinutes: Int? = nil
    ) {
        self.yaml = yaml
        self.parsedMapping = parsedMapping
        self.suggestedName = suggestedName
        self.usage = usage
        self.websiteURL = websiteURL
        self.recommendedIntervalMinutes = recommendedIntervalMinutes
    }
}

/// Fetches remote subscriptions (direct, or preferring the running core's local proxy port with automatic fallback when unavailable),
/// parses Subscription-Userinfo / profile-web-page-url / profile-update-interval headers,
/// decrypts `age` payloads if needed, and validates YAML (building full AST only when requested).
enum SourceFetcher {
    static let maxArmoredWireBytes = 22 * 1024 * 1024

    static func decodeValidatedLocalPayload(
        _ data: Data,
        ageIdentityKey: String?,
        retainParsedMapping: Bool
    ) throws -> (yaml: String, parsedMapping: YAMLMapping?) {
        let isEncrypted = AgeDecryptor.isEncrypted(data)
        let maxWire = isEncrypted ? maxArmoredWireBytes : YAMLCodec.maxBytes
        guard data.count <= maxWire else {
            throw AppError.invalidInput(
                isEncrypted
                    ? "Encrypted subscription file exceeds 22 MB limit."
                    : "Subscription file exceeds 16 MB limit.")
        }
        let decrypted = try AgeDecryptor.decryptIfNeeded(data, identityKey: ageIdentityKey)
        if retainParsedMapping {
            return (decrypted, try YAMLCodec.parseMapping(decrypted))
        }
        try YAMLCodec.validateMapping(decrypted)
        return (decrypted, nil)
    }

    static func writeValidatedLocalPayload(
        _ data: Data,
        ageIdentityKey: String?,
        to storage: AppStorage,
        id: UUID
    ) async throws {
        let isEncrypted = AgeDecryptor.isEncrypted(data)
        let maxWire = isEncrypted ? maxArmoredWireBytes : YAMLCodec.maxBytes
        guard data.count <= maxWire else {
            throw AppError.invalidInput(
                isEncrypted
                    ? "Encrypted subscription file exceeds 22 MB limit."
                    : "Subscription file exceeds 16 MB limit.")
        }
        try await Task.detached(priority: .userInitiated) {
            try storage.ensureDirectories()
            if !isEncrypted {
                guard let plain = String(data: data, encoding: .utf8) else {
                    throw AppError.decryption("Subscription payload is not valid UTF-8.")
                }
                try YAMLCodec.validateMapping(plain)
                try storage.writeSubscriptionBody(plain, id: id)
            } else {
                let destURL = storage.subscriptionFileURL(id: id)
                try AgeDecryptor.decryptToFileIfNeeded(data, identityKey: ageIdentityKey, to: destURL)
                do {
                    try YAMLCodec.validateMapping(try storage.readSubscriptionBody(id: id))
                } catch {
                    storage.deleteSubscriptionBody(id: id)
                    throw error
                }
            }
        }.value
    }

    /// Builds a Mihomo/Clash.Meta-compatible default `User-Agent` so unified subscription panels
    /// (V2Board, Xboard, SSPanel, Sub-Store, Subconverter) recognize VLESS/Hysteria2/TUIC/AnyTLS support
    /// instead of misclassifying `"ClashYuer"` as legacy non-Meta Clash (`HTTP 422`).
    static func defaultUserAgent(coreVersion: String? = nil) -> String {
        let trimmed = coreVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isValidToken =
            !trimmed.isEmpty
            && trimmed != "unknown"
            && trimmed.utf8.count <= 32
            && trimmed.allSatisfy {
                $0.isASCII
                    && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" || $0 == "+")
            }
        let ver = isValidToken ? trimmed : "v1.19"
        return "clash.meta/\(ver) (\(ProductInfo.name))"
    }

    static func extractHTTPErrorDetail(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["message", "detail", "error", "msg"] {
                if let str = json[key] as? String {
                    let clean = collapseSingleLine(str, maxChars: 160)
                    if !clean.isEmpty { return clean }
                }
            }
        }
        guard let rawText = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowerPrefix = trimmed.prefix(64).lowercased()
        if lowerPrefix.contains("<!doctype") || lowerPrefix.contains("<html") || lowerPrefix.hasPrefix("<") {
            return nil
        }
        let clean = collapseSingleLine(trimmed, maxChars: 160)
        return clean.isEmpty ? nil : clean
    }

    private static func collapseSingleLine(_ text: String, maxChars: Int) -> String {
        let collapsed =
            text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(maxChars)) + "…"
    }

    static func resolvedProxyDictionary(
        proxyRoute: SubscriptionProxyRoute,
        runningListeners: ListenerSettings?
    ) -> [String: Any] {
        switch proxyRoute {
        case .direct:
            return [:]
        case .currentCore:
            if let listeners = runningListeners, let httpPort = listeners.effectiveHTTPPort {
                return [
                    kCFNetworkProxiesHTTPEnable as String: 1,
                    kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                    kCFNetworkProxiesHTTPPort as String: httpPort,
                    kCFNetworkProxiesHTTPSEnable as String: 1,
                    kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                    kCFNetworkProxiesHTTPSPort as String: httpPort,
                ]
            } else if let listeners = runningListeners, let socksPort = listeners.effectiveSOCKSPort {
                return [
                    kCFNetworkProxiesSOCKSEnable as String: 1,
                    kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
                    kCFNetworkProxiesSOCKSPort as String: socksPort,
                ]
            } else {
                // Core stopped or local HTTP/SOCKS/Mixed listeners disabled (e.g. pure TUN mode):
                // fall back to a normal request, which automatically traverses TUN when active.
                return [:]
            }
        }
    }

    static func fetch(
        url: URL,
        userAgent: String,
        coreVersion: String? = nil,
        authorization: String? = nil,
        timeoutSeconds: Int? = nil,
        proxyRoute: SubscriptionProxyRoute,
        runningListeners: ListenerSettings?,
        ageIdentityKey: String?,
        retainParsedMapping: Bool = false
    ) async throws -> FetchedSubscription {
        guard let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
            let host = url.host, !host.isEmpty
        else {
            throw AppError.invalidInput("Subscription URL must use http or https with a valid host.")
        }

        let effectiveTimeout = TimeInterval(max(5, min(timeoutSeconds ?? 30, 300)))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = effectiveTimeout
        config.timeoutIntervalForResource = max(60, effectiveTimeout * 2)
        config.connectionProxyDictionary = resolvedProxyDictionary(
            proxyRoute: proxyRoute,
            runningListeners: runningListeners)

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: effectiveTimeout)
        let trimmedUA = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        request.setValue(
            trimmedUA.isEmpty ? defaultUserAgent(coreVersion: coreVersion) : trimmedUA,
            forHTTPHeaderField: "User-Agent")
        if let auth = authorization?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }

        // Release raw wire `Data` before YAML parsing so encrypted + AST buffers do not overlap in RAM.
        let (yaml, http): (String, HTTPURLResponse) = try await {
            let (data, response) = try await BoundedSubscriptionDownloader.download(
                request: request,
                configuration: config,
                maxPlainBytes: YAMLCodec.maxBytes,
                maxArmoredBytes: Self.maxArmoredWireBytes)
            let decrypted = try AgeDecryptor.decryptIfNeeded(data, identityKey: ageIdentityKey)
            return (decrypted, response)
        }()

        let parsed: YAMLMapping?
        if retainParsedMapping {
            parsed = try YAMLCodec.parseMapping(yaml)
        } else {
            try YAMLCodec.validateMapping(yaml)
            parsed = nil
        }

        let usage = parseUsageHeader(http.value(forHTTPHeaderField: "Subscription-Userinfo"))
        let name = parseSuggestedName(http.value(forHTTPHeaderField: "Content-Disposition"))
        let website = parseWebsiteHeader(http.value(forHTTPHeaderField: "profile-web-page-url"))
        let interval = parseUpdateIntervalHeader(http.value(forHTTPHeaderField: "profile-update-interval"))
        return FetchedSubscription(
            yaml: yaml,
            parsedMapping: parsed,
            suggestedName: name,
            usage: usage,
            websiteURL: website,
            recommendedIntervalMinutes: interval)
    }

    static func parseWebsiteHeader(_ header: String?) -> URL? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
            let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            url.host?.isEmpty == false
        else { return nil }
        return url
    }

    static func parseUpdateIntervalHeader(_ header: String?) -> Int? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
            let hours = Int(raw), hours > 0
        else { return nil }
        return min(hours, 30 * 24) * 60
    }

    static func parseUsageHeader(_ header: String?) -> SubscriptionUsage? {
        guard let header, !header.isEmpty else { return nil }
        let recognizedKeys: Set<String> = ["upload", "download", "total", "expire"]
        var values: [String: Int64] = [:]
        for part in header.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard recognizedKeys.contains(key) else { continue }
            let raw = kv[1].trimmingCharacters(in: .whitespaces)
            if let num = Int64(raw) {
                if num >= 0 { values[key] = num }
            } else if let dbl = Double(raw), dbl.isFinite,
                dbl >= 0, dbl < 9_223_372_036_854_775_808.0
            {
                values[key] = Int64(dbl)
            }
        }
        guard !values.isEmpty else { return nil }
        let expire = values["expire"].flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        return SubscriptionUsage(
            uploadBytes: max(0, values["upload"] ?? 0),
            downloadBytes: max(0, values["download"] ?? 0),
            totalBytes: max(0, values["total"] ?? 0),
            expireAt: expire)
    }

    /// Splits RFC 6266 `Content-Disposition` parameters respecting quoted `;` and RFC 5987 `charset'lang'value` syntax.
    static func parseSuggestedName(_ disposition: String?) -> String? {
        guard let disposition, !disposition.isEmpty else { return nil }
        var utf8Name: String?
        var asciiName: String?

        for part in splitHeaderParameters(disposition) {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            let lowered = trimmed.lowercased()
            if lowered.hasPrefix("filename*=") {
                var raw = String(trimmed.dropFirst("filename*=".count)).trimmingCharacters(in: .whitespaces)
                if raw.count >= 2, raw.first == "\"", raw.last == "\"" {
                    raw = String(raw.dropFirst().dropLast())
                }
                guard let firstQuote = raw.firstIndex(of: "'"),
                    let secondQuote = raw[raw.index(after: firstQuote)...].firstIndex(of: "'")
                else {
                    continue
                }
                let charset = raw[..<firstQuote].lowercased()
                guard charset.isEmpty || charset == "utf-8" || charset == "utf8" || charset == "iso-8859-1"
                else {
                    continue
                }
                let encodedValue = String(raw[raw.index(after: secondQuote)...])
                guard !encodedValue.isEmpty else { continue }
                let decoded: String?
                if charset == "iso-8859-1" {
                    decoded = decodePercentISO88591(encodedValue)
                } else {
                    decoded = encodedValue.removingPercentEncoding
                }
                if let clean = decoded?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
                    let stripped = stripYAMLExtension(clean)
                    if !stripped.isEmpty {
                        utf8Name = stripped
                    }
                }
            } else if lowered.hasPrefix("filename=") {
                var raw = String(trimmed.dropFirst("filename=".count)).trimmingCharacters(in: .whitespaces)
                if raw.count >= 2,
                    (raw.first == "\"" && raw.last == "\"") || (raw.first == "'" && raw.last == "'")
                {
                    raw = String(raw.dropFirst().dropLast())
                }
                raw = raw.replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    let stripped = stripYAMLExtension(raw)
                    if !stripped.isEmpty {
                        asciiName = stripped
                    }
                }
            }
        }
        return utf8Name ?? asciiName
    }

    private static func splitHeaderParameters(_ header: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in header {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == ";" && !inQuotes {
                parts.append(current)
                current.removeAll(keepingCapacity: true)
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            parts.append(current)
        }
        return parts
    }

    private static func decodePercentISO88591(_ text: String) -> String? {
        var scalars = String.UnicodeScalarView()
        let utf8 = Array(text.utf8)
        var i = 0
        while i < utf8.count {
            if utf8[i] == 0x25 {
                guard i + 2 < utf8.count,
                    let hi = hexNibble(utf8[i + 1]),
                    let lo = hexNibble(utf8[i + 2])
                else { return nil }
                scalars.append(UnicodeScalar((hi << 4) | lo))
                i += 3
            } else {
                scalars.append(UnicodeScalar(utf8[i]))
                i += 1
            }
        }
        return String(scalars)
    }

    private static func hexNibble(_ b: UInt8) -> UInt8? {
        if b >= 0x30 && b <= 0x39 { return b - 0x30 }
        if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
        if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
        return nil
    }

    private static func stripYAMLExtension(_ name: String) -> String {
        let baseName = (name as NSString).lastPathComponent
        let sanitized = String(
            baseName.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = sanitized.lowercased()
        if lower.hasSuffix(".yaml") {
            return String(sanitized.dropLast(5))
        }
        if lower.hasSuffix(".yml") {
            return String(sanitized.dropLast(4))
        }
        return sanitized
    }

    private static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    /// Strictly matches local loopback endpoints (`127.0.0.0/8`, `::1`, `localhost`) and NEVER LAN addresses.
    static func isStrictLoopbackHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return false }
        if host == "localhost" { return true }
        if let v4 = TunIPv4.parse(host) {
            return TunIPv4.isLoopback(v4)
        }
        if let v6 = TunIPv6Address(host) {
            return v6.isLoopback
        }
        return false
    }

    private static func isPrivateOrSpecialIPv4(_ v4: UInt32) -> Bool {
        let first = v4 >> 24
        let second = (v4 >> 16) & 0xFF
        if first == 0 || first == 10 || first == 127 { return true }
        if first == 169 && second == 254 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        if first == 192 && second == 168 { return true }
        if (v4 & 0xffc0_0000) == 0x6440_0000 { return true }  // 100.64.0.0/10 CGNAT
        if (v4 & 0xfffe_0000) == 0xc612_0000 { return true }  // 198.18.0.0/15 FakeIP / Benchmark
        if (v4 & 0xffffff00) == 0xc000_0000 { return true }  // 192.0.0.0/24 IETF protocol
        if (v4 & 0xffffff00) == 0xc000_0200 { return true }  // 192.0.2.0/24 TEST-NET-1
        if (v4 & 0xffffff00) == 0xc633_6400 { return true }  // 198.51.100.0/24 TEST-NET-2
        if (v4 & 0xffffff00) == 0xcb00_7100 { return true }  // 203.0.113.0/24 TEST-NET-3
        if (v4 & 0xe000_0000) == 0xe000_0000 { return true }  // 224.0.0.0/3 Multicast + Reserved
        return false
    }

    /// Matches loopback, RFC 1918, link-local, CGNAT, FakeIP, 6to4/NAT64-embedded private IPs, multicast/reserved,
    /// FQDN trailing-dot, and non-canonical shorthand/octal/hex/integer numeric IPv4 SSRF bypass hosts.
    static func isNonPublicHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return true }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
        {
            return true
        }
        if let v4 = TunIPv4.parse(host) {
            return isPrivateOrSpecialIPv4(v4)
        }
        if host.contains(":") {
            guard let v6 = TunIPv6Address(host) else { return true }
            if !v6.isGlobalUnicast { return true }
            let raw = v6.value
            let top16 = UInt16(raw >> 112)
            if top16 == 0x2002 {
                // 6to4 (`2002:WWXX:YYZZ::/16`): check embedded IPv4 `WW.XX.YY.ZZ`
                let embeddedV4 = UInt32((raw >> 80) & 0xffff_ffff)
                if isPrivateOrSpecialIPv4(embeddedV4) { return true }
            }
            if (raw >> 96) == 0x2001_0000 { return true }  // 2001:0000::/32 Teredo
            if (raw >> 96) == 0x2001_0db8 { return true }  // 2001:db8::/32 documentation
            if (raw >> 80) == 0x2001_0002_0000 { return true }  // 2001:2::/48 benchmarking
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if let lastLabel = labels.last, !lastLabel.isEmpty {
            let isNumericOrHexTLD =
                lastLabel.allSatisfy(\.isNumber)
                || (lastLabel.hasPrefix("0x") && lastLabel.dropFirst(2).allSatisfy(\.isHexDigit))
            if isNumericOrHexTLD {
                return true
            }
        }
        return false
    }

    static func isLoopbackOrPrivateHost(_ rawHost: String) -> Bool {
        isNonPublicHost(rawHost)
    }
}

/// Streams HTTP response bodies in native Foundation chunks with a strict byte-size cap.
private final class BoundedSubscriptionDownloader: NSObject, URLSessionDataDelegate, Sendable {
    private static let maxErrorBodyBytes = 4096

    private struct State: ~Copyable {
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var response: HTTPURLResponse?
        var isErrorResponse = false
        var earlyErrorBodyCutoff = false
        var buffer = Data()
        var cachedIsEncrypted: Bool?
        var overflowLimitMB: Int?
        var activeTask: URLSessionDataTask?
        var cancelled = false
    }

    private let maxPlainBytes: Int
    private let maxArmoredBytes: Int
    private let state = Mutex(State())

    private init(maxPlainBytes: Int, maxArmoredBytes: Int) {
        self.maxPlainBytes = maxPlainBytes
        self.maxArmoredBytes = maxArmoredBytes
    }

    static func download(
        request: URLRequest,
        configuration: URLSessionConfiguration,
        maxPlainBytes: Int,
        maxArmoredBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let delegate = BoundedSubscriptionDownloader(
            maxPlainBytes: maxPlainBytes, maxArmoredBytes: maxArmoredBytes)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let shouldStart: Bool = delegate.state.withLock { s in
                    if s.cancelled {
                        return false
                    }
                    s.continuation = continuation
                    s.activeTask = task
                    return true
                }
                if shouldStart {
                    task.resume()
                } else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private func cancel() {
        let (task, cont): (URLSessionDataTask?, CheckedContinuation<(Data, HTTPURLResponse), Error>?) =
            state.withLock { s in
                s.cancelled = true
                let t = s.activeTask
                s.activeTask = nil
                let c = s.continuation
                s.continuation = nil
                return (t, c)
            }
        task?.cancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<(Data, HTTPURLResponse), Error>) {
        let cont: CheckedContinuation<(Data, HTTPURLResponse), Error>? = state.withLock { s in
            s.activeTask = nil
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
            let nextScheme = nextURL.scheme?.lowercased(),
            (nextScheme == "http" || nextScheme == "https"),
            let nextHost = nextURL.host, !nextHost.isEmpty
        else {
            task.cancel()
            completionHandler(nil)
            finish(with: .failure(AppError.network("Blocked unsupported subscription redirect scheme.")))
            return
        }

        let origURL = task.originalRequest?.url
        let prevURL = response.url ?? origURL
        let origHost = origURL?.host ?? ""
        let prevHost = prevURL?.host ?? ""
        let fromPublic =
            (!origHost.isEmpty && !SourceFetcher.isNonPublicHost(origHost))
            || (!prevHost.isEmpty && !SourceFetcher.isNonPublicHost(prevHost))
        if fromPublic && SourceFetcher.isNonPublicHost(nextHost) {
            task.cancel()
            completionHandler(nil)
            finish(
                with: .failure(
                    AppError.network("Blocked unsafe subscription redirect to private or loopback host."))
            )
            return
        }

        var sanitized = request
        if let origTimeout = task.originalRequest?.timeoutInterval, origTimeout > 0 {
            sanitized.timeoutInterval = origTimeout
        }
        if let baseURL = prevURL ?? origURL {
            let baseScheme = baseURL.scheme?.lowercased() ?? ""
            let baseHost = baseURL.host ?? ""
            let basePort = baseURL.port ?? (baseScheme == "https" ? 443 : 80)
            let nextPort = nextURL.port ?? (nextScheme == "https" ? 443 : 80)
            let downgraded = (baseScheme == "https" && nextScheme != "https")
            let crossOrigin =
                (baseHost.lowercased() != nextHost.lowercased() || basePort != nextPort)
            if downgraded || crossOrigin {
                sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
                sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
                sanitized.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
            }
        }
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(AppError.network("Invalid response while downloading subscription.")))
            return
        }
        guard (200...299).contains(http.statusCode) else {
            state.withLock { s in
                s.response = http
                s.isErrorResponse = true
                s.earlyErrorBodyCutoff = false
                s.buffer.removeAll(keepingCapacity: false)
            }
            completionHandler(.allow)
            return
        }
        if http.expectedContentLength > Int64(maxArmoredBytes) {
            let limitMB = maxArmoredBytes / (1024 * 1024)
            state.withLock { $0.overflowLimitMB = limitMB }
            completionHandler(.cancel)
            finish(
                with: .failure(
                    AppError.invalidInput("Subscription payload exceeds \(limitMB) MB limit.")))
            return
        }
        state.withLock { s in
            s.response = http
            s.isErrorResponse = false
            s.earlyErrorBodyCutoff = false
            s.buffer.removeAll(keepingCapacity: false)
            s.cachedIsEncrypted = nil
            if http.expectedContentLength > 0 {
                s.buffer.reserveCapacity(Int(min(http.expectedContentLength, Int64(maxPlainBytes))))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        enum Action {
            case none
            case cancelErrorSnippet
            case cancelOverflow(Int)
        }
        let action: Action = state.withLock { s in
            if s.isErrorResponse {
                let remaining = Self.maxErrorBodyBytes - s.buffer.count
                if remaining > 0 {
                    s.buffer.append(data.prefix(remaining))
                }
                if s.buffer.count >= Self.maxErrorBodyBytes && !s.earlyErrorBodyCutoff {
                    s.earlyErrorBodyCutoff = true
                    return .cancelErrorSnippet
                }
                return .none
            }
            if let existing = s.overflowLimitMB { return .cancelOverflow(existing) }
            let nextCount = s.buffer.count + data.count
            if nextCount > maxArmoredBytes {
                let mb = maxArmoredBytes / (1024 * 1024)
                s.overflowLimitMB = mb
                return .cancelOverflow(mb)
            }
            s.buffer.append(data)
            if s.cachedIsEncrypted == nil && s.buffer.count >= 512 {
                s.cachedIsEncrypted = AgeDecryptor.isEncrypted(s.buffer)
            }
            if nextCount > maxPlainBytes {
                let encrypted = s.cachedIsEncrypted ?? AgeDecryptor.isEncrypted(s.buffer)
                s.cachedIsEncrypted = encrypted
                if !encrypted {
                    let mb = maxPlainBytes / (1024 * 1024)
                    s.overflowLimitMB = mb
                    return .cancelOverflow(mb)
                }
            }
            return .none
        }
        switch action {
        case .none:
            break
        case .cancelErrorSnippet:
            dataTask.cancel()
        case .cancelOverflow(let mb):
            dataTask.cancel()
            finish(
                with: .failure(
                    AppError.invalidInput("Subscription file exceeds \(mb) MB limit.")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let snap:
            (
                overflowLimitMB: Int?,
                isErrorResponse: Bool,
                earlyErrorBodyCutoff: Bool,
                data: Data,
                response: HTTPURLResponse?
            ) = state.withLock { s in
                let out = (s.overflowLimitMB, s.isErrorResponse, s.earlyErrorBodyCutoff, s.buffer, s.response)
                s.buffer = Data()
                return out
            }
        if let mb = snap.overflowLimitMB {
            finish(
                with: .failure(
                    AppError.invalidInput("Subscription file exceeds \(mb) MB limit.")))
            return
        }
        if snap.isErrorResponse, let http = snap.response {
            if let error, !snap.earlyErrorBodyCutoff, (error as NSError).code == NSURLErrorCancelled {
                finish(with: .failure(error))
                return
            }
            if let detail = SourceFetcher.extractHTTPErrorDetail(from: snap.data) {
                finish(
                    with: .failure(
                        AppError.network("Subscription server returned HTTP \(http.statusCode): \(detail)")))
            } else {
                finish(
                    with: .failure(
                        AppError.network("Subscription server returned HTTP \(http.statusCode).")))
            }
            return
        }
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let http = snap.response else {
            finish(with: .failure(AppError.network("Invalid response while downloading subscription.")))
            return
        }
        finish(with: .success((snap.data, http)))
    }
}
