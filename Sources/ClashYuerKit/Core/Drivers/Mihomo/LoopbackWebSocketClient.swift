import Foundation
import Network
import Synchronization

/// Native `NWProtocolWebSocket` loopback client with deterministic mid-handshake/stream `forceCancel()` teardown.
final class LoopbackWebSocketClient: Sendable {
    private struct ClientState {
        var isClosed = false
        var hasStarted = false
        var pendingCancelActions: [UUID: @Sendable () -> Void] = [:]
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.clashyuer.mihomo.ws", qos: .utility)
    private let state = Mutex(ClientState())

    init(endpoint: CoreControllerEndpoint, requestTarget: String, maxMessageBytes: Int) throws {
        let hostPart =
            (endpoint.host.contains(":") && !endpoint.host.hasPrefix("["))
            ? "[\(endpoint.host)]" : endpoint.host
        guard (1...65535).contains(endpoint.port),
            let url = URL(string: "ws://\(hostPart):\(endpoint.port)\(requestTarget)")
        else {
            throw AppError.invalidInput("Invalid WebSocket URL")
        }
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = max(1024, maxMessageBytes)
        if !endpoint.secret.isEmpty {
            wsOptions.setAdditionalHeaders([("Authorization", "Bearer \(endpoint.secret)")])
        }
        let params = NWParameters.tcp
        params.preferNoProxies = true
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        self.connection = NWConnection(to: .url(url), using: params)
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
            return (true, s.hasStarted, actions)
        }
        for action in callbacks { action() }
        if shouldCancel {
            connection.stateUpdateHandler = nil
            if hadStarted {
                connection.forceCancel()
            } else {
                connection.cancel()
            }
        }
    }

    func connect(timeoutSeconds: Double) async throws {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket connection timed out.") },
            onTimeout: { [self] in close() },
            onCancel: { [self] in close() }
        ) { [self] finish in
            guard
                let opID = registerOperation(markStarted: true, { _ = finish(.failure(AppError.cancelled)) })
            else { return }
            connection.stateUpdateHandler = { [weak self] nwState in
                switch nwState {
                case .ready:
                    self?.unregisterOperation(opID)
                    if finish(.success(true)) { self?.connection.stateUpdateHandler = nil }
                case .failed(let err):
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
    }

    func receiveMessage() async throws -> Data {
        while true {
            try Task.checkCancellation()
            let frame: Data? = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                    let once = OnceContinuation(cont)
                    guard let opID = registerOperation({ once.resume(throwing: AppError.cancelled) }) else {
                        return
                    }
                    connection.receiveMessage { [weak self] content, context, isComplete, error in
                        self?.unregisterOperation(opID)
                        if let error {
                            once.resume(throwing: AppError.network(error.localizedDescription))
                            return
                        }
                        let meta =
                            context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                            as? NWProtocolWebSocket.Metadata
                        if meta?.opcode == .close {
                            self?.close()
                            once.resume(throwing: AppError.network("WebSocket closed by controller."))
                        } else if meta?.opcode == .ping || meta?.opcode == .pong {
                            once.resume(returning: nil)
                        } else if let content, !content.isEmpty {
                            once.resume(returning: content)
                        } else if isComplete {
                            once.resume(throwing: AppError.network("WebSocket stream EOF."))
                        } else {
                            once.resume(returning: nil)
                        }
                    }
                }
            } onCancel: { [self] in
                close()
            }
            if let frame { return frame }
        }
    }

    func sendKeepalivePing(timeoutSeconds: Double) async throws {
        let _: Bool = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { AppError.network("WebSocket keepalive ping timed out.") },
            onTimeout: { [self] in close() },
            onCancel: { [self] in close() }
        ) { [self] finish in
            guard let opID = registerOperation({ _ = finish(.failure(AppError.cancelled)) }) else { return }
            let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
            meta.setPongHandler(queue) { [weak self] error in
                self?.unregisterOperation(opID)
                _ = finish(
                    error.map { .failure(AppError.network($0.localizedDescription)) } ?? .success(true))
            }
            connection.send(
                content: nil,
                contentContext: NWConnection.ContentContext(identifier: "ping", metadata: [meta]),
                isComplete: true,
                completion: .contentProcessed { [weak self] error in
                    if let error {
                        self?.unregisterOperation(opID)
                        _ = finish(.failure(AppError.network(error.localizedDescription)))
                    }
                })
        }
    }
}
