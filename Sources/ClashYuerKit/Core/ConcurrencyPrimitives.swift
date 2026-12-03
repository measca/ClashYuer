import Foundation
import Synchronization

// MARK: - Mutex-Protected Continuation, Cancellation & Async Serialization Primitives

/// Ensures a `CheckedContinuation` is resumed at most once across racing timeout, cancellation, and callback paths.
final class OnceContinuation<Value: Sendable>: Sendable {
    private let storage: Mutex<CheckedContinuation<Value, Error>?>

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.storage = Mutex(continuation)
    }

    @discardableResult
    func resume(with result: Result<Value, Error>) -> Bool {
        let target = storage.withLock { cont -> CheckedContinuation<Value, Error>? in
            let current = cont
            cont = nil
            return current
        }
        guard let target else { return false }
        target.resume(with: result)
        return true
    }

    @discardableResult
    func resume(returning value: Value) -> Bool {
        resume(with: .success(value))
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        resume(with: .failure(error))
    }
}

/// Coordinates task cancellation with late-registered asynchronous handles (`NSXPCConnection`, `URLSessionTask`, sockets).
final class CancellationHookBox: Sendable {
    private struct State {
        var cancelled = false
        var action: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    /// Registers `handler` if not yet cancelled and returns `true`; if already cancelled, runs `handler` immediately and returns `false`.
    @discardableResult
    func register(_ handler: @escaping @Sendable () -> Void) -> Bool {
        let runNow = state.withLock { s -> Bool in
            if s.cancelled { return true }
            s.action = handler
            return false
        }
        if runNow {
            handler()
            return false
        }
        return true
    }

    func clear() {
        state.withLock { $0.action = nil }
    }

    func cancel() {
        let handler = state.withLock { s -> (@Sendable () -> Void)? in
            guard !s.cancelled else { return nil }
            s.cancelled = true
            let current = s.action
            s.action = nil
            return current
        }
        handler?()
    }
}

/// Cancellation-safe FIFO async gate using `Synchronization.Mutex` (`os_unfair_lock`).
final class AsyncSerialGate: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var isLocked = false
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    var hasWaitersForTesting: Bool { state.withLock { !$0.waiters.isEmpty } }

    func withLock<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async throws -> T {
        try await acquire(cancellable: true)
        defer { release() }
        return try await operation()
    }

    func withLockUncancellable<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async -> T
    ) async -> T {
        try? await acquire(cancellable: false)
        defer { release() }
        return await operation()
    }

    private func acquire(cancellable: Bool) async throws {
        if cancellable {
            try Task.checkCancellation()
        }
        let acquiredImmediately = state.withLock { s -> Bool in
            guard !s.isLocked else { return false }
            s.isLocked = true
            return true
        }
        if acquiredImmediately { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Decision {
                    case enqueue
                    case grantNow
                    case cancelNow
                }
                let decision = state.withLock { s -> Decision in
                    if cancellable && Task.isCancelled {
                        return .cancelNow
                    }
                    if !s.isLocked {
                        s.isLocked = true
                        return .grantNow
                    }
                    s.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return .enqueue
                }
                switch decision {
                case .enqueue:
                    break
                case .grantNow:
                    continuation.resume(returning: ())
                case .cancelNow:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: { [self] in
            guard cancellable else { return }
            let removed = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let index = s.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return s.waiters.remove(at: index).continuation
            }
            removed?.resume(throwing: CancellationError())
        }

        // Guard against a race where `release()` popped and resumed this waiter concurrently with task cancellation.
        if cancellable && Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    private func release() {
        let next = state.withLock { s -> CheckedContinuation<Void, Error>? in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst().continuation
            }
            s.isLocked = false
            return nil
        }
        next?.resume(returning: ())
    }
}

/// Bridges callback-based operations to Swift Concurrency with immediate timer/hook cleanup on completion.
nonisolated(nonsending) func withAsyncTimeoutAndCancellation<Value: Sendable>(
    timeoutSeconds: Double,
    timeoutError: @escaping @Sendable () -> Error,
    onTimeout: (@Sendable () -> Void)? = nil,
    onCancel: (@Sendable () -> Void)? = nil,
    start: (@escaping @Sendable (Result<Value, Error>) -> Bool) -> Void
) async throws -> Value {
    try Task.checkCancellation()
    let cancelHook = CancellationHookBox()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + max(0.05, timeoutSeconds))

            @Sendable func finish(_ result: Result<Value, Error>) -> Bool {
                timer.cancel()
                cancelHook.clear()
                return once.resume(with: result)
            }

            timer.setEventHandler {
                timer.cancel()
                cancelHook.clear()
                if once.resume(throwing: timeoutError()) {
                    onTimeout?()
                }
            }
            timer.resume()

            guard
                cancelHook.register({
                    timer.cancel()
                    if once.resume(throwing: CancellationError()) {
                        onCancel?()
                    }
                })
            else {
                return
            }

            start(finish)
        }
    } onCancel: {
        cancelHook.cancel()
    }
}

// MARK: - Fast Hex Encoding & Zero-Copy UTF-8 Boundary Truncation

enum HexEncoding {
    private static let table: [UInt8] = Array("0123456789abcdef".utf8)

    static func lowercaseHex<S: Sequence>(_ bytes: S, count: Int? = nil) -> String where S.Element == UInt8 {
        let capacity = (count ?? bytes.underestimatedCount) * 2
        var out: [UInt8] = []
        out.reserveCapacity(max(capacity, 64))
        for byte in bytes {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

enum UTF8Truncator {
    /// Truncates `text` to at most `maxBytes` UTF-8 bytes on a valid scalar boundary without allocating `[UInt8]`.
    static func truncate(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while end > utf8.startIndex && (utf8[end] & 0b1100_0000) == 0b1000_0000 {
            end = utf8.index(before: end)
        }
        return String(text[..<end])
    }
}

// MARK: - Core Lifecycle Serialization & Coalescing Coordinator

struct ValidatedCompileCache {
    let installationID: UUID
    let subscriptionID: UUID
    let subscriptionYAMLSHA256: String
    let overrideYAMLs: [String]
    let settings: AppSettings
    let ipv6Available: Bool?
    let compiled: CompiledCoreConfig
}

/// Identifies the service to resume after a failed change, including user stops that have already finished.
@MainActor
struct CoreRecoveryPoint {
    private let subscriptionID: UUID?
    private let installationID: UUID?
    private let compiledSHA256: String?
    private let observedConfig: CoreObservedConfig?
    private let stopGeneration: UInt64
    private let completedStopGeneration: UInt64

    init(state: AppState) {
        subscriptionID = state.coreState.runningInfo?.subscriptionID
        installationID = state.coreState.runningInfo?.installationID
        compiledSHA256 = state.coreState.runningInfo?.compiledSHA256
        observedConfig = state.coreState.runningInfo?.observedConfig
        stopGeneration = state.coreOps.stopGeneration
        completedStopGeneration = state.coreOps.completedStopGeneration
    }

    func canRestoreRunningService(in state: AppState) -> Bool {
        guard let info = state.coreState.runningInfo else { return false }
        return info.subscriptionID == subscriptionID && state.selectedSubscriptionID == subscriptionID
            && info.installationID == installationID && state.selectedInstallationID == installationID
            && completedStopGeneration == state.coreOps.completedStopGeneration
            && !state.coreOps.stopRequested && !state.isShuttingDown && !Task.isCancelled
    }

    func recover(after failure: String, in state: AppState, restoreChangedConfig: Bool = false) async
        -> String
    {
        switch state.coreState {
        case .failed where stopGeneration == state.coreOps.stopGeneration: break
        case .running(let info)
        where restoreChangedConfig && completedStopGeneration == state.coreOps.completedStopGeneration
            && (info.compiledSHA256 != compiledSHA256 || info.subscriptionID != subscriptionID
                || info.installationID != installationID || info.observedConfig.mode != observedConfig?.mode
                || info.observedConfig.logLevel != observedConfig?.logLevel):
            break
        default: return failure
        }
        guard let subscriptionID, let installationID,
            state.selectedSubscriptionID == subscriptionID, state.selectedInstallationID == installationID,
            !state.coreOps.isLocked, !state.coreOps.stopRequested,
            !state.isShuttingDown, !Task.isCancelled,
            (failure != CoreOperationCoordinator.abortedSyncError || restoreChangedConfig)
        else { return failure }
        if let error = await state.performCoreStartOrSync(
            skipIfUnchanged: restoreChangedConfig && state.coreState.isRunning,
            allowHotReload: state.settings.general.hotReloadOnSubscriptionSwitch,
            silent: true, showErrorToast: false),
            error != CoreOperationCoordinator.abortedSyncError
        {
            let detail = state.tr(
                "恢复原代理服务失败：\(error)", "Failed to restore the previous proxy service: \(error)")
            return state.reportError(AppError.coreProcessFailed(failure + "\n" + detail), showToast: false)
        }
        return failure
    }
}

/// A lifecycle change can arrive during either the Helper write or disk confirmation.
@MainActor
final class SettingsProxyTransaction {
    var needsSync = false
    var attemptedDNSSync = false
    private(set) var attemptedWrite = false

    func commit(
        in state: AppState, forceBinding: Bool, restoring: Bool = false,
        checkCommit: () throws -> Void = {}
    ) async throws -> Bool {
        let requested = state.settings.systemProxy
        var force = forceBinding
        var errors: [String] = []
        repeat {
            try checkCommit()
            let info = state.coreState.runningInfo
            let listeners = info?.listeners ?? state.settings.proxy.listeners
            var target = requested
            if !listeners.hasProxyListener && (!restoring || info != nil) { target.enabled = false }
            let shouldApply = force || needsSync || target != requested
            needsSync = false
            force = false
            let canApply =
                restoring
                ? info != nil && !state.isShuttingDown && !state.coreOps.stopRequested
                : info != nil || !target.enabled
            if restoring, attemptedDNSSync, canApply, let info {
                do {
                    try await state.networkManager.applyAutoDNSIfNeeded(
                        enabled: state.settings.tun.autoDNS, allowed: info.autoDNSAllowed,
                        dnsServers: info.tunDNSServers)
                } catch { errors.append(error.localizedDescription) }
            }
            if shouldApply && canApply {
                attemptedWrite = true
                do {
                    try await state.networkManager.applySystemProxy(
                        settings: target, listeners: listeners, restoringAfterFailedWrite: restoring)
                } catch {
                    guard restoring else { throw error }
                    errors.append(
                        state.tr("恢复原系统代理失败：", "Failed to restore the previous system proxy: ")
                            + error.localizedDescription)
                }
            }
            try checkCommit()
            if needsSync { continue }
            state.settings.systemProxy = target
            do { try await state.confirmSettingsSave() } catch {
                guard restoring else { throw error }
                errors.append(error.localizedDescription)
            }
            try checkCommit()
        } while needsSync
        state.coreOps.settingsProxyTransaction = nil
        if !errors.isEmpty { throw AppError.coreProcessFailed(errors.joined(separator: "\n")) }
        return requested.enabled && !state.settings.systemProxy.enabled
    }
}

/// Serializes core lifecycle transitions, coalesces concurrent sync/restart requests with real error propagation,
/// and guarantees `stopRequested` can never leak stuck at `true` on timeout or cancellation.
@MainActor
final class CoreOperationCoordinator {
    static let abortedSyncError = AppError.cancelled.localizedDescription

    struct PendingSync {
        var skipIfUnchanged: Bool
        var stopCurrentOnFailure: Bool
        var allowHotReload: Bool
        var closeConnectionsOnHotReload: Bool
        var silent: Bool
        var showErrorToast: Bool
        var completionWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    }

    private(set) var isLocked = false
    private var activeStopRequestCount = 0
    private(set) var stopGeneration: UInt64 = 0
    var completedStopGeneration: UInt64 = 0
    var stopRequested: Bool { activeStopRequestCount > 0 }
    var isTunToggleInFlight = false
    var isSystemProxyInFlight = false
    let settingsGate = AsyncSerialGate()
    private var settingsWindowSave: Task<Void, Never>?
    private(set) var discardSettingsWindowSaveRequested = false
    var settingsForBackgroundSaves: AppSettings?
    enum BackgroundSaveState { case idle, deferred, requested }
    var backgroundSaveState: BackgroundSaveState = .idle
    var settingsProxyTransaction: SettingsProxyTransaction?
    private(set) var isShuttingDown = false
    var lastStateSequence: UInt64 = 0
    var modePatchGeneration: UInt64 = 0
    var pendingValidatedCompile: ValidatedCompileCache?
    var lastSyncedSettings: AppSettings = .init()
    private var busyDepth = 0
    private var activeBatchWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    var activeRunnerTask: Task<Void, Never>?
    private var pendingSync: PendingSync?
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    func startSettingsWindowSave(_ save: @escaping @MainActor () async -> Void) {
        guard settingsWindowSave == nil, !isShuttingDown else { return }
        settingsWindowSave = Task { @MainActor in
            if !discardSettingsWindowSaveRequested && !isShuttingDown { await save() }
            settingsWindowSave = nil
            discardSettingsWindowSaveRequested = false
        }
    }

    func discardSettingsWindowSaveAndWait() async {
        guard let settingsWindowSave else { return }
        discardSettingsWindowSaveRequested = true
        await settingsWindowSave.value
    }

    func clearValidatedCompileIfMatching(subscriptionID: UUID? = nil) {
        if let subscriptionID {
            if pendingValidatedCompile?.subscriptionID == subscriptionID { pendingValidatedCompile = nil }
        } else {
            pendingValidatedCompile = nil
        }
    }

    func tryAcquire() -> Bool {
        guard !isLocked, !isShuttingDown else { return false }
        isLocked = true
        return true
    }

    func pushStopRequest() {
        stopGeneration &+= 1
        activeStopRequestCount += 1
        activeRunnerTask?.cancel()
        failAndDrainPendingSync(with: Self.abortedSyncError)
    }

    func popStopRequest() {
        activeStopRequestCount = max(0, activeStopRequestCount - 1)
        if !stopRequested { resumeStopWaiters() }
    }

    func waitForStopCompletion() async {
        guard stopRequested, !isShuttingDown else { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    private func resumeStopWaiters() {
        for waiter in stopWaiters { waiter.resume() }
        stopWaiters.removeAll()
    }

    func abortForShutdown() {
        isShuttingDown = true
        activeStopRequestCount += 1
        pendingValidatedCompile = nil
        activeRunnerTask?.cancel()
        completeActiveBatch(with: Self.abortedSyncError)
        failAndDrainPendingSync(with: Self.abortedSyncError)
        resumeIdleWaiters()
        resumeStopWaiters()
    }

    func registerInitialBatchWaiter(id: UUID, continuation: CheckedContinuation<String?, Never>) {
        activeBatchWaiters[id] = continuation
    }

    func replaceActiveBatchWaiters(_ waiters: [UUID: CheckedContinuation<String?, Never>]) {
        activeBatchWaiters = waiters
    }

    func completeActiveBatch(with result: String?) {
        guard !activeBatchWaiters.isEmpty else { return }
        let waiters = Array(activeBatchWaiters.values)
        activeBatchWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: result) }
    }

    func cancelActiveBatchWaiter(_ id: UUID) {
        guard let cont = activeBatchWaiters.removeValue(forKey: id) else { return }
        cont.resume(returning: Self.abortedSyncError)
        if activeBatchWaiters.isEmpty && pendingSync == nil {
            activeRunnerTask?.cancel()
        }
    }

    private func failAndDrainPendingSync(with result: String?) {
        guard let pending = pendingSync else { return }
        pendingSync = nil
        for waiter in pending.completionWaiters.values {
            waiter.resume(returning: result)
        }
    }

    private func resumeIdleWaiters() {
        let waiters = Array(idleWaiters.values)
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func enqueueAndAwaitSync(
        skipIfUnchanged: Bool,
        stopCurrentOnFailure: Bool,
        allowHotReload: Bool = false,
        closeConnectionsOnHotReload: Bool = false,
        silent: Bool,
        showErrorToast: Bool
    ) async -> String? {
        guard !isShuttingDown, !stopRequested, !Task.isCancelled else { return Self.abortedSyncError }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard self.isLocked, !self.isShuttingDown, !self.stopRequested, !Task.isCancelled else {
                    continuation.resume(returning: Self.abortedSyncError)
                    return
                }
                if var existing = self.pendingSync {
                    existing.skipIfUnchanged = existing.skipIfUnchanged && skipIfUnchanged
                    existing.stopCurrentOnFailure = existing.stopCurrentOnFailure || stopCurrentOnFailure
                    existing.allowHotReload = existing.allowHotReload && allowHotReload
                    existing.closeConnectionsOnHotReload =
                        existing.closeConnectionsOnHotReload || closeConnectionsOnHotReload
                    if !silent {
                        existing.silent = false
                        existing.showErrorToast = existing.showErrorToast || showErrorToast
                    }
                    existing.completionWaiters[waiterID] = continuation
                    self.pendingSync = existing
                } else {
                    var fresh = PendingSync(
                        skipIfUnchanged: skipIfUnchanged,
                        stopCurrentOnFailure: stopCurrentOnFailure,
                        allowHotReload: allowHotReload,
                        closeConnectionsOnHotReload: closeConnectionsOnHotReload,
                        silent: silent,
                        showErrorToast: showErrorToast)
                    fresh.completionWaiters[waiterID] = continuation
                    self.pendingSync = fresh
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let cont = self?.pendingSync?.completionWaiters.removeValue(forKey: waiterID) {
                    cont.resume(returning: Self.abortedSyncError)
                }
            }
        }
    }

    func popPendingSync() -> PendingSync? {
        guard !stopRequested, !isShuttingDown, let pending = pendingSync else {
            failAndDrainPendingSync(with: Self.abortedSyncError)
            return nil
        }
        pendingSync = nil
        return pending
    }

    func release() {
        isLocked = false
        activeRunnerTask = nil
        completeActiveBatch(with: Self.abortedSyncError)
        failAndDrainPendingSync(with: Self.abortedSyncError)
        resumeIdleWaiters()
    }

    private func cancelWaiter(_ id: UUID) {
        idleWaiters.removeValue(forKey: id)?.resume()
    }

    func waitUntilIdle(timeout: Duration = .seconds(4)) async {
        guard isLocked else { return }
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.cancelWaiter(waiterID)
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if self.isLocked && !Task.isCancelled && !self.isShuttingDown {
                    self.idleWaiters[waiterID] = continuation
                } else {
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(waiterID) }
        }
    }

    func enterBusy() -> Bool {
        busyDepth += 1
        return true
    }

    func leaveBusy() -> Bool {
        busyDepth = max(0, busyDepth - 1)
        return busyDepth > 0
    }
}
