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
    private var renderedScript: Data = Data()
    private var activeSessions: [UUID: PACConnectionSession] = [:]
    private let queue = DispatchQueue(label: "com.clashyuer.pac-server")

    var currentURL: URL? {
        guard let port, listener != nil else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/proxy.pac?v=\(version)")
    }

    func start(template: String, listeners: ListenerSettings) async throws -> URL {
        if let url = try await update(template: template, listeners: listeners, forceCacheBust: false) {
            return url
        }
        resetListener()
        startGeneration &+= 1
        let gen = startGeneration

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
                Task { await self?.handle(connection: conn) }
            }
            newListener.start(queue: queue)
        }

        guard startGeneration == gen else {
            newListener.cancel()
            throw AppError.cancelled
        }
        (self.listener, self.port) = (newListener, boundPort)
        return URL(string: "http://127.0.0.1:\(boundPort)/proxy.pac?v=\(version)")!
    }

    @discardableResult
    func update(
        template: String,
        listeners: ListenerSettings,
        skipValidation: Bool = false,
        forceCacheBust: Bool = true
    ) async throws -> URL? {
        let rendered = Self.render(template: template, listeners: listeners)
        let candidateData = Data(rendered.utf8)
        let changed = (candidateData != renderedScript)
        if !skipValidation && changed && template != AppStorage.defaultPACScript() {
            try Self.validate(script: rendered)
        }
        renderedScript = candidateData
        if changed || forceCacheBust { version &+= 1 }
        return currentURL
    }

    func stop() {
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
        if startGeneration == generation { resetListener() }
    }

    private func handle(connection: NWConnection) {
        guard listener != nil, activeSessions.count < Self.maxConcurrentSessions else {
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

    // MARK: - Lightweight Zero-JSC Structural PAC Validation

    private static let regexPrecedingWords: Set<String> = [
        "return", "case", "throw", "typeof", "void", "delete", "in", "instanceof", "new", "else", "do",
    ]

    static func validateSize(_ script: String) throws {
        guard script.utf8.count <= maxScriptUTF8Bytes else {
            throw AppError.invalidInput("PAC script exceeds the 1 MiB limit.")
        }
    }

    /// Single-pass structural PAC check without booting `JSVirtualMachine`: verifies size, closed
    /// comments/strings/templates/regexes, balanced `()[]{}`, `FindProxyForURL` entry, and non-empty `return`.
    static func validate(script: String) throws {
        try validateSize(script)
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.invalidInput("PAC script cannot be empty.")
        }
        let s = Array(script.unicodeScalars)
        let n = s.count
        var (brackets, parenStmt, tplDepths): ([UnicodeScalar], [Bool], [Int]) = ([], [], [])
        var stripped = String.UnicodeScalarView()
        stripped.reserveCapacity(n)
        var (canRegex, inTemplate, prevWord, i) = (true, false, "", 0)
        func isIdent(_ u: UnicodeScalar) -> Bool {
            Character(u).isLetter || Character(u).isNumber || u == "_" || u == "$"
        }
        while i < n {
            if inTemplate {
                let c = s[i]
                i += 1
                if c == "\\" {
                    guard i < n else { throw AppError.invalidInput("Unterminated template literal.") }
                    i += 1
                } else if c == "`" {
                    (inTemplate, canRegex, prevWord) = (false, false, "")
                    stripped.append(contentsOf: " 0 ".unicodeScalars)
                } else if c == "$" && i < n && s[i] == "{" {
                    tplDepths.append(brackets.count)
                    brackets.append("{")
                    (inTemplate, canRegex, prevWord, i) = (false, true, "", i + 1)
                }
                continue
            }
            let c = s[i]
            if c == "/" && i + 1 < n && (s[i + 1] == "/" || s[i + 1] == "*") {
                if s[i + 1] == "/" {
                    while i < n && s[i] != "\n" && s[i] != "\r" { i += 1 }
                } else {
                    i += 2
                    while i + 1 < n && !(s[i] == "*" && s[i + 1] == "/") { i += 1 }
                    guard i + 1 < n else { throw AppError.invalidInput("Unterminated block comment.") }
                    i += 2
                }
                stripped.append(" ")
            } else if c == "'" || c == "\"" {
                i += 1
                while i < n && s[i] != c && s[i] != "\n" && s[i] != "\r" {
                    if s[i] == "\\" {
                        i += 1
                        if i < n && s[i] == "\r" && i + 1 < n && s[i + 1] == "\n" { i += 1 }
                    }
                    i += 1
                }
                guard i < n && s[i] == c else { throw AppError.invalidInput("Unterminated string literal.") }
                stripped.append(contentsOf: " 0 ".unicodeScalars)
                (canRegex, prevWord, i) = (false, "", i + 1)
            } else if c == "`" {
                (i, inTemplate) = (i + 1, true)
            } else if c == "/" && canRegex {
                var inClass = false
                i += 1
                while i < n && s[i] != "\n" && s[i] != "\r" && (inClass || s[i] != "/") {
                    if s[i] == "\\" {
                        guard i + 1 < n, s[i + 1] != "\n", s[i + 1] != "\r" else { break }
                        i += 2
                        continue
                    }
                    if s[i] == "[" { inClass = true } else if s[i] == "]" { inClass = false }
                    i += 1
                }
                guard i < n && s[i] == "/" else { throw AppError.invalidInput("Unterminated regex literal.") }
                i += 1
                while i < n && Character(s[i]).isLetter { i += 1 }
                stripped.append(contentsOf: " 0 ".unicodeScalars)
                (canRegex, prevWord) = (false, "")
            } else if isIdent(c) {
                let (prevDot, start) = (i > 0 && s[i - 1] == ".", i)
                while i < n && isIdent(s[i]) {
                    stripped.append(s[i])
                    i += 1
                }
                let word = String(String.UnicodeScalarView(s[start..<i]))
                (canRegex, prevWord) = (!prevDot && regexPrecedingWords.contains(word), prevDot ? "" : word)
            } else if (c == "+" || c == "-") && i + 1 < n && s[i + 1] == c {
                stripped.append(contentsOf: [c, c])
                (canRegex, prevWord, i) = (false, "", i + 2)
            } else {
                if c == "(" || c == "[" || c == "{" {
                    if c == "(" {
                        parenStmt.append(["if", "while", "for", "with", "catch"].contains(prevWord))
                    }
                    brackets.append(c)
                    stripped.append(c)
                    (canRegex, prevWord) = (true, "")
                } else if c == ")" || c == "]" || c == "}" {
                    guard brackets.popLast() == (c == ")" ? "(" : (c == "]" ? "[" : "{")) else {
                        throw AppError.invalidInput("Unmatched '\(c)' in PAC script.")
                    }
                    let afterStmt = c == ")" ? (parenStmt.popLast() ?? false) : false
                    if c == "}", tplDepths.last == brackets.count {
                        tplDepths.removeLast()
                        (inTemplate, prevWord) = (true, "")
                    } else {
                        stripped.append(c)
                        (canRegex, prevWord) = (c == "}" || afterStmt, "")
                    }
                } else {
                    stripped.append(c)
                    if c != " " && c != "\t" && c != "\n" && c != "\r" {
                        (canRegex, prevWord) = (c != ".", "")
                    }
                }
                i += 1
            }
        }
        guard !inTemplate && brackets.isEmpty && tplDepths.isEmpty else {
            throw AppError.invalidInput("Unclosed delimiter in PAC script.")
        }
        let code = String(stripped)
        let params = #"\((?:[^()]|\([^()]*\))*\)"#
        let entry =
            "\\bfunction\\s+FindProxyForURL\\s*\(params)\\s*\\{|(?:\\bFindProxyForURL|\\.\\s*FindProxyForURL)\\s*=\\s*(?:function(?:\\s+[\\w$]+)?\\s*\(params)\\s*\\{|(?:[\\w$]+|\(params))\\s*=>)"
        guard code.range(of: entry, options: .regularExpression) != nil else {
            throw AppError.invalidInput("PAC script must define function FindProxyForURL(url, host).")
        }
        let concise =
            "(?:\\bFindProxyForURL|\\.\\s*FindProxyForURL)\\s*=\\s*(?:[\\w$]+|\(params))\\s*=>\\s*(?![{;])\\S"
        if code.range(of: concise, options: .regularExpression) == nil,
            code.range(of: #"(?:^|[^.\w$])return\b\s*[^\s;}]"#, options: .regularExpression) == nil
        {
            throw AppError.invalidInput(
                "PAC FindProxyForURL(url, host) must return a proxy directive string.")
        }
    }
}
