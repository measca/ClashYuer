import Foundation
import Network

/// Lightweight loopback HTTP server that serves a rendered PAC script at `http://127.0.0.1:<port>/proxy.pac?v=<n>`.
public actor PACServer {
    private static let maxConcurrentSessions = 32
    private static let maxScriptUTF8Bytes = 1_048_576

    private var listener: NWListener?
    private var port: UInt16?
    private var version: UInt64 = 1
    private var startGeneration: UInt64 = 0
    private var renderedScript: Data = Data()
    private var activeSessions: [UUID: PACConnectionSession] = [:]
    private let queue = DispatchQueue(label: "com.clashyuer.pac-server")

    public init() {}

    public var currentURL: URL? {
        guard let port, listener != nil else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/proxy.pac?v=\(version)")
    }

    public func start(template: String, listeners: ListenerSettings) async throws -> URL {
        let rendered = Self.render(template: template, listeners: listeners)
        let candidateData = Data(rendered.utf8)

        if candidateData == renderedScript, let url = currentURL {
            return url
        }

        if template != AppStorage.defaultPACScript() {
            try Self.validate(script: rendered)
        }
        renderedScript = candidateData
        version &+= 1

        if let url = currentURL {
            return url
        }

        listener?.cancel()
        listener = nil
        port = nil
        cancelAllSessions()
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
                    if let p = newListener.port?.rawValue {
                        newListener.stateUpdateHandler = { [weak self] laterState in
                            switch laterState {
                            case .failed, .cancelled:
                                Task { await self?.handleListenerClosed(generation: gen) }
                            default:
                                break
                            }
                        }
                        _ = finish(.success(p))
                    } else {
                        newListener.cancel()
                        _ = finish(.failure(AppError.network("PAC server bound without a valid port.")))
                    }
                case .failed(let error):
                    if !finish(.failure(AppError.network("PAC server failed: \(error.localizedDescription)")))
                    {
                        Task { await self?.handleListenerClosed(generation: gen) }
                    }
                case .cancelled:
                    if !finish(.failure(AppError.cancelled)) {
                        Task { await self?.handleListenerClosed(generation: gen) }
                    }
                default:
                    break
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
        self.listener = newListener
        self.port = boundPort
        return URL(string: "http://127.0.0.1:\(boundPort)/proxy.pac?v=\(version)")!
    }

    @discardableResult
    public func update(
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
        if changed || forceCacheBust {
            version &+= 1
        }
        return currentURL
    }

    public func stop() {
        startGeneration &+= 1
        listener?.cancel()
        listener = nil
        port = nil
        renderedScript = Data()
        cancelAllSessions()
    }

    private func cancelAllSessions() {
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        for session in sessions {
            session.cancel()
        }
    }

    private func handleListenerClosed(generation: UInt64) {
        guard startGeneration == generation else { return }
        listener = nil
        port = nil
        cancelAllSessions()
    }

    private func handle(connection: NWConnection) {
        guard listener != nil, activeSessions.count < Self.maxConcurrentSessions else {
            connection.cancel()
            return
        }
        let id = UUID()
        let session = PACConnectionSession(
            id: id,
            connection: connection,
            queue: queue,
            script: renderedScript
        ) { [weak self] finishedID in
            Task { await self?.removeSession(id: finishedID) }
        }
        activeSessions[id] = session
        session.start()
    }

    private func removeSession(id: UUID) {
        activeSessions.removeValue(forKey: id)
    }
}

private final class PACConnectionSession: @unchecked Sendable {
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let lfHeaderEnd = Data("\n\n".utf8)
    private static let maxHeaderBytes = 8192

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
            sendResponse(
                Data(
                    "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        .utf8))
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if error != nil {
                self.close()
                return
            }
            let prevCount = self.accumulated.count
            if let data, !data.isEmpty {
                self.accumulated.append(data)
            }
            let scanStart = max(0, prevCount - 3)
            let window = self.accumulated[scanStart..<self.accumulated.count]
            let foundEnd =
                window.range(of: Self.headerEnd) != nil || window.range(of: Self.lfHeaderEnd) != nil
            if foundEnd {
                self.finish()
            } else if self.accumulated.count >= Self.maxHeaderBytes {
                self.sendResponse(
                    Data(
                        "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            .utf8))
            } else if isComplete {
                if self.accumulated.isEmpty {
                    self.close()
                } else {
                    self.finish()
                }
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
            let header = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/x-ns-proxy-autoconfig; charset=utf-8",
                "Content-Length: \(script.count)",
                "Cache-Control: no-store",
                "Connection: close",
                "", "",
            ].joined(separator: "\r\n")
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
            content: response,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
    }
}

extension PACServer {
    enum RequestClassification: Equatable {
        case pac(isHead: Bool)
        case methodNotAllowed
        case notFound
    }

    static func classifyHTTPRequestLine(from rawBytes: Data) -> RequestClassification {
        guard let lineStart = rawBytes.firstIndex(where: { $0 != 0x0D && $0 != 0x0A }) else {
            return .notFound
        }
        let remainder = rawBytes[lineStart..<rawBytes.endIndex]
        let lineEnd = remainder.firstIndex(where: { $0 == 0x0D || $0 == 0x0A }) ?? remainder.endIndex
        let lineSlice = remainder[lineStart..<lineEnd]
        guard !lineSlice.isEmpty else { return .notFound }
        let line = String(decoding: lineSlice, as: UTF8.self)
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
        guard tokens.count == 2 || (tokens.count == 3 && tokens[2].hasPrefix("HTTP/1.")) else {
            return .notFound
        }
        let method = tokens[0]
        guard method == "GET" || method == "HEAD" else { return .methodNotAllowed }
        let rawTarget = String(tokens[1])
        let pathPart: Substring
        if rawTarget.lowercased().hasPrefix("http://") || rawTarget.lowercased().hasPrefix("https://"),
            let url = URLComponents(string: rawTarget)
        {
            pathPart = Substring(url.path)
        } else {
            pathPart =
                rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        }
        guard pathPart == "/proxy.pac" else { return .notFound }
        return .pac(isHead: method == "HEAD")
    }

    static func parseHTTPRequestLine(from rawBytes: Data) -> (isPAC: Bool, isHead: Bool) {
        if case .pac(let isHead) = classifyHTTPRequestLine(from: rawBytes) {
            return (true, isHead)
        }
        return (false, false)
    }

    private static func stripJSComments(in source: String) -> String {
        let chars = Array(source.unicodeScalars)
        let count = chars.count
        var out = String.UnicodeScalarView()
        out.reserveCapacity(count)
        var canStartRegex = true
        var prevWord = ""
        var parenStartsStmt: [Bool] = []
        var i = 0

        func isIdentContinue(_ s: UnicodeScalar) -> Bool {
            switch s.value {
            case 48...57, 65...90, 97...122, 95, 36: return true
            case 0...127: return false
            default:
                let ch = Character(s)
                return ch.isLetter || ch.isNumber
            }
        }

        while i < count {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                out.append(c)
                i += 1
                continue
            }
            if c == "/" && i + 1 < count && chars[i + 1] == "/" {
                while i < count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < count && chars[i + 1] == "*" {
                i += 2
                while i < count {
                    if chars[i] == "*" && i + 1 < count && chars[i + 1] == "/" {
                        i += 2
                        break
                    }
                    i += 1
                }
                continue
            }
            if c == "/" && canStartRegex {
                out.append(c)
                i += 1
                var inClass = false
                while i < count {
                    let rc = chars[i]
                    out.append(rc)
                    i += 1
                    if rc == "\\" && i < count {
                        out.append(chars[i])
                        i += 1
                        continue
                    }
                    if rc == "\n" || rc == "\r" { break }
                    if rc == "[" {
                        inClass = true
                    } else if rc == "]" {
                        inClass = false
                    } else if rc == "/" && !inClass {
                        while i < count && isIdentContinue(chars[i]) {
                            out.append(chars[i])
                            i += 1
                        }
                        break
                    }
                }
                canStartRegex = false
                prevWord = ""
                continue
            }
            if c == "'" || c == "\"" || c == "`" {
                let q = c
                out.append(q)
                i += 1
                while i < count {
                    let sc = chars[i]
                    out.append(sc)
                    i += 1
                    if sc == "\\" && i < count {
                        out.append(chars[i])
                        i += 1
                        continue
                    }
                    if sc == q { break }
                }
                canStartRegex = false
                prevWord = ""
                continue
            }
            if isIdentContinue(c) {
                let prevIsDot = (i > 0 && chars[i - 1] == ".")
                let start = i
                while i < count && isIdentContinue(chars[i]) {
                    out.append(chars[i])
                    i += 1
                }
                let word = String(String.UnicodeScalarView(chars[start..<i]))
                canStartRegex = !prevIsDot && regexPrecedingKeywords.contains(word)
                prevWord = prevIsDot ? "" : word
                continue
            }
            out.append(c)
            if c == "(" {
                parenStartsStmt.append(
                    prevWord == "if" || prevWord == "while" || prevWord == "for"
                        || prevWord == "with" || prevWord == "catch")
                canStartRegex = true
            } else if c == ")" {
                canStartRegex = parenStartsStmt.popLast() ?? false
            } else {
                canStartRegex = regexPrecedingPunct.contains(c)
            }
            prevWord = ""
            i += 1
        }
        return String(out)
    }

    public static func render(template: String, listeners: ListenerSettings) -> String {
        let mixed = listeners.primaryMixedPort ?? 7890
        let httpPort = listeners.effectiveHTTPPort
        let socksPort = listeners.effectiveSOCKSPort

        // Fail-closed proxy chain: omit trailing `; DIRECT` so transient core reloads never trigger
        // CFNetwork / Chrome bad-proxy caching that silently leaks proxied requests over DIRECT (`[1.3]`).
        let proxyChain: String = {
            var directives: [String] = []
            if let httpPort, let socksPort {
                if httpPort == socksPort {
                    directives.append("PROXY 127.0.0.1:\(httpPort)")
                } else {
                    directives.append("PROXY 127.0.0.1:\(httpPort)")
                    directives.append("SOCKS5 127.0.0.1:\(socksPort)")
                }
            } else if let httpPort {
                directives.append("PROXY 127.0.0.1:\(httpPort)")
            } else if let socksPort {
                directives.append("SOCKS5 127.0.0.1:\(socksPort)")
            } else {
                directives.append("PROXY 127.0.0.1:\(mixed)")
            }
            return directives.joined(separator: "; ") + ";"
        }()

        var output = template.replacingOccurrences(of: "%proxy-chain%", with: proxyChain)

        let hostTokens = ["%proxy-host%", "127.0.0.1", "localhost"]
        if httpPort == nil, let socksPort {
            for host in hostTokens {
                output = output.replacingOccurrences(of: "PROXY \(host):%http-port%; SOCKS", with: "SOCKS")
                output = output.replacingOccurrences(of: "PROXY \(host):%mixed-port%; SOCKS", with: "SOCKS")
                output = output.replacingOccurrences(of: "; PROXY \(host):%http-port%", with: "")
                output = output.replacingOccurrences(of: "; PROXY \(host):%mixed-port%", with: "")
                output = output.replacingOccurrences(
                    of: "PROXY \(host):%mixed-port%", with: "SOCKS5 \(host):\(socksPort)")
                output = output.replacingOccurrences(
                    of: "PROXY \(host):%http-port%", with: "SOCKS5 \(host):\(socksPort)")
            }
        } else if socksPort == nil, let httpPort {
            for host in hostTokens {
                output = output.replacingOccurrences(of: "SOCKS5 \(host):%socks-port%; PROXY", with: "PROXY")
                output = output.replacingOccurrences(of: "SOCKS5 \(host):%mixed-port%; PROXY", with: "PROXY")
                output = output.replacingOccurrences(of: "; SOCKS5 \(host):%socks-port%", with: "")
                output = output.replacingOccurrences(of: "; SOCKS5 \(host):%mixed-port%", with: "")
                output = output.replacingOccurrences(
                    of: "SOCKS5 \(host):%mixed-port%", with: "PROXY \(host):\(httpPort)")
                output = output.replacingOccurrences(
                    of: "SOCKS5 \(host):%socks-port%", with: "PROXY \(host):\(httpPort)")
            }
        }

        return
            output
            .replacingOccurrences(of: "%proxy-host%", with: "127.0.0.1")
            .replacingOccurrences(of: "%mixed-port%", with: String(mixed))
            .replacingOccurrences(of: "%http-port%", with: String(httpPort ?? mixed))
            .replacingOccurrences(of: "%socks-port%", with: String(socksPort ?? mixed))
    }

    // MARK: - Zero-JSC Structural PAC Validation (`[3.4]`, `[5.1]`)

    private static let regexPrecedingKeywords: Set<String> = [
        "return", "case", "throw", "typeof", "void", "delete", "in", "instanceof", "new", "else", "do",
    ]

    private static let regexPrecedingPunct: Set<UnicodeScalar> = [
        "(", ",", "=", ":", "[", "!", "&", "|", "?", "{", "}", ";", "+", "-", "*", "/", "%", "~", "^", "<",
        ">",
    ]

    private static let allowedPunctuation: Set<UnicodeScalar> = [
        "(", ")", "[", "]", "{", "}", ";", ",", ".", ":", "?",
        "+", "-", "*", "/", "%", "=", "!", "<", ">", "&", "|", "^", "~",
    ]

    public static func validateAsync(script: String, timeoutSeconds: Double = 2.0) async throws {
        try Task.checkCancellation()
        _ = timeoutSeconds
        try validate(script: script)
    }

    /// Validates PAC script structure without initializing `JSVirtualMachine` (avoiding 8–30 MB of permanent
    /// WebKit Gigacage/bmalloc dirty memory while rejecting invalid tokens, nested template literal errors,
    /// and missing `FindProxyForURL`).
    public static func validate(script: String) throws {
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.invalidInput("PAC script cannot be empty.")
        }
        guard script.utf8.count <= maxScriptUTF8Bytes else {
            throw AppError.invalidInput("PAC script exceeds maximum size (1 MB).")
        }

        let chars = Array(script.unicodeScalars)
        let count = chars.count
        var brackets: [UnicodeScalar] = []
        var parenStartsStatementAfterClose: [Bool] = []
        var templateReturnDepths: [Int] = []
        var canStartRegex = true
        var foundEntryFunction = false
        var entryBodyDepth: Int?
        var foundReturnInEntry = false
        var prevWord = ""

        func isIdentStart(_ s: UnicodeScalar) -> Bool {
            switch s.value {
            case 65...90, 97...122, 95, 36:
                return true
            case 0...127:
                return false
            default:
                return Character(s).isLetter
            }
        }

        func isIdentContinue(_ s: UnicodeScalar) -> Bool {
            switch s.value {
            case 48...57, 65...90, 97...122, 95, 36:
                return true
            case 0...127:
                return false
            default:
                let ch = Character(s)
                return ch.isLetter || ch.isNumber
            }
        }

        func isDigit(_ s: UnicodeScalar) -> Bool {
            s.value >= 48 && s.value <= 57
        }

        func isSpace(_ s: UnicodeScalar) -> Bool {
            s == " " || s == "\t" || s == "\n" || s == "\r"
        }

        func skipSpacesAndComments(from start: Int) throws -> Int {
            var idx = start
            while idx < count {
                let ch = chars[idx]
                if isSpace(ch) {
                    idx += 1
                    continue
                }
                if ch == "/" && idx + 1 < count && chars[idx + 1] == "/" {
                    while idx < count && chars[idx] != "\n" { idx += 1 }
                    continue
                }
                if ch == "/" && idx + 1 < count && chars[idx + 1] == "*" {
                    idx += 2
                    var closed = false
                    while idx < count {
                        if chars[idx] == "*" && idx + 1 < count && chars[idx + 1] == "/" {
                            idx += 2
                            closed = true
                            break
                        }
                        idx += 1
                    }
                    guard closed else {
                        throw AppError.invalidInput("PAC script syntax error: unterminated block comment.")
                    }
                    continue
                }
                break
            }
            return idx
        }

        func consumeParameterList(from openParenIndex: Int) throws -> Int {
            guard openParenIndex < count && chars[openParenIndex] == "(" else {
                throw AppError.invalidInput(
                    "PAC script syntax error: invalid FindProxyForURL parameter list.")
            }
            var j = openParenIndex + 1
            var parenDepth = 1
            while j < count && parenDepth > 0 {
                let pc = chars[j]
                if pc == "/" && j + 1 < count && chars[j + 1] == "/" {
                    while j < count && chars[j] != "\n" { j += 1 }
                    continue
                }
                if pc == "/" && j + 1 < count && chars[j + 1] == "*" {
                    j = try skipSpacesAndComments(from: j)
                    continue
                }
                if pc == "'" || pc == "\"" || pc == "`" {
                    let q = pc
                    j += 1
                    var closed = false
                    while j < count {
                        let sc = chars[j]
                        j += 1
                        if sc == "\\" {
                            guard j < count else { break }
                            j += 1
                            continue
                        }
                        if q != "`" && (sc == "\n" || sc == "\r") { break }
                        if sc == q {
                            closed = true
                            break
                        }
                    }
                    guard closed else {
                        throw AppError.invalidInput("PAC script syntax error: unterminated string literal.")
                    }
                    continue
                }
                if pc == "(" {
                    parenDepth += 1
                } else if pc == ")" {
                    parenDepth -= 1
                } else if parenDepth == 1 && (pc == "{" || pc == "}" || pc == ";") {
                    throw AppError.invalidInput(
                        "PAC script syntax error: malformed FindProxyForURL signature.")
                }
                j += 1
            }
            guard parenDepth == 0 else {
                throw AppError.invalidInput(
                    "PAC script syntax error: unclosed FindProxyForURL parameter list.")
            }
            return j
        }

        func consumeTemplateSegment(from start: Int) throws -> (next: Int, enteredInterpolation: Bool) {
            var j = start
            while j < count {
                let sc = chars[j]
                j += 1
                if sc == "\\" {
                    guard j < count else {
                        throw AppError.invalidInput("PAC script syntax error: unterminated template literal.")
                    }
                    j += 1
                    continue
                }
                if sc == "`" {
                    return (j, false)
                }
                if sc == "$" && j < count && chars[j] == "{" {
                    j += 1
                    templateReturnDepths.append(brackets.count)
                    brackets.append("{")
                    return (j, true)
                }
            }
            throw AppError.invalidInput("PAC script syntax error: unterminated string literal.")
        }

        var i = 0
        if count >= 2 && chars[0] == "#" && chars[1] == "!" {
            while i < count && chars[i] != "\n" { i += 1 }
        }

        while i < count {
            let c = chars[i]
            if isSpace(c) {
                i += 1
                continue
            }
            if c == "/" && i + 1 < count && chars[i + 1] == "/" {
                while i < count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < count && chars[i + 1] == "*" {
                i += 2
                var closed = false
                while i < count {
                    if chars[i] == "*" && i + 1 < count && chars[i + 1] == "/" {
                        i += 2
                        closed = true
                        break
                    }
                    i += 1
                }
                guard closed else {
                    throw AppError.invalidInput("PAC script syntax error: unterminated block comment.")
                }
                continue
            }
            if c == "/" && canStartRegex {
                i += 1
                var inClass = false
                var closed = false
                while i < count {
                    let rc = chars[i]
                    if rc == "\\" {
                        guard i + 1 < count, chars[i + 1] != "\n", chars[i + 1] != "\r" else {
                            throw AppError.invalidInput("PAC script syntax error: invalid regex escape.")
                        }
                        i += 2
                        continue
                    }
                    if rc == "\n" || rc == "\r" { break }
                    if rc == "[" {
                        inClass = true
                    } else if rc == "]" {
                        inClass = false
                    } else if rc == "/" && !inClass {
                        i += 1
                        while i < count && isIdentContinue(chars[i]) { i += 1 }
                        closed = true
                        break
                    }
                    i += 1
                }
                guard closed else {
                    throw AppError.invalidInput("PAC script syntax error: unterminated regular expression.")
                }
                canStartRegex = false
                prevWord = ""
                continue
            }
            if c == "'" || c == "\"" {
                let quote = c
                i += 1
                var closed = false
                while i < count {
                    let sc = chars[i]
                    i += 1
                    if sc == "\\" {
                        guard i < count else { break }
                        i += 1
                        continue
                    }
                    if sc == "\n" || sc == "\r" {
                        break
                    }
                    if sc == quote {
                        closed = true
                        break
                    }
                }
                guard closed else {
                    throw AppError.invalidInput("PAC script syntax error: unterminated string literal.")
                }
                canStartRegex = false
                prevWord = ""
                continue
            }
            if c == "`" {
                let tpl = try consumeTemplateSegment(from: i + 1)
                i = tpl.next
                canStartRegex = tpl.enteredInterpolation
                prevWord = ""
                continue
            }
            if isDigit(c) || (c == "." && i + 1 < count && isDigit(chars[i + 1])) {
                if c == "0" && i + 1 < count {
                    let pfx = chars[i + 1]
                    if pfx == "x" || pfx == "X" || pfx == "o" || pfx == "O" || pfx == "b" || pfx == "B" {
                        i += 2
                        guard i < count, isIdentContinue(chars[i]) else {
                            throw AppError.invalidInput("PAC script syntax error: malformed numeric literal.")
                        }
                        while i < count && isIdentContinue(chars[i]) { i += 1 }
                        canStartRegex = false
                        prevWord = ""
                        continue
                    }
                }
                while i < count && (isDigit(chars[i]) || chars[i] == "_") { i += 1 }
                if i < count && chars[i] == "." {
                    i += 1
                    while i < count && (isDigit(chars[i]) || chars[i] == "_") { i += 1 }
                }
                if i < count && (chars[i] == "e" || chars[i] == "E") {
                    i += 1
                    if i < count && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                    guard i < count && isDigit(chars[i]) else {
                        throw AppError.invalidInput("PAC script syntax error: malformed exponent in number.")
                    }
                    while i < count && (isDigit(chars[i]) || chars[i] == "_") { i += 1 }
                }
                if i < count && isIdentStart(chars[i]) && chars[i] != "n" {
                    throw AppError.invalidInput(
                        "PAC script syntax error: identifier cannot start immediately after numeric literal.")
                }
                if i < count && chars[i] == "n" { i += 1 }
                canStartRegex = false
                prevWord = ""
                continue
            }
            if isIdentStart(c) {
                let prevIsDot = (i > 0 && chars[i - 1] == ".")
                let dotReceiver = prevIsDot ? prevWord : ""
                let start = i
                while i < count && isIdentContinue(chars[i]) { i += 1 }
                let word = String(String.UnicodeScalarView(chars[start..<i]))
                if !prevIsDot && word == "return" && entryBodyDepth != nil {
                    let afterReturn = try skipSpacesAndComments(from: i)
                    if afterReturn < count, chars[afterReturn] != ";" && chars[afterReturn] != "}" {
                        foundReturnInEntry = true
                    }
                }
                let isGlobalEntryTarget =
                    !prevIsDot || dotReceiver == "globalThis" || dotReceiver == "this"
                if isGlobalEntryTarget && word == "FindProxyForURL" {
                    if !prevIsDot && prevWord == "function" {
                        var j = try skipSpacesAndComments(from: i)
                        j = try consumeParameterList(from: j)
                        j = try skipSpacesAndComments(from: j)
                        guard j < count && chars[j] == "{" else {
                            throw AppError.invalidInput(
                                "PAC script syntax error: FindProxyForURL must have a function body.")
                        }
                        foundEntryFunction = true
                        brackets.append("{")
                        entryBodyDepth = brackets.count
                        i = j + 1
                        canStartRegex = true
                        prevWord = ""
                        continue
                    }
                    var j = try skipSpacesAndComments(from: i)
                    if j < count && chars[j] == "=", j + 1 >= count || chars[j + 1] != "=" {
                        j = try skipSpacesAndComments(from: j + 1)
                        if j < count && isIdentStart(chars[j]) {
                            var kwEnd = j
                            while kwEnd < count && isIdentContinue(chars[kwEnd]) { kwEnd += 1 }
                            let rhsWord = String(String.UnicodeScalarView(chars[j..<kwEnd]))
                            if rhsWord == "function" {
                                j = try skipSpacesAndComments(from: kwEnd)
                                if j < count && isIdentStart(chars[j]) {
                                    while j < count && isIdentContinue(chars[j]) { j += 1 }
                                    j = try skipSpacesAndComments(from: j)
                                }
                                j = try consumeParameterList(from: j)
                                j = try skipSpacesAndComments(from: j)
                                guard j < count && chars[j] == "{" else {
                                    throw AppError.invalidInput(
                                        "PAC script syntax error: FindProxyForURL must have a function body.")
                                }
                                foundEntryFunction = true
                                brackets.append("{")
                                entryBodyDepth = brackets.count
                                i = j + 1
                                canStartRegex = true
                                prevWord = ""
                                continue
                            }
                        } else if j < count && chars[j] == "(" {
                            let afterParams = try skipSpacesAndComments(
                                from: try consumeParameterList(from: j))
                            if afterParams + 1 < count, chars[afterParams] == "=",
                                chars[afterParams + 1] == ">"
                            {
                                let bodyStart = try skipSpacesAndComments(from: afterParams + 2)
                                guard bodyStart < count, chars[bodyStart] != ";" else {
                                    throw AppError.invalidInput(
                                        "PAC script syntax error: FindProxyForURL arrow function requires a body."
                                    )
                                }
                                foundEntryFunction = true
                                if chars[bodyStart] == "{" {
                                    brackets.append("{")
                                    entryBodyDepth = brackets.count
                                    i = bodyStart + 1
                                    canStartRegex = true
                                } else {
                                    foundReturnInEntry = true
                                    i = bodyStart
                                    canStartRegex = true
                                }
                                prevWord = ""
                                continue
                            }
                        }
                    }
                }
                canStartRegex = !prevIsDot && Self.regexPrecedingKeywords.contains(word)
                prevWord = prevIsDot ? "" : word
                continue
            }

            guard Self.allowedPunctuation.contains(c) else {
                throw AppError.invalidInput("PAC script syntax error: unexpected character '\(c)'.")
            }

            var regexAfterCloseParen = false
            switch c {
            case "(", "[", "{":
                if prevWord == "function" && c == "(" {
                    // Anonymous function expression `function(...)` is valid
                } else if prevWord == "function" {
                    throw AppError.invalidInput("PAC script syntax error: unexpected token after function.")
                }
                if c == "(" {
                    parenStartsStatementAfterClose.append(
                        prevWord == "if" || prevWord == "while" || prevWord == "for"
                            || prevWord == "with" || prevWord == "catch")
                }
                brackets.append(c)
            case ")", "]", "}":
                let expected: UnicodeScalar = c == ")" ? "(" : (c == "]" ? "[" : "{")
                guard brackets.last == expected else {
                    throw AppError.invalidInput("PAC script syntax error: unmatched '\(c)'.")
                }
                if c == ")" {
                    regexAfterCloseParen = parenStartsStatementAfterClose.popLast() ?? false
                }
                if c == "}", entryBodyDepth == brackets.count {
                    entryBodyDepth = nil
                }
                brackets.removeLast()
                if c == "}", templateReturnDepths.last == brackets.count {
                    templateReturnDepths.removeLast()
                    let tpl = try consumeTemplateSegment(from: i + 1)
                    i = tpl.next
                    canStartRegex = tpl.enteredInterpolation
                    prevWord = ""
                    continue
                }
            default:
                break
            }
            canStartRegex = (c == ")") ? regexAfterCloseParen : Self.regexPrecedingPunct.contains(c)
            if c != "*" && c != "." {
                prevWord = ""
            }
            i += 1
        }

        guard brackets.isEmpty && templateReturnDepths.isEmpty else {
            throw AppError.invalidInput("PAC script syntax error: unclosed delimiter.")
        }
        guard foundEntryFunction else {
            throw AppError.invalidInput("PAC script must define function FindProxyForURL(url, host).")
        }
        guard foundReturnInEntry else {
            throw AppError.invalidInput(
                "PAC FindProxyForURL(url, host) must return a proxy directive string.")
        }
    }
}
