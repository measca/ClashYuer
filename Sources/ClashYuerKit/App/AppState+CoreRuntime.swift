import ClashYuerHelperProtocol
import Foundation

extension AppState {
    // MARK: - Core Control & Sync Loop

    @discardableResult
    func startCore(showErrorToast: Bool = true) async -> String? {
        await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: showErrorToast)
    }

    @discardableResult
    func restartCore(showErrorToast: Bool = true) async -> String? {
        await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: showErrorToast)
    }

    @discardableResult
    func stopCore(forNetworkRecovery: Bool = false) async -> String? {
        coreOps.pushStopRequest()
        defer { coreOps.popStopRequest() }
        await coreManager.requestPreemptiveStop()

        if !coreOps.tryAcquire() {
            let deadline = ContinuousClock.now + .seconds(15)
            while !coreOps.tryAcquire() {
                guard !isShuttingDown, !Task.isCancelled, ContinuousClock.now < deadline else {
                    return CoreOperationCoordinator.abortedSyncError
                }
                await coreOps.waitUntilIdle(timeout: .seconds(1))
            }
        }
        coreOps.pendingValidatedCompile = nil
        let pendingReplay = proxySession.replayingSubscriptionID
        defer {
            if let pendingReplay { proxySession.clearReplayingIfMatching(pendingReplay) }
            coreOps.release()
        }

        return await runCoreBusy {
            if self.coreState.isRunning {
                do {
                    try await self.networkManager.clearSystemProxyBeforeStoppingCore(
                        forNetworkRecovery: forNetworkRecovery)
                } catch {
                    if let pendingReplay {
                        await Task { await self.proxySession.loadAndReplay(for: pendingReplay) }.value
                    }
                    let message = self.tr(
                        "系统代理恢复待确认，可重试停止内核。",
                        "System proxy restoration is unconfirmed. Retry stopping the core.")
                    throw AppError.helper("\(message)\n\(error.localizedDescription)")
                }
            }
            self.networkManager.reachability.lastObservedTunIPv6Available = nil
            self.proxySession.cancelActiveTasks()
            self.telemetry.stopAllStreams()
            await self.coreManager.stop()
            self.coreOps.completedStopGeneration = self.coreOps.stopGeneration
            self.handleCoreStateChange(.stopped)
            self.proxySession.releaseTransientData()
            self.telemetry.resetLiveMetrics()
            MemoryReclamation.shared.notify(.coreStopped)
            self.appendLog(.info, "Core stopped.")
            if forNetworkRecovery {
                try await self.networkManager.restoreAll()
            } else if let cleanupError = await self.networkManager.cleanupAll() {
                throw AppError.helper(cleanupError)
            }
        }
    }

    @discardableResult
    func syncRunningCoreIfNeeded(silent: Bool = false, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown else { return nil }
        let preSyncPID = coreState.runningInfo?.pid
        let allowHotReload = settings.general.hotReloadOnSubscriptionSwitch
        let err: String?
        if coreOps.isLocked {
            coreOps.pendingValidatedCompile = nil
            err = await coreOps.enqueueAndAwaitSync(
                skipIfUnchanged: true, stopCurrentOnFailure: false,
                allowHotReload: allowHotReload, closeConnectionsOnHotReload: false,
                silent: silent, showErrorToast: showErrorToast)
        } else {
            guard coreState.isRunning else {
                coreOps.pendingValidatedCompile = nil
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
            coreOps.pendingValidatedCompile = nil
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
        let needIPv6Probe = settings.tunEnabled
        let fallbackIPv6 =
            settings.tunEnabled ? networkManager.reachability.lastObservedTunIPv6Available : nil
        let activeSettings = settings
        let engineDriver = coreManager.driver

        return try await Task.detached(priority: .userInitiated) {
            try storageRef.requireReadableInlineOverride(for: subID)
            let body = try storageRef.readSubscriptionBody(id: subID)
            var yamls = try orderedOverrideIDs.map { try storageRef.readRequiredOverrideBody(id: $0) }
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
                cached.subscriptionYAMLSHA256 == AppStorage.sha256Hex(body)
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
        coreOps.pendingValidatedCompile = nil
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
                coreOps.pendingValidatedCompile = nil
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

        func abortIfRequested() -> Bool {
            guard coreOps.stopRequested || isShuttingDown || Task.isCancelled else { return false }
            coreOps.pendingValidatedCompile = nil
            coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
            return true
        }
        while true {
            if abortIfRequested() { return }
            if currentSkip && !isFirstIteration && !coreState.isRunning {
                coreOps.pendingValidatedCompile = nil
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

            let cached = coreOps.pendingValidatedCompile
            coreOps.pendingValidatedCompile = nil
            var preloaded: LoadedSyncCandidate?

            // Fast-path `skipIfUnchanged` BEFORE flipping `isCoreLifecycleBusy = true` so no-op refreshes never flicker.
            if currentSkip, coreState.isRunning, (try? settings.validate()) != nil,
                let loaded = try? await prepareCandidateSyncInputs(
                    subscription: subscription, installation: installation,
                    cached: cached, compileForReuse: true)
            {
                if abortIfRequested() { return }
                if let candidate = loaded.candidateForReuse,
                    settings == loaded.loadedSettings,
                    let reusedInfo = try? await coreManager.reuseRunningIfUnchanged(
                        compiled: candidate, installation: installation, subscription: subscription)
                {
                    if abortIfRequested() { return }
                    if !currentSilent { lastError = nil }
                    let settingsChanged = coreOps.lastSyncedSettings != loaded.loadedSettings
                    coreOps.lastSyncedSettings = loaded.loadedSettings
                    await networkManager.reachability.updateTunIPv6(reusedInfo, probed: loaded.probedIPv6)
                    if coreState != .running(reusedInfo) {
                        let curSeq = await coreManager.currentStateSequence()
                        coreOps.lastStateSequence = max(coreOps.lastStateSequence, curSeq)
                        handleCoreStateChange(.running(reusedInfo))
                    }
                    var bindingError: String?
                    if settingsChanged {
                        if reusedInfo.tunEnabled { await networkManager.reapplyActiveTunRoutesIfNeeded() }
                        do { try await syncNetworkBindings(for: reusedInfo) } catch {
                            bindingError = reportError(error, showToast: !currentSilent && currentShowToast)
                        }
                    }
                    coreOps.completeActiveBatch(with: bindingError)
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
                    if self.settings.tunEnabled {
                        let helperReady = await self.ensureHelperReady(
                            featureZh: "TUN", featureEn: "TUN", interactive: false)
                        if !helperReady {
                            self.settings.tunEnabled = false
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
                    let previous = currentAllowHotReload ? self.coreState.runningInfo?.subscriptionID : nil
                    if let previous { self.proxySession.markReplaying(subscriptionID: previous) }
                    defer { if let previous { self.proxySession.clearReplayingIfMatching(previous) } }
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
                    self.coreOps.lastSyncedSettings = self.settings
                    await net.reachability.updateTunIPv6(info, probed: candidate.probedIPv6)
                    if outcome.sequence > 0 {
                        self.coreOps.lastStateSequence = max(
                            self.coreOps.lastStateSequence, outcome.sequence)
                    }
                    if !outcome.reusedRunning {
                        self.proxySession.markReplaying(subscriptionID: subscription.id)
                    }
                    self.handleCoreStateChange(.running(info))

                    if outcome.reusedRunning {
                        if info.tunEnabled { await net.reapplyActiveTunRoutesIfNeeded() }
                        try await self.syncNetworkBindings(for: info)
                        return
                    }

                    defer { self.proxySession.clearReplayingIfMatching(subscription.id) }
                    do { try await self.syncNetworkBindings(for: info) } catch {
                        await self.proxySession.loadAndReplay(for: subscription.id)
                        throw error
                    }
                    self.appendLog(
                        .info,
                        outcome.hotReloaded
                            ? "Core configuration hot-reloaded (\(info.engineID) \(info.version), PID \(info.pid))."
                            : "Core started (\(info.engineID) \(info.version), PID \(info.pid)).")
                    await self.proxySession.loadAndReplay(for: subscription.id)
                    if outcome.hotReloaded && currentCloseOnHotReload,
                        let session = await self.coreManager.session()
                    {
                        try? await session.closeAllConnections()
                    }
                    if !(await self.coreManager.currentState().isRunning) {
                        await net.cleanupAll()
                    }
                } catch {
                    let restored = error as? CoreManager.RestoredReload
                    if let restored, !self.isShuttingDown {
                        if self.coreOps.stopRequested {
                            self.proxySession.markReplaying(subscriptionID: restored.subscriptionID)
                        } else {
                            await Task { await self.proxySession.loadAndReplay(for: restored.subscriptionID) }
                                .value
                        }
                    }
                    let error = restored?.cause ?? error
                    let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let managerState = await self.coreManager.currentState()
                    if currentStopOnFail || !managerState.isRunning {
                        self.proxySession.cancelActiveTasks()
                        self.telemetry.stopAllStreams()
                        self.networkManager.reachability.lastObservedTunIPv6Available = nil
                        await self.coreManager.stopAndMarkFailed(msg)
                        await self.networkManager.cleanupAll()
                        self.proxySession.groups = []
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

    // MARK: - Sequenced Core Lifecycle & Crash Recovery

    func handleSequencedCoreStateChange(sequence: UInt64, newState: CoreRunState) {
        guard sequence >= coreOps.lastStateSequence else { return }
        coreOps.lastStateSequence = sequence
        handleCoreStateChange(newState)
    }

    func handleCoreStateChange(_ newState: CoreRunState) {
        let previousInfo = coreState.runningInfo
        coreState = newState
        ConfigPreviewReader.clearCachedProviderPaths()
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
                coreOps.modePatchGeneration &+= 1
                proxySession.resetSession()
            }
            updateTelemetryStreams(forceRestart: !sameProcess)
        case .starting:
            coreOps.modePatchGeneration &+= 1
            proxySession.resetSession()
            networkManager.reachability.stopPathMonitoring()
            telemetry.stopAllStreams()
        case .stopped, .stopping, .failed:
            GroupIconCache.shared.updateActiveLocalHTTPPort(nil)
            coreOps.modePatchGeneration &+= 1
            proxySession.resetSession()
            networkManager.reachability.stopPathMonitoring()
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
        guard sequence >= coreOps.lastStateSequence else { return }
        coreOps.lastStateSequence = sequence
        handleCoreStateChange(.failed(msg))
        lastError = msg
        appendLog(.error, msg)
        showToast(msg, style: .error, duration: .seconds(4))
        proxySession.cancelActiveTasks()
        proxySession.groups = []
        telemetry.resetLiveMetrics()

        let crashSequence = coreOps.lastStateSequence
        Task { @MainActor [weak self] in
            guard let self, !self.isShuttingDown else { return }
            await self.teardownResidualNetworkAfterUnexpectedExit(expectedSequence: crashSequence)
        }
    }

    private func teardownResidualNetworkAfterUnexpectedExit(expectedSequence: UInt64) async {
        while !coreOps.tryAcquire() {
            guard !isShuttingDown, coreOps.lastStateSequence == expectedSequence, !coreState.isRunning else {
                return
            }
            await coreOps.waitUntilIdle(timeout: .seconds(2))
        }
        defer { coreOps.release() }
        guard !isShuttingDown, coreOps.lastStateSequence == expectedSequence, !coreState.isRunning else {
            return
        }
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

    // MARK: - Live Hot Patching & Core Maintenance

    func setMode(_ mode: CoreMode) async {
        let stopGeneration = coreOps.stopGeneration
        await coreOps.settingsGate.withLockUncancellable {
            guard !isShuttingDown, !coreOps.stopRequested, !Task.isCancelled,
                coreOps.stopGeneration == stopGeneration
            else { return }
            let previous = settings
            let previousRunning = coreState.runningInfo
            let effectiveMode = previousRunning?.observedConfig.mode ?? previous.mode
            coreOps.modePatchGeneration &+= 1
            let generation = coreOps.modePatchGeneration
            @MainActor func checkGeneration() throws {
                guard !isShuttingDown, !Task.isCancelled, coreOps.stopGeneration == stopGeneration,
                    coreOps.modePatchGeneration == generation
                else { throw AppError.cancelled }
            }
            let expectedSequence = coreOps.lastStateSequence
            var patchedSequence: UInt64?
            coreOps.settingsForBackgroundSaves = previous
            defer { coreOps.settingsForBackgroundSaves = nil }
            do {
                settings.mode = mode
                if let info = previousRunning {
                    var observed = info.observedConfig
                    observed.mode = mode
                    coreState = .running(info.with(observedConfig: observed))
                    patchedSequence = try await applyHotPatch(.mode(mode), expectedSequence: expectedSequence)
                }
                try checkGeneration()
                try await confirmSettingsSave()
                try checkGeneration()
                coreOps.lastSyncedSettings.mode = mode
                if let patchedSequence, effectiveMode != mode, settings.general.autoCloseConnections {
                    try? await coreManager.closeConnectionsIfCurrent(expectedSequence: patchedSequence)
                }
            } catch {
                settings.mode = previous.mode
                coreOps.settingsForBackgroundSaves = settings
                var message = error.localizedDescription
                if let patchedSequence, patchedSequence == coreOps.lastStateSequence {
                    do {
                        _ = try await applyHotPatch(.mode(effectiveMode), expectedSequence: patchedSequence)
                    } catch { message += "\n" + error.localizedDescription }
                } else if patchedSequence == nil, expectedSequence == coreOps.lastStateSequence,
                    let previousRunning
                {
                    coreState = .running(previousRunning)
                }
                do { try await confirmSettingsSave() } catch {
                    if message != error.localizedDescription { message += "\n" + error.localizedDescription }
                }
                if message != CoreOperationCoordinator.abortedSyncError {
                    reportError(AppError.coreProcessFailed(message))
                }
            }
        }
    }

    @discardableResult
    func applyHotPatch(_ patch: CoreManager.LivePatch, expectedSequence: UInt64) async throws -> UInt64 {
        let updated = try await coreManager.patchRunningConfig(patch, expectedSequence: expectedSequence)
        guard updated.sequence >= coreOps.lastStateSequence else { throw AppError.cancelled }
        coreOps.lastStateSequence = updated.sequence
        coreState = .running(updated.info)
        return updated.sequence
    }

    @discardableResult
    func updateLogLevel(_ level: LogLevel, showErrorToast: Bool = true) async -> String? {
        let previousLevel = settings.proxy.logLevel
        settings.proxy.logLevel = level
        if coreState.isRunning {
            do {
                try await applyHotPatch(.logLevel(level), expectedSequence: coreOps.lastStateSequence)
                coreOps.lastSyncedSettings.proxy.logLevel = level
                saveData()
                syncLogStream(forceRestart: true)
            } catch {
                settings.proxy.logLevel = previousLevel
                return reportError(error, showToast: showErrorToast)
            }
        } else {
            coreOps.lastSyncedSettings.proxy.logLevel = level
            saveData()
        }
        return nil
    }

    private func withRunningCoreSession(
        showErrorToast: Bool,
        _ action: (MihomoSession) async throws -> Void
    ) async -> String? {
        guard let session = await coreManager.session() else {
            return reportError(
                AppError.coreProcessFailed(tr("内核未运行。", "Core is not running.")),
                showToast: showErrorToast)
        }
        do {
            try await action(session)
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    @discardableResult
    func refreshGeo(showErrorToast: Bool = true) async -> String? {
        lastError = nil
        return await withRunningCoreSession(showErrorToast: showErrorToast) { session in
            try await session.refreshGeo()
            self.appendLog(.info, "GEO databases updated.")
        }
    }

    @discardableResult
    func clearDNSCache(showErrorToast: Bool = true, showSuccessToast: Bool = true) async -> String? {
        await withRunningCoreSession(showErrorToast: showErrorToast) { session in
            try await session.clearDNSCache()
            self.appendLog(.info, "DNS cache cleared.")
            if showSuccessToast { self.showToast(self.t("toast.dnsCleared", fallback: "DNS cache cleared")) }
        }
    }

    @discardableResult
    func clearFakeIPCache(showErrorToast: Bool = true, showSuccessToast: Bool = true) async -> String? {
        await withRunningCoreSession(showErrorToast: showErrorToast) { session in
            try await session.clearFakeIPCache()
            self.appendLog(.info, "FakeIP cache cleared.")
            if showSuccessToast {
                self.showToast(self.t("toast.fakeIPCleared", fallback: "FakeIP cache cleared"))
            }
        }
    }
}
