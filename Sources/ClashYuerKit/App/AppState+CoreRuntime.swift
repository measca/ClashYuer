import ClashYuerHelperProtocol
import Foundation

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
        completeActiveBatch(with: Self.abortedSyncError)
        failAndDrainPendingSync(with: Self.abortedSyncError)
        resumeIdleWaiters()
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

extension AppState {
    // MARK: - Core Control

    @discardableResult
    func startCore(showErrorToast: Bool = true) async -> String? {
        await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: showErrorToast)
    }

    @discardableResult
    func restartCore(showErrorToast: Bool = true) async -> String? {
        await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: showErrorToast)
    }

    func stopCore() async {
        coreOps.pushStopRequest()
        defer { coreOps.popStopRequest() }
        await coreManager.requestPreemptiveStop()

        if !coreOps.tryAcquire() {
            let deadline = ContinuousClock.now + .seconds(15)
            while !coreOps.tryAcquire() {
                guard !isShuttingDown, !Task.isCancelled, ContinuousClock.now < deadline else { return }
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
            self.releasePopoverTransientData()
            self.telemetry.resetLiveMetrics()
            MemoryReclamation.shared.notify(.coreStopped)
            self.appendLog(.info, "Core stopped.")
        }
    }

    @discardableResult
    func syncRunningCoreIfNeeded(silent: Bool = false, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown else { return nil }
        let preSyncPID = coreState.runningInfo?.pid
        let allowHotReload = generalSettings.hotReloadOnSubscriptionSwitch
        let err: String?
        if coreOps.isLocked {
            pendingValidatedCompile = nil
            err = await coreOps.enqueueAndAwaitSync(
                skipIfUnchanged: true, stopCurrentOnFailure: false,
                allowHotReload: allowHotReload, closeConnectionsOnHotReload: false,
                silent: silent, showErrorToast: showErrorToast)
        } else {
            guard coreState.isRunning else {
                pendingValidatedCompile = nil
                return nil
            }
            err = await performCoreStartOrSync(
                skipIfUnchanged: true, allowHotReload: allowHotReload,
                closeConnectionsOnHotReload: false, silent: silent, showErrorToast: showErrorToast)
        }
        if err == CoreOperationCoordinator.abortedSyncError {
            if isShuttingDown { return nil }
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
            if !coreState.isRunning || coreOps.stopRequested || isShuttingDown { return nil }
            if let currentPID = coreState.runningInfo?.pid, currentPID != preSyncPID { return nil }
        }
        return err
    }

    @discardableResult
    func performCoreStartOrSync(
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
                    await self?.runCoreSyncLoop(
                        initialSkipIfUnchanged: skipIfUnchanged,
                        initialStopOnFailure: stopCurrentOnFailure,
                        initialAllowHotReload: allowHotReload,
                        initialCloseConnectionsOnHotReload: closeConnectionsOnHotReload,
                        initialSilent: silent,
                        initialShowErrorToast: showErrorToast)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.coreOps.cancelActiveBatchWaiter(callerID) }
        }
    }

    private struct LoadedSyncCandidate {
        let subYAML: String
        let overrideYAMLs: [String]
        let probedIPv6: Bool?
        let loadedSettings: AppSettings
        let prevalidated: CompiledCoreConfig?
        let candidateForReuse: CompiledCoreConfig?
    }

    private func prepareCandidateSyncInputs(
        subscription: Subscription,
        installation: CoreInstallation,
        cached: ValidatedCompileCache?,
        compileForReuse: Bool
    ) async throws -> LoadedSyncCandidate {
        let storageRef = storage
        let subID = subscription.id
        let orderedOverrideIDs = orderedEnabledOverrideIDs(for: subscription)
        let inlineYAML = subscription.inlineOverrideYAML
        let needIPv6Probe = tunEnabledPreference
        let fallbackIPv6 = tunEnabledPreference ? lastObservedTunIPv6Available : nil
        let activeSettings = settings
        let engineDriver = driver

        return try await Task.detached(priority: .userInitiated) {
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
                cached.ipv6Available == effectiveIPv6,
                cached.subscriptionYAMLSHA256 == Self.sha256Hex(body)
            {
                return LoadedSyncCandidate(
                    subYAML: body, overrideYAMLs: yamls, probedIPv6: ipv6,
                    loadedSettings: activeSettings, prevalidated: cached.compiled,
                    candidateForReuse: cached.compiled)
            }
            let reuseCompiled: CompiledCoreConfig? =
                compileForReuse
                ? (try? engineDriver.compile(
                    CoreCompileInput(
                        subscriptionYAML: body, overrideYAMLs: yamls,
                        settings: activeSettings, ipv6Available: effectiveIPv6)))
                : nil
            return LoadedSyncCandidate(
                subYAML: body, overrideYAMLs: yamls, probedIPv6: ipv6,
                loadedSettings: activeSettings, prevalidated: nil,
                candidateForReuse: reuseCompiled)
        }.value
    }

    private func failMissingSyncPrerequisite(
        key: String, fallback: String, silent: Bool, showToastFlag: Bool
    ) {
        pendingValidatedCompile = nil
        guard !silent else {
            coreOps.completeActiveBatch(with: nil)
            return
        }
        let msg = t(key, fallback: fallback)
        lastError = msg
        if showToastFlag { showToast(msg, style: .warning, duration: .seconds(3)) }
        coreOps.completeActiveBatch(with: msg)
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

        func advanceToNextPending() -> Bool {
            isFirstIteration = false
            guard !coreOps.stopRequested, !isShuttingDown, let next = coreOps.popPendingSync() else {
                pendingValidatedCompile = nil
                return false
            }
            currentSkip = next.skipIfUnchanged
            currentStopOnFail = next.stopCurrentOnFailure
            currentAllowHotReload = next.allowHotReload
            currentCloseOnHotReload = next.closeConnectionsOnHotReload
            currentSilent = next.silent
            currentShowToast = next.showErrorToast
            coreOps.replaceActiveBatchWaiters(next.completionWaiters)
            return true
        }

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
                failMissingSyncPrerequisite(
                    key: "core.installFirst",
                    fallback: "Please install or import a core binary first.",
                    silent: currentSilent, showToastFlag: currentShowToast)
                return
            }
            guard let subscription = selectedSubscription else {
                failMissingSyncPrerequisite(
                    key: "sources.selectFirst",
                    fallback: "Please add and select a subscription first.",
                    silent: currentSilent, showToastFlag: currentShowToast)
                return
            }

            let cached = pendingValidatedCompile
            pendingValidatedCompile = nil
            var preloaded: LoadedSyncCandidate?

            // Fast-path `skipIfUnchanged` BEFORE flipping `isCoreLifecycleBusy = true` so no-op refreshes never flicker.
            if currentSkip, coreState.isRunning, (try? settings.validate()) != nil,
                let loaded = try? await prepareCandidateSyncInputs(
                    subscription: subscription, installation: installation,
                    cached: cached, compileForReuse: true)
            {
                if coreOps.stopRequested || isShuttingDown || Task.isCancelled {
                    coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
                    return
                }
                if let candidate = loaded.candidateForReuse,
                    settings == loaded.loadedSettings,
                    let reusedInfo = try? await coreManager.reuseRunningIfUnchanged(
                        compiled: candidate, installation: installation, subscription: subscription)
                {
                    if coreOps.stopRequested || isShuttingDown || Task.isCancelled {
                        coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
                        return
                    }
                    if !currentSilent { lastError = nil }
                    let settingsChanged = lastSyncedCoreSettings != loaded.loadedSettings
                    lastSyncedCoreSettings = loaded.loadedSettings
                    if reusedInfo.tunEnabled {
                        if let ipv6 = loaded.probedIPv6 { lastObservedTunIPv6Available = ipv6 }
                    } else {
                        lastObservedTunIPv6Available = nil
                    }
                    if coreState != .running(reusedInfo) {
                        let curSeq = await coreManager.currentStateSequence()
                        lastCoreStateSequence = max(lastCoreStateSequence, curSeq)
                        handleCoreStateChange(.running(reusedInfo))
                    }
                    if settingsChanged {
                        if reusedInfo.tunEnabled { await networkManager.reapplyActiveTunRoutesIfNeeded() }
                        await syncNetworkBindings(for: reusedInfo)
                    }
                    coreOps.completeActiveBatch(with: nil)
                    if advanceToNextPending() { continue }
                    return
                }
                preloaded = loaded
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

                    let candidate: LoadedSyncCandidate
                    if let preloaded, preloaded.loadedSettings == self.settings {
                        candidate = preloaded
                    } else {
                        candidate = try await self.prepareCandidateSyncInputs(
                            subscription: subscription, installation: installation,
                            cached: cached, compileForReuse: false)
                    }
                    guard !self.isShuttingDown, !self.coreOps.stopRequested, !Task.isCancelled else {
                        throw AppError.cancelled
                    }

                    let net = self.networkManager
                    let binaryPath = installation.binaryPath
                    let outcome = try await self.coreManager.start(
                        installation: installation,
                        subscription: subscription,
                        subscriptionYAML: candidate.subYAML,
                        overrideYAMLs: candidate.overrideYAMLs,
                        settings: self.settings,
                        ipv6Available: candidate.probedIPv6,
                        prevalidatedCompiled: candidate.loadedSettings == self.settings
                            ? candidate.prevalidated : nil,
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
                    if !info.tunEnabled { await net.unregisterTunCoreProcess() }
                    self.lastSyncedCoreSettings = self.settings
                    if info.tunEnabled {
                        if let probed = candidate.probedIPv6 {
                            self.lastObservedTunIPv6Available = probed
                        } else {
                            self.lastObservedTunIPv6Available = await Task.detached(priority: .utility) {
                                MihomoTunIPv6.available()
                            }.value
                        }
                    } else {
                        self.lastObservedTunIPv6Available = nil
                    }
                    if outcome.sequence > 0 {
                        self.lastCoreStateSequence = max(self.lastCoreStateSequence, outcome.sequence)
                    }
                    if !outcome.reusedRunning { self.replayingSubscriptionID = subscription.id }
                    self.handleCoreStateChange(.running(info))

                    if outcome.reusedRunning {
                        if info.tunEnabled { await net.reapplyActiveTunRoutesIfNeeded() }
                        await self.syncNetworkBindings(for: info)
                        return
                    }

                    defer {
                        if self.replayingSubscriptionID == subscription.id {
                            self.replayingSubscriptionID = nil
                        }
                    }
                    await self.syncNetworkBindings(for: info)
                    self.appendLog(
                        .info,
                        outcome.hotReloaded
                            ? "Core configuration hot-reloaded (\(info.engineID) \(info.version), PID \(info.pid))."
                            : "Core started (\(info.engineID) \(info.version), PID \(info.pid)).")
                    await self.loadAndReplayProxyGroups(for: subscription.id)
                    if outcome.hotReloaded && currentCloseOnHotReload,
                        let session = await self.coreManager.session()
                    {
                        try? await session.closeAllConnections()
                    }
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

            coreOps.completeActiveBatch(
                with: stepAborted ? CoreOperationCoordinator.abortedSyncError : stepErr)
            if !advanceToNextPending() { return }
        }
    }

    func currentSession() async -> MihomoSession? {
        await coreManager.session()
    }

    // MARK: - Sequenced Core Lifecycle & Crash Recovery

    func handleSequencedCoreStateChange(sequence: UInt64, newState: CoreRunState) {
        guard sequence >= lastCoreStateSequence else { return }
        lastCoreStateSequence = sequence
        handleCoreStateChange(newState)
    }

    func handleCoreStateChange(_ newState: CoreRunState) {
        let previousInfo = coreState.runningInfo
        coreState = newState
        clearCachedProviderPaths()
        switch newState {
        case .running(let newInfo):
            GroupIconCache.shared.updateActiveLocalHTTPPort(newInfo.listeners.effectiveHTTPPort)
            startNetworkPathMonitorIfNeeded()
            let sameProcess = previousInfo?.pid == newInfo.pid && previousInfo?.endpoint == newInfo.endpoint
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
            GroupIconCache.shared.updateActiveLocalHTTPPort(nil)
            modePatchGeneration &+= 1
            sessionTimedOutNodes.removeAll()
            stopNetworkPathMonitor()
            telemetry.stopAllStreams()
            telemetry.resetLiveMetrics()
        }
    }

    func handleSequencedUnexpectedExit(sequence: UInt64, status: Int32, stderrTail: String) {
        guard !isShuttingDown else { return }
        let statusDesc =
            status < 0
            ? tr("信号 \(-status)", "signal \(-status)")
            : tr("退出码 \(status)", "exit code \(status)")
        let msg =
            stderrTail.isEmpty
            ? tr("代理内核意外退出（\(statusDesc)）。", "Core process exited unexpectedly (\(statusDesc)).")
            : tr(
                "代理内核异常退出（\(statusDesc)）：\(stderrTail)",
                "Core exited (\(statusDesc)): \(stderrTail)")
        guard sequence >= lastCoreStateSequence else { return }
        lastCoreStateSequence = sequence
        handleCoreStateChange(.failed(msg))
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
        guard !isShuttingDown, lastCoreStateSequence == expectedSequence, !coreState.isRunning else { return }
        await teardownResidualNetworkOnCoreExit()
    }

    func teardownResidualNetworkOnCoreExit() async {
        await networkManager.cleanupAll()
    }

    @discardableResult
    func runCoreBusy(
        clearError: Bool = true,
        showErrorToast: Bool = true,
        _ work: () async throws -> Void
    ) async -> String? {
        isCoreLifecycleBusy = coreOps.enterBusy()
        if clearError { lastError = nil }
        defer { isCoreLifecycleBusy = coreOps.leaveBusy() }
        do {
            try await work()
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }
}
