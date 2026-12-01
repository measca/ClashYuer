import ClashYuerHelperProtocol
import Foundation

/// Serializes core lifecycle transitions, coalesces concurrent sync/restart requests with real error propagation (`[1.3]`),
/// and guarantees `stopRequested` can never leak stuck at `true` on timeout or cancellation (`[2.1]`).
@MainActor
internal final class CoreOperationCoordinator {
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
    var stopRequested: Bool { activeStopRequestCount > 0 }
    var isTunToggleInFlight = false
    private var isShuttingDown = false
    private var busyDepth = 0
    private var activeBatchWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    var activeRunnerTask: Task<Void, Never>?
    private var pendingSync: PendingSync?
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func tryAcquire() -> Bool {
        guard !isLocked, !isShuttingDown else { return false }
        isLocked = true
        return true
    }

    func pushStopRequest() {
        activeStopRequestCount += 1
        activeRunnerTask?.cancel()
        failAndDrainPendingSync(with: Self.abortedSyncError)
    }

    func popStopRequest() {
        activeStopRequestCount = max(0, activeStopRequestCount - 1)
    }

    func abortForShutdown() {
        isShuttingDown = true
        activeStopRequestCount += 1
        activeRunnerTask?.cancel()
        failAndDrainActiveBatch(with: Self.abortedSyncError)
        failAndDrainPendingSync(with: Self.abortedSyncError)
        let waiters = Array(idleWaiters.values)
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func registerInitialBatchWaiter(id: UUID, continuation: CheckedContinuation<String?, Never>) {
        activeBatchWaiters[id] = continuation
    }

    func replaceActiveBatchWaiters(_ waiters: [UUID: CheckedContinuation<String?, Never>]) {
        activeBatchWaiters = waiters
    }

    func completeActiveBatch(with result: String?) {
        let waiters = Array(activeBatchWaiters.values)
        activeBatchWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    func cancelActiveBatchWaiter(_ id: UUID) {
        guard let cont = activeBatchWaiters.removeValue(forKey: id) else { return }
        cont.resume(returning: Self.abortedSyncError)
        if activeBatchWaiters.isEmpty && pendingSync == nil {
            activeRunnerTask?.cancel()
        }
    }

    private func failAndDrainActiveBatch(with result: String?) {
        guard !activeBatchWaiters.isEmpty else { return }
        let waiters = Array(activeBatchWaiters.values)
        activeBatchWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    private func failAndDrainPendingSync(with result: String?) {
        guard let pending = pendingSync else { return }
        pendingSync = nil
        for waiter in pending.completionWaiters.values {
            waiter.resume(returning: result)
        }
    }

    /// Enqueues a coalesced sync/start request while `isLocked == true` and suspends until the active
    /// runner executes it and delivers its real `String?` error (`[1.3]`).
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
                self?.cancelPendingSyncWaiter(waiterID)
            }
        }
    }

    private func cancelPendingSyncWaiter(_ id: UUID) {
        guard let cont = pendingSync?.completionWaiters.removeValue(forKey: id) else { return }
        cont.resume(returning: Self.abortedSyncError)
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
        failAndDrainActiveBatch(with: Self.abortedSyncError)
        failAndDrainPendingSync(with: Self.abortedSyncError)
        let waiters = Array(idleWaiters.values)
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let cont = idleWaiters.removeValue(forKey: id) {
            cont.resume()
        }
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
            Task { @MainActor [weak self] in
                self?.cancelWaiter(waiterID)
            }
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

extension AppState {
    // MARK: - Core Control

    @discardableResult
    public func startCore(showErrorToast: Bool = true) async -> String? {
        await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: showErrorToast)
    }

    public func stopCore() async {
        coreOps.pushStopRequest()
        defer { coreOps.popStopRequest() }
        // Immediately signal `CoreManager` so any slow `waitForReady` or `-t` validation aborts in milliseconds (`[1.3]`).
        await coreManager.requestPreemptiveStop()

        if !coreOps.tryAcquire() {
            let deadline = ContinuousClock.now + .seconds(15)
            while !coreOps.tryAcquire() {
                guard !isShuttingDown, !Task.isCancelled, ContinuousClock.now < deadline else {
                    return
                }
                await coreOps.waitUntilIdle(timeout: .seconds(1))
            }
        }
        pendingValidatedCompile = nil
        lastObservedTunIPv6Available = nil
        defer { coreOps.release() }

        _ = await runCoreBusy {
            self.cancelActiveLatencyTasks()
            self.telemetry.stopAllStreams()
            await self.coreManager.stop()
            self.handleCoreStateChange(.stopped)
            await self.networkManager.cleanupAll()
            self.proxyGroups = []
            self.telemetry.resetLiveMetrics()
            self.appendLog(.info, "Core stopped.")
        }
    }

    @discardableResult
    public func restartCore(showErrorToast: Bool = true) async -> String? {
        await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: showErrorToast)
    }

    /// Re-compiles current settings/subscription/overrides; skips restart if SHA-256 is unchanged.
    @discardableResult
    public func syncRunningCoreIfNeeded(silent: Bool = false, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown else { return nil }
        let allowHotReload = generalSettings.hotReloadOnSubscriptionSwitch
        let err: String?
        if coreOps.isLocked {
            pendingValidatedCompile = nil
            err = await coreOps.enqueueAndAwaitSync(
                skipIfUnchanged: true,
                stopCurrentOnFailure: false,
                allowHotReload: allowHotReload,
                closeConnectionsOnHotReload: false,
                silent: silent,
                showErrorToast: showErrorToast)
        } else {
            guard coreState.isRunning else {
                pendingValidatedCompile = nil
                return nil
            }
            err = await performCoreStartOrSync(
                skipIfUnchanged: true,
                allowHotReload: allowHotReload,
                closeConnectionsOnHotReload: false,
                silent: silent,
                showErrorToast: showErrorToast)
        }
        if err == CoreOperationCoordinator.abortedSyncError {
            if isShuttingDown {
                return nil
            }
            if Task.isCancelled {
                return err
            }
            let deadline = ContinuousClock.now + .seconds(4)
            while (coreOps.stopRequested || coreOps.isLocked) && !isShuttingDown && !Task.isCancelled
                && ContinuousClock.now < deadline
            {
                if coreOps.isLocked {
                    await coreOps.waitUntilIdle(timeout: .milliseconds(250))
                } else {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
            if !coreState.isRunning || coreOps.stopRequested || isShuttingDown {
                return nil
            }
        }
        return err
    }

    @discardableResult
    internal func performCoreStartOrSync(
        skipIfUnchanged: Bool,
        stopCurrentOnFailure: Bool = false,
        allowHotReload: Bool = false,
        closeConnectionsOnHotReload: Bool = false,
        silent: Bool = false,
        showErrorToast: Bool = true
    ) async -> String? {
        guard !isShuttingDown, !Task.isCancelled else { return CoreOperationCoordinator.abortedSyncError }
        if !coreOps.tryAcquire() {
            pendingValidatedCompile = nil
            return await coreOps.enqueueAndAwaitSync(
                skipIfUnchanged: skipIfUnchanged,
                stopCurrentOnFailure: stopCurrentOnFailure,
                allowHotReload: allowHotReload,
                closeConnectionsOnHotReload: closeConnectionsOnHotReload,
                silent: silent,
                showErrorToast: showErrorToast)
        }

        let callerID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || self.isShuttingDown || self.coreOps.stopRequested {
                    self.coreOps.release()
                    continuation.resume(returning: CoreOperationCoordinator.abortedSyncError)
                    return
                }
                self.coreOps.registerInitialBatchWaiter(id: callerID, continuation: continuation)
                self.coreOps.activeRunnerTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.runCoreSyncLoop(
                        initialSkipIfUnchanged: skipIfUnchanged,
                        initialStopOnFailure: stopCurrentOnFailure,
                        initialAllowHotReload: allowHotReload,
                        initialCloseConnectionsOnHotReload: closeConnectionsOnHotReload,
                        initialSilent: silent,
                        initialShowErrorToast: showErrorToast)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.coreOps.cancelActiveBatchWaiter(callerID)
            }
        }
    }

    private func runCoreSyncLoop(
        initialSkipIfUnchanged: Bool,
        initialStopOnFailure: Bool,
        initialAllowHotReload: Bool,
        initialCloseConnectionsOnHotReload: Bool,
        initialSilent: Bool,
        initialShowErrorToast: Bool
    ) async {
        defer { coreOps.release() }

        var currentSkip = initialSkipIfUnchanged
        var currentStopOnFail = initialStopOnFailure
        var currentAllowHotReload = initialAllowHotReload
        var currentCloseOnHotReload = initialCloseConnectionsOnHotReload
        var currentSilent = initialSilent
        var currentShowToast = initialShowErrorToast
        var isFirstIteration = true

        while true {
            if coreOps.stopRequested || isShuttingDown || Task.isCancelled {
                pendingValidatedCompile = nil
                coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
                return
            }
            if currentSkip && !isFirstIteration && !coreState.isRunning {
                pendingValidatedCompile = nil
                coreOps.completeActiveBatch(with: nil)
                return
            }
            guard let installation = selectedInstallation else {
                pendingValidatedCompile = nil
                var errMsg: String?
                if !currentSilent {
                    let msg = t(
                        "core.installFirst", fallback: "Please install or import a core binary first.")
                    lastError = msg
                    if currentShowToast {
                        showToast(msg, style: .warning, duration: .seconds(3))
                    }
                    errMsg = msg
                }
                coreOps.completeActiveBatch(with: errMsg)
                return
            }
            guard let subscription = selectedSubscription else {
                pendingValidatedCompile = nil
                var errMsg: String?
                if !currentSilent {
                    let msg = t(
                        "sources.selectFirst", fallback: "Please add and select a subscription first.")
                    lastError = msg
                    if currentShowToast {
                        showToast(msg, style: .warning, duration: .seconds(3))
                    }
                    errMsg = msg
                }
                coreOps.completeActiveBatch(with: errMsg)
                return
            }

            let cached = self.pendingValidatedCompile
            self.pendingValidatedCompile = nil

            var preloadedInputs:
                (
                    subYAML: String,
                    overrideYAMLs: [String],
                    probedIPv6: Bool?,
                    loadedSettings: AppSettings,
                    prevalidated: CompiledCoreConfig?
                )?

            // Fast-path `skipIfUnchanged` BEFORE flipping `isCoreLifecycleBusy = true` so no-op
            // subscription refreshes and non-core settings saves never dim or flicker popover controls.
            if currentSkip, coreState.isRunning {
                let storageRef = self.storage
                let subID = subscription.id
                let orderedOverrideIDs = self.orderedEnabledOverrideIDs(for: subscription)
                let inlineYAML = subscription.inlineOverrideYAML
                let needIPv6Probe = self.tunEnabledPreference && self.proxySettings.ipv6
                let fallbackIPv6 = self.tunEnabledPreference ? self.lastObservedTunIPv6Available : nil
                let activeSettings = self.settings
                let engineDriver = self.driver
                let engineMatches = installation.engineID == engineDriver.id

                let preloadedTaskResult =
                    (try? activeSettings.validate()) != nil
                    ? (try? await Task.detached(
                        priority: .userInitiated
                    ) {
                        () throws -> (
                            subYAML: String,
                            overrideYAMLs: [String],
                            probedIPv6: Bool?,
                            prevalidated: CompiledCoreConfig?,
                            candidateForReuse: CompiledCoreConfig?
                        ) in
                        let body = try storageRef.readSubscriptionBody(id: subID)
                        var yamls = orderedOverrideIDs.map { storageRef.readOverrideBody(id: $0) }
                        if !inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            yamls.append(inlineYAML)
                        }
                        let ipv6 = needIPv6Probe ? MihomoTunIPv6.available() : nil
                        let effectiveIPv6 = ipv6 ?? fallbackIPv6
                        if let cached,
                            cached.installationID == installation.id,
                            cached.subscriptionID == subID,
                            cached.overrideYAMLs == yamls,
                            cached.settings == activeSettings,
                            cached.ipv6Available == nil || cached.ipv6Available == effectiveIPv6,
                            cached.subscriptionYAMLSHA256 == Self.sha256Hex(body)
                        {
                            return (body, yamls, ipv6, cached.compiled, cached.compiled)
                        }
                        let compiledForReuse: CompiledCoreConfig? =
                            engineMatches
                            ? (try? engineDriver.compile(
                                CoreCompileInput(
                                    subscriptionYAML: body,
                                    overrideYAMLs: yamls,
                                    settings: activeSettings,
                                    ipv6Available: effectiveIPv6)))
                            : nil
                        return (body, yamls, ipv6, nil, compiledForReuse)
                    }.value)
                    : nil

                if let loaded = preloadedTaskResult {
                    if self.coreOps.stopRequested || self.isShuttingDown || Task.isCancelled {
                        coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
                        return
                    }
                    if let candidate = loaded.candidateForReuse,
                        self.settings == activeSettings,
                        let reusedInfo = try? await self.coreManager.reuseRunningIfUnchanged(
                            compiled: candidate,
                            installation: installation,
                            subscription: subscription)
                    {
                        if self.coreOps.stopRequested || self.isShuttingDown || Task.isCancelled {
                            coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
                            return
                        }
                        if !currentSilent {
                            self.lastError = nil
                        }
                        let settingsChanged = self.lastSyncedCoreSettings != activeSettings
                        self.lastSyncedCoreSettings = activeSettings
                        if reusedInfo.tunEnabled {
                            if let ipv6 = loaded.probedIPv6 {
                                self.lastObservedTunIPv6Available = ipv6
                            }
                        } else {
                            self.lastObservedTunIPv6Available = nil
                        }
                        if self.coreState != .running(reusedInfo) {
                            self.handleCoreStateChange(.running(reusedInfo))
                        }
                        if settingsChanged {
                            if reusedInfo.tunEnabled {
                                await self.networkManager.reapplyActiveTunRoutesIfNeeded()
                            }
                            await self.syncNetworkBindings(for: reusedInfo)
                        }
                        coreOps.completeActiveBatch(with: nil)
                        isFirstIteration = false
                        guard !coreOps.stopRequested, !isShuttingDown,
                            let nextPending = coreOps.popPendingSync()
                        else {
                            pendingValidatedCompile = nil
                            return
                        }
                        currentSkip = nextPending.skipIfUnchanged
                        currentStopOnFail = nextPending.stopCurrentOnFailure
                        currentAllowHotReload = nextPending.allowHotReload
                        currentCloseOnHotReload = nextPending.closeConnectionsOnHotReload
                        currentSilent = nextPending.silent
                        currentShowToast = nextPending.showErrorToast
                        coreOps.replaceActiveBatchWaiters(nextPending.completionWaiters)
                        continue
                    }
                    preloadedInputs = (
                        subYAML: loaded.subYAML,
                        overrideYAMLs: loaded.overrideYAMLs,
                        probedIPv6: loaded.probedIPv6,
                        loadedSettings: activeSettings,
                        prevalidated: loaded.prevalidated
                    )
                }
            }

            var stepAborted = false
            let stepErr = await runCoreBusy(
                clearError: !currentSilent,
                showErrorToast: !currentSilent && currentShowToast
            ) {
                do {
                    if self.tunEnabledPreference {
                        let helperReady = await self.ensureHelperReady(
                            featureZh: "TUN", featureEn: "TUN", interactive: false)
                        if !helperReady {
                            self.tunEnabledPreference = false
                            self.saveData()
                        }
                    }
                    guard !self.isShuttingDown, !self.coreOps.stopRequested, !Task.isCancelled else {
                        throw AppError.cancelled
                    }

                    let subYAML: String
                    let overrideYAMLs: [String]
                    let probedIPv6: Bool?
                    if let preloadedInputs {
                        subYAML = preloadedInputs.subYAML
                        overrideYAMLs = preloadedInputs.overrideYAMLs
                        probedIPv6 = preloadedInputs.probedIPv6
                    } else {
                        let storageRef = self.storage
                        let subID = subscription.id
                        let orderedOverrideIDs = self.orderedEnabledOverrideIDs(for: subscription)
                        let inlineYAML = subscription.inlineOverrideYAML
                        let needIPv6Probe = self.tunEnabledPreference && self.proxySettings.ipv6
                        (subYAML, overrideYAMLs, probedIPv6) = try await Task.detached(
                            priority: .userInitiated
                        ) {
                            let body = try storageRef.readSubscriptionBody(id: subID)
                            var yamls = orderedOverrideIDs.map { storageRef.readOverrideBody(id: $0) }
                            if !inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                yamls.append(inlineYAML)
                            }
                            let ipv6 = needIPv6Probe ? MihomoTunIPv6.available() : nil
                            return (body, yamls, ipv6)
                        }.value
                    }

                    guard !self.isShuttingDown, !self.coreOps.stopRequested, !Task.isCancelled else {
                        throw AppError.cancelled
                    }

                    let net = self.networkManager
                    let activeSettings = self.settings
                    let effectiveIPv6 =
                        probedIPv6 ?? (self.tunEnabledPreference ? self.lastObservedTunIPv6Available : nil)
                    let prevalidated: CompiledCoreConfig?
                    if let preloadedInputs,
                        let cachedPrevalidated = preloadedInputs.prevalidated,
                        preloadedInputs.loadedSettings == activeSettings
                    {
                        prevalidated = cachedPrevalidated
                    } else if let cached,
                        cached.installationID == installation.id,
                        cached.subscriptionID == subscription.id,
                        cached.overrideYAMLs == overrideYAMLs,
                        cached.settings == activeSettings,
                        cached.ipv6Available == nil || cached.ipv6Available == effectiveIPv6,
                        cached.subscriptionYAMLSHA256 == Self.sha256Hex(subYAML)
                    {
                        prevalidated = cached.compiled
                    } else {
                        prevalidated = nil
                    }

                    let binaryPath = installation.binaryPath
                    let outcome = try await self.coreManager.start(
                        installation: installation,
                        subscription: subscription,
                        subscriptionYAML: subYAML,
                        overrideYAMLs: overrideYAMLs,
                        settings: activeSettings,
                        ipv6Available: probedIPv6,
                        prevalidatedCompiled: prevalidated,
                        skipIfUnchanged: currentSkip,
                        preferHotReload: currentAllowHotReload,
                        releaseOldTun: {
                            await net.unregisterTunCoreProcess()
                            await net.closeTun()
                        },
                        prepareNewTun: { plan in try await net.openTun(plan: plan) },
                        onProcessSpawned: { pid in
                            await net.registerTunCoreProcess(pid: pid, binaryPath: binaryPath)
                        },
                        activateNewTun: { sessionID in try await net.activateTun(sessionID: sessionID) },
                        cleanupFailedTunSession: { sessionID in
                            await net.unregisterTunCoreProcess()
                            await net.closeTunSession(sessionID)
                        })

                    let info = outcome.info
                    if !info.tunEnabled {
                        await net.unregisterTunCoreProcess()
                    }
                    self.lastSyncedCoreSettings = self.settings
                    if info.tunEnabled {
                        if let probedIPv6 {
                            self.lastObservedTunIPv6Available = probedIPv6
                        } else {
                            self.lastObservedTunIPv6Available = await Task.detached(priority: .utility) {
                                MihomoTunIPv6.available()
                            }.value
                        }
                    } else {
                        self.lastObservedTunIPv6Available = nil
                    }
                    self.handleCoreStateChange(.running(info))

                    if outcome.reusedRunning {
                        if info.tunEnabled {
                            await net.reapplyActiveTunRoutesIfNeeded()
                        }
                        await self.syncNetworkBindings(for: info)
                        return
                    }

                    await self.syncNetworkBindings(for: info)
                    if outcome.hotReloaded {
                        self.appendLog(
                            .info,
                            "Core configuration hot-reloaded (\(info.engineID) \(info.version), PID \(info.pid))."
                        )
                    } else {
                        self.appendLog(
                            .info, "Core started (\(info.engineID) \(info.version), PID \(info.pid)).")
                    }
                    await self.loadAndReplayProxyGroups(for: subscription.id)
                    if outcome.hotReloaded && currentCloseOnHotReload {
                        if let session = await self.coreManager.session() {
                            try? await session.closeAllConnections()
                        }
                    }

                    // Guard against core crashing right during post-start group refresh (`[2.2]`).
                    if !(await self.coreManager.currentState().isRunning) {
                        await self.teardownResidualNetworkOnCoreExit()
                    }
                } catch {
                    let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let managerState = await self.coreManager.currentState()
                    if currentStopOnFail || !managerState.isRunning {
                        self.cancelActiveLatencyTasks()
                        self.telemetry.stopAllStreams()
                        self.lastObservedTunIPv6Available = nil
                        await self.coreManager.stopAndMarkFailed(msg)
                        await self.networkManager.cleanupAll()
                        self.proxyGroups = []
                        self.telemetry.resetLiveMetrics()
                        if !(error is CancellationError), (error as? AppError) != .cancelled {
                            self.handleCoreStateChange(.failed(msg))
                        } else {
                            self.handleCoreStateChange(.stopped)
                        }
                    }
                    if error is CancellationError || (error as? AppError) == .cancelled {
                        stepAborted = true
                        return
                    }
                    throw error
                }
            }

            let effectiveErr = stepAborted ? CoreOperationCoordinator.abortedSyncError : stepErr
            coreOps.completeActiveBatch(with: effectiveErr)
            isFirstIteration = false

            guard !coreOps.stopRequested, !isShuttingDown, let nextPending = coreOps.popPendingSync() else {
                pendingValidatedCompile = nil
                return
            }
            currentSkip = nextPending.skipIfUnchanged
            currentStopOnFail = nextPending.stopCurrentOnFailure
            currentAllowHotReload = nextPending.allowHotReload
            currentCloseOnHotReload = nextPending.closeConnectionsOnHotReload
            currentSilent = nextPending.silent
            currentShowToast = nextPending.showErrorToast
            coreOps.replaceActiveBatchWaiters(nextPending.completionWaiters)
        }
    }

    public func currentSession() async -> MihomoSession? {
        await coreManager.session()
    }

    // MARK: - Live Runtime Actions & Hot Patching

    public func setMode(_ mode: CoreMode) async {
        let previousPreference = modePreference
        let previousRunning = coreState.runningInfo
        let previousEffectiveMode = previousRunning?.observedConfig.mode ?? previousPreference
        modePatchGeneration &+= 1
        let patchGen = modePatchGeneration

        modePreference = mode
        if let info = previousRunning, info.observedConfig.mode != mode {
            coreState = .running(info.with(observedConfig: info.observedConfig.with(mode: mode)))
        }

        guard let runningAtStart = coreState.runningInfo else {
            lastSyncedCoreSettings.mode = mode
            saveData()
            return
        }
        guard let session = await coreManager.session() else {
            if modePatchGeneration == patchGen {
                modePreference = previousPreference
                if let prev = previousRunning, coreState.runningInfo?.pid == prev.pid {
                    coreState = .running(prev)
                }
            }
            return
        }
        do {
            try await session.setMode(mode)
            if previousEffectiveMode != mode && generalSettings.autoCloseConnections {
                try? await session.closeAllConnections()
            }
            guard modePatchGeneration == patchGen else { return }
            if let latestInfo = await coreManager.currentState().runningInfo,
                latestInfo.pid == runningAtStart.pid
            {
                let patchedObserved = latestInfo.observedConfig.with(mode: mode)
                await coreManager.updateActiveCompiledSHA(observedConfig: patchedObserved)
                if let synced = await coreManager.currentState().runningInfo,
                    synced.pid == runningAtStart.pid,
                    modePatchGeneration == patchGen
                {
                    coreState = .running(synced)
                }
            }
            lastSyncedCoreSettings.mode = mode
            saveData()
        } catch {
            if modePatchGeneration == patchGen {
                modePreference = previousPreference
                if let prev = previousRunning, coreState.runningInfo?.pid == prev.pid {
                    coreState = .running(prev)
                }
            }
            reportError(error)
        }
    }

    internal func syncHotPatchedRunningConfig(session: MihomoSession) async {
        guard let info = coreState.runningInfo else { return }
        let observed = (try? await session.config()) ?? info.observedConfig
        await coreManager.updateActiveCompiledSHA(observedConfig: observed)
        if let updated = await coreManager.currentState().runningInfo, updated.pid == info.pid {
            coreState = .running(updated)
        }
    }

    @discardableResult
    public func updateLogLevel(_ level: LogLevel, showErrorToast: Bool = true) async -> String? {
        proxySettings.logLevel = level
        saveData()
        if let session = await coreManager.session() {
            do {
                try await session.setLogLevel(level)
                await syncHotPatchedRunningConfig(session: session)
                lastSyncedCoreSettings.proxy.logLevel = level
                syncLogStream(forceRestart: true)
            } catch {
                return reportError(error, showToast: showErrorToast)
            }
        }
        return nil
    }

    public func triggerSelectProxy(group: String, proxy: String) {
        let optimisticSnapshot: (previous: String?, applied: Bool, knownUnchanged: Bool) = {
            guard let idx = proxyGroups.firstIndex(where: { $0.name == group }) else {
                return (nil, false, false)
            }
            let prev = proxyGroups[idx].selected
            guard prev != proxy else { return (prev, false, true) }
            proxyGroups[idx].selected = proxy
            return (prev, true, false)
        }()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSelectProxy(
                group: group,
                proxy: proxy,
                optimisticSnapshot: optimisticSnapshot)
        }
    }

    public func selectProxy(group: String, proxy: String) async {
        let currentSelected =
            proxyGroups.first(where: { $0.name == group })?.selected
            ?? selectedSubscription?.selectedNodes[group]
        await performSelectProxy(
            group: group,
            proxy: proxy,
            optimisticSnapshot: (
                previous: nil, applied: false, knownUnchanged: currentSelected == proxy
            ))
    }

    private func performSelectProxy(
        group: String,
        proxy: String,
        optimisticSnapshot: (previous: String?, applied: Bool, knownUnchanged: Bool)
    ) async {
        func rollbackOptimisticSelectionIfNeeded() {
            guard optimisticSnapshot.applied,
                let idx = proxyGroups.firstIndex(where: { $0.name == group }),
                proxyGroups[idx].selected == proxy
            else { return }
            proxyGroups[idx].selected = optimisticSnapshot.previous
        }

        guard let session = await coreManager.session() else {
            rollbackOptimisticSelectionIfNeeded()
            return
        }
        do {
            try await session.selectProxy(group: group, proxy: proxy)
            if !optimisticSnapshot.knownUnchanged && generalSettings.autoCloseConnections {
                let targetGroup = generalSettings.autoCloseGroupConnectionsOnly ? group : nil
                try? await session.closeConnections(inGroup: targetGroup)
            }
            if let subID = selectedSubscriptionID,
                let idx = subscriptions.firstIndex(where: { $0.id == subID }),
                subscriptions[idx].selectedNodes[group] != proxy
            {
                subscriptions[idx].selectedNodes[group] = proxy
                saveData()
            }
            await refreshProxyGroups()
        } catch {
            rollbackOptimisticSelectionIfNeeded()
            reportError(error)
        }
    }

    /// Fetches proxy groups from the running core, replays saved node selections before publishing to UI,
    /// and updates `proxyGroups` in a single atomic assignment so open popovers never flash default nodes.
    internal func loadAndReplayProxyGroups(for subscriptionID: UUID) async {
        guard let session = await coreManager.session() else {
            proxyGroups = []
            return
        }
        isRefreshingProxyGroups = true
        defer { isRefreshingProxyGroups = false }
        do {
            var fetchedGroups = try await session.proxyGroups()
            if let sub = subscriptions.first(where: { $0.id == subscriptionID }) {
                let pendingSelections: [(group: String, proxy: String)] = fetchedGroups.compactMap { group in
                    guard group.isSelectable,
                        let desired = sub.selectedNodes[group.name],
                        desired != group.selected,
                        group.nodes.contains(where: { $0.name == desired })
                    else { return nil }
                    return (group.name, desired)
                }
                if !pendingSelections.isEmpty {
                    let replayedAny = await withTaskGroup(of: Bool.self) { taskGroup in
                        for item in pendingSelections {
                            taskGroup.addTask {
                                (try? await session.selectProxy(group: item.group, proxy: item.proxy)) != nil
                            }
                        }
                        var anySucceeded = false
                        for await ok in taskGroup where ok {
                            anySucceeded = true
                        }
                        return anySucceeded
                    }
                    if replayedAny, let postReplay = try? await session.proxyGroups() {
                        fetchedGroups = postReplay
                    }
                }
            }
            let merged = mergeSessionLatencyState(into: fetchedGroups)
            syncLiveSelectedNodes(from: merged, subscriptionID: subscriptionID)
            if releaseIdlePopoverDataWhenHidden && !isPopoverVisible {
                if !proxyGroups.isEmpty {
                    proxyGroups.removeAll(keepingCapacity: false)
                }
            } else {
                proxyGroups = merged
            }
        } catch {
            appendLog(.warning, "Failed to load proxy groups: \(error.localizedDescription)")
        }
    }

    public func refreshProxyGroups(syncSelectionRecord: Bool = true) async {
        guard let session = await coreManager.session() else {
            proxyGroups = []
            return
        }
        isRefreshingProxyGroups = true
        defer { isRefreshingProxyGroups = false }
        do {
            let fetchedGroups = try await session.proxyGroups()
            let merged = mergeSessionLatencyState(into: fetchedGroups)
            proxyGroups = merged
            if syncSelectionRecord, let runningSubID = coreState.runningInfo?.subscriptionID {
                syncLiveSelectedNodes(from: merged, subscriptionID: runningSubID)
            }
        } catch {
            appendLog(.warning, "Failed to load proxy groups: \(error.localizedDescription)")
        }
    }

    private func mergeSessionLatencyState(into fetchedGroups: [ProxyGroup]) -> [ProxyGroup] {
        for group in fetchedGroups {
            for node in group.nodes where node.delayMs != nil {
                sessionTimedOutNodes.remove(node.name)
            }
        }
        guard !sessionTimedOutNodes.isEmpty else { return fetchedGroups }
        return fetchedGroups.map { group in
            var groupChanged = false
            let mergedNodes = group.nodes.map { node -> ProxyNode in
                guard !node.isBuiltInPolicy,
                    node.delayMs == nil,
                    !node.timedOut,
                    node.alive,
                    sessionTimedOutNodes.contains(node.name)
                else {
                    return node
                }
                groupChanged = true
                return ProxyNode(
                    name: node.name,
                    type: node.type,
                    alive: false,
                    delayMs: nil,
                    timedOut: true)
            }
            guard groupChanged else { return group }
            return ProxyGroup(
                name: group.name,
                type: group.type,
                selected: group.selected,
                hidden: group.hidden,
                icon: group.icon,
                testURL: group.testURL,
                timeoutMs: group.timeoutMs,
                nodes: mergedNodes)
        }
    }

    private func syncLiveSelectedNodes(from groups: [ProxyGroup], subscriptionID: UUID) {
        guard let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else { return }
        var updatedMap = subscriptions[idx].selectedNodes
        var changed = false
        if !groups.isEmpty {
            let validSelectableNames = Set(groups.lazy.filter(\.isSelectable).map(\.name))
            let beforeCount = updatedMap.count
            updatedMap = updatedMap.filter { validSelectableNames.contains($0.key) }
            if updatedMap.count != beforeCount {
                changed = true
            }
        }
        for group in groups where group.isSelectable {
            guard let liveSelected = group.selected, !liveSelected.isEmpty else { continue }
            if updatedMap[group.name] != liveSelected {
                updatedMap[group.name] = liveSelected
                changed = true
            }
        }
        if changed {
            subscriptions[idx].selectedNodes = updatedMap
            saveData()
        }
    }

    // MARK: - Latency Testing (`[5.5]`)

    private static let defaultLatencyConcurrency = GeneralSettings.defaultLatencyConcurrency

    internal var effectiveLatencyConcurrency: Int {
        let configured = generalSettings.latencyConcurrency
        if GeneralSettings.latencyConcurrencyRange.contains(configured) {
            return configured
        }
        return GeneralSettings.defaultLatencyConcurrency
    }

    internal func effectiveLatencyTestURL(groupURL: String? = nil) -> String {
        let configured = generalSettings.latencyTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedConfigured =
            GeneralSettings.isValidLatencyTestURL(configured)
            ? configured
            : GeneralSettings.defaultLatencyTestURL
        if normalizedConfigured != GeneralSettings.defaultLatencyTestURL {
            return normalizedConfigured
        }
        let trimmedGroup = groupURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if GeneralSettings.isValidLatencyTestURL(trimmedGroup) {
            return trimmedGroup
        }
        return normalizedConfigured
    }

    internal func effectiveLatencyTimeoutMs(groupTimeout: Int? = nil) -> Int {
        let configured =
            (500...30000).contains(generalSettings.latencyTimeoutMs)
            ? generalSettings.latencyTimeoutMs
            : GeneralSettings.defaultLatencyTimeoutMs
        if configured != GeneralSettings.defaultLatencyTimeoutMs {
            return configured
        }
        if let groupTimeout, groupTimeout > 0 {
            return groupTimeout
        }
        return configured
    }

    internal static func isExpectedLatencyTimeout(_ error: Error) -> Bool {
        if let urlErr = error as? URLError, urlErr.code == .timedOut {
            return true
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
            return true
        }
        if let code = (error as? AppError)?.httpStatusCode,
            code == 504 || code == 503 || code == 502 || code == 408
        {
            return true
        }
        let desc = error.localizedDescription
        return desc.contains("Timeout") || desc.contains("timed out")
    }

    private struct LeafLatencyTarget: Sendable {
        let name: String
        let url: String
        let timeoutMs: Int
    }

    private func collectUniqueLeafNodes(
        from groups: [ProxyGroup],
        groupsByName: [String: ProxyGroup]
    ) -> [LeafLatencyTarget] {
        var visitedGroups: Set<String> = []
        var seenNodes: Set<String> = []
        var results: [LeafLatencyTarget] = []

        func walk(_ group: ProxyGroup, inheritedURL: String?, inheritedTimeout: Int?) {
            guard visitedGroups.insert(group.name).inserted else { return }
            let url =
                (group.testURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? group.testURL
                : inheritedURL
            let timeout = (group.timeoutMs ?? 0) > 0 ? group.timeoutMs : inheritedTimeout

            for node in group.nodes {
                if let nested = groupsByName[node.name] {
                    walk(nested, inheritedURL: url, inheritedTimeout: timeout)
                } else if !node.isBuiltInPolicy,
                    seenNodes.insert(node.name).inserted
                {
                    results.append(
                        LeafLatencyTarget(
                            name: node.name,
                            url: effectiveLatencyTestURL(groupURL: url),
                            timeoutMs: effectiveLatencyTimeoutMs(groupTimeout: timeout)))
                }
            }
        }

        for group in groups {
            walk(group, inheritedURL: group.testURL, inheritedTimeout: group.timeoutMs)
        }
        return results
    }

    internal func patchNodeLatenciesBatch(_ updates: [String: Int?]) {
        guard !updates.isEmpty else { return }
        for (name, maybeDelay) in updates {
            let isAlive = maybeDelay.map { $0 >= 0 } ?? false
            if isAlive {
                sessionTimedOutNodes.remove(name)
            } else {
                sessionTimedOutNodes.insert(name)
            }
        }
        var changed = false
        var updatedGroups = proxyGroups
        for gIdx in updatedGroups.indices {
            var nodes = updatedGroups[gIdx].nodes
            var groupChanged = false
            for nIdx in nodes.indices {
                let name = nodes[nIdx].name
                guard let maybeDelay = updates[name] else { continue }
                let old = nodes[nIdx]
                let isAlive = maybeDelay.map { $0 >= 0 } ?? false
                let normalizedDelay = isAlive ? maybeDelay.map { max(1, $0) } : nil
                nodes[nIdx] = ProxyNode(
                    name: old.name,
                    type: old.type,
                    alive: isAlive,
                    delayMs: normalizedDelay,
                    timedOut: !isAlive)
                groupChanged = true
            }
            if groupChanged {
                let g = updatedGroups[gIdx]
                updatedGroups[gIdx] = ProxyGroup(
                    name: g.name,
                    type: g.type,
                    selected: g.selected,
                    hidden: g.hidden,
                    icon: g.icon,
                    testURL: g.testURL,
                    timeoutMs: g.timeoutMs,
                    nodes: nodes)
                changed = true
            }
        }
        if changed {
            proxyGroups = updatedGroups
        }
    }

    private func runConcurrentNodeLatencyTests(
        _ targets: [LeafLatencyTarget],
        session: MihomoSession,
        generation: UInt64,
        maxConcurrency: Int = AppState.defaultLatencyConcurrency,
        onFlushCompleted: (@MainActor ([String]) -> Void)? = nil
    ) async {
        guard !targets.isEmpty else { return }
        var nextIndex = 0
        var pendingUpdates: [String: Int?] = [:]
        var nextFlushAt = ContinuousClock.now + .milliseconds(120)

        await withTaskGroup(of: (String, Int?, Error?).self) { taskGroup in
            while nextIndex < min(maxConcurrency, targets.count) {
                let target = targets[nextIndex]
                nextIndex += 1
                taskGroup.addTask {
                    do {
                        let delay = try await session.testLatency(
                            proxy: target.name,
                            url: target.url,
                            timeoutMs: target.timeoutMs)
                        return (target.name, delay, nil)
                    } catch {
                        return (target.name, nil, error)
                    }
                }
            }

            for await (name, delay, error) in taskGroup {
                guard self.latencyGeneration == generation else {
                    taskGroup.cancelAll()
                    return
                }
                if let error {
                    if !(error is CancellationError) {
                        if !Self.isExpectedLatencyTimeout(error) {
                            appendLog(.warning, "Latency test error: \(error.localizedDescription)")
                        }
                        pendingUpdates[name] = .some(nil)
                    }
                } else {
                    pendingUpdates[name] = .some(delay)
                }

                let now = ContinuousClock.now
                if !pendingUpdates.isEmpty && now >= nextFlushAt && self.latencyGeneration == generation {
                    let completedNames = Array(pendingUpdates.keys)
                    patchNodeLatenciesBatch(pendingUpdates)
                    onFlushCompleted?(completedNames)
                    pendingUpdates.removeAll(keepingCapacity: true)
                    nextFlushAt = now + .milliseconds(120)
                }

                if !Task.isCancelled && self.latencyGeneration == generation && nextIndex < targets.count {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    taskGroup.addTask {
                        do {
                            let delay = try await session.testLatency(
                                proxy: target.name,
                                url: target.url,
                                timeoutMs: target.timeoutMs)
                            return (target.name, delay, nil)
                        } catch {
                            return (target.name, nil, error)
                        }
                    }
                }
            }
        }

        if !pendingUpdates.isEmpty && !Task.isCancelled && latencyGeneration == generation {
            let completedNames = Array(pendingUpdates.keys)
            patchNodeLatenciesBatch(pendingUpdates)
            onFlushCompleted?(completedNames)
        }
    }

    /// Batches `testingProxies` mutations into a single `@Observable` write (`[5.5]`).
    private func beginTestingProxies(_ names: [String]) {
        guard !names.isEmpty else { return }
        var updated = testingProxies
        for name in names {
            testingProxyCounts[name] = (testingProxyCounts[name] ?? 0) + 1
            updated.insert(name)
        }
        if updated != testingProxies {
            testingProxies = updated
        }
    }

    private func endTestingProxies(_ names: [String]) {
        guard !names.isEmpty else { return }
        var updated = testingProxies
        for name in names {
            let remaining = (testingProxyCounts[name] ?? 1) - 1
            if remaining <= 0 {
                testingProxyCounts.removeValue(forKey: name)
                updated.remove(name)
            } else {
                testingProxyCounts[name] = remaining
            }
        }
        if updated != testingProxies {
            testingProxies = updated
        }
    }

    internal func cancelActiveLatencyTasks() {
        latencyGeneration &+= 1
        for task in activeLatencyTasks.values {
            task.cancel()
        }
        activeLatencyTasks.removeAll()
        testingProxyCounts.removeAll()
        if !testingProxies.isEmpty { testingProxies = [] }
        if isTestingAllGroups { isTestingAllGroups = false }
    }

    private func runTrackedLatencyTask(_ operation: @escaping @MainActor () async -> Void) async {
        let token = UUID()
        let task = Task { @MainActor in
            await operation()
        }
        activeLatencyTasks[token] = task
        await task.value
        activeLatencyTasks.removeValue(forKey: token)
    }

    public func testLatency(proxy: String, testURL: String? = nil, timeoutMs: Int? = nil) async {
        guard !isTestingAllGroups, !testingProxies.contains(proxy) else { return }
        if let nestedGroup = proxyGroups.first(where: { $0.name == proxy }) {
            await testGroupLatency(group: nestedGroup)
            return
        }
        if ProxyNode.isBuiltInPolicy(name: proxy) { return }

        let gen = latencyGeneration
        beginTestingProxies([proxy])
        guard let session = await coreManager.session() else {
            if latencyGeneration == gen { endTestingProxies([proxy]) }
            return
        }
        guard latencyGeneration == gen, !Task.isCancelled else {
            if latencyGeneration == gen { endTestingProxies([proxy]) }
            return
        }

        await runTrackedLatencyTask { [weak self] in
            guard let self else { return }
            defer {
                if self.latencyGeneration == gen {
                    self.endTestingProxies([proxy])
                }
            }
            let url = self.effectiveLatencyTestURL(groupURL: testURL)
            let timeout = self.effectiveLatencyTimeoutMs(groupTimeout: timeoutMs)
            var measured: Int?
            do {
                measured = try await session.testLatency(proxy: proxy, url: url, timeoutMs: timeout)
            } catch {
                if !Task.isCancelled && !(error is CancellationError),
                    !Self.isExpectedLatencyTimeout(error)
                {
                    self.appendLog(
                        .warning, "Latency test failed for '\(proxy)': \(error.localizedDescription)")
                }
            }
            if !Task.isCancelled && self.latencyGeneration == gen {
                self.patchNodeLatenciesBatch([proxy: measured])
                // Only re-query /proxies if an auto-selecting group directly references this node (`[5.5]`).
                let referencedByAutoGroup = self.proxyGroups.contains { grp in
                    !grp.isSelectable && grp.nodes.contains(where: { $0.name == proxy })
                }
                if referencedByAutoGroup {
                    await self.refreshProxyGroups()
                }
            }
        }
    }

    public func testGroupLatency(group: ProxyGroup) async {
        guard !isTestingAllGroups, !testingProxies.contains(group.name) else { return }

        let groupsByName = Dictionary(
            proxyGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let leafTargets = collectUniqueLeafNodes(from: [group], groupsByName: groupsByName)
        guard !leafTargets.isEmpty else { return }

        var remainingNodes = Set(leafTargets.map(\.name))
        let initialTracked = [group.name] + Array(remainingNodes)

        let gen = latencyGeneration
        beginTestingProxies(initialTracked)
        guard let session = await coreManager.session() else {
            if latencyGeneration == gen { endTestingProxies(initialTracked) }
            return
        }
        guard latencyGeneration == gen, !Task.isCancelled else {
            if latencyGeneration == gen { endTestingProxies(initialTracked) }
            return
        }

        await runTrackedLatencyTask { [weak self] in
            guard let self else { return }
            defer {
                if self.latencyGeneration == gen {
                    self.endTestingProxies([group.name] + Array(remainingNodes))
                }
            }

            await self.runConcurrentNodeLatencyTests(
                leafTargets,
                session: session,
                generation: gen,
                maxConcurrency: self.effectiveLatencyConcurrency
            ) { completedNames in
                let finished = completedNames.filter { remainingNodes.remove($0) != nil }
                if !finished.isEmpty {
                    self.endTestingProxies(finished)
                }
            }

            if !Task.isCancelled && self.latencyGeneration == gen,
                !group.isSelectable || self.proxyGroups.contains(where: { !$0.isSelectable })
            {
                await self.refreshProxyGroups()
            }
        }
    }

    public func testAllGroupsLatency() async {
        guard !isTestingAllGroups, testingProxies.isEmpty else { return }
        guard activeMode != .direct else { return }
        let targets: [ProxyGroup] =
            switch activeMode {
            case .direct:
                []
            case .global:
                proxyGroups.filter { $0.name.caseInsensitiveCompare("GLOBAL") == .orderedSame }
            case .rule:
                proxyGroups.filter { !$0.hidden && $0.name.caseInsensitiveCompare("GLOBAL") != .orderedSame }
            }
        guard !targets.isEmpty else { return }

        let groupsByName = Dictionary(
            proxyGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let leafTargets = collectUniqueLeafNodes(from: targets, groupsByName: groupsByName)
        guard !leafTargets.isEmpty else { return }

        var remainingNodes = Set(leafTargets.map(\.name))
        let initialNodes = Array(remainingNodes)

        let gen = latencyGeneration
        isTestingAllGroups = true
        beginTestingProxies(initialNodes)
        guard let session = await coreManager.session() else {
            if latencyGeneration == gen {
                endTestingProxies(initialNodes)
                isTestingAllGroups = false
            }
            return
        }
        guard latencyGeneration == gen, !Task.isCancelled else {
            if latencyGeneration == gen {
                endTestingProxies(initialNodes)
                isTestingAllGroups = false
            }
            return
        }

        await runTrackedLatencyTask { [weak self] in
            guard let self else { return }
            defer {
                if self.latencyGeneration == gen {
                    if !remainingNodes.isEmpty {
                        self.endTestingProxies(Array(remainingNodes))
                    }
                    self.isTestingAllGroups = false
                }
            }

            await self.runConcurrentNodeLatencyTests(
                leafTargets,
                session: session,
                generation: gen,
                maxConcurrency: self.effectiveLatencyConcurrency
            ) { completedNames in
                let finished = completedNames.filter { remainingNodes.remove($0) != nil }
                if !finished.isEmpty {
                    self.endTestingProxies(finished)
                }
            }
            if !Task.isCancelled && self.latencyGeneration == gen,
                self.proxyGroups.contains(where: { !$0.isSelectable })
            {
                await self.refreshProxyGroups()
            }
        }
    }

    // MARK: - Maintenance & Cache Actions

    @discardableResult
    public func refreshGeo(showErrorToast: Bool = true) async -> String? {
        guard !isGeoUpdating else { return nil }
        guard let session = await coreManager.session() else {
            return reportError(
                AppError.coreProcessFailed(language == .english ? "Core is not running." : "内核未运行。"),
                showToast: showErrorToast)
        }
        isGeoUpdating = true
        defer { isGeoUpdating = false }
        lastError = nil
        do {
            try await session.refreshGeo()
            appendLog(.info, "GEO databases updated.")
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    @discardableResult
    public func clearDNSCache(showErrorToast: Bool = true, showSuccessToast: Bool = true) async -> String? {
        guard let session = await coreManager.session() else {
            return reportError(
                AppError.coreProcessFailed(language == .english ? "Core is not running." : "内核未运行。"),
                showToast: showErrorToast)
        }
        do {
            try await session.clearDNSCache()
            appendLog(.info, "DNS cache cleared.")
            if showSuccessToast {
                showToast(t("toast.dnsCleared", fallback: "DNS cache cleared"))
            }
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    @discardableResult
    public func clearFakeIPCache(showErrorToast: Bool = true, showSuccessToast: Bool = true) async -> String?
    {
        guard let session = await coreManager.session() else {
            return reportError(
                AppError.coreProcessFailed(language == .english ? "Core is not running." : "内核未运行。"),
                showToast: showErrorToast)
        }
        do {
            try await session.clearFakeIPCache()
            appendLog(.info, "FakeIP cache cleared.")
            if showSuccessToast {
                showToast(t("toast.fakeIPCleared", fallback: "FakeIP cache cleared"))
            }
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    // MARK: - Core Installation & Upgrade Management

    public var availableCoreUpdate: CoreReleaseInfo? {
        guard let release = latestRelease,
            let selected = selectedInstallation,
            release.engineID == selected.engineID,
            !release.assets.isEmpty
        else { return nil }
        return Self.isVersion(release.version, newerThan: selected.version) ? release : nil
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        CoreVersionComparator.isVersion(candidate, newerThan: current)
    }

    @discardableResult
    public func checkLatestCoreRelease(
        engineID: String = ProductInfo.defaultEngineID,
        showErrorToast: Bool = true
    ) async -> String? {
        guard !isCheckingCoreUpdate else { return nil }
        isCheckingCoreUpdate = true
        defer { isCheckingCoreUpdate = false }
        lastError = nil
        do {
            guard engineID == driver.id else {
                throw AppError.notFound("Unsupported core engine '\(engineID)'.")
            }
            latestRelease = try await driver.latestRelease(architecture: .current)
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    @discardableResult
    public func installCoreRelease(
        _ release: CoreReleaseInfo,
        asset: CoreReleaseAsset,
        showErrorToast: Bool = true
    ) async -> String? {
        guard !isDownloadingCore else { return nil }
        isDownloadingCore = true
        coreDownloadGeneration &+= 1
        let downloadGen = coreDownloadGeneration
        coreDownloadProgress = 0
        lastError = nil

        var installedRecord: CoreInstallation?
        var downloadError: String?
        do {
            guard release.engineID == driver.id else {
                throw AppError.notFound("Unsupported core engine '\(release.engineID)'.")
            }
            let id = UUID()
            let dest = storage.coreBinaryURL(engineID: release.engineID, id: id)
            let sha = try await driver.downloadAndExtract(asset: asset, to: dest) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.coreDownloadGeneration == downloadGen else { return }
                    self.coreDownloadProgress = fraction
                }
            }

            if let existing = installations.first(where: {
                $0.sha256 == sha && $0.engineID == release.engineID
            }) {
                try? FileManager.default.removeItem(at: dest)
                appendLog(.info, "\(release.engineID) \(existing.version) is already installed.")
                let toast =
                    language == .english
                    ? "Already installed: \(existing.version)"
                    : "已安装相同版本：\(existing.version)"
                showToast(toast, style: .info)
                installedRecord = existing
            } else {
                let version = (try? await driver.probeVersion(binaryURL: dest)) ?? release.version
                let record = CoreInstallation(
                    id: id, engineID: release.engineID, version: version,
                    binaryPath: dest.path, sha256: sha)
                installations.append(record)
                saveData()
                appendLog(.info, "Installed \(release.engineID) \(version).")
                installedRecord = record
            }
        } catch {
            downloadError = reportError(error, showToast: showErrorToast)
        }

        if coreDownloadGeneration == downloadGen {
            coreDownloadProgress = nil
        }
        isDownloadingCore = false

        if let downloadError {
            return downloadError
        }
        guard let record = installedRecord else { return nil }

        let previousInstallationID = selectedInstallationID
        var switchError: String?
        if coreState.isRunning {
            if coreState.runningInfo?.engineID == record.engineID {
                switchError = await selectInstallation(record.id, showErrorToast: showErrorToast)
            }
        } else {
            selectedInstallationID = record.id
            saveData()
            if selectedSubscription != nil {
                switchError = await startCore(showErrorToast: showErrorToast)
                if coreState.runningInfo?.installationID != record.id,
                    let previousInstallationID,
                    previousInstallationID != record.id
                {
                    selectedInstallationID = previousInstallationID
                    saveData()
                }
            }
        }
        let newVersionActive =
            selectedInstallationID == record.id
            && (selectedSubscription == nil || coreState.runningInfo?.installationID == record.id)
        if newVersionActive {
            let superseded = installations.filter { $0.engineID == record.engineID && $0.id != record.id }
            for old in superseded {
                try? FileManager.default.removeItem(atPath: old.binaryPath)
            }
            if !superseded.isEmpty {
                installations.removeAll { $0.engineID == record.engineID && $0.id != record.id }
                saveData()
            }
        }
        if latestRelease?.version == release.version {
            latestRelease = nil
        }
        return switchError
    }

    @discardableResult
    func selectInstallation(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        if coreOps.isLocked {
            await coreOps.waitUntilIdle(timeout: .seconds(8))
        }
        guard !isShuttingDown, !coreOps.stopRequested else {
            return CoreOperationCoordinator.abortedSyncError
        }
        guard id != selectedInstallationID else { return nil }
        guard installations.contains(where: { $0.id == id }) else { return nil }
        let previous = selectedInstallationID
        selectedInstallationID = id
        saveData()
        if coreState.isRunning || coreOps.isLocked {
            let err = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast)
            if err != nil
                || (!isShuttingDown && coreState.isRunning && coreState.runningInfo?.installationID != id)
            {
                selectedInstallationID = previous
                saveData()
            }
            return err
        }
        return nil
    }

    // MARK: - Sequenced Core Lifecycle & Crash Recovery (`[2.2]`, `[5.4]`)

    internal func handleSequencedCoreStateChange(sequence: UInt64, newState: CoreRunState) {
        guard sequence >= lastCoreStateSequence else { return }
        lastCoreStateSequence = sequence
        handleCoreStateChange(newState)
    }

    internal func handleCoreStateChange(_ newState: CoreRunState) {
        let previousInfo = coreState.runningInfo
        coreState = newState
        clearCachedProviderPaths()
        switch newState {
        case .running(let newInfo):
            startNetworkPathMonitorIfNeeded()
            let sameProcess =
                previousInfo?.pid == newInfo.pid
                && previousInfo?.endpoint == newInfo.endpoint
            let configBaseChanged =
                !sameProcess
                || previousInfo?.subscriptionID != newInfo.subscriptionID
                || previousInfo?.hotPatchBaseSHA256 != newInfo.hotPatchBaseSHA256
            if configBaseChanged {
                modePatchGeneration &+= 1
                sessionTimedOutNodes.removeAll()
            }
            updateTelemetryStreams(forceRestart: !sameProcess)
        case .starting:
            modePatchGeneration &+= 1
            sessionTimedOutNodes.removeAll()
            stopNetworkPathMonitor()
            telemetry.stopAllStreams()
        case .stopped, .stopping, .failed:
            modePatchGeneration &+= 1
            sessionTimedOutNodes.removeAll()
            stopNetworkPathMonitor()
            telemetry.stopAllStreams()
            telemetry.resetLiveMetrics()
        }
    }

    /// Receives sequenced unexpected-exit notifications atomically with state sequence (`[2.2]`)
    /// so `coreState` is guaranteed `.failed` before network cleanup runs, and waits for any tail-of-startup
    /// lock holder instead of dropping proxy/DNS/TUN teardown!
    internal func handleSequencedUnexpectedExit(sequence: UInt64, status: Int32, stderrTail: String) {
        guard !isShuttingDown else { return }
        let en = language == .english
        let statusDesc =
            status < 0
            ? (en ? "signal \(-status)" : "信号 \(-status)")
            : (en ? "exit code \(status)" : "退出码 \(status)")
        let msg: String
        if stderrTail.isEmpty {
            msg =
                en
                ? "Core process exited unexpectedly (\(statusDesc))."
                : "代理内核意外退出（\(statusDesc)）。"
        } else {
            msg =
                en
                ? "Core exited (\(statusDesc)): \(stderrTail)"
                : "代理内核异常退出（\(statusDesc)）：\(stderrTail)"
        }
        if sequence >= lastCoreStateSequence {
            lastCoreStateSequence = sequence
            handleCoreStateChange(.failed(msg))
        }
        lastError = msg
        appendLog(.error, msg)
        showToast(msg, style: .error, duration: .seconds(4))
        cancelActiveLatencyTasks()
        proxyGroups = []
        telemetry.resetLiveMetrics()

        let crashSequence = lastCoreStateSequence
        Task { @MainActor [weak self] in
            guard let self, !self.isShuttingDown else { return }
            await self.teardownResidualNetworkAfterUnexpectedExit(expectedSequence: crashSequence)
        }
    }

    private func teardownResidualNetworkAfterUnexpectedExit(expectedSequence: UInt64) async {
        while !coreOps.tryAcquire() {
            guard !isShuttingDown, lastCoreStateSequence == expectedSequence, !coreState.isRunning else {
                return
            }
            await coreOps.waitUntilIdle(timeout: .seconds(2))
        }
        defer { coreOps.release() }
        guard !isShuttingDown, lastCoreStateSequence == expectedSequence, !coreState.isRunning else {
            return
        }
        await teardownResidualNetworkOnCoreExit()
    }

    internal func teardownResidualNetworkOnCoreExit() async {
        await networkManager.cleanupAll()
    }

    @discardableResult
    internal func runCoreBusy(
        clearError: Bool = true,
        showErrorToast: Bool = true,
        _ work: () async throws -> Void
    ) async -> String? {
        isCoreLifecycleBusy = coreOps.enterBusy()
        if clearError { lastError = nil }
        defer {
            isCoreLifecycleBusy = coreOps.leaveBusy()
        }
        do {
            try await work()
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }
}
