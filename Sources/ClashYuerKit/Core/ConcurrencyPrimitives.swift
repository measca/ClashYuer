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

/// Serializes core lifecycle transitions, coalesces concurrent sync/restart requests with real error propagation,
/// and guarantees `stopRequested` can never leak stuck at `true` on timeout or cancellation.
@MainActor
final class CoreOperationCoordinator {
    static let abortedSyncError = AppError.cancelled.localizedDescription

    struct SyncOptions {
        var skipIfUnchanged: Bool
        var allowHotReload = false
        var closeConnectionsOnHotReload = false
        var silent = false
        var showErrorToast = true
        var allowColdStart = true
        var reportMissingPrerequisites = true
        var allowInteractiveHelper = true
        var preparedHelper = false

        mutating func merge(_ other: Self) {
            skipIfUnchanged = skipIfUnchanged && other.skipIfUnchanged
            allowHotReload = allowHotReload && other.allowHotReload
            closeConnectionsOnHotReload = closeConnectionsOnHotReload || other.closeConnectionsOnHotReload
            allowColdStart = allowColdStart || other.allowColdStart
            reportMissingPrerequisites = reportMissingPrerequisites || other.reportMissingPrerequisites
            allowInteractiveHelper = allowInteractiveHelper || other.allowInteractiveHelper
            preparedHelper = preparedHelper || other.preparedHelper
            if !other.silent {
                silent = false
                showErrorToast = showErrorToast || other.showErrorToast
            }
        }
    }

    struct PendingSync {
        var options: SyncOptions
        var completionWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    }

    private(set) var isLocked = false
    private var activeStopRequestCount = 0
    private(set) var stopGeneration: UInt64 = 0
    var stopRequested: Bool { activeStopRequestCount > 0 }
    var isTunToggleInFlight = false
    var isSystemProxyInFlight = false
    let settingsGate = AsyncSerialGate()
    private var settingsWindowSave: Task<Void, Never>?
    private(set) var discardSettingsWindowSaveRequested = false
    var settingsForBackgroundSaves: AppSettings?
    enum BackgroundSaveState { case idle, deferred, requested }
    var backgroundSaveState: BackgroundSaveState = .idle
    private(set) var isShuttingDown = false
    var lastStateSequence: UInt64 = 0
    var lastPresentedFailureSequence: UInt64?
    var modePatchGeneration: UInt64 = 0
    var pendingValidatedCompile: ValidatedCompileCache?
    var lastSyncedSettings: AppSettings = .init()
    private var busyDepth = 0
    private var activeBatchWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    var activeRunnerTask: Task<Void, Never>?
    var activationTask: Task<Void, Never>?
    private(set) var pendingActivation: SyncOptions?
    private var pendingSync: PendingSync?
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var hasIdleWaitersForTesting: Bool { !idleWaiters.isEmpty }

    func deferBackgroundSaves() {
        backgroundSaveState = .deferred
    }

    func checkSettingsCommit(fromSettingsWindow: Bool) throws {
        guard !isShuttingDown, !Task.isCancelled,
            !fromSettingsWindow || !discardSettingsWindowSaveRequested
        else { throw AppError.cancelled }
    }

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
        cancelActivation()
        activeRunnerTask?.cancel()
        failAndDrainPendingSync(with: Self.abortedSyncError)
    }

    func popStopRequest() {
        activeStopRequestCount = max(0, activeStopRequestCount - 1)
    }

    func abortForShutdown() {
        isShuttingDown = true
        activeStopRequestCount += 1
        pendingValidatedCompile = nil
        cancelActivation()
        activeRunnerTask?.cancel()
        completeActiveBatch(with: Self.abortedSyncError)
        failAndDrainPendingSync(with: Self.abortedSyncError)
        resumeIdleWaiters()
    }

    func deferActivation(_ options: SyncOptions) {
        if pendingActivation == nil {
            pendingActivation = options
        } else {
            pendingActivation?.merge(options)
        }
    }

    func takeActivation() -> SyncOptions? {
        defer { pendingActivation = nil }
        return pendingActivation
    }

    func isCurrentActivation(_ generation: UInt64) -> Bool {
        !isShuttingDown && !stopRequested && stopGeneration == generation
    }

    func resumeActivation(_ waitForHelper: @escaping @MainActor (SyncOptions, UInt64) async -> Bool) {
        let generation = stopGeneration
        guard isCurrentActivation(generation), pendingActivation != nil, activationTask == nil else { return }
        activationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if stopGeneration == generation { activationTask = nil } }
            while isCurrentActivation(generation), !Task.isCancelled, let options = takeActivation() {
                if await waitForHelper(options, generation) { return }
            }
        }
    }

    func requestActivation(_ options: SyncOptions, generation: UInt64) -> Bool {
        guard isCurrentActivation(generation) else { return false }
        if !options.allowInteractiveHelper, activationTask == nil,
            pendingActivation?.allowInteractiveHelper == true
        {
            pendingValidatedCompile = nil
            return false
        }
        deferActivation(options)
        return true
    }

    // Called at the committed input snapshot, so requests submitted afterwards stay queued.
    func mergePendingActivation(into options: inout SyncOptions, settings: AppSettings) {
        guard let pendingActivation else { return }
        // A background refresh cannot consume an interactive request still waiting for approval.
        if !options.allowInteractiveHelper, !options.preparedHelper, pendingActivation.allowInteractiveHelper,
            settings.tunEnabled || settings.systemProxy.enabled
        {
            return
        }
        options.merge(pendingActivation)
        self.pendingActivation = nil
    }

    private func cancelActivation() {
        activationTask?.cancel()
        activationTask = nil
        pendingActivation = nil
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
        allowHotReload: Bool = false,
        closeConnectionsOnHotReload: Bool = false,
        silent: Bool,
        showErrorToast: Bool
    ) async -> String? {
        await enqueueAndAwaitSync(
            SyncOptions(
                skipIfUnchanged: skipIfUnchanged, allowHotReload: allowHotReload,
                closeConnectionsOnHotReload: closeConnectionsOnHotReload, silent: silent,
                showErrorToast: showErrorToast))
    }

    func enqueueAndAwaitSync(_ options: SyncOptions) async -> String? {
        guard !isShuttingDown, !stopRequested, !Task.isCancelled else { return Self.abortedSyncError }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard self.isLocked, !self.isShuttingDown, !self.stopRequested, !Task.isCancelled else {
                    continuation.resume(returning: Self.abortedSyncError)
                    return
                }
                if var existing = self.pendingSync {
                    existing.options.merge(options)
                    existing.completionWaiters[waiterID] = continuation
                    self.pendingSync = existing
                } else {
                    self.pendingSync = PendingSync(
                        options: options, completionWaiters: [waiterID: continuation])
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let cont = pendingSync?.completionWaiters.removeValue(forKey: waiterID) {
                    if pendingSync?.completionWaiters.isEmpty == true { pendingSync = nil }
                    cont.resume(returning: Self.abortedSyncError)
                } else {
                    cancelActiveBatchWaiter(waiterID)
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

    func withIdleCoreAndSettings(
        stopGeneration: UInt64, _ operation: () async -> Void
    ) async {
        while isCurrentActivation(stopGeneration), !Task.isCancelled {
            await waitUntilIdle()
            let finished = await settingsGate.withLockUncancellable {
                guard isCurrentActivation(stopGeneration), !Task.isCancelled else { return true }
                // A startup may already hold the lifecycle lock and be waiting for settingsGate.
                guard tryAcquire() else { return false }
                defer { release() }
                await operation()
                return true
            }
            if finished { return }
        }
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
