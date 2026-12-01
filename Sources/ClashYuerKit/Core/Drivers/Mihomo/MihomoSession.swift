import CryptoKit
import Darwin
import Foundation
import Network
import Synchronization

/// Mihomo REST & WebSocket session with `Mutex` synchronization,
/// deterministic `NWConnection` loopback WebSocket teardown, and fast ASCII ISO-8601 parsing.
public final class MihomoSession: Sendable {
    public static let restMaxConnectionsPerHost = 128

    private struct SessionState {
        var restSession: URLSession?
        var activeWebSockets: [UUID: LoopbackWebSocketClient] = [:]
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

        self.state = Mutex(
            SessionState(
                restSession: URLSession(configuration: restConfig),
                activeWebSockets: [:],
                isClosed: false))
    }

    deinit {
        close()
    }

    public func close() {
        let (restToInvalidate, wsToClose) = state.withLock {
            s -> (URLSession?, [LoopbackWebSocketClient]) in
            guard !s.isClosed else { return (nil, []) }
            s.isClosed = true
            let rest = s.restSession
            let sockets = Array(s.activeWebSockets.values)
            s.restSession = nil
            s.activeWebSockets.removeAll()
            return (rest, sockets)
        }
        restToInvalidate?.invalidateAndCancel()
        for ws in wsToClose {
            ws.close()
        }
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

    public func reloadConfig(path: String, force: Bool = true) async throws {
        let query = force ? [URLQueryItem(name: "force", value: "true")] : []
        try await sendJSON(
            method: "PUT",
            path: "/configs",
            query: query,
            body: ["path": path],
            timeoutSeconds: 30)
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

    public func closeConnections(inGroup group: String? = nil) async throws {
        guard let group else {
            try await closeAllConnections()
            return
        }
        struct MinimalRootDTO: Decodable {
            struct ItemDTO: Decodable {
                let id: String
                let chains: [String]?
            }
            let connections: [ItemDTO]?
        }
        let root = try await getJSON("/connections", timeoutSeconds: 10, as: MinimalRootDTO.self)
        let targetIDs = (root.connections ?? []).compactMap { item -> String? in
            guard let chains = item.chains, chains.contains(group) else { return nil }
            return item.id
        }
        guard !targetIDs.isEmpty else { return }

        let maxBatchConcurrency = 20
        var nextIndex = 0
        await withTaskGroup(of: Void.self) { taskGroup in
            while nextIndex < min(maxBatchConcurrency, targetIDs.count) {
                let connID = targetIDs[nextIndex]
                nextIndex += 1
                taskGroup.addTask { [self] in
                    try? await self.closeConnection(id: connID)
                }
            }
            for await _ in taskGroup {
                guard !Task.isCancelled else {
                    taskGroup.cancelAll()
                    return
                }
                if nextIndex < targetIDs.count {
                    let connID = targetIDs[nextIndex]
                    nextIndex += 1
                    taskGroup.addTask { [self] in
                        try? await self.closeConnection(id: connID)
                    }
                }
            }
        }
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

    private func sendJSON(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: [String: String],
        timeoutSeconds: TimeInterval? = nil
    ) async throws {
        var req = try makeRequest(method: method, path: path, query: query)
        if let timeoutSeconds {
            req.timeoutInterval = timeoutSeconds
        }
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

    private func makeWebSocketTarget(path: String, query: [URLQueryItem]) throws -> String {
        guard (1...65535).contains(endpoint.port), !endpoint.host.isEmpty else {
            throw AppError.invalidInput(
                "Invalid controller endpoint URL: \(endpoint.host):\(endpoint.port)\(path)")
        }
        var components = URLComponents()
        components.scheme = "ws"
        components.host = endpoint.host
        components.port = endpoint.port
        components.percentEncodedPath = path
        if !query.isEmpty { components.queryItems = query }
        guard components.url != nil else {
            throw AppError.invalidInput(
                "Invalid controller endpoint URL: \(endpoint.host):\(endpoint.port)\(path)")
        }
        let encodedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let encodedQuery = components.percentEncodedQuery, !encodedQuery.isEmpty {
            return "\(encodedPath)?\(encodedQuery)"
        }
        return encodedPath
    }

    private func unregisterWebSocket(_ id: UUID) {
        _ = state.withLock { $0.activeWebSockets.removeValue(forKey: id) }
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
        let requestTarget: String
        do {
            requestTarget = try makeWebSocketTarget(path: path, query: query)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let targetEndpoint = self.endpoint
        return AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            let streamID = UUID()
            let client: LoopbackWebSocketClient
            do {
                client = try LoopbackWebSocketClient(
                    endpoint: targetEndpoint,
                    requestTarget: requestTarget,
                    maxMessageBytes: maxMessageBytes)
            } catch {
                continuation.finish(throwing: error)
                return
            }

            let registered = self.state.withLock { s -> Bool in
                guard !s.isClosed else { return false }
                s.activeWebSockets[streamID] = client
                return true
            }
            guard registered else {
                client.close()
                continuation.finish(throwing: AppError.cancelled)
                return
            }

            let pingTask: Task<Void, Never>? =
                enableKeepalivePing
                ? Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(25))
                        guard !Task.isCancelled else { break }
                        do {
                            try await client.sendKeepalivePing(timeoutSeconds: 10)
                        } catch {
                            client.close()
                            break
                        }
                    }
                }
                : nil

            let task = Task.detached(priority: .utility) { [weak self] in
                let decoder = makeDecoder()
                var lastLoggedWarningAt: ContinuousClock.Instant?
                defer {
                    pingTask?.cancel()
                    self?.unregisterWebSocket(streamID)
                    client.close()
                }
                do {
                    try await client.connectAndHandshake(timeoutSeconds: 10)
                    while !Task.isCancelled {
                        let messageData = try await client.receiveMessage()
                        do {
                            let decoded = try decode(messageData, decoder)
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
                        continuation.finish(throwing: error)
                    } else {
                        continuation.finish()
                    }
                }
            }
            continuation.onTermination = { [weak self] _ in
                pingTask?.cancel()
                task.cancel()
                self?.unregisterWebSocket(streamID)
                client.close()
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

// MARK: - Lightweight Loopback RFC 6455 WebSocket Client (Zero CFNetwork Retention)

/// Direct `NWConnection` RFC 6455 client for local `ws://<host>:<port>` Mihomo streams.
/// Bypasses `CFNetwork` (`URLSessionWebSocketTask` / `URLProtocol` / `ProxyConnectionEstablishment`)
/// so frequent stream open/cancel cycles (e.g. `/memory` on Popover toggle) release 100% of memory immediately.
internal final class LoopbackWebSocketClient: Sendable {
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let maxHandshakeHeaderBytes = 16 * 1024
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    private struct ClientState {
        var isClosed = false
        var readBuffer = Data()
        var readOffset = 0
        var fragmentBuffer = Data()
        var isFragmenting = false
        var pendingRead: OnceContinuation<Data>?
        var pendingPong: (@Sendable (Result<Bool, Error>) -> Bool)?
    }

    private let endpoint: CoreControllerEndpoint
    private let requestTarget: String
    private let maxMessageBytes: Int
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.clashyuer.mihomo.ws", qos: .utility)
    private let state = Mutex(ClientState())

    init(endpoint: CoreControllerEndpoint, requestTarget: String, maxMessageBytes: Int) throws {
        guard (1...65535).contains(endpoint.port),
            let nwPort = NWEndpoint.Port(rawValue: UInt16(endpoint.port))
        else {
            throw AppError.invalidInput("Invalid WebSocket port: \(endpoint.port)")
        }
        self.endpoint = endpoint
        self.requestTarget = requestTarget
        self.maxMessageBytes = max(1024, maxMessageBytes)

        let params = NWParameters.tcp
        params.preferNoProxies = true
        let nwHost: NWEndpoint.Host =
            switch endpoint.host {
            case "127.0.0.1": .ipv4(.loopback)
            case "::1": .ipv6(.loopback)
            default: NWEndpoint.Host(endpoint.host)
            }
        self.connection = NWConnection(host: nwHost, port: nwPort, using: params)
    }

    deinit {
        close()
    }

    func close() {
        let (shouldCancel, reader, pong) = state.withLock {
            s -> (Bool, OnceContinuation<Data>?, (@Sendable (Result<Bool, Error>) -> Bool)?) in
            guard !s.isClosed else { return (false, nil, nil) }
            s.isClosed = true
            s.readBuffer.removeAll(keepingCapacity: false)
            s.readOffset = 0
            s.fragmentBuffer.removeAll(keepingCapacity: false)
            s.isFragmenting = false
            let r = s.pendingRead
            let p = s.pendingPong
            s.pendingRead = nil
            s.pendingPong = nil
            return (true, r, p)
        }
        reader?.resume(throwing: AppError.cancelled)
        _ = pong?(.failure(AppError.cancelled))
        if shouldCancel {
            connection.stateUpdateHandler = nil
            connection.forceCancel()
        }
    }

    func connectAndHandshake(timeoutSeconds: Double) async throws {
        try await waitUntilReady(timeoutSeconds: timeoutSeconds)

        var rng = SystemRandomNumberGenerator()
        var keyBytes = [UInt8](repeating: 0, count: 16)
        for idx in keyBytes.indices {
            keyBytes[idx] = UInt8.random(in: 0...255, using: &rng)
        }
        let secKey = Data(keyBytes).base64EncodedString()
        let expectedAccept = Data(
            Insecure.SHA1.hash(data: Data((secKey + Self.wsGUID).utf8))
        ).base64EncodedString()

        let hostField: String
        if endpoint.host.contains(":") && !endpoint.host.hasPrefix("[") {
            hostField = "[\(endpoint.host)]:\(endpoint.port)"
        } else {
            hostField = "\(endpoint.host):\(endpoint.port)"
        }

        var requestLines = [
            "GET \(requestTarget) HTTP/1.1",
            "Host: \(hostField)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(secKey)",
            "Sec-WebSocket-Version: 13",
        ]
        if !endpoint.secret.isEmpty {
            requestLines.append("Authorization: Bearer \(endpoint.secret)")
        }
        let rawRequest = Data((requestLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        try await sendRaw(rawRequest, timeoutSeconds: timeoutSeconds)

        let headerData = try await readHandshakeHeaders(timeoutSeconds: timeoutSeconds)
        guard
            let headerText = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1)
        else {
            throw AppError.network("Malformed HTTP response during WebSocket handshake.")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw AppError.network("Empty HTTP status line during WebSocket handshake.")
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
            statusParts[0].hasPrefix("HTTP/1."),
            let statusCode = Int(statusParts[1])
        else {
            throw AppError.network("Invalid HTTP status line during WebSocket handshake.")
        }
        guard statusCode == 101 else {
            throw AppError.coreAPIError(statusCode: statusCode, message: "HTTP \(statusCode)")
        }

        var acceptHeader: String?
        var hasUpgrade = false
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "sec-websocket-accept" {
                acceptHeader = value
            } else if name == "upgrade", value.lowercased().contains("websocket") {
                hasUpgrade = true
            }
        }
        guard hasUpgrade, acceptHeader == expectedAccept else {
            throw AppError.network("WebSocket handshake verification failed.")
        }
    }

    func receiveMessage() async throws -> Data {
        while true {
            try Task.checkCancellation()
            try await ensureBufferedBytes(2)
            let (b0, b1) = state.withLock { s -> (UInt8, UInt8) in
                let first = s.readBuffer[s.readBuffer.startIndex + s.readOffset]
                let second = s.readBuffer[s.readBuffer.startIndex + s.readOffset + 1]
                s.readOffset += 2
                return (first, second)
            }

            let fin = (b0 & 0x80) != 0
            let rsv = b0 & 0x70
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            let len7 = Int(b1 & 0x7F)

            if rsv != 0 {
                throw AppError.network("Unsupported WebSocket extension bits (0x\(String(rsv, radix: 16))).")
            }
            if opcode >= 0x08 && (!fin || len7 > 125) {
                throw AppError.network("Invalid WebSocket control frame.")
            }

            let payloadLength: Int
            if len7 == 126 {
                try await ensureBufferedBytes(2)
                payloadLength = state.withLock { s in
                    let base = s.readBuffer.startIndex + s.readOffset
                    let hi = Int(s.readBuffer[base])
                    let lo = Int(s.readBuffer[base + 1])
                    s.readOffset += 2
                    return (hi << 8) | lo
                }
            } else if len7 == 127 {
                try await ensureBufferedBytes(8)
                let rawLen: UInt64 = state.withLock { s in
                    let base = s.readBuffer.startIndex + s.readOffset
                    var v: UInt64 = 0
                    for i in 0..<8 {
                        v = (v << 8) | UInt64(s.readBuffer[base + i])
                    }
                    s.readOffset += 8
                    return v
                }
                guard rawLen <= UInt64(maxMessageBytes) else {
                    throw AppError.network("WebSocket frame exceeds \(maxMessageBytes) bytes.")
                }
                payloadLength = Int(rawLen)
            } else {
                payloadLength = len7
            }

            guard payloadLength <= maxMessageBytes else {
                throw AppError.network("WebSocket frame exceeds \(maxMessageBytes) bytes.")
            }

            var maskKey: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
            if masked {
                try await ensureBufferedBytes(4)
                maskKey = state.withLock { s in
                    let base = s.readBuffer.startIndex + s.readOffset
                    s.readOffset += 4
                    return (
                        s.readBuffer[base],
                        s.readBuffer[base + 1],
                        s.readBuffer[base + 2],
                        s.readBuffer[base + 3]
                    )
                }
            }

            var payload: Data
            if payloadLength > 0 {
                try await ensureBufferedBytes(payloadLength)
                payload = state.withLock { s in
                    let start = s.readBuffer.startIndex + s.readOffset
                    let slice = Data(s.readBuffer[start..<(start + payloadLength)])
                    s.readOffset += payloadLength
                    Self.compactReadBufferIfNeeded(&s)
                    return slice
                }
                if masked {
                    let keyArr = [maskKey.0, maskKey.1, maskKey.2, maskKey.3]
                    payload.withUnsafeMutableBytes { buf in
                        guard let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<buf.count {
                            ptr[i] ^= keyArr[i & 3]
                        }
                    }
                }
            } else {
                payload = Data()
                state.withLock { Self.compactReadBufferIfNeeded(&$0) }
            }

            // Any valid frame from the peer proves connection liveness for keepalive ping waiters.
            let pongWaiter = state.withLock { s -> (@Sendable (Result<Bool, Error>) -> Bool)? in
                let w = s.pendingPong
                s.pendingPong = nil
                return w
            }
            _ = pongWaiter?(.success(true))

            switch opcode {
            case 0x08:  // Close
                _ = try? await sendMaskedFrame(opcode: 0x08, payload: Data(), timeoutSeconds: 1)
                close()
                throw AppError.network("WebSocket closed by controller.")
            case 0x09:  // Ping -> reply with masked Pong
                try await sendMaskedFrame(opcode: 0x0A, payload: payload, timeoutSeconds: 5)
            case 0x0A:  // Pong
                continue
            case 0x01, 0x02:  // Text or Binary
                let wasFragmenting = state.withLock { $0.isFragmenting }
                if wasFragmenting {
                    throw AppError.network("Unexpected new WebSocket data frame before FIN.")
                }
                if fin {
                    return payload
                }
                state.withLock { s in
                    s.isFragmenting = true
                    s.fragmentBuffer = payload
                }
            case 0x00:  // Continuation
                let completed: Data? = try state.withLock { s in
                    guard s.isFragmenting else {
                        throw AppError.network("Unexpected WebSocket continuation frame.")
                    }
                    guard s.fragmentBuffer.count + payload.count <= self.maxMessageBytes else {
                        throw AppError.network(
                            "Fragmented WebSocket message exceeds \(self.maxMessageBytes) bytes.")
                    }
                    s.fragmentBuffer.append(payload)
                    if fin {
                        let full = s.fragmentBuffer
                        s.fragmentBuffer.removeAll(keepingCapacity: false)
                        s.isFragmenting = false
                        return full
                    }
                    return nil
                }
                if let completed {
                    return completed
                }
            default:
                throw AppError.network("Unsupported WebSocket opcode 0x\(String(opcode, radix: 16)).")
            }
        }
    }

    func sendKeepalivePing(timeoutSeconds: Double) async throws {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket keepalive ping timed out.") },
            onTimeout: { [self] in
                state.withLock { $0.pendingPong = nil }
            },
            onCancel: { [self] in
                state.withLock { $0.pendingPong = nil }
            }
        ) { [self] finish in
            let installed = state.withLock { s -> Bool in
                guard !s.isClosed else { return false }
                let prev = s.pendingPong
                s.pendingPong = finish
                _ = prev?(.success(true))
                return true
            }
            guard installed else {
                _ = finish(.failure(AppError.cancelled))
                return
            }
            Task.detached(priority: .utility) { [self] in
                do {
                    try await sendMaskedFrame(
                        opcode: 0x09, payload: Data(), timeoutSeconds: min(5, timeoutSeconds))
                } catch {
                    let cleared = state.withLock { s -> (@Sendable (Result<Bool, Error>) -> Bool)? in
                        let w = s.pendingPong
                        s.pendingPong = nil
                        return w
                    }
                    _ = cleared?(.failure(error))
                }
            }
        }
    }

    private static func compactReadBufferIfNeeded(_ s: inout ClientState) {
        if s.readOffset >= s.readBuffer.count {
            s.readBuffer.removeAll(keepingCapacity: s.readBuffer.count <= 65536)
            s.readOffset = 0
        } else if s.readOffset >= 8192 {
            s.readBuffer.removeSubrange(0..<s.readOffset)
            s.readOffset = 0
        }
    }

    private func waitUntilReady(timeoutSeconds: Double) async throws {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket connection timed out.") },
            onTimeout: { [self] in close() },
            onCancel: { [self] in close() }
        ) { [self] finish in
            let isAlreadyClosed = state.withLock { $0.isClosed }
            if isAlreadyClosed {
                _ = finish(.failure(AppError.cancelled))
                return
            }
            connection.stateUpdateHandler = { [weak self] nwState in
                switch nwState {
                case .ready:
                    if finish(.success(true)) {
                        self?.connection.stateUpdateHandler = nil
                    }
                case .failed(let err):
                    if finish(.failure(AppError.network(err.localizedDescription))) {
                        self?.close()
                    }
                case .cancelled:
                    _ = finish(.failure(AppError.cancelled))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func readHandshakeHeaders(timeoutSeconds: Double) async throws -> Data {
        let deadline = ContinuousClock.now + .milliseconds(Int(max(100, timeoutSeconds * 1000)))
        while true {
            try Task.checkCancellation()
            let foundHeader: Data? = try state.withLock { s in
                if s.isClosed { throw AppError.cancelled }
                let unread = s.readBuffer[s.readOffset..<s.readBuffer.count]
                if let range = unread.range(of: Self.headerTerminator) {
                    let headerSlice = Data(unread[unread.startIndex..<range.lowerBound])
                    s.readOffset = range.upperBound - s.readBuffer.startIndex
                    Self.compactReadBufferIfNeeded(&s)
                    return headerSlice
                }
                if unread.count > Self.maxHandshakeHeaderBytes {
                    throw AppError.network("WebSocket handshake response exceeded maximum header size.")
                }
                return nil
            }
            if let foundHeader {
                return foundHeader
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            let secs = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) * 1e-18
            guard secs > 0.01 else {
                close()
                throw AppError.network("WebSocket handshake timed out.")
            }
            let chunk: Data = try await withAsyncTimeoutAndCancellation(
                timeoutSeconds: secs,
                timeoutError: { AppError.network("WebSocket handshake timed out.") },
                onTimeout: { [self] in close() },
                onCancel: { [self] in close() }
            ) { [self] finish in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
                    data, _, isComplete, error in
                    if let error {
                        _ = finish(.failure(AppError.network(error.localizedDescription)))
                        return
                    }
                    if let data, !data.isEmpty {
                        _ = finish(.success(data))
                    } else if isComplete {
                        _ = finish(
                            .failure(AppError.network("Connection closed during WebSocket handshake.")))
                    } else {
                        _ = finish(.success(Data()))
                    }
                }
            }
            if !chunk.isEmpty {
                state.withLock { $0.readBuffer.append(chunk) }
            }
        }
    }

    private func ensureBufferedBytes(_ needed: Int) async throws {
        while true {
            try Task.checkCancellation()
            let satisfied = try state.withLock { s -> Bool in
                if s.isClosed { throw AppError.cancelled }
                return (s.readBuffer.count - s.readOffset) >= needed
            }
            if satisfied { return }

            let chunk = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                    let once = OnceContinuation(cont)
                    let closedNow = state.withLock { s -> Bool in
                        if s.isClosed { return true }
                        s.pendingRead = once
                        return false
                    }
                    if closedNow {
                        once.resume(throwing: AppError.cancelled)
                        return
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                        [weak self] data, _, isComplete, error in
                        _ = self?.state.withLock { s -> Bool in
                            s.pendingRead = nil
                            return true
                        }
                        if let error {
                            once.resume(throwing: AppError.network(error.localizedDescription))
                            return
                        }
                        if let data, !data.isEmpty {
                            once.resume(returning: data)
                        } else if isComplete {
                            once.resume(throwing: AppError.network("WebSocket stream EOF."))
                        } else {
                            once.resume(returning: Data())
                        }
                    }
                }
            } onCancel: { [self] in
                close()
            }
            if !chunk.isEmpty {
                state.withLock { $0.readBuffer.append(chunk) }
            }
        }
    }

    private func sendMaskedFrame(opcode: UInt8, payload: Data, timeoutSeconds: Double) async throws {
        var rng = SystemRandomNumberGenerator()
        let mask: [UInt8] = [
            UInt8.random(in: 0...255, using: &rng),
            UInt8.random(in: 0...255, using: &rng),
            UInt8.random(in: 0...255, using: &rng),
            UInt8.random(in: 0...255, using: &rng),
        ]
        var frame = Data()
        frame.reserveCapacity(6 + payload.count)
        frame.append(0x80 | (opcode & 0x0F))
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else if payload.count <= 65535 {
            frame.append(0x80 | 126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let len64 = UInt64(payload.count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(contentsOf: mask)
        for (idx, byte) in payload.enumerated() {
            frame.append(byte ^ mask[idx & 3])
        }
        try await sendRaw(frame, timeoutSeconds: timeoutSeconds)
    }

    private func sendRaw(_ data: Data, timeoutSeconds: Double) async throws {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket write timed out.") },
            onTimeout: { [self] in close() },
            onCancel: { [self] in close() }
        ) { [self] finish in
            let isClosed = state.withLock { $0.isClosed }
            if isClosed {
                _ = finish(.failure(AppError.cancelled))
                return
            }
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        _ = finish(.failure(AppError.network(error.localizedDescription)))
                    } else {
                        _ = finish(.success(true))
                    }
                })
        }
    }
}
