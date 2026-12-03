import CFNetwork
import Foundation
import Network

/// Lightweight loopback HTTP server that serves a rendered PAC script at `http://127.0.0.1:<port>/proxy.pac?v=<n>`.
actor PACServer {
    private static let maxConcurrentSessions = 32
    static let maxScriptUTF8Bytes = 1_048_576

    private var listener: NWListener?
    private var port: UInt16?
    private var version: UInt64 = 1
    private var startGeneration: UInt64 = 0
    private var scriptRevision: UInt64 = 0
    private let validateScript: @Sendable (String) async throws -> Void
    private var renderedScript: Data = Data()
    private var activeSessions: [UUID: PACConnectionSession] = [:]
    private let queue = DispatchQueue(label: "com.clashyuer.pac-server")

    init(validateScript: @escaping @Sendable (String) async throws -> Void = PACServer.validateForUse) {
        self.validateScript = validateScript
    }

    var currentURL: URL? {
        guard let port, listener != nil else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/proxy.pac?v=\(version)")
    }

    func start(template: String, listeners: ListenerSettings) async throws -> URL {
        guard let url = try await configure(template, listeners, bindIfNeeded: true, forceCacheBust: false)
        else { throw AppError.cancelled }
        return url
    }

    @discardableResult
    func update(
        template: String, listeners: ListenerSettings, skipValidation: Bool = false,
        forceCacheBust: Bool = true
    ) async throws -> URL? {
        try await configure(
            template, listeners, skipValidation: skipValidation, forceCacheBust: forceCacheBust)
    }

    private func configure(
        _ template: String, _ listeners: ListenerSettings, bindIfNeeded: Bool = false,
        skipValidation: Bool = false, forceCacheBust: Bool
    ) async throws -> URL? {
        guard !Task.isCancelled else { throw AppError.cancelled }
        scriptRevision &+= 1
        let revision = scriptRevision
        func requireCurrent() throws {
            guard revision == scriptRevision, !Task.isCancelled else { throw AppError.cancelled }
        }
        let rendered = Self.render(template: template, listeners: listeners)
        let candidate = Data(rendered.utf8)
        let changed = candidate != renderedScript
        do {
            if !skipValidation && changed && template != AppStorage.defaultPACScript() {
                try await validateScript(rendered)
            }
            try requireCurrent()
            if bindIfNeeded && listener == nil {
                resetListener()
                startGeneration &+= 1
                let generation = startGeneration
                let (newListener, boundPort) = try await bindListener(generation: generation)
                guard revision == scriptRevision, startGeneration == generation, !Task.isCancelled else {
                    newListener.cancel()
                    throw AppError.cancelled
                }
                (listener, port) = (newListener, boundPort)
            }
        } catch {
            try requireCurrent()
            throw error
        }
        renderedScript = candidate
        if changed || forceCacheBust { version &+= 1 }
        return currentURL
    }

    private func bindListener(generation gen: UInt64) async throws -> (NWListener, UInt16) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let newListener = try NWListener(using: params)

        let boundPort: UInt16 = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: 5,
            timeoutError: { AppError.network("PAC server start timed out.") },
            onTimeout: { newListener.cancel() },
            onCancel: { newListener.cancel() }
        ) { finish in
            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let p = newListener.port?.rawValue else {
                        newListener.cancel()
                        _ = finish(.failure(AppError.network("PAC server bound without a valid port.")))
                        return
                    }
                    newListener.stateUpdateHandler = { [weak self] later in
                        if case .failed = later { Task { await self?.handleListenerClosed(generation: gen) } }
                        if case .cancelled = later {
                            Task { await self?.handleListenerClosed(generation: gen) }
                        }
                    }
                    _ = finish(.success(p))
                case .failed(let err):
                    if !finish(.failure(AppError.network("PAC server failed: \(err.localizedDescription)"))) {
                        Task { await self?.handleListenerClosed(generation: gen) }
                    }
                case .cancelled:
                    if !finish(.failure(AppError.cancelled)) {
                        Task { await self?.handleListenerClosed(generation: gen) }
                    }
                default: break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                Task { await self?.handle(connection: conn, generation: gen) }
            }
            newListener.start(queue: queue)
        }

        return (newListener, boundPort)
    }

    func stop() {
        scriptRevision &+= 1
        startGeneration &+= 1
        renderedScript = Data()
        resetListener()
    }

    private func resetListener() {
        listener?.cancel()
        listener = nil
        port = nil
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        for session in sessions { session.cancel() }
    }

    private func handleListenerClosed(generation: UInt64) {
        guard startGeneration == generation else { return }
        startGeneration &+= 1
        resetListener()
    }

    private func handle(connection: NWConnection, generation: UInt64) {
        guard startGeneration == generation, listener != nil,
            activeSessions.count < Self.maxConcurrentSessions
        else {
            connection.cancel()
            return
        }
        let id = UUID()
        let session = PACConnectionSession(
            id: id, connection: connection, queue: queue, script: renderedScript
        ) { [weak self] finishedID in
            Task { await self?.removeSession(id: finishedID) }
        }
        activeSessions[id] = session
        session.start()
    }

    private func removeSession(id: UUID) { activeSessions.removeValue(forKey: id) }
}

private final class PACConnectionSession: @unchecked Sendable {
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let lfHeaderEnd = Data("\n\n".utf8)
    private static let maxHeaderBytes = 8192
    private static let headerTooLargeResponse = Data(
        "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)

    private let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let script: Data
    private let onComplete: @Sendable (UUID) -> Void
    private let timeoutTimer: DispatchSourceTimer
    private var accumulated = Data()
    private var closed = false

    init(
        id: UUID,
        connection: NWConnection,
        queue: DispatchQueue,
        script: Data,
        onComplete: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.script = script
        self.onComplete = onComplete
        self.timeoutTimer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() {
        connection.start(queue: queue)
        timeoutTimer.schedule(deadline: .now() + 5)
        timeoutTimer.setEventHandler { [weak self] in
            self?.close()
        }
        timeoutTimer.resume()
        receiveChunk()
    }

    func cancel() {
        queue.async { [weak self] in
            self?.close()
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        accumulated.removeAll(keepingCapacity: false)
        timeoutTimer.cancel()
        connection.cancel()
        onComplete(id)
    }

    private func receiveChunk() {
        guard !closed else { return }
        let remaining = Self.maxHeaderBytes - accumulated.count
        guard remaining > 0 else {
            sendResponse(Self.headerTooLargeResponse)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            guard error == nil else {
                self.close()
                return
            }
            let prevCount = self.accumulated.count
            if let data, !data.isEmpty { self.accumulated.append(data) }
            let window = self.accumulated[max(0, prevCount - 3)..<self.accumulated.count]
            if window.range(of: Self.headerEnd) != nil || window.range(of: Self.lfHeaderEnd) != nil {
                self.finish()
            } else if self.accumulated.count >= Self.maxHeaderBytes {
                self.sendResponse(Self.headerTooLargeResponse)
            } else if isComplete {
                self.accumulated.isEmpty ? self.close() : self.finish()
            } else {
                self.receiveChunk()
            }
        }
    }

    private func finish() {
        let parsed = PACServer.classifyHTTPRequestLine(from: accumulated)
        accumulated.removeAll(keepingCapacity: false)
        let response: Data
        switch parsed {
        case .pac(let isHead):
            let header =
                "HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig; charset=utf-8\r\n"
                + "Content-Length: \(script.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            var bytes = Data(header.utf8)
            if !isHead { bytes.append(script) }
            response = bytes
        case .methodNotAllowed:
            response = Data(
                "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    .utf8)
        case .notFound:
            response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        sendResponse(response)
    }

    private func sendResponse(_ response: Data) {
        accumulated.removeAll(keepingCapacity: false)
        connection.send(
            content: response, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [weak self] _ in self?.close() })
    }
}

extension PACServer {
    enum RequestClassification: Equatable {
        case pac(isHead: Bool)
        case methodNotAllowed, notFound
    }

    static func classifyHTTPRequestLine(from rawBytes: Data) -> RequestClassification {
        guard let start = rawBytes.firstIndex(where: { $0 != 0x0D && $0 != 0x0A }) else { return .notFound }
        let end = rawBytes[start...].firstIndex(where: { $0 == 0x0D || $0 == 0x0A }) ?? rawBytes.endIndex
        let tokens = String(decoding: rawBytes[start..<end], as: UTF8.self)
            .split(separator: " ", omittingEmptySubsequences: true)
        guard tokens.count == 2 || (tokens.count == 3 && tokens[2].hasPrefix("HTTP/1.")) else {
            return .notFound
        }
        guard tokens[0] == "GET" || tokens[0] == "HEAD" else { return .methodNotAllowed }
        let raw = String(tokens[1])
        let path: Substring =
            if (raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://")),
                let url = URLComponents(string: raw)
            {
                Substring(url.path)
            } else {
                raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            }
        return path == "/proxy.pac" ? .pac(isHead: tokens[0] == "HEAD") : .notFound
    }

    static func render(template: String, listeners: ListenerSettings) -> String {
        let mixed = listeners.primaryMixedPort ?? 7890
        let httpPort = listeners.effectiveHTTPPort
        let socksPort = listeners.effectiveSOCKSPort

        let proxyChain =
            switch (httpPort, socksPort) {
            case (let h?, let s?) where h != s: "PROXY 127.0.0.1:\(h); SOCKS5 127.0.0.1:\(s);"
            case (let h?, _): "PROXY 127.0.0.1:\(h);"
            case (nil, let s?): "SOCKS5 127.0.0.1:\(s);"
            case (nil, nil): "PROXY 127.0.0.1:\(mixed);"
            }
        var output = template.replacingOccurrences(of: "%proxy-chain%", with: proxyChain)

        let hostTokens = ["%proxy-host%", "127.0.0.1", "localhost"]
        let fallbackRule:
            (offProto: String, offToken: String, keepPrefix: String, toProto: String, port: Int)? =
                if httpPort == nil, let socksPort {
                    ("PROXY", "%http-port%", "SOCKS", "SOCKS5", socksPort)
                } else if socksPort == nil, let httpPort {
                    ("SOCKS5", "%socks-port%", "PROXY", "PROXY", httpPort)
                } else {
                    nil
                }
        if let rule = fallbackRule {
            for host in hostTokens {
                for portToken in [rule.offToken, "%mixed-port%"] {
                    let target = "\(rule.offProto) \(host):\(portToken)"
                    output = output.replacingOccurrences(
                        of: "\(target); \(rule.keepPrefix)", with: rule.keepPrefix)
                    output = output.replacingOccurrences(of: "; \(target)", with: "")
                    output = output.replacingOccurrences(
                        of: target, with: "\(rule.toProto) \(host):\(rule.port)")
                }
            }
        }

        return
            output
            .replacingOccurrences(of: "%proxy-host%", with: "127.0.0.1")
            .replacingOccurrences(of: "%mixed-port%", with: String(mixed))
            .replacingOccurrences(of: "%http-port%", with: String(httpPort ?? mixed))
            .replacingOccurrences(of: "%socks-port%", with: String(socksPort ?? mixed))
    }

    static func validateSize(_ script: String) throws {
        guard script.utf8.count <= maxScriptUTF8Bytes else {
            throw AppError.invalidInput("PAC script exceeds the 1 MiB limit.")
        }
    }

    /// Execute custom scripts only in a disposable child, since PAC code can run indefinitely.
    static func validateForUse(script: String) async throws {
        try validateSize(script)
        // In SwiftPM tests the production CLI is a sibling of the loaded test bundle.
        let host = Bundle(for: PACServer.self).bundleURL
        guard
            let executable = host.pathExtension == "xctest"
                ? host.deletingLastPathComponent().appendingPathComponent("ClashYuer")
                : Bundle.main.executableURL
        else { throw AppError.notFound("PAC validation executable unavailable.") }
        let output = try await SubprocessRunner.run(
            executable: executable, arguments: ["--validate-pac"], stdinData: Data(script.utf8),
            timeoutSeconds: 3, maxOutputBytes: 4096)
        guard output.exitCode == 0 else { throw invalidScript }
    }

    private static var invalidScript: AppError {
        .invalidInput(
            "PAC validation failed. FindProxyForURL(url, host) must return a proxy directive string.")
    }

    static func evaluateStandardInput() -> Bool {
        var data = Data()
        do {
            while let chunk = try FileHandle.standardInput.read(upToCount: 32 * 1024), !chunk.isEmpty {
                guard data.count + chunk.count <= maxScriptUTF8Bytes else { return false }
                data.append(chunk)
            }
        } catch { return false }
        guard let script = String(data: data, encoding: .utf8) else { return false }
        return (try? validate(script: script)) != nil
    }

    /// Called only by the validation worker and by resource verification for the bundled template.
    static func validate(script: String) throws {
        try validateSize(script)
        let probe = URL(string: "http://127.0.0.1/")!
        guard
            let proxies = CFNetworkCopyProxiesForAutoConfigurationScript(
                script as CFString, probe as CFURL, nil),
            CFArrayGetCount(proxies.takeRetainedValue()) > 0
        else { throw invalidScript }
    }
}
