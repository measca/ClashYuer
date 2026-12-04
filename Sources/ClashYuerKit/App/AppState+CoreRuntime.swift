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
    func stopCore(showErrorToast: Bool = true) async -> String? {
        let settingsTransaction = coreOps.settingsProxyTransaction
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

        var unconfirmedExit: String?
        let error = await runCoreBusy(showErrorToast: showErrorToast) {
            let session = await self.coreManager.currentState().sessionIdentity
            // A live candidate may already have replaced the ports from the saved settings.
            // Even if restoring the proxy fails, that candidate must not survive Stop.
            if let session,
                settingsTransaction?.bindingSession != session,
                settingsTransaction?.appliedCoreSession != session,
                settingsTransaction?.invalidatedCoreSequence != self.coreOps.lastStateSequence
            {
                do {
                    try await self.networkManager.clearSystemProxyBeforeStoppingCore()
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
            let stopError = await self.coreManager.stop()
            let sequence = await self.coreManager.currentStateSequence()
            let newState = await self.coreManager.currentState()
            self.handleSequencedCoreStateChange(sequence: sequence, newState: newState)
            self.proxySession.releaseTransientData()
            self.telemetry.resetLiveMetrics()
            MemoryReclamation.shared.notify(.coreStopped)
            let cleanupError = await self.networkManager.cleanupAll()
            if let stopError {
                let message = [stopError, cleanupError].compactMap { $0 }.joined(separator: "\n")
                unconfirmedExit = message
                if self.coreOps.lastStateSequence == sequence {
                    self.coreState = .stopUnconfirmed(message)
                    self.publishCoreFailure(message, sequence: sequence)
                }
            } else {
                self.appendLog(.info, "Core stopped.")
                if let cleanupError { throw AppError.helper(cleanupError) }
            }
        }
        return unconfirmedExit ?? error
    }

    @discardableResult
    func syncRunningCoreIfNeeded(silent: Bool = false, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown else { return nil }
        let allowHotReload = settings.general.hotReloadOnSubscriptionSwitch
        guard coreOps.isLocked || coreState.isRunning else {
            coreOps.pendingValidatedCompile = nil
            return nil
        }
        return await performCoreStartOrSync(
            skipIfUnchanged: true, allowHotReload: allowHotReload,
            closeConnectionsOnHotReload: false, silent: silent, showErrorToast: showErrorToast)
    }

    @discardableResult
    func performCoreStartOrSync(
        skipIfUnchanged: Bool,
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
        if showToastFlag { presentNativeError(msg) }
        coreOps.completeActiveBatch(with: msg)
    }

    private func runCoreSyncLoop(
        initialSkipIfUnchanged: Bool,
        initialAllowHotReload: Bool,
        initialCloseConnectionsOnHotReload: Bool,
        initialSilent: Bool,
        initialShowErrorToast: Bool
    ) async {
        defer { coreOps.release() }

        if let crash = await coreManager.currentUnexpectedExit(),
            crash.sequence >= coreOps.lastStateSequence,
            coreOps.lastPresentedFailureSequence != crash.sequence,
            !isShuttingDown, !coreOps.stopRequested
        {
            _ = await finishCoreFailure(crash.message, sequence: crash.sequence)
        }

        var currentSkip = initialSkipIfUnchanged
        var currentAllowHotReload = initialAllowHotReload
        var currentCloseOnHotReload = initialCloseConnectionsOnHotReload
        var currentSilent = initialSilent
        var currentShowToast = initialShowErrorToast

        func advanceToNextPending() -> Bool {
            guard !coreOps.stopRequested, !isShuttingDown, let next = coreOps.popPendingSync() else {
                coreOps.pendingValidatedCompile = nil
                return false
            }
            currentSkip = next.skipIfUnchanged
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
            if currentSkip && !coreState.isRunning {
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
                        guard await coreManager.currentState() == .running(reusedInfo) else {
                            coreOps.completeActiveBatch(with: CoreOperationCoordinator.abortedSyncError)
                            return
                        }
                        handleSequencedCoreStateChange(sequence: curSeq, newState: .running(reusedInfo))
                    }
                    var bindingError: String?
                    if settingsChanged {
                        if reusedInfo.tunEnabled { await networkManager.reapplyActiveTunRoutesIfNeeded() }
                        do { try await syncNetworkBindings(for: reusedInfo) } catch {
                            bindingError = await settleCoreFailure(error)
                        }
                    }
                    coreOps.completeActiveBatch(with: bindingError)
                    if bindingError != nil { return }
                    if advanceToNextPending() { continue }
                    return
                }
                preloaded = loaded
            }

            var stepError: String?
            await runCoreBusy(clearError: !currentSilent, showErrorToast: false) {
                do {
                    if self.settings.tunEnabled {
                        let helperReady = await self.ensureHelperReady(
                            featureZh: "TUN", featureEn: "TUN", interactive: false)
                        if !helperReady {
                            throw AppError.helper(
                                self.lastError
                                    ?? self.tr(
                                        "特权助手不可用，无法启动 TUN。", "The privileged helper is unavailable for TUN."))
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
                            try await net.registerTunCoreProcess(pid: pid, binaryPath: binaryPath)
                        },
                        activateNewTun: { sessionID in try await net.activateTun(sessionID: sessionID) },
                        cleanupFailedTunSession: { sessionID in
                            await net.unregisterTunCoreProcess()
                            await net.closeTunSession(sessionID)
                        })

                    if self.coreOps.stopRequested, !outcome.reusedRunning {
                        await self.coreManager.stop()
                        throw AppError.cancelled
                    }
                    let info = outcome.info
                    if !info.tunEnabled { await net.unregisterTunCoreProcess() }
                    self.coreOps.lastSyncedSettings = self.settings
                    await net.reachability.updateTunIPv6(info, probed: candidate.probedIPv6)
                    guard !self.isShuttingDown, !self.coreOps.stopRequested,
                        await self.coreManager.currentState() == .running(info),
                        outcome.sequence >= self.coreOps.lastStateSequence
                    else { throw AppError.cancelled }
                    if !outcome.reusedRunning {
                        self.proxySession.markReplaying(subscriptionID: subscription.id)
                    }
                    self.handleSequencedCoreStateChange(sequence: outcome.sequence, newState: .running(info))

                    if outcome.reusedRunning {
                        if info.tunEnabled { await net.reapplyActiveTunRoutesIfNeeded() }
                        try await self.syncNetworkBindings(for: info)
                        return
                    }

                    defer { self.proxySession.clearReplayingIfMatching(subscription.id) }
                    try await self.syncNetworkBindings(for: info)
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
                    if let reason = await self.coreManager.currentState().failureMessage {
                        throw AppError.coreProcessFailed(reason)
                    }
                } catch {
                    stepError = await self.settleCoreFailure(error)
                }
            }

            coreOps.completeActiveBatch(with: stepError)
            if stepError != nil || !advanceToNextPending() { return }
        }
    }

    // MARK: - Sequenced Core Lifecycle & Crash Recovery

    func handleSequencedCoreStateChange(sequence: UInt64, newState: CoreRunState) {
        guard sequence > coreOps.lastStateSequence else { return }
        coreOps.lastStateSequence = sequence
        handleCoreStateChange(newState)
    }

    func handleCoreStateChange(_ newState: CoreRunState) {
        let previousInfo = coreState.runningInfo
        coreState = newState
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
        case .stopped, .stopping, .failed, .stopUnconfirmed:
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
        guard sequence >= coreOps.lastStateSequence, coreOps.lastPresentedFailureSequence != sequence else {
            return
        }
        handleSequencedCoreStateChange(sequence: sequence, newState: .failed(msg))
        Task { @MainActor [weak self] in
            await self?.finishUnexpectedExit(msg, sequence: sequence)
        }
    }

    private func finishUnexpectedExit(_ message: String, sequence: UInt64) async {
        while !coreOps.tryAcquire() {
            guard !isShuttingDown, coreOps.lastStateSequence == sequence else { return }
            await coreOps.waitUntilIdle(timeout: .seconds(2))
        }
        defer { coreOps.release() }
        guard !isShuttingDown, coreOps.lastStateSequence == sequence, !coreOps.stopRequested,
            coreOps.lastPresentedFailureSequence != sequence
        else { return }
        _ = await finishCoreFailure(message, sequence: sequence)
    }

    func handleInterruptedHelperLease(epoch: UInt64) async {
        guard !isShuttingDown, let running = coreState.runningInfo else { return }
        let pid = running.pid
        let endpoint = running.endpoint
        let stopGeneration = coreOps.stopGeneration
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !self.isShuttingDown, !self.coreOps.stopRequested,
                self.coreOps.stopGeneration == stopGeneration,
                let current = self.coreState.runningInfo
            else { return false }
            return current.pid == pid && current.endpoint == endpoint
        }
        await coreOps.settingsGate.withLockUncancellable {
            guard isCurrent(), await networkManager.handleHelperSessionInterrupted(epoch: epoch),
                isCurrent(), let info = coreState.runningInfo
            else { return }
            appendLog(.warning, "Privileged Helper XPC connection interrupted.", source: "helper")
            if info.tunEnabled {
                let message = tr(
                    "TUN 所需的特权助手连接已断开。",
                    "The privileged Helper session required by TUN was lost.")
                await failCoreIfCurrent(
                    AppError.helper(message), expectedSequence: coreOps.lastStateSequence,
                    matchingTunProcess: (pid, endpoint))
            } else {
                let sequence = coreOps.lastStateSequence
                await networkManager.reapplyActiveBindings(for: info, settings: settings) { [weak self] in
                    isCurrent() && self?.coreOps.lastStateSequence == sequence
                }
            }
        }
    }

    @discardableResult
    func failCoreIfCurrent(
        _ error: Error, expectedSequence: UInt64,
        matchingTunProcess: (pid: pid_t, endpoint: CoreControllerEndpoint)? = nil
    ) async -> String {
        let stopGeneration = coreOps.stopGeneration
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        func matchesTunProcess(_ info: RunningCoreInfo?) -> Bool {
            guard let matchingTunProcess, let info else { return false }
            return info.tunEnabled && info.pid == matchingTunProcess.pid
                && info.endpoint == matchingTunProcess.endpoint
        }
        func isCurrent() -> Bool {
            guard !isShuttingDown, !coreOps.stopRequested, !Task.isCancelled,
                coreOps.stopGeneration == stopGeneration
            else { return false }
            return matchingTunProcess != nil
                ? matchesTunProcess(coreState.runningInfo) : coreOps.lastStateSequence == expectedSequence
        }
        while !coreOps.tryAcquire() {
            guard isCurrent() else { return message }
            await coreOps.waitUntilIdle(timeout: .seconds(2))
        }
        defer { coreOps.release() }
        if matchingTunProcess != nil {
            guard matchesTunProcess(await coreManager.currentState().runningInfo) else { return message }
        } else {
            guard await coreManager.currentStateSequence() == expectedSequence else { return message }
        }
        guard isCurrent() else { return message }
        return await settleCoreFailure(error)
    }

    private func settleCoreFailure(_ error: Error) async -> String {
        guard !isShuttingDown, !coreOps.stopRequested, !Task.isCancelled,
            !(error is CancellationError), (error as? AppError) != .cancelled
        else { return CoreOperationCoordinator.abortedSyncError }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let failure = await coreManager.stopAndMarkFailed(message)
        return await finishCoreFailure(
            failure.message, sequence: failure.sequence, stopUnconfirmed: failure.stopUnconfirmed)
    }

    private func finishCoreFailure(
        _ message: String, sequence: UInt64, stopUnconfirmed: Bool = false
    ) async -> String {
        func failure(_ message: String) -> CoreRunState {
            if stopUnconfirmed { return .stopUnconfirmed(message) }
            return .failed(message)
        }
        handleSequencedCoreStateChange(sequence: sequence, newState: failure(message))
        networkManager.reachability.lastObservedTunIPv6Available = nil
        proxySession.cancelActiveTasks()
        proxySession.releaseTransientData()
        telemetry.stopAllStreams()
        telemetry.resetLiveMetrics()
        MemoryReclamation.shared.notify(.coreStopped)
        let cleanupError = await networkManager.cleanupAll()
        let fullError = [message, cleanupError].compactMap { $0 }.joined(separator: "\n")
        guard !isShuttingDown, !coreOps.stopRequested, coreOps.lastStateSequence == sequence else {
            return CoreOperationCoordinator.abortedSyncError
        }
        coreState = failure(fullError)
        publishCoreFailure(fullError, sequence: sequence)
        return fullError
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
            let running = coreState.runningInfo
            let effectiveMode = running?.observedConfig.mode ?? previous.mode
            guard effectiveMode != mode || previous.mode != mode else { return }
            coreOps.modePatchGeneration &+= 1
            let generation = coreOps.modePatchGeneration
            @MainActor func checkGeneration() throws {
                guard !isShuttingDown, !Task.isCancelled, coreOps.stopGeneration == stopGeneration,
                    coreOps.modePatchGeneration == generation
                else { throw AppError.cancelled }
            }
            let expectedSequence = coreOps.lastStateSequence
            var patchedSequence: UInt64?
            var saved = false
            coreOps.settingsForBackgroundSaves = previous
            defer { coreOps.settingsForBackgroundSaves = nil }
            do {
                if running != nil, effectiveMode != mode {
                    patchedSequence = try await applyHotPatch(.mode(mode), expectedSequence: expectedSequence)
                }
                try checkGeneration()
                settings.mode = mode
                try await confirmSettingsSave()
                saved = true
                try checkGeneration()
                coreOps.lastSyncedSettings.mode = mode
                if let patchedSequence, settings.general.autoCloseConnections {
                    try? await coreManager.closeConnectionsIfCurrent(expectedSequence: patchedSequence)
                }
            } catch {
                settings.mode = previous.mode
                coreOps.settingsForBackgroundSaves = previous
                if saved { saveData() }
                guard !(error is CancellationError), (error as? AppError) != .cancelled,
                    stopGeneration == coreOps.stopGeneration, !isShuttingDown
                else { return }
                if running != nil, effectiveMode != mode {
                    await failCoreIfCurrent(error, expectedSequence: patchedSequence ?? expectedSequence)
                } else {
                    let message = reportError(error, showToast: false)
                    presentNativeError(message)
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
    func updateLogLevel(_ level: LogLevel) async -> String? {
        guard coreState.isRunning else { return nil }
        let sequence = coreOps.lastStateSequence
        do {
            try await applyHotPatch(.logLevel(level), expectedSequence: sequence)
            syncLogStream(forceRestart: true)
            return nil
        } catch {
            return await failCoreIfCurrent(error, expectedSequence: sequence)
        }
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
            self.appendLog(.info, "The core accepted the GEO update request.")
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
