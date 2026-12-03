import Darwin
import Foundation
import Network
import Synchronization

/// A per-task delegate. URLSession delivers its callbacks on the session's serial delegate queue.
private final class ControllerResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let continuation: OnceContinuation<Data>
    private var body = Data()
    private var httpFailure: Int?
    private static let errorLimit = 4096

    init(maxBytes: Int, continuation: CheckedContinuation<Data, Error>) {
        self.maxBytes = maxBytes
        self.continuation = OnceContinuation(continuation)
    }

    private var tooLarge: AppError {
        .network("Core controller response exceeds the \(maxBytes)-byte limit.")
    }

    private func httpError(_ status: Int) -> AppError {
        .coreAPIError(statusCode: status, message: String(data: body, encoding: .utf8) ?? "HTTP \(status)")
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            continuation.resume(throwing: AppError.network("Invalid HTTP response from core controller."))
            completionHandler(.cancel)
            return
        }
        if !(200...299).contains(http.statusCode) { httpFailure = http.statusCode }
        if httpFailure == nil && http.expectedContentLength > Int64(maxBytes) {
            continuation.resume(throwing: tooLarge)
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let remaining = (httpFailure == nil ? maxBytes : Self.errorLimit) - body.count
        guard data.count <= remaining else {
            if let httpFailure {
                body.append(data.prefix(remaining))
                continuation.resume(throwing: httpError(httpFailure))
            } else {
                continuation.resume(throwing: tooLarge)
            }
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation.resume(throwing: error)
        } else if let httpFailure {
            continuation.resume(throwing: httpError(httpFailure))
        } else {
            continuation.resume(returning: body)
        }
    }
}

/// Mihomo REST & WebSocket session with `Mutex` synchronization and deterministic loopback TCP WebSocket streams.
final class MihomoSession: Sendable {
    static let restMaxConnectionsPerHost = 128
    private static let catalogResponseLimit = 32 * 1024 * 1024

    private struct SessionState {
        var restSession: URLSession?
        var activeWebSockets: [UUID: LoopbackWebSocketClient] = [:]
        var isClosed = false
    }

    private let endpoint: CoreControllerEndpoint
    private let state: Mutex<SessionState>

    init(endpoint: CoreControllerEndpoint) {
        self.endpoint = endpoint
        let restConfig = URLSessionConfiguration.ephemeral
        restConfig.connectionProxyDictionary = [:]
        restConfig.httpMaximumConnectionsPerHost = Self.restMaxConnectionsPerHost
        restConfig.timeoutIntervalForRequest = 30
        restConfig.urlCache = nil
        restConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.state = Mutex(SessionState(restSession: URLSession(configuration: restConfig)))
    }

    deinit {
        close()
    }

    func close() {
        let (restToInvalidate, wsToClose) = state.withLock { s -> (URLSession?, [LoopbackWebSocketClient]) in
            guard !s.isClosed else { return (nil, []) }
            s.isClosed = true
            let rest = s.restSession
            let sockets = Array(s.activeWebSockets.values)
            s.restSession = nil
            s.activeWebSockets.removeAll()
            return (rest, sockets)
        }
        restToInvalidate?.invalidateAndCancel()
        for ws in wsToClose { ws.close() }
    }

    // MARK: - Queries

    func version() async throws -> String {
        struct DTO: Decodable { let version: String }
        return try await getJSON("/version", as: DTO.self).version
    }

    func config(timeoutSeconds: TimeInterval? = nil) async throws -> CoreObservedConfig {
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
        let dto = try await getJSON(
            "/configs", timeoutSeconds: timeoutSeconds, maxBytes: 4 * 1024 * 1024, as: DTO.self)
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

    func proxyGroups() async throws -> [ProxyGroup] {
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

        let allMap = try await getJSON("/proxies", maxBytes: Self.catalogResponseLimit, as: RootDTO.self)
            .proxies
        let groupTypes: Set<String> = ["Selector", "URLTest", "Fallback", "LoadBalance", "Relay"]

        let orderedNames: [String]
        if let globalOrder = allMap["GLOBAL"]?.all {
            var seen: Set<String> = []
            let uniqueGlobal = globalOrder.filter { seen.insert($0).inserted }
            orderedNames = uniqueGlobal + allMap.keys.filter { !seen.contains($0) }.sorted()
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
                if let cached = builtNodes[memberName] { return cached }
                let m = allMap[memberName]
                let lastDelay = m?.history?.lastDelay
                let node = ProxyNode(
                    name: memberName,
                    type: m?.type ?? "Unknown",
                    alive: m?.alive ?? true,
                    delayMs: (lastDelay ?? 0) > 0 ? lastDelay : nil,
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

    func routingRules() async throws -> [RoutingRule] {
        struct StreamedRulesDTO: Decodable {
            let rules: [RoutingRule]
            private enum RootKeys: String, CodingKey { case rules }
            private struct RawRule: Decodable { let type, payload, proxy: String }

            init(from decoder: any Decoder) throws {
                let root = try decoder.container(keyedBy: RootKeys.self)
                var list = try root.nestedUnkeyedContainer(forKey: .rules)
                var internedTypes: [String: String] = [:]
                var internedProxies: [String: String] = [:]
                func intern(_ s: String, into map: inout [String: String]) -> String {
                    if let hit = map[s] { return hit }
                    map[s] = s
                    return s
                }
                var out: [RoutingRule] = []
                if let est = list.count { out.reserveCapacity(est) }
                var idx = 0
                while !list.isAtEnd {
                    let raw = try list.decode(RawRule.self)
                    out.append(
                        RoutingRule(
                            id: idx,
                            type: intern(raw.type, into: &internedTypes),
                            payload: raw.payload,
                            proxy: intern(raw.proxy, into: &internedProxies)))
                    idx += 1
                }
                self.rules = out
            }
        }
        return try await getJSON("/rules", maxBytes: Self.catalogResponseLimit, as: StreamedRulesDTO.self)
            .rules
    }

    func providers() async throws -> [ProviderInfo] {
        struct ProviderDTO: Decodable {
            let name: String?
            let vehicleType: String?
            let format: String?
            let updatedAt: String?
            let ruleCount: Int?
            let proxies: CountedJSONArray?
        }
        struct RootDTO: Decodable { let providers: [String: ProviderDTO] }

        async let proxyRes = getJSON(
            "/providers/proxies", maxBytes: Self.catalogResponseLimit, as: RootDTO.self)
        async let ruleRes = getJSON("/providers/rules", maxBytes: Self.catalogResponseLimit, as: RootDTO.self)
        let (pRoot, rRoot) = try await (proxyRes, ruleRes)

        func mapProviders(_ map: [String: ProviderDTO], kind: ProviderKind) -> [ProviderInfo] {
            map.filter { ($0.value.vehicleType ?? "HTTP").lowercased() != "compatible" }
                .sorted { $0.key < $1.key }
                .map { key, v in
                    ProviderInfo(
                        name: v.name ?? key,
                        kind: kind,
                        vehicleType: v.vehicleType ?? "HTTP",
                        format: v.format,
                        count: kind == .proxy ? (v.proxies?.count ?? 0) : (v.ruleCount ?? 0),
                        updatedAt: v.updatedAt.flatMap(Self.parseISO8601Timestamp))
                }
        }
        return mapProviders(pRoot.providers, kind: .proxy) + mapProviders(rRoot.providers, kind: .rule)
    }

    // MARK: - Mutations

    func setMode(_ mode: CoreMode) async throws {
        try await send(method: "PATCH", path: "/configs", jsonBody: ["mode": mode.rawValue])
    }

    func setLogLevel(_ level: LogLevel) async throws {
        try await send(method: "PATCH", path: "/configs", jsonBody: ["log-level": level.rawValue])
    }

    func reloadConfig(path: String, force: Bool = true) async throws {
        let query = force ? [URLQueryItem(name: "force", value: "true")] : []
        try await send(
            method: "PUT", path: "/configs", query: query, jsonBody: ["path": path], timeoutSeconds: 30)
    }

    func selectProxy(group: String, proxy: String) async throws {
        try await send(method: "PUT", path: "/proxies/\(encodePathSegment(group))", jsonBody: ["name": proxy])
    }

    private func delayQuery(url: String, timeoutMs: Int) -> ([URLQueryItem], TimeInterval) {
        (
            [URLQueryItem(name: "url", value: url), URLQueryItem(name: "timeout", value: String(timeoutMs))],
            max(15.0, TimeInterval(timeoutMs) / 1000.0 + 10.0)
        )
    }

    func testLatency(proxy: String, url: String, timeoutMs: Int) async throws -> Int {
        struct DTO: Decodable { let delay: Int }
        let (items, reqTimeout) = delayQuery(url: url, timeoutMs: timeoutMs)
        let raw = try await getJSON(
            "/proxies/\(encodePathSegment(proxy))/delay",
            query: items, timeoutSeconds: reqTimeout, as: DTO.self
        ).delay
        guard raw >= 0 else { throw AppError.network("Proxy latency test timed out.") }
        return max(1, raw)
    }

    func testGroupLatency(group: String, url: String, timeoutMs: Int) async throws -> [String: Int] {
        let (items, reqTimeout) = delayQuery(url: url, timeoutMs: timeoutMs)
        let rawMap = try await getJSON(
            "/group/\(encodePathSegment(group))/delay",
            query: items, timeoutSeconds: reqTimeout, maxBytes: 4 * 1024 * 1024, as: [String: Int].self)
        return rawMap.filter { $0.value > 0 }
    }

    func closeConnection(id: String) async throws {
        try await send(method: "DELETE", path: "/connections/\(encodePathSegment(id))")
    }

    func closeAllConnections() async throws {
        try await send(method: "DELETE", path: "/connections")
    }

    func closeConnections(inGroup group: String? = nil) async throws {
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
        let root = try await getJSON(
            "/connections", timeoutSeconds: 10, maxBytes: 4 * 1024 * 1024, as: MinimalRootDTO.self)
        let targetIDs = (root.connections ?? []).compactMap { item -> String? in
            item.chains?.contains(group) == true ? item.id : nil
        }
        guard !targetIDs.isEmpty else { return }

        var nextIndex = 0
        await withTaskGroup(of: Void.self) { taskGroup in
            while nextIndex < min(20, targetIDs.count) {
                let connID = targetIDs[nextIndex]
                nextIndex += 1
                taskGroup.addTask { [self] in try? await self.closeConnection(id: connID) }
            }
            for await _ in taskGroup {
                guard !Task.isCancelled else {
                    taskGroup.cancelAll()
                    return
                }
                if nextIndex < targetIDs.count {
                    let connID = targetIDs[nextIndex]
                    nextIndex += 1
                    taskGroup.addTask { [self] in try? await self.closeConnection(id: connID) }
                }
            }
        }
    }

    func refreshProxyProvider(name: String) async throws {
        try await send(method: "PUT", path: "/providers/proxies/\(encodePathSegment(name))")
    }

    func refreshRuleProvider(name: String) async throws {
        try await send(method: "PUT", path: "/providers/rules/\(encodePathSegment(name))")
    }

    func refreshGeo() async throws {
        try await send(method: "POST", path: "/configs/geo", timeoutSeconds: 120)
    }

    func clearDNSCache() async throws {
        try await send(method: "POST", path: "/cache/dns/flush")
    }

    func clearFakeIPCache() async throws {
        try await send(method: "POST", path: "/cache/fakeip/flush")
    }

    // MARK: - WebSocket Streams

    func streamTraffic() -> AsyncThrowingStream<TrafficSample, Error> {
        struct DTO: Decodable { let up, down: Int64 }
        return webSocketStream(
            path: "/traffic", bufferingPolicy: .bufferingNewest(1), maxMessageBytes: 64 * 1024
        ) {
            data, decoder in
            let dto = try decoder.decode(DTO.self, from: data)
            return TrafficSample(uploadBytesPerSec: dto.up, downloadBytesPerSec: dto.down)
        }
    }

    func streamMemory() -> AsyncThrowingStream<MemorySample, Error> {
        struct DTO: Decodable {
            let inuse: UInt64
            let oslimit: UInt64?
        }
        return webSocketStream(
            path: "/memory", bufferingPolicy: .bufferingNewest(1), maxMessageBytes: 64 * 1024
        ) {
            data, decoder in
            let dto = try decoder.decode(DTO.self, from: data)
            return MemorySample(inUseBytes: dto.inuse, limitBytes: dto.oslimit)
        }
    }

    func streamConnections() -> AsyncThrowingStream<ConnectionSnapshot, Error> {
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

    func streamLogs(level: LogLevel) -> AsyncThrowingStream<LogEntry, Error> {
        struct DTO: Decodable { let type, payload: String }
        return webSocketStream(
            path: "/logs",
            query: [URLQueryItem(name: "level", value: level.rawValue)],
            bufferingPolicy: .bufferingNewest(64),
            maxMessageBytes: 256 * 1024,
            enableKeepalivePing: true
        ) { data, decoder in
            let dto = try decoder.decode(DTO.self, from: data)
            let cappedPayload =
                dto.payload.utf8.count > 16 * 1024
                ? UTF8Truncator.truncate(dto.payload, maxBytes: 16 * 1024) + " … [truncated]"
                : dto.payload
            return LogEntry(
                level: LogLevel(rawValue: dto.type.lowercased()) ?? .info, source: "core",
                message: cappedPayload)
        }
    }

    // MARK: - HTTP / WS Plumbing

    private func makeRequest(
        method: String, path: String, query: [URLQueryItem] = [], timeoutSeconds: TimeInterval? = nil
    ) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "http"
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
        req.timeoutInterval = timeoutSeconds ?? 10
        if !endpoint.secret.isEmpty {
            req.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func performDataTask(_ req: URLRequest, maxBytes: Int) async throws -> Data {
        do {
            let cancel = CancellationHookBox()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Foundation cannot create tasks once close() has invalidated the session.
                    state.withLock { current in
                        guard let session = current.restSession, !current.isClosed else {
                            continuation.resume(throwing: AppError.cancelled)
                            return
                        }
                        let task = session.dataTask(with: req)
                        task.delegate = ControllerResponse(maxBytes: maxBytes, continuation: continuation)
                        cancel.register { task.cancel() }
                        task.resume()
                    }
                }
            } onCancel: {
                cancel.cancel()
            }
        } catch {
            if state.withLock({ $0.isClosed }) { throw AppError.cancelled }
            throw error
        }
    }

    private func getJSON<T: Decodable>(
        _ path: String,
        query: [URLQueryItem] = [],
        timeoutSeconds: TimeInterval? = nil,
        maxBytes: Int = 64 * 1024, as type: T.Type
    ) async throws -> T {
        let req = try makeRequest(method: "GET", path: path, query: query, timeoutSeconds: timeoutSeconds)
        let data = try await performDataTask(req, maxBytes: maxBytes)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func send(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        jsonBody: [String: String]? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws {
        var req = try makeRequest(method: method, path: path, query: query, timeoutSeconds: timeoutSeconds)
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(jsonBody)
        }
        _ = try await performDataTask(req, maxBytes: 64 * 1024)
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
                    do {
                        try await client.connect(timeoutSeconds: 10)
                    } catch {
                        if !Task.isCancelled, (error as? AppError) != .cancelled,
                            (error as? AppError)?.httpStatusCode == nil,
                            let self, !self.state.withLock({ $0.isClosed })
                        {
                            do {
                                _ = try await self.version()
                            } catch let apiErr as AppError where apiErr.httpStatusCode != nil {
                                throw apiErr
                            } catch {}
                        }
                        throw error
                    }
                    while !Task.isCancelled {
                        let messageData = try await client.receiveMessage()
                        do {
                            continuation.yield(try decode(messageData, decoder))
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

    static func parseISO8601Timestamp(_ value: String) -> Date? {
        let style = value.utf8.contains(UInt8(ascii: ".")) ? isoFractionalStyle : isoStandardStyle
        if let parsed = try? style.parse(value), parsed.timeIntervalSince1970 > 0 {
            return parsed
        }
        return nil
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
            if map.count > 512 { map.removeAll(keepingCapacity: true) }
        }
    }
}

private final class ConnectionDateCache: Sendable {
    static let userInfoKey = CodingUserInfoKey(rawValue: "com.clashyuer.mihomo.connectionDateCache")!
    private let entries = Mutex<[String: (raw: String, date: Date)]>([:])

    func resolve(id: String, raw: String) -> Date {
        entries.withLock { map in
            if let cached = map[id], cached.raw == raw { return cached.date }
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
        entries.withLock { $0 = $0.filter { keep.contains($0.key) } }
    }
}

private struct DecodedConnectionSnapshot: Decodable {
    let snapshot: ConnectionSnapshot
    private enum RootKeys: String, CodingKey { case downloadTotal, uploadTotal, connections }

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
            func intern(_ s: String) -> String { interner?.intern(s) ?? s }
            let formattedChains: String
            if rawChains.isEmpty {
                formattedChains = ""
            } else if rawChains.count == 1 {
                formattedChains = intern(rawChains[0])
            } else {
                formattedChains = intern(rawChains.reversed().joined(separator: " → "))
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
        var seenIDs = Set<String>()
        if c.contains(.connections), (try? c.decodeNil(forKey: .connections)) != true,
            var list = try? c.nestedUnkeyedContainer(forKey: .connections)
        {
            if let est = list.count { items.reserveCapacity(est) }
            while !list.isAtEnd {
                if let decoded = try? list.decode(DecodedItem.self) {
                    if seenIDs.insert(decoded.item.id).inserted { items.append(decoded.item) }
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
