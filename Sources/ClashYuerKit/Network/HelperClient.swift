import ClashYuerHelperProtocol
import Foundation

/// Serialized XPC client talking to `ClashYuerHelper` with immediate timer cleanup,
/// unified retry logic (`[6.5]`), cancellation safety (`[3.6]`), and structured fault propagation (`[1.11]`).
actor HelperClient {
    private let requestGate = AsyncSerialGate()
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var connectionEpoch: UInt64 = 0
    private var connectionHoldsLease = false
    private let onInterrupted: (@Sendable (UInt64) -> Void)?
    private let makeConnection: @Sendable () throws -> NSXPCConnection

    init(
        makeConnection: @escaping @Sendable () throws -> NSXPCConnection = HelperClient.privilegedConnection,
        onSequencedInterrupted: (@Sendable (UInt64) -> Void)? = nil
    ) {
        self.makeConnection = makeConnection
        self.onInterrupted = onSequencedInterrupted
    }

    func activeConnectionEpoch() -> UInt64 {
        connectionEpoch
    }

    func ping(timeoutSeconds: Double = 10) async throws -> HelperStatus {
        let reply = try await send(
            .ping,
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
        guard case .status(let status) = reply else {
            throw AppError.helper("Unexpected response from Helper.")
        }
        guard status.protocolVersion == HelperProductIdentity.protocolVersion else {
            throw AppError.helperProtocolMismatch(
                helperVersion: status.protocolVersion,
                appVersion: HelperProductIdentity.protocolVersion)
        }
        return status
    }

    func setSystemProxy(_ fields: HelperProxyFields) async throws {
        _ = try await send(.setSystemProxy(fields), establishesLease: true)
    }

    func clearSystemProxy(force: Bool = false, timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .clearSystemProxy(force: force),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    func setDNS(_ servers: [String]) async throws {
        _ = try await send(.setDNS(servers), establishesLease: true)
    }

    func clearDNS(force: Bool = false, timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .clearDNS(force: force),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    func registerCoreProcess(pid: Int32, binaryPath: String, timeoutSeconds: Double = 5) async throws {
        _ = try await send(
            .registerCoreProcess(pid: pid, binaryPath: binaryPath),
            establishesLease: true,
            timeoutSeconds: timeoutSeconds)
    }

    func unregisterCoreProcess(pid: Int32, timeoutSeconds: Double = 5) async throws {
        _ = try await send(
            .unregisterCoreProcess(pid: pid),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    func openTun(plan: HelperTunNetworkPlan, timeoutSeconds: Double = 15) async throws -> (
        HelperTunSessionInfo, FileHandle
    ) {
        let data = try HelperXPC.encode(plan)
        return try await requestGate.withLock {
            try await self.executeWithRetry(
                establishesLease: true,
                timeoutSeconds: timeoutSeconds,
                fallbackError: AppError.helper("Failed to open TUN via Helper."),
                call: { proxy, finish in
                    proxy.openTun(data) { [weak self] responseData, fd in
                        if !finish(.success((responseData, fd))) {
                            try? fd?.close()
                            if let lateReply = try? HelperXPC.decode(HelperReply.self, from: responseData),
                                case .tunOpened(let info) = lateReply
                            {
                                Task { try? await self?.closeTun(sessionID: info.sessionID) }
                            }
                        }
                    }
                },
                extractReply: { (replyData: Data, handle: FileHandle?) in
                    do {
                        let reply = try HelperXPC.decode(HelperReply.self, from: replyData)
                        return (reply, handle)
                    } catch {
                        try? handle?.close()
                        throw error
                    }
                },
                cleanupExtra: { handle in
                    try? handle?.close()
                },
                transform: { reply, handle in
                    guard case .tunOpened(let info) = reply else {
                        try? handle?.close()
                        throw AppError.helper("Unexpected TUN reply from Helper.")
                    }
                    guard let handle else {
                        throw AppError.helper("Helper did not deliver a TUN file handle.")
                    }
                    return (info, handle)
                })
        }
    }

    func activateTun(sessionID: UUID) async throws {
        _ = try await send(.activateTun(sessionID: sessionID), establishesLease: true)
    }

    func closeTun(sessionID: UUID, timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .closeTun(sessionID: sessionID),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    func cleanupShutdown(
        corePID: Int32?,
        tunSessionID: UUID?,
        clearProxy: Bool,
        clearDNS: Bool,
        timeoutSeconds: Double = 5
    ) async throws {
        _ = try await send(
            .cleanupShutdown(
                corePID: corePID,
                tunSessionID: tunSessionID,
                clearProxy: clearProxy,
                clearDNS: clearDNS),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
        connectionHoldsLease = false
    }

    func recoverNetwork(id: UUID, proxyOnly: Bool, sweepProxy: Bool, sweepDNS: Bool, timeoutSeconds: Double)
        async throws
    {
        _ = try await send(
            .recoverNetwork(id: id, proxyOnly: proxyOnly, sweepProxy: sweepProxy, sweepDNS: sweepDNS),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
        if !proxyOnly { connectionHoldsLease = false }
    }

    /// Intentional disconnect when no active System Proxy / TUN / DNS / Core lease needs to remain bound to XPC.
    func disconnect() async {
        await requestGate.withLockUncancellable {
            self.resetConnection(notifyIfLeased: false)
        }
    }

    private func send(
        _ command: HelperCommand,
        establishesLease: Bool,
        allowRetryWhenLeased: Bool = false,
        timeoutSeconds: Double = 15
    ) async throws -> HelperReply {
        let requestData = try HelperXPC.encode(command)
        let preserveConnectionOnReplyFailure: Bool =
            switch command {
            case .ping, .setSystemProxy, .clearSystemProxy, .setDNS, .clearDNS, .recoverNetwork: true
            default: false
            }
        return try await requestGate.withLock {
            try await self.executeWithRetry(
                establishesLease: establishesLease,
                allowRetryWhenLeased: allowRetryWhenLeased,
                preserveConnectionOnReplyFailure: preserveConnectionOnReplyFailure,
                timeoutSeconds: timeoutSeconds,
                fallbackError: AppError.helper("Helper XPC request failed."),
                call: { proxy, finish in
                    proxy.send(requestData) { data in
                        _ = finish(.success(data))
                    }
                },
                extractReply: { (replyData: Data) in
                    (try HelperXPC.decode(HelperReply.self, from: replyData), ())
                },
                cleanupExtra: { _ in },
                transform: { reply, _ in reply })
        }
    }

    private func executeWithRetry<Raw: Sendable, Extra, Output>(
        establishesLease: Bool,
        allowRetryWhenLeased: Bool = false,
        preserveConnectionOnReplyFailure: Bool = false,
        timeoutSeconds: Double,
        fallbackError: AppError,
        call: (HelperXPCInterface, @escaping @Sendable (Result<Raw, Error>) -> Bool) -> Void,
        extractReply: (Raw) throws -> (HelperReply, Extra),
        cleanupExtra: (Extra) -> Void,
        transform: (HelperReply, Extra) throws -> Output
    ) async throws -> Output {
        var lastError: Error?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let hadExisting = (connection != nil)
            let hadLease = connectionHoldsLease
            let (conn, connID) = try ensureConnection()
            if preserveConnectionOnReplyFailure && establishesLease { connectionHoldsLease = true }
            do {
                let raw: Raw = try await performXPC(timeoutSeconds: timeoutSeconds) {
                    finish in
                    let proxy =
                        conn.remoteObjectProxyWithErrorHandler { error in
                            _ = finish(
                                .failure(AppError.helper("Helper XPC error: \(error.localizedDescription)")))
                        } as? HelperXPCInterface
                    guard let proxy else {
                        _ = finish(.failure(AppError.helper("Helper XPC proxy unavailable.")))
                        return
                    }
                    call(proxy, finish)
                }
                let (reply, extra) = try extractReply(raw)
                if case .failure(let fault) = reply {
                    cleanupExtra(extra)
                    if fault.code == .transport && attempt == 0 && (!hadLease || allowRetryWhenLeased) {
                        resetConnection(notifyIfLeased: hadLease)
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    if fault.code == .transport && hadLease {
                        resetConnection(notifyIfLeased: true)
                    }
                    throw AppError.helperFault(fault)
                }
                let output = try transform(reply, extra)
                if establishesLease {
                    connectionHoldsLease = true
                }
                return output
            } catch {
                lastError = error
                if error is ReplyDeadlineExceeded {
                    let timeout = AppError.helper("Helper request timed out after \(Int(timeoutSeconds))s.")
                    // A late status reply needs no cleanup. Keep pending preference writes ordered
                    // with their eventual restore without dropping an existing TUN lease.
                    if preserveConnectionOnReplyFailure { throw timeout }
                    if connectionID == connID { resetConnection(notifyIfLeased: true) }
                    if !hadLease && hadExisting && attempt == 0 {
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    throw timeout
                }
                if error is CancellationError || (error as? AppError) == .cancelled {
                    throw error
                }
                if preserveConnectionOnReplyFailure, case AppError.helperFault = error { throw error }
                if hadLease {
                    let isTransient = Self.isTransientXPCError(error)
                    if isTransient {
                        resetConnection(notifyIfLeased: true)
                        if allowRetryWhenLeased && attempt == 0 {
                            try await Task.sleep(for: .milliseconds(50))
                            continue
                        }
                    }
                    throw error
                }
                if attempt == 0 && (hadExisting || Self.isTransientXPCError(error)) {
                    resetConnection(notifyIfLeased: false)
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                throw error
            }
        }
        throw lastError ?? fallbackError
    }

    private static func isTransientXPCError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if case AppError.helper(let msg) = error {
            return msg.hasPrefix("Helper XPC error:")
        }
        return false
    }

    private struct ReplyDeadlineExceeded: Error {}

    private func performXPC<T: Sendable>(
        timeoutSeconds: Double,
        invoke: (@escaping @Sendable (Result<T, Error>) -> Bool) -> Void
    ) async throws -> T {
        try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: { ReplyDeadlineExceeded() },
            start: invoke)
    }

    private static func privilegedConnection() throws -> NSXPCConnection {
        let requirement =
            SystemServices.helperServerSigningRequirement()
            ?? SystemServices.helperLocalServerSigningRequirement()
        guard let requirement else {
            throw AppError.notConfigured("Privileged Helper is not authorized.")
        }
        let conn = NSXPCConnection(
            machServiceName: HelperProductIdentity.serviceIdentifier, options: .privileged)
        conn.setCodeSigningRequirement(requirement)
        return conn
    }

    private func ensureConnection() throws -> (NSXPCConnection, UUID) {
        if let existing = connection, let id = connectionID { return (existing, id) }
        let conn = try makeConnection()
        let id = UUID()
        connectionEpoch &+= 1
        conn.remoteObjectInterface = HelperXPC.makeInterface()
        conn.invalidationHandler = { [weak self] in
            Task { await self?.handleConnectionClosed(id: id) }
        }
        conn.interruptionHandler = { [weak self] in
            Task { await self?.handleConnectionClosed(id: id) }
        }
        conn.resume()
        connectionID = id
        connection = conn
        connectionHoldsLease = false
        return (conn, id)
    }

    private func resetConnection(notifyIfLeased: Bool) {
        let shouldNotify = notifyIfLeased && connectionHoldsLease
        let interruptedEpoch = connectionEpoch
        connectionHoldsLease = false
        connectionID = nil
        connection?.invalidate()
        connection = nil
        if shouldNotify {
            onInterrupted?(interruptedEpoch)
        }
    }

    private func handleConnectionClosed(id: UUID) {
        guard connectionID == id else { return }
        resetConnection(notifyIfLeased: true)
    }
}
