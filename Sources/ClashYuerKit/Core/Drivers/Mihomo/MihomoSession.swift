import Darwin
import Foundation
import Synchronization

/// Mihomo REST & WebSocket session with `Mutex` synchronization,
/// immediate `URLSessionWebSocketTask` teardown, and fast ASCII ISO-8601 parsing.
public final class MihomoSession: Sendable {
    public static let restMaxConnectionsPerHost = 64

    private struct SessionState {
        var restSession: URLSession?
        var wsSession: URLSession?
        var isClosed = false
    }

    private let endpoint: CoreControllerEndpoint
    private let state: Mutex<SessionState>

    public init(endpoint: CoreControllerEndpoint) {
        self.endpoint = endpoint

        // Dedicated high-concurrency loopback REST pool so 24-way parallel `/proxies/<name>/delay`
        // checks never queue behind active `/traffic`, `/memory`, `/logs`, or `/connections` WebSockets
        // (Foundation's default `httpMaximumConnectionsPerHost == 6` otherwise starves queued tasks).
        let restConfig = URLSessionConfiguration.ephemeral
        restConfig.connectionProxyDictionary = [:]
        restConfig.httpMaximumConnectionsPerHost = Self.restMaxConnectionsPerHost
        restConfig.timeoutIntervalForRequest = 30
        restConfig.urlCache = nil
        restConfig.requestCachePolicy = .reloadIgnoringLocalCacheData

        // Separate WebSocket session with generous idle timeout so quiet `/logs?level=warning` streams stay alive.
        let wsConfig = URLSessionConfiguration.ephemeral
        wsConfig.connectionProxyDictionary = [:]
        wsConfig.httpMaximumConnectionsPerHost = 16
        wsConfig.timeoutIntervalForRequest = 60

        self.state = Mutex(
            SessionState(
                restSession: URLSession(configuration: restConfig),
                wsSession: URLSession(configuration: wsConfig),
                isClosed: false))
    }

    deinit {
        close()
    }

    public func close() {
        let (restToInvalidate, wsToInvalidate) = state.withLock { s -> (URLSession?, URLSession?) in
            guard !s.isClosed else { return (nil, nil) }
            s.isClosed = true
            let rest = s.restSession
            let ws = s.wsSession
            s.restSession = nil
            s.wsSession = nil
            return (rest, ws)
        }
        restToInvalidate?.invalidateAndCancel()
        wsToInvalidate?.invalidateAndCancel()
    }

    // MARK: - Queries

    public func version() async throws -> String {
        struct DTO: Decodable { let version: String }
        return try await getJSON("/version", as: DTO.self).version
    }

    public func config(timeoutSeconds: TimeInterval? = nil) async throws -> CoreObservedConfig {
        struct TunDTO: Decodable { let enable: Bool? }
        struct DTO: Decodable {
            let mode: String?
            let port: Int?
            let socksPort: Int?
            let mixedPort: Int?
            let allowLAN: Bool?
            let ipv6: Bool?
            let logLevel: String?
            let tun: TunDTO?

            enum CodingKeys: String, CodingKey {
                case mode, port, ipv6, tun
                case socksPort = "socks-port"
                case mixedPort = "mixed-port"
                case allowLAN = "allow-lan"
                case logLevel = "log-level"
            }
        }
        let dto = try await getJSON("/configs", timeoutSeconds: timeoutSeconds, as: DTO.self)
        return CoreObservedConfig(
            mode: CoreMode(rawValue: (dto.mode ?? "rule").lowercased()) ?? .rule,
            tunEnabled: dto.tun?.enable ?? false,
            allowLAN: dto.allowLAN ?? false,
            ipv6: dto.ipv6 ?? false,
            logLevel: LogLevel(rawValue: (dto.logLevel ?? "info").lowercased()) ?? .info,
            mixedPort: dto.mixedPort ?? 0,
            httpPort: dto.port ?? 0,
            socksPort: dto.socksPort ?? 0)
    }

    public func proxyGroups() async throws -> [ProxyGroup] {
        struct LastDelayHistory: Decodable {
            struct Entry: Decodable { let delay: Int }
            let lastDelay: Int?

            init(from decoder: any Decoder) throws {
                var container = try decoder.unkeyedContainer()
                var latest: Int?
                while !container.isAtEnd {
                    if let entry = try? container.decode(Entry.self) {
                        latest = entry.delay
                    } else {
                        _ = try container.decode(IgnoredJSONValue.self)
                    }
                }
                self.lastDelay = latest
            }
        }
        struct ProxyDTO: Decodable {
            let name: String
            let type: String
            let now: String?
            let all: [String]?
            let alive: Bool?
            let hidden: Bool?
            let icon: String?
            let history: LastDelayHistory?
            let testUrl: String?
            let timeout: Int?
        }
        struct RootDTO: Decodable { let proxies: [String: ProxyDTO] }

        let root = try await getJSON("/proxies", as: RootDTO.self)
        let allMap = root.proxies
        let groupTypes: Set<String> = ["Selector", "URLTest", "Fallback", "LoadBalance", "Relay"]

        let orderedNames: [String]
        if let globalOrder = allMap["GLOBAL"]?.all {
            var seen: Set<String> = []
            let uniqueGlobal = globalOrder.filter { seen.insert($0).inserted }
            let rest = allMap.keys.filter { !seen.contains($0) }.sorted()
            orderedNames = uniqueGlobal + rest
        } else {
            orderedNames = allMap.keys.sorted()
        }

        var builtNodes: [String: ProxyNode] = [:]
        builtNodes.reserveCapacity(allMap.count)

        return orderedNames.compactMap { name -> ProxyGroup? in
            guard let dto = allMap[name], groupTypes.contains(dto.type), let members = dto.all else {
                return nil
            }
            let nodes = members.map { memberName -> ProxyNode in
                if let cached = builtNodes[memberName] {
                    return cached
                }
                let m = allMap[memberName]
                let lastDelay = m?.history?.lastDelay
                let latestDelay = (lastDelay ?? 0) > 0 ? lastDelay : nil
                let node = ProxyNode(
                    name: memberName,
                    type: m?.type ?? "Unknown",
                    alive: m?.alive ?? true,
                    delayMs: latestDelay,
                    timedOut: lastDelay == 0)
                builtNodes[memberName] = node
                return node
            }
            return ProxyGroup(
                name: dto.name,
                type: dto.type,
                selected: dto.now,
                hidden: dto.hidden ?? false,
                icon: dto.icon,
                testURL: dto.testUrl,
                timeoutMs: dto.timeout,
                nodes: ProxyNode.placingBuiltInPoliciesAtBottom(nodes))
        }
    }

    public func routingRules() async throws -> [RoutingRule] {
        struct StreamedRulesDTO: Decodable {
            let rules: [RoutingRule]

            private enum RootKeys: String, CodingKey { case rules }
            private enum RuleKeys: String, CodingKey { case type, payload, proxy }

            private struct RawRule: Decodable {
                let type: String
                let payload: String
                let proxy: String
                init(from decoder: any Decoder) throws {
                    let c = try decoder.container(keyedBy: RuleKeys.self)
                    self.type = try c.decode(String.self, forKey: .type)
                    self.payload = try c.decode(String.self, forKey: .payload)
                    self.proxy = try c.decode(String.self, forKey: .proxy)
                }
            }

            init(from decoder: any Decoder) throws {
                let root = try decoder.container(keyedBy: RootKeys.self)
                var list = try root.nestedUnkeyedContainer(forKey: .rules)
                var internedTypes: [String: String] = [:]
                var internedProxies: [String: String] = [:]
                internedTypes.reserveCapacity(24)
                internedProxies.reserveCapacity(32)
                var out: [RoutingRule] = []
                if let est = list.count { out.reserveCapacity(est) }
                var idx = 0
                while !list.isAtEnd {
                    let raw = try list.decode(RawRule.self)
                    let canonicalType =
                        internedTypes[raw.type]
                        ?? {
                            internedTypes[raw.type] = raw.type
                            return raw.type
                        }()
                    let canonicalProxy =
                        internedProxies[raw.proxy]
                        ?? {
                            internedProxies[raw.proxy] = raw.proxy
                            return raw.proxy
                        }()
                    out.append(
                        RoutingRule(
                            id: idx, type: canonicalType, payload: raw.payload, proxy: canonicalProxy))
                    idx += 1
                }
                self.rules = out
            }
        }
        return try await getJSON("/rules", as: StreamedRulesDTO.self).rules
    }

    public func providers() async throws -> [ProviderInfo] {
        struct ProviderDTO: Decodable {
            let name: String?
            let vehicleType: String?
            let format: String?
            let updatedAt: String?
            let ruleCount: Int?
            let proxies: CountedJSONArray?
        }
        struct RootDTO: Decodable { let providers: [String: ProviderDTO] }

        async let proxyRes = getJSON("/providers/proxies", as: RootDTO.self)
        async let ruleRes = getJSON("/providers/rules", as: RootDTO.self)
        let (pRoot, rRoot) = try await (proxyRes, ruleRes)

        let pList = pRoot.providers
            .filter { ($0.value.vehicleType ?? "HTTP").lowercased() != "compatible" }
            .sorted(by: { $0.key < $1.key })
            .map { key, v in
                ProviderInfo(
                    name: v.name ?? key,
                    kind: .proxy,
                    vehicleType: v.vehicleType ?? "HTTP",
                    format: v.format,
                    count: v.proxies?.count ?? 0,
                    updatedAt: v.updatedAt.flatMap(Self.parseISO8601Timestamp))
            }
        let rList = rRoot.providers
            .filter { ($0.value.vehicleType ?? "HTTP").lowercased() != "compatible" }
            .sorted(by: { $0.key < $1.key })
            .map { key, v in
                ProviderInfo(
                    name: v.name ?? key,
                    kind: .rule,
                    vehicleType: v.vehicleType ?? "HTTP",
                    format: v.format,
                    count: v.ruleCount ?? 0,
                    updatedAt: v.updatedAt.flatMap(Self.parseISO8601Timestamp))
            }
        return pList + rList
    }

    public func connections() async throws -> ConnectionSnapshot {
        try await getJSON("/connections", timeoutSeconds: 10, as: DecodedConnectionSnapshot.self).snapshot
    }

    // MARK: - Mutations

    public func setMode(_ mode: CoreMode) async throws {
        try await sendJSON(method: "PATCH", path: "/configs", body: ["mode": mode.rawValue])
    }

    public func setLogLevel(_ level: LogLevel) async throws {
        try await sendJSON(method: "PATCH", path: "/configs", body: ["log-level": level.rawValue])
    }

    public func selectProxy(group: String, proxy: String) async throws {
        let encoded = encodePathSegment(group)
        try await sendJSON(method: "PUT", path: "/proxies/\(encoded)", body: ["name": proxy])
    }

    public func testLatency(proxy: String, url: String, timeoutMs: Int) async throws -> Int {
        struct DTO: Decodable { let delay: Int }
        let encoded = encodePathSegment(proxy)
        let items = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "timeout", value: String(timeoutMs)),
        ]
        let reqTimeout = max(15.0, TimeInterval(timeoutMs) / 1000.0 + 10.0)
        let raw = try await getJSON(
            "/proxies/\(encoded)/delay", query: items, timeoutSeconds: reqTimeout, as: DTO.self
        ).delay
        guard raw >= 0 else {
            throw AppError.network("Proxy latency test timed out.")
        }
        return max(1, raw)
    }

    public func testGroupLatency(group: String, url: String, timeoutMs: Int) async throws -> [String: Int] {
        let encoded = encodePathSegment(group)
        let items = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "timeout", value: String(timeoutMs)),
        ]
        let reqTimeout = max(15.0, TimeInterval(timeoutMs) / 1000.0 + 10.0)
        let rawMap = try await getJSON(
            "/group/\(encoded)/delay", query: items, timeoutSeconds: reqTimeout, as: [String: Int].self)
        return rawMap.filter { $0.value > 0 }
    }

    public func closeConnection(id: String) async throws {
        let encoded = encodePathSegment(id)
        try await send(method: "DELETE", path: "/connections/\(encoded)")
    }

    public func closeAllConnections() async throws {
        try await send(method: "DELETE", path: "/connections")
    }

    public func refreshProxyProvider(name: String) async throws {
        try await send(method: "PUT", path: "/providers/proxies/\(encodePathSegment(name))")
    }

    public func refreshRuleProvider(name: String) async throws {
        try await send(method: "PUT", path: "/providers/rules/\(encodePathSegment(name))")
    }

    public func refreshGeo() async throws {
        try await send(method: "POST", path: "/configs/geo", timeoutSeconds: 120)
    }

    public func clearDNSCache() async throws {
        try await send(method: "POST", path: "/cache/dns/flush")
    }

    public func clearFakeIPCache() async throws {
        try await send(method: "POST", path: "/cache/fakeip/flush")
    }

    // MARK: - WebSocket Streams

    public func streamTraffic() -> AsyncThrowingStream<TrafficSample, Error> {
        struct DTO: Decodable {
            let up: Int64
            let down: Int64
        }
        return webSocketStream(
            path: "/traffic",
            bufferingPolicy: .bufferingNewest(1),
            maxMessageBytes: 64 * 1024
        ) { data, decoder in
            let dto = try decoder.decode(DTO.self, from: data)
            return TrafficSample(uploadBytesPerSec: dto.up, downloadBytesPerSec: dto.down)
        }
    }

    public func streamMemory() -> AsyncThrowingStream<MemorySample, Error> {
        struct DTO: Decodable {
            let inuse: UInt64
            let oslimit: UInt64?
        }
        return webSocketStream(
            path: "/memory",
            bufferingPolicy: .bufferingNewest(1),
            maxMessageBytes: 64 * 1024
        ) { data, decoder in
            let dto = try decoder.decode(DTO.self, from: data)
            return MemorySample(inUseBytes: dto.inuse, limitBytes: dto.oslimit)
        }
    }

    public func streamConnections() -> AsyncThrowingStream<ConnectionSnapshot, Error> {
        webSocketStream(
            path: "/connections",
            bufferingPolicy: .bufferingNewest(1),
            maxMessageBytes: 4 * 1024 * 1024,
            enableKeepalivePing: false,
            makeDecoder: {
                let decoder = JSONDecoder()
                decoder.userInfo[ConnectionDateCache.userInfoKey] = ConnectionDateCache()
                decoder.userInfo[StringInternBox.userInfoKey] = StringInternBox()
                return decoder
            }
        ) { data, decoder in
            (decoder.userInfo[StringInternBox.userInfoKey] as? StringInternBox)?.resetIfOversized()
            return try decoder.decode(DecodedConnectionSnapshot.self, from: data).snapshot
        }
    }

    public func streamLogs(level: LogLevel) -> AsyncThrowingStream<LogEntry, Error> {
        struct DTO: Decodable {
            let type: String
            let payload: String
        }
        return webSocketStream(
            path: "/logs",
            query: [URLQueryItem(name: "level", value: level.rawValue)],
            bufferingPolicy: .bufferingNewest(64),
            maxMessageBytes: 256 * 1024,
            enableKeepalivePing: true
        ) { data, decoder in
            let dto = try decoder.decode(DTO.self, from: data)
            let cappedPayload: String
            if dto.payload.utf8.count > 16 * 1024 {
                cappedPayload = UTF8Truncator.truncate(dto.payload, maxBytes: 16 * 1024) + " … [truncated]"
            } else {
                cappedPayload = dto.payload
            }
            return LogEntry(
                level: LogLevel(rawValue: dto.type.lowercased()) ?? .info, source: "core",
                message: cappedPayload)
        }
    }

    // MARK: - HTTP / WS Plumbing

    private func makeRequest(
        method: String, path: String, query: [URLQueryItem] = [], webSocket: Bool = false
    ) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = webSocket ? "ws" : "http"
        components.host = endpoint.host
        components.port = endpoint.port
        components.percentEncodedPath = path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw AppError.invalidInput(
                "Invalid controller endpoint URL: \(endpoint.host):\(endpoint.port)\(path)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if !webSocket {
            req.timeoutInterval = 10
        }
        if !endpoint.secret.isEmpty {
            req.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func performDataTask(_ req: URLRequest) async throws -> (Data, URLResponse) {
        let activeSession = state.withLock { s -> URLSession? in
            s.isClosed ? nil : s.restSession
        }
        guard let activeSession else {
            throw AppError.cancelled
        }
        do {
            return try await activeSession.data(for: req)
        } catch {
            if state.withLock({ $0.isClosed }) {
                throw AppError.cancelled
            }
            throw error
        }
    }

    private func getJSON<T: Decodable>(
        _ path: String,
        query: [URLQueryItem] = [],
        timeoutSeconds: TimeInterval? = nil,
        as type: T.Type
    ) async throws -> T {
        var req = try makeRequest(method: "GET", path: path, query: query)
        if let timeoutSeconds {
            req.timeoutInterval = timeoutSeconds
        }
        let (data, response) = try await performDataTask(req)
        try validateHTTP(response, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func sendJSON(method: String, path: String, body: [String: String]) async throws {
        var req = try makeRequest(method: method, path: path)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await performDataTask(req)
        try validateHTTP(response, data: data)
    }

    private func send(method: String, path: String, timeoutSeconds: TimeInterval? = nil) async throws {
        var req = try makeRequest(method: method, path: path)
        if let timeoutSeconds {
            req.timeoutInterval = timeoutSeconds
        }
        let (data, response) = try await performDataTask(req)
        try validateHTTP(response, data: data)
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AppError.network("Invalid HTTP response from core controller.")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw AppError.coreAPIError(statusCode: http.statusCode, message: msg)
        }
    }

    private static func abortWebSocket(_ ws: URLSessionWebSocketTask, code: URLSessionWebSocketTask.CloseCode)
    {
        ws.cancel(with: code, reason: nil)
        (ws as URLSessionTask).cancel()
    }

    private func webSocketStream<T: Sendable>(
        path: String,
        query: [URLQueryItem] = [],
        bufferingPolicy: AsyncThrowingStream<T, Error>.Continuation.BufferingPolicy = .bufferingNewest(16),
        maxMessageBytes: Int = 4 * 1024 * 1024,
        enableKeepalivePing: Bool = false,
        makeDecoder: @escaping @Sendable () -> JSONDecoder = { JSONDecoder() },
        decode: @escaping @Sendable (Data, JSONDecoder) throws -> T
    ) -> AsyncThrowingStream<T, Error> {
        let req: URLRequest
        do {
            req = try makeRequest(method: "GET", path: path, query: query, webSocket: true)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            let wsTask = state.withLock { s -> URLSessionWebSocketTask? in
                guard !s.isClosed, let session = s.wsSession else { return nil }
                return session.webSocketTask(with: req)
            }
            guard let ws = wsTask else {
                continuation.finish(throwing: AppError.cancelled)
                return
            }
            ws.maximumMessageSize = maxMessageBytes

            let pingTask: Task<Void, Never>? =
                enableKeepalivePing
                ? Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(25))
                        guard !Task.isCancelled else { break }
                        do {
                            try await Self.sendPingWithTimeout(ws, timeoutSeconds: 10)
                        } catch {
                            Self.abortWebSocket(ws, code: .goingAway)
                            break
                        }
                    }
                }
                : nil

            let task = Task.detached(priority: .utility) {
                let decoder = makeDecoder()
                var lastLoggedWarningAt: ContinuousClock.Instant?
                ws.resume()
                defer {
                    pingTask?.cancel()
                    Self.abortWebSocket(ws, code: .normalClosure)
                }
                do {
                    while !Task.isCancelled {
                        let message = try await ws.receive()
                        do {
                            let decoded: T
                            switch message {
                            case .data(let d):
                                decoded = try decode(d, decoder)
                            case .string(let s):
                                var sCopy = s
                                decoded = try withExtendedLifetime(sCopy) {
                                    if let fast = try sCopy.withUTF8({ utf8 -> T? in
                                        guard let base = utf8.baseAddress else {
                                            return try decode(Data(), decoder)
                                        }
                                        let view = Data(
                                            bytesNoCopy: UnsafeMutableRawPointer(mutating: base),
                                            count: utf8.count,
                                            deallocator: .none)
                                        return try decode(view, decoder)
                                    }) {
                                        return fast
                                    }
                                    return try decode(Data(sCopy.utf8), decoder)
                                }
                            @unknown default:
                                continue
                            }
                            continuation.yield(decoded)
                        } catch {
                            let now = ContinuousClock.now
                            if lastLoggedWarningAt == nil
                                || lastLoggedWarningAt!.duration(to: now) >= .seconds(30)
                            {
                                lastLoggedWarningAt = now
                                NSLog(
                                    "[ClashYuer] Mihomo WebSocket decode warning on %@: %@", path,
                                    error.localizedDescription)
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    if !Task.isCancelled {
                        if let http = ws.response as? HTTPURLResponse,
                            http.statusCode != 101,
                            !(200...299).contains(http.statusCode)
                        {
                            continuation.finish(
                                throwing: AppError.coreAPIError(
                                    statusCode: http.statusCode,
                                    message: "HTTP \(http.statusCode)"))
                        } else {
                            continuation.finish(throwing: error)
                        }
                    } else {
                        continuation.finish()
                    }
                }
            }
            continuation.onTermination = { _ in
                pingTask?.cancel()
                task.cancel()
                Self.abortWebSocket(ws, code: .normalClosure)
            }
        }
    }

    private static func sendPingWithTimeout(_ ws: URLSessionWebSocketTask, timeoutSeconds: Double)
        async throws
    {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket keepalive ping timed out.") }
        ) { finish in
            ws.sendPing { error in
                if let error {
                    _ = finish(.failure(error))
                } else {
                    _ = finish(.success(true))
                }
            }
        }
    }

    private func encodePathSegment(_ segment: String) -> String {
        if segment == "." { return "%2E" }
        if segment == ".." { return "%2E%2E" }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    private static let isoFractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoStandardStyle = Date.ISO8601FormatStyle()

    /// Fast zero-allocation ASCII RFC 3339 / ISO-8601 parser with Foundation fallback.
    static func parseISO8601Timestamp(_ value: String) -> Date? {
        if let fast = parseFastRFC3339(value), fast.timeIntervalSince1970 > 0 {
            return fast
        }
        let style = value.utf8.contains(UInt8(ascii: ".")) ? isoFractionalStyle : isoStandardStyle
        if let parsed = try? style.parse(value), parsed.timeIntervalSince1970 > 0 {
            return parsed
        }
        return nil
    }

    private static func parseFastRFC3339(_ value: String) -> Date? {
        var copy = value
        return copy.withUTF8 { utf8 in
            guard utf8.count >= 20,
                utf8[4] == UInt8(ascii: "-"),
                utf8[7] == UInt8(ascii: "-"),
                utf8[10] == UInt8(ascii: "T") || utf8[10] == UInt8(ascii: "t"),
                utf8[13] == UInt8(ascii: ":"),
                utf8[16] == UInt8(ascii: ":")
            else { return nil }

            @inline(__always)
            func dec(_ pos: Int, _ len: Int) -> Int? {
                var v = 0
                for k in 0..<len {
                    let b = utf8[pos + k]
                    guard b >= 0x30 && b <= 0x39 else { return nil }
                    v = v * 10 + Int(b - 0x30)
                }
                return v
            }

            guard let year = dec(0, 4),
                let month = dec(5, 2), (1...12).contains(month),
                let day = dec(8, 2),
                let hour = dec(11, 2), (0...23).contains(hour),
                let minute = dec(14, 2), (0...59).contains(minute),
                let second = dec(17, 2), (0...60).contains(second)
            else { return nil }

            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            let maxDay: Int =
                switch month {
                case 2: isLeap ? 29 : 28
                case 4, 6, 9, 11: 30
                default: 31
                }
            guard (1...maxDay).contains(day) else { return nil }

            var idx = 19
            var fractionalSeconds: Double = 0
            if idx < utf8.count && utf8[idx] == UInt8(ascii: ".") {
                idx += 1
                let fracStart = idx
                var num: Double = 0
                var scale: Double = 1
                while idx < utf8.count && utf8[idx] >= 0x30 && utf8[idx] <= 0x39 {
                    if scale < 1_000_000_000 {
                        num = num * 10 + Double(utf8[idx] - 0x30)
                        scale *= 10
                    }
                    idx += 1
                }
                guard idx > fracStart else { return nil }
                fractionalSeconds = num / scale
            }

            var tzOffsetSeconds = 0
            guard idx < utf8.count else { return nil }
            let tzChar = utf8[idx]
            if tzChar == UInt8(ascii: "Z") || tzChar == UInt8(ascii: "z") {
                guard idx + 1 == utf8.count else { return nil }
            } else if tzChar == UInt8(ascii: "+") || tzChar == UInt8(ascii: "-") {
                let sign = tzChar == UInt8(ascii: "-") ? -1 : 1
                guard idx + 6 == utf8.count,
                    utf8[idx + 3] == UInt8(ascii: ":"),
                    let tzH = dec(idx + 1, 2), (0...23).contains(tzH),
                    let tzM = dec(idx + 4, 2), (0...59).contains(tzM)
                else { return nil }
                tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
            } else {
                return nil
            }

            let y = year - (month <= 2 ? 1 : 0)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146_097 + doe - 719_468
            let epochSeconds =
                Double(days * 86_400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds)
                + fractionalSeconds
            return Date(timeIntervalSince1970: epochSeconds)
        }
    }
}

private struct CountedJSONArray: Decodable {
    let count: Int

    init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var n = 0
        while !container.isAtEnd {
            _ = try container.decode(IgnoredJSONValue.self)
            n += 1
        }
        self.count = n
    }
}

/// Confined exclusively to a single serial `JSONDecoder` inside `webSocketStream`'s receive task.
private final class StringInternBox: Sendable {
    static let userInfoKey = CodingUserInfoKey(rawValue: "com.clashyuer.mihomo.stringInternBox")!
    private let pool = Mutex<[String: String]>([:])

    func intern(_ value: String) -> String {
        if value.isEmpty { return "" }
        return pool.withLock { map in
            if let hit = map[value] { return hit }
            map[value] = value
            return value
        }
    }

    func resetIfOversized() {
        pool.withLock { map in
            if map.count > 512 {
                map.removeAll(keepingCapacity: true)
            }
        }
    }
}

/// Confined exclusively to a single serial `JSONDecoder` inside `webSocketStream`'s receive task.
private final class ConnectionDateCache: Sendable {
    static let userInfoKey = CodingUserInfoKey(rawValue: "com.clashyuer.mihomo.connectionDateCache")!
    private let entries = Mutex<[String: (raw: String, date: Date)]>([:])

    func resolve(id: String, raw: String) -> Date {
        entries.withLock { map in
            if let cached = map[id], cached.raw == raw {
                return cached.date
            }
            let parsed = MihomoSession.parseISO8601Timestamp(raw) ?? Date()
            map[id] = (raw, parsed)
            return parsed
        }
    }

    func needsPrune(activeCount: Int) -> Bool {
        entries.withLock { $0.count > activeCount + 256 }
    }

    func prune(activeIDs: [String]) {
        let keep = Set(activeIDs)
        entries.withLock { map in
            map = map.filter { keep.contains($0.key) }
        }
    }
}

/// Decodes `/connections` directly into `ConnectionSnapshot` + `[ConnectionItem]` in a single pass.
private struct DecodedConnectionSnapshot: Decodable {
    let snapshot: ConnectionSnapshot

    private enum RootKeys: String, CodingKey {
        case downloadTotal
        case uploadTotal
        case connections
    }

    private struct DecodedItem: Decodable {
        let item: ConnectionItem

        private enum ItemKeys: String, CodingKey {
            case id, metadata, upload, download, start, chains, rule, rulePayload
        }
        private enum MetaKeys: String, CodingKey {
            case network, type, sourceIP, destinationIP, sourcePort, destinationPort, host, process,
                processPath
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: ItemKeys.self)
            let id = try c.decode(String.self, forKey: .id)
            let m = try c.nestedContainer(keyedBy: MetaKeys.self, forKey: .metadata)
            let upload = try c.decode(Int64.self, forKey: .upload)
            let download = try c.decode(Int64.self, forKey: .download)
            let startRaw = try c.decode(String.self, forKey: .start)
            let cache = decoder.userInfo[ConnectionDateCache.userInfoKey] as? ConnectionDateCache
            let startTime =
                cache?.resolve(id: id, raw: startRaw)
                ?? (MihomoSession.parseISO8601Timestamp(startRaw) ?? Date())
            let rawChains = (try? c.decodeIfPresent([String].self, forKey: .chains)) ?? []
            let interner = decoder.userInfo[StringInternBox.userInfoKey] as? StringInternBox
            func intern(_ s: String) -> String {
                interner?.intern(s) ?? s
            }
            let formattedChains: String
            if rawChains.isEmpty {
                formattedChains = ""
            } else if rawChains.count == 1 {
                formattedChains = intern(rawChains[0])
            } else {
                var built = rawChains[rawChains.count - 1]
                for idx in stride(from: rawChains.count - 2, through: 0, by: -1) {
                    built += " → "
                    built += rawChains[idx]
                }
                formattedChains = intern(built)
            }
            self.item = ConnectionItem(
                id: id,
                host: (try? m.decodeIfPresent(String.self, forKey: .host)) ?? "",
                destinationIP: (try? m.decodeIfPresent(String.self, forKey: .destinationIP)) ?? "",
                destinationPort: (try? m.decodeIfPresent(String.self, forKey: .destinationPort)) ?? "",
                sourceIP: (try? m.decodeIfPresent(String.self, forKey: .sourceIP)) ?? "",
                sourcePort: (try? m.decodeIfPresent(String.self, forKey: .sourcePort)) ?? "",
                network: intern((try? m.decodeIfPresent(String.self, forKey: .network)) ?? ""),
                type: intern((try? m.decodeIfPresent(String.self, forKey: .type)) ?? ""),
                process: intern((try? m.decodeIfPresent(String.self, forKey: .process)) ?? ""),
                processPath: intern((try? m.decodeIfPresent(String.self, forKey: .processPath)) ?? ""),
                rule: intern((try? c.decodeIfPresent(String.self, forKey: .rule)) ?? ""),
                rulePayload: (try? c.decodeIfPresent(String.self, forKey: .rulePayload)) ?? "",
                chainsText: formattedChains,
                uploadBytes: upload,
                downloadBytes: download,
                startTime: startTime)
        }
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: RootKeys.self)
        let down = (try? c.decodeIfPresent(Int64.self, forKey: .downloadTotal)) ?? 0
        let up = (try? c.decodeIfPresent(Int64.self, forKey: .uploadTotal)) ?? 0
        var items: [ConnectionItem] = []
        if c.contains(.connections), (try? c.decodeNil(forKey: .connections)) != true,
            var list = try? c.nestedUnkeyedContainer(forKey: .connections)
        {
            if let est = list.count { items.reserveCapacity(est) }
            while !list.isAtEnd {
                if let decoded = try? list.decode(DecodedItem.self) {
                    items.append(decoded.item)
                } else {
                    _ = try list.decode(IgnoredJSONValue.self)
                }
            }
        }
        if let cache = decoder.userInfo[ConnectionDateCache.userInfoKey] as? ConnectionDateCache,
            cache.needsPrune(activeCount: items.count)
        {
            cache.prune(activeIDs: items.map(\.id))
        }
        self.snapshot = ConnectionSnapshot(downloadTotal: down, uploadTotal: up, connections: items)
    }
}
