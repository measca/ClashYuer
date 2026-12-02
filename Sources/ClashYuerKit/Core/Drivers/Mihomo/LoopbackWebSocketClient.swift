import CryptoKit
import Foundation
import Network
import Synchronization

/// Raw TCP RFC 6455 loopback client sending exact lowercase `Upgrade: websocket` (required by official
/// `Mihomo` case-sensitive routing) with deterministic mid-handshake/stream `forceCancel()` teardown.
final class LoopbackWebSocketClient: Sendable {
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxHandshakeHeaderBytes = 16 * 1024

    private struct ClientState {
        var isClosed = false
        var hasStarted = false
        var pendingCancelActions: [UUID: @Sendable () -> Void] = [:]
        var readBuffer = Data()
        var readOffset = 0
        var fragmentBuffer = Data()
        var isFragmenting = false
    }

    private let endpoint: CoreControllerEndpoint
    private let requestTarget: String
    private let maxMessageBytes: Int
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.clashyuer.mihomo.ws", qos: .utility)
    private let state = Mutex(ClientState())

    init(endpoint: CoreControllerEndpoint, requestTarget: String, maxMessageBytes: Int) throws {
        let rawHost =
            (endpoint.host.hasPrefix("[") && endpoint.host.hasSuffix("]"))
            ? String(endpoint.host.dropFirst().dropLast()) : endpoint.host
        guard !rawHost.isEmpty,
            (1...65535).contains(endpoint.port),
            let nwPort = NWEndpoint.Port(rawValue: UInt16(endpoint.port)),
            requestTarget.hasPrefix("/"),
            !rawHost.utf8.contains(0x0D), !rawHost.utf8.contains(0x0A),
            !requestTarget.utf8.contains(0x0D), !requestTarget.utf8.contains(0x0A),
            !endpoint.secret.utf8.contains(0x0D), !endpoint.secret.utf8.contains(0x0A)
        else {
            throw AppError.invalidInput("Invalid WebSocket URL")
        }
        self.endpoint = endpoint
        self.requestTarget = requestTarget
        self.maxMessageBytes = max(1024, maxMessageBytes)
        let params = NWParameters.tcp
        params.preferNoProxies = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        self.connection = NWConnection(host: NWEndpoint.Host(rawHost), port: nwPort, using: params)
    }

    deinit { close() }

    private func registerOperation(markStarted: Bool = false, _ onClose: @escaping @Sendable () -> Void)
        -> UUID?
    {
        let id = UUID()
        let accepted = state.withLock { s -> Bool in
            guard !s.isClosed else { return false }
            if markStarted { s.hasStarted = true }
            s.pendingCancelActions[id] = onClose
            return true
        }
        if !accepted {
            onClose()
            return nil
        }
        return id
    }

    private func unregisterOperation(_ id: UUID) {
        _ = state.withLock { $0.pendingCancelActions.removeValue(forKey: id) }
    }

    func close() {
        let (shouldCancel, hadStarted, callbacks) = state.withLock {
            s -> (Bool, Bool, [@Sendable () -> Void]) in
            guard !s.isClosed else { return (false, false, []) }
            s.isClosed = true
            let actions = Array(s.pendingCancelActions.values)
            s.pendingCancelActions.removeAll()
            s.readBuffer.removeAll(keepingCapacity: false)
            s.readOffset = 0
            s.fragmentBuffer.removeAll(keepingCapacity: false)
            s.isFragmenting = false
            return (true, s.hasStarted, actions)
        }
        for action in callbacks { action() }
        if shouldCancel {
            connection.stateUpdateHandler = nil
            if hadStarted { connection.forceCancel() } else { connection.cancel() }
        }
    }

    private func remainingSeconds(until deadline: ContinuousClock.Instant) throws -> Double {
        let rem = ContinuousClock.now.duration(to: deadline)
        let secs = Double(rem.components.seconds) + Double(rem.components.attoseconds) * 1e-18
        guard secs > 0.01 else {
            close()
            throw AppError.network("WebSocket connection timed out.")
        }
        return secs
    }

    func connect(timeoutSeconds: Double) async throws {
        let deadline = ContinuousClock.now + .milliseconds(Int(max(50, timeoutSeconds * 1000)))
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket connection timed out.") },
            onTimeout: { [self] in close() },
            onCancel: { [self] in close() }
        ) { [self] finish in
            guard
                let opID = registerOperation(
                    markStarted: true, { _ = finish(.failure(AppError.cancelled)) })
            else { return }
            connection.stateUpdateHandler = { [weak self] nwState in
                switch nwState {
                case .ready:
                    self?.unregisterOperation(opID)
                    if finish(.success(true)) { self?.connection.stateUpdateHandler = nil }
                case .waiting(let err), .failed(let err):
                    self?.unregisterOperation(opID)
                    if finish(.failure(AppError.network(err.localizedDescription))) { self?.close() }
                case .cancelled:
                    self?.unregisterOperation(opID)
                    _ = finish(.failure(AppError.cancelled))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            if state.withLock({ $0.isClosed }) {
                connection.stateUpdateHandler = nil
                connection.forceCancel()
            }
        }

        let secKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let expectedAccept = Data(
            Insecure.SHA1.hash(data: Data((secKey + Self.wsGUID).utf8))
        ).base64EncodedString()
        let hostPart =
            (endpoint.host.contains(":") && !endpoint.host.hasPrefix("["))
            ? "[\(endpoint.host)]" : endpoint.host
        var req =
            "GET \(requestTarget) HTTP/1.1\r\n"
            + "Host: \(hostPart):\(endpoint.port)\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(secKey)\r\n"
            + "Sec-WebSocket-Version: 13\r\n"
        if !endpoint.secret.isEmpty {
            req += "Authorization: Bearer \(endpoint.secret)\r\n"
        }
        req += "\r\n"
        try await sendRaw(Data(req.utf8), timeoutSeconds: try remainingSeconds(until: deadline))

        let headerData = try await readHandshakeHeaders(until: deadline)
        let headerText =
            String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1) ?? ""
        let lines = headerText.components(separatedBy: "\r\n")
        let statusParts = (lines.first ?? "").split(
            separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
            statusParts[0].hasPrefix("HTTP/1."),
            let statusCode = Int(statusParts[1])
        else {
            close()
            throw AppError.network("Invalid HTTP status line during WebSocket handshake.")
        }
        guard statusCode == 101 else {
            close()
            throw AppError.coreAPIError(statusCode: statusCode, message: "HTTP \(statusCode)")
        }
        var acceptHeader: String?
        var hasUpgrade = false
        var hasConnectionUpgrade = false
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "sec-websocket-accept" {
                acceptHeader = val
            } else if name == "upgrade", val.lowercased().contains("websocket") {
                hasUpgrade = true
            } else if name == "connection", val.lowercased().contains("upgrade") {
                hasConnectionUpgrade = true
            }
        }
        guard hasUpgrade, hasConnectionUpgrade, acceptHeader == expectedAccept else {
            close()
            throw AppError.network("WebSocket handshake verification failed.")
        }
    }

    func receiveMessage() async throws -> Data {
        do {
            return try await receiveNextCompleteMessage()
        } catch {
            close()
            throw error
        }
    }

    private func receiveNextCompleteMessage() async throws -> Data {
        while true {
            try Task.checkCancellation()
            try await ensureBufferedBytes(2)
            let (b0, b1) = state.withLock { s -> (UInt8, UInt8) in
                let base = s.readBuffer.startIndex + s.readOffset
                s.readOffset += 2
                return (s.readBuffer[base], s.readBuffer[base + 1])
            }
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            let len7 = Int(b1 & 0x7F)
            if (b0 & 0x70) != 0 || (opcode >= 0x08 && (!fin || len7 > 125)) {
                throw AppError.network("Invalid WebSocket frame header.")
            }

            let payloadLen: Int
            if len7 == 126 {
                try await ensureBufferedBytes(2)
                payloadLen = state.withLock { s in
                    let base = s.readBuffer.startIndex + s.readOffset
                    s.readOffset += 2
                    return (Int(s.readBuffer[base]) << 8) | Int(s.readBuffer[base + 1])
                }
            } else if len7 == 127 {
                try await ensureBufferedBytes(8)
                let rawLen: UInt64 = state.withLock { s in
                    let base = s.readBuffer.startIndex + s.readOffset
                    s.readOffset += 8
                    return (0..<8).reduce(UInt64(0)) { ($0 << 8) | UInt64(s.readBuffer[base + $1]) }
                }
                guard rawLen <= UInt64(maxMessageBytes) else {
                    throw AppError.network("WebSocket frame exceeds \(maxMessageBytes) bytes.")
                }
                payloadLen = Int(rawLen)
            } else {
                payloadLen = len7
            }
            guard payloadLen <= maxMessageBytes else {
                throw AppError.network("WebSocket frame exceeds \(maxMessageBytes) bytes.")
            }

            var maskKey: [UInt8] = []
            if masked {
                try await ensureBufferedBytes(4)
                maskKey = state.withLock { s in
                    let base = s.readBuffer.startIndex + s.readOffset
                    s.readOffset += 4
                    return Array(s.readBuffer[base..<(base + 4)])
                }
            }
            var payload = Data()
            if payloadLen > 0 {
                try await ensureBufferedBytes(payloadLen)
                payload = state.withLock { s in
                    let start = s.readBuffer.startIndex + s.readOffset
                    let slice = Data(s.readBuffer[start..<(start + payloadLen)])
                    s.readOffset += payloadLen
                    Self.compactReadBuffer(&s)
                    return slice
                }
                if masked {
                    for i in payload.indices { payload[i] ^= maskKey[i & 3] }
                }
            } else {
                state.withLock { Self.compactReadBuffer(&$0) }
            }

            switch opcode {
            case 0x08:
                _ = try? await sendMaskedFrame(opcode: 0x08, payload: Data(), timeoutSeconds: 1)
                close()
                throw AppError.network("WebSocket closed by controller.")
            case 0x09:
                try await sendMaskedFrame(opcode: 0x0A, payload: payload, timeoutSeconds: 5)
            case 0x0A:
                continue
            case 0x01, 0x02:
                if state.withLock({ $0.isFragmenting }) {
                    throw AppError.network("Unexpected new WebSocket data frame before FIN.")
                }
                if fin { return payload }
                state.withLock {
                    $0.isFragmenting = true
                    $0.fragmentBuffer = payload
                }
            case 0x00:
                let completed: Data? = try state.withLock { s in
                    guard s.isFragmenting, s.fragmentBuffer.count + payload.count <= maxMessageBytes else {
                        throw AppError.network("Invalid or oversized fragmented WebSocket message.")
                    }
                    s.fragmentBuffer.append(payload)
                    guard fin else { return nil }
                    let full = s.fragmentBuffer
                    s.fragmentBuffer.removeAll(keepingCapacity: false)
                    s.isFragmenting = false
                    return full
                }
                if let completed { return completed }
            default:
                throw AppError.network("Unsupported WebSocket opcode 0x\(String(opcode, radix: 16)).")
            }
        }
    }

    func sendKeepalivePing(timeoutSeconds: Double) async throws {
        try await sendMaskedFrame(opcode: 0x09, payload: Data(), timeoutSeconds: timeoutSeconds)
    }

    private static func compactReadBuffer(_ s: inout ClientState) {
        if s.readOffset >= s.readBuffer.count {
            s.readBuffer.removeAll(keepingCapacity: s.readBuffer.count <= 65536)
            s.readOffset = 0
        } else if s.readOffset >= 8192 {
            s.readBuffer.removeSubrange(0..<s.readOffset)
            s.readOffset = 0
        }
    }

    private func readHandshakeHeaders(until deadline: ContinuousClock.Instant) async throws -> Data {
        while true {
            try Task.checkCancellation()
            let found: Data? = try state.withLock { s in
                if s.isClosed { throw AppError.cancelled }
                let unread = s.readBuffer[s.readOffset..<s.readBuffer.count]
                if let range = unread.range(of: Self.headerTerminator) {
                    let slice = Data(unread[unread.startIndex..<range.lowerBound])
                    s.readOffset = range.upperBound - s.readBuffer.startIndex
                    Self.compactReadBuffer(&s)
                    return slice
                }
                if unread.count > Self.maxHandshakeHeaderBytes {
                    throw AppError.network("WebSocket handshake response exceeded maximum header size.")
                }
                return nil
            }
            if let found { return found }
            let secs = try remainingSeconds(until: deadline)
            let chunk: Data = try await withAsyncTimeoutAndCancellation(
                timeoutSeconds: secs,
                timeoutError: { AppError.network("WebSocket handshake timed out.") },
                onTimeout: { [self] in close() },
                onCancel: { [self] in close() }
            ) { [self] finish in
                guard let opID = registerOperation({ _ = finish(.failure(AppError.cancelled)) }) else {
                    return
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
                    [weak self] data, _, isComplete, error in
                    self?.unregisterOperation(opID)
                    if let error {
                        _ = finish(.failure(AppError.network(error.localizedDescription)))
                    } else if let data, !data.isEmpty {
                        _ = finish(.success(data))
                    } else if isComplete {
                        _ = finish(
                            .failure(AppError.network("Connection closed during WebSocket handshake.")))
                    } else {
                        _ = finish(.success(Data()))
                    }
                }
            }
            if !chunk.isEmpty { state.withLock { $0.readBuffer.append(chunk) } }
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
            let chunk: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                    let once = OnceContinuation(cont)
                    guard let opID = registerOperation({ once.resume(throwing: AppError.cancelled) }) else {
                        return
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                        [weak self] data, _, isComplete, error in
                        self?.unregisterOperation(opID)
                        if let error {
                            once.resume(throwing: AppError.network(error.localizedDescription))
                        } else if let data, !data.isEmpty {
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
            if !chunk.isEmpty { state.withLock { $0.readBuffer.append(chunk) } }
        }
    }

    private func sendMaskedFrame(opcode: UInt8, payload: Data, timeoutSeconds: Double) async throws {
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        var frame = Data(capacity: 14 + payload.count)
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
        for (idx, byte) in payload.enumerated() { frame.append(byte ^ mask[idx & 3]) }
        try await sendRaw(frame, timeoutSeconds: timeoutSeconds)
    }

    private func sendRaw(_ data: Data, timeoutSeconds: Double) async throws {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket write timed out.") },
            onTimeout: { [self] in close() },
            onCancel: { [self] in close() }
        ) { [self] finish in
            guard let opID = registerOperation({ _ = finish(.failure(AppError.cancelled)) }) else { return }
            connection.send(
                content: data,
                completion: .contentProcessed { [weak self] error in
                    self?.unregisterOperation(opID)
                    _ = finish(
                        error.map { .failure(AppError.network($0.localizedDescription)) } ?? .success(true))
                })
        }
    }
}
