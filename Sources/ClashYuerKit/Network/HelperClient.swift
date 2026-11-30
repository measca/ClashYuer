import ClashYuerHelperProtocol
import Foundation

/// Serialized XPC client talking to `ClashYuerHelper` with immediate timer cleanup,
/// unified retry logic (`[6.5]`), cancellation safety (`[3.6]`), and structured fault propagation (`[1.11]`).
public actor HelperClient {
    private let requestGate = AsyncSerialGate()
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var connectionEpoch: UInt64 = 0
    private var connectionHoldsLease = false
    private let onInterrupted: (@Sendable (UInt64) -> Void)?

    public init(onInterrupted: (@Sendable () -> Void)? = nil) {
        if let onInterrupted {
            self.onInterrupted = { _ in onInterrupted() }
        } else {
            self.onInterrupted = nil
        }
    }

    public init(onSequencedInterrupted: @escaping @Sendable (UInt64) -> Void) {
        self.onInterrupted = onSequencedInterrupted
    }

    public func activeConnectionEpoch() -> UInt64 {
        connectionEpoch
    }

    public func ping(timeoutSeconds: Double = 10) async throws -> HelperStatus {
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

    public func setSystemProxy(_ fields: HelperProxyFields) async throws {
        _ = try await send(.setSystemProxy(fields), establishesLease: true)
    }

    public func clearSystemProxy(force: Bool = false, timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .clearSystemProxy(force: force),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    public func setDNS(_ servers: [String]) async throws {
        _ = try await send(.setDNS(servers), establishesLease: true)
    }

    public func clearDNS(force: Bool = false, timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .clearDNS(force: force),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    public func registerCoreProcess(pid: Int32, binaryPath: String, timeoutSeconds: Double = 5) async throws {
        _ = try await send(
            .registerCoreProcess(pid: pid, binaryPath: binaryPath),
            establishesLease: true,
            timeoutSeconds: timeoutSeconds)
    }

    public func unregisterCoreProcess(pid: Int32, timeoutSeconds: Double = 5) async throws {
        _ = try await send(
            .unregisterCoreProcess(pid: pid),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    public func openTun(plan: HelperTunNetworkPlan, timeoutSeconds: Double = 15) async throws -> (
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

    public func activateTun(sessionID: UUID) async throws {
        _ = try await send(.activateTun(sessionID: sessionID), establishesLease: true)
    }

    public func closeTun(sessionID: UUID, timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .closeTun(sessionID: sessionID),
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
    }

    public func cleanupShutdown(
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

    public func restoreAll(timeoutSeconds: Double = 10) async throws {
        _ = try await send(
            .restoreAll,
            establishesLease: false,
            allowRetryWhenLeased: true,
            timeoutSeconds: timeoutSeconds)
        connectionHoldsLease = false
    }

    /// Intentional disconnect when no active System Proxy / TUN / DNS / Core lease needs to remain bound to XPC.
    public func disconnect() {
        resetConnection(notifyIfLeased: false)
    }

    private func send(
        _ command: HelperCommand,
        establishesLease: Bool,
        allowRetryWhenLeased: Bool = false,
        timeoutSeconds: Double = 15
    ) async throws -> HelperReply {
        let requestData = try HelperXPC.encode(command)
        return try await requestGate.withLock {
            try await self.executeWithRetry(
                establishesLease: establishesLease,
                allowRetryWhenLeased: allowRetryWhenLeased,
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
            do {
                let raw: Raw = try await performXPC(connID: connID, timeoutSeconds: timeoutSeconds) {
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
                if error is CancellationError || (error as? AppError) == .cancelled {
                    throw error
                }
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

    private func performXPC<T: Sendable>(
        connID: UUID,
        timeoutSeconds: Double,
        invoke: (@escaping @Sendable (Result<T, Error>) -> Bool) -> Void
    ) async throws -> T {
        try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: timeoutSeconds,
            timeoutError: {
                AppError.helper("Helper request timed out after \(Int(timeoutSeconds))s.")
            },
            onTimeout: { [weak self] in
                Task { await self?.invalidateTimedOutConnection(id: connID) }
            },
            start: invoke)
    }

    private func ensureConnection() throws -> (NSXPCConnection, UUID) {
        if let existing = connection, let id = connectionID { return (existing, id) }
        let requirement =
            SystemServices.helperServerSigningRequirement()
            ?? SystemServices.helperLocalServerSigningRequirement()
        guard let requirement else {
            throw AppError.notConfigured("Privileged Helper is not authorized.")
        }
        let id = UUID()
        connectionEpoch &+= 1
        let conn = NSXPCConnection(
            machServiceName: HelperProductIdentity.serviceIdentifier, options: .privileged)
        conn.remoteObjectInterface = HelperXPC.makeInterface()
        conn.setCodeSigningRequirement(requirement)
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

    private func invalidateTimedOutConnection(id: UUID) {
        guard connectionID == id else { return }
        resetConnection(notifyIfLeased: true)
    }

    private func handleConnectionClosed(id: UUID) {
        guard connectionID == id else { return }
        resetConnection(notifyIfLeased: true)
    }
}
