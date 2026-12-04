import ClashYuerHelperProtocol
import Foundation

extension AppState {
    // MARK: - Core Control & Sync Loop

    func enqueueCoreActivation(
        allowHotReload: Bool = true,
        closeConnectionsOnHotReload: Bool = false,
        expectedStopGeneration: UInt64? = nil,
        coldStart: Bool = true, allowInteractiveHelper: Bool = true
    ) {
        if coreOps.requestActivation(
            .init(
                skipIfUnchanged: true, allowHotReload: allowHotReload,
                closeConnectionsOnHotReload: closeConnectionsOnHotReload,
                allowColdStart: coldStart, reportMissingPrerequisites: false,
                allowInteractiveHelper: allowInteractiveHelper),
            generation: expectedStopGeneration ?? coreOps.stopGeneration)
        {
            resumeCoreActivationAfterHelperApproval()
        }
    }

    func resumeCoreActivationAfterHelperApproval() {
        coreOps.resumeActivation { [weak self] options, generation in
            if case .waiting = await self?.activateCore(options, generation: generation) { return true }
            return false
        }
    }

    private enum CoreActivationOutcome {
        case finished(String?)
        case waiting
    }

    private func activateCore(
        _ requested: CoreOperationCoordinator.SyncOptions, generation: UInt64
    ) async -> CoreActivationOutcome {
        guard coreOps.isCurrentActivation(generation), !Task.isCancelled else {
            return .finished(CoreOperationCoordinator.abortedSyncError)
        }
        guard requested.allowColdStart || coreState.isRunning || coreOps.isLocked else {
            coreOps.clearValidatedCompileIfMatching(subscriptionID: selectedSubscriptionID)
            return .finished(nil)
        }
        guard selectedInstallation != nil, selectedSubscription != nil else {
            coreOps.clearValidatedCompileIfMatching(subscriptionID: selectedSubscriptionID)
            return .finished(missingSyncPrerequisite(requested))
        }
        var options = requested
        options.preparedHelper = false
        if settings.tunEnabled || settings.systemProxy.enabled {
            let readiness = await prepareHelperForCoreStart(
                allowAuthorization: requested.allowInteractiveHelper)
            guard coreOps.isCurrentActivation(generation), !Task.isCancelled else {
                return .finished(CoreOperationCoordinator.abortedSyncError)
            }
            if settings.tunEnabled || settings.systemProxy.enabled {
                switch readiness {
                case .ready:
                    options.preparedHelper = true
                case .waitingForApproval:
                    if !helperState.isAwaitingSystemApproval, helperState.status == .enabled {
                        options.preparedHelper = true
                    } else {
                        coreOps.clearValidatedCompileIfMatching()
                        if requested.allowInteractiveHelper {
                            coreOps.deferActivation(requested)
                            return .waiting
                        }
                        return .finished(nil)
                    }
                case .cancelled, .failed:
                    coreOps.clearValidatedCompileIfMatching()
                    if requested.allowInteractiveHelper { _ = coreOps.takeActivation() }
                    return .finished(nil)
                }
            }
        }
        return .finished(await performCoreStartOrSync(options, generation: generation))
    }

    @discardableResult
    func startCore(showErrorToast: Bool = true) async -> String? {
        let options = CoreOperationCoordinator.SyncOptions(
            skipIfUnchanged: false, showErrorToast: showErrorToast)
        if case .finished(let error) = await activateCore(options, generation: coreOps.stopGeneration) {
            return error
        }
        return nil
    }

    @discardableResult
    func restartCore(showErrorToast: Bool = true) async -> String? {
        await startCore(showErrorToast: showErrorToast)
    }

    @discardableResult
    func stopCore(showErrorToast: Bool = true) async -> String? {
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
            if await self.coreManager.currentState().sessionIdentity != nil {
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
        let options = CoreOperationCoordinator.SyncOptions(
            skipIfUnchanged: true, allowHotReload: settings.general.hotReloadOnSubscriptionSwitch,
            silent: silent,
            showErrorToast: showErrorToast, allowColdStart: false, allowInteractiveHelper: false)
        if case .finished(let error) = await activateCore(options, generation: coreOps.stopGeneration) {
            return error
        }
        return nil
    }

    private func performCoreStartOrSync(
        _ options: CoreOperationCoordinator.SyncOptions, generation: UInt64
    ) async -> String? {
        while coreOps.isLocked, coreOps.activeRunnerTask == nil {
            guard coreOps.isCurrentActivation(generation), !Task.isCancelled else {
                return CoreOperationCoordinator.abortedSyncError
            }
            await coreOps.waitUntilIdle()
        }
        guard coreOps.isCurrentActivation(generation), !Task.isCancelled else {
            return CoreOperationCoordinator.abortedSyncError
        }
        if !coreOps.tryAcquire() {
            coreOps.pendingValidatedCompile = nil
            return await coreOps.enqueueAndAwaitSync(options)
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
                    await self?.runCoreSyncLoop(options)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.coreOps.cancelActiveBatchWaiter(callerID) }
        }
    }

    private struct LoadedSyncCandidate {
        let installation: CoreInstallation
        let subscription: Subscription
        let subYAML: String
        let overrideYAMLs: [String]
        let loadedSettings: AppSettings
        var probedIPv6: Bool?
        var prevalidated: CompiledCoreConfig?
        var candidateForReuse: CompiledCoreConfig?
    }

    private func prepareCandidateSyncInputs(
        cached: ValidatedCompileCache?, options: inout CoreOperationCoordinator.SyncOptions
    ) async throws -> LoadedSyncCandidate? {
        let storageRef = storage
        let snapshot = try await coreOps.settingsGate.withLock { () -> LoadedSyncCandidate? in
            guard let installation = selectedInstallation, let subscription = selectedSubscription else {
                return nil
            }
            let subID = subscription.id
            let orderedOverrideIDs = orderedEnabledOverrideIDs(for: subscription)
            let inlineYAML = subscription.inlineOverrideYAML
            let activeSettings = settings
            coreOps.mergePendingActivation(into: &options, settings: activeSettings)
            let (body, yamls) = try await Task.detached(priority: .userInitiated) {
                try storageRef.requireReadableInlineOverride(for: subID)
                let body = try storageRef.readSubscriptionBody(id: subID)
                var yamls = try orderedOverrideIDs.map { try storageRef.readRequiredOverrideBody(id: $0) }
                if !inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    yamls.append(inlineYAML)
                }
                return (body, yamls)
            }.value
            return LoadedSyncCandidate(
                installation: installation, subscription: subscription, subYAML: body, overrideYAMLs: yamls,
                loadedSettings: activeSettings)
        }
        guard let snapshot else { return nil }
        try Task.checkCancellation()
        let fallbackIPv6 = networkManager.reachability.lastObservedTunIPv6Available
        let engineDriver = coreManager.driver
        let compileForReuse = options.skipIfUnchanged && coreState.isRunning

        return await Task.detached(priority: .userInitiated) {
            var candidate = snapshot
            let activeSettings = candidate.loadedSettings
            candidate.probedIPv6 = activeSettings.tunEnabled ? MihomoTunIPv6.available() : nil
            let effectiveIPv6 = activeSettings.tunEnabled ? candidate.probedIPv6 ?? fallbackIPv6 : nil
            if let cached,
                cached.installationID == candidate.installation.id,
                cached.subscriptionID == candidate.subscription.id,
                cached.overrideYAMLs == candidate.overrideYAMLs,
                cached.settings == activeSettings,
                cached.ipv6Available == effectiveIPv6,
                cached.subscriptionYAMLSHA256 == AppStorage.sha256Hex(candidate.subYAML)
            {
                candidate.prevalidated = cached.compiled
                candidate.candidateForReuse = cached.compiled
            } else if compileForReuse, (try? activeSettings.validate()) != nil {
                candidate.candidateForReuse = try? engineDriver.compile(
                    CoreCompileInput(
                        subscriptionYAML: candidate.subYAML, overrideYAMLs: candidate.overrideYAMLs,
                        settings: activeSettings, ipv6Available: effectiveIPv6))
            }
            return candidate
        }.value
    }

    private func missingSyncPrerequisite(_ options: CoreOperationCoordinator.SyncOptions) -> String? {
        guard options.reportMissingPrerequisites, !options.silent else { return nil }
        let msg =
            selectedInstallation == nil
            ? t("core.installFirst", fallback: "Please install or import a core binary first.")
            : t("sources.selectFirst", fallback: "Please add and select a subscription first.")
        lastError = msg
        if options.showErrorToast { presentNativeError(msg) }
        return msg
    }

    private func runCoreSyncLoop(_ initial: CoreOperationCoordinator.SyncOptions) async {
        defer { coreOps.release() }

        if let crash = await coreManager.currentUnexpectedExit(),
            crash.sequence >= coreOps.lastStateSequence,
            coreOps.lastPresentedFailureSequence != crash.sequence,
            !isShuttingDown, !coreOps.stopRequested
        {
            _ = await finishCoreFailure(crash.message, sequence: crash.sequence)
        }

        var current = initial

        func advanceToNextPending() -> Bool {
            guard !coreOps.stopRequested, !isShuttingDown, let next = coreOps.popPendingSync() else {
                coreOps.pendingValidatedCompile = nil
                return false
            }
            current = next.options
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
            if !current.allowColdStart, !coreState.isRunning {
                coreOps.pendingValidatedCompile = nil
                coreOps.completeActiveBatch(with: nil)
                if advanceToNextPending() { continue }
                return
            }
            let cached = coreOps.pendingValidatedCompile
            coreOps.pendingValidatedCompile = nil
            let candidate: LoadedSyncCandidate
            do {
                guard
                    let loaded = try await prepareCandidateSyncInputs(cached: cached, options: &current)
                else {
                    if abortIfRequested() { return }
                    coreOps.completeActiveBatch(with: missingSyncPrerequisite(current))
                    if advanceToNextPending() { continue }
                    return
                }
                candidate = loaded
            } catch {
                coreOps.completeActiveBatch(with: await settleCoreFailure(error))
                if advanceToNextPending() { continue }
                return
            }
            if abortIfRequested() { return }
            let installation = candidate.installation
            let subscription = candidate.subscription
            let activeSettings = candidate.loadedSettings
            guard selectedInstallationID == installation.id, selectedSubscriptionID == subscription.id,
                settings == activeSettings
            else { continue }
            if !current.preparedHelper, activeSettings.tunEnabled || activeSettings.systemProxy.enabled {
                if current.allowInteractiveHelper {
                    coreOps.deferActivation(current)
                    resumeCoreActivationAfterHelperApproval()
                }
                coreOps.completeActiveBatch(with: nil)
                if advanceToNextPending() { continue }
                return
            }

            if current.skipIfUnchanged, let compiled = candidate.candidateForReuse,
                let running = coreState.runningInfo,
                running.installationID == installation.id, running.subscriptionID == subscription.id,
                running.hotPatchBaseSHA256 == compiled.hotPatchBaseSHA256,
                running.observedConfig.mode == compiled.effectiveMode,
                running.observedConfig.logLevel != compiled.effectiveLogLevel,
                activeSettings.proxy.logLevel != coreOps.lastSyncedSettings.proxy.logLevel
            {
                do {
                    try await applyHotPatch(
                        .logLevel(compiled.effectiveLogLevel), expectedSequence: coreOps.lastStateSequence)
                    syncLogStream(forceRestart: true)
                } catch {
                    coreOps.completeActiveBatch(with: await settleCoreFailure(error))
                    if advanceToNextPending() { continue }
                    return
                }
            }

            // Compare effective configuration before showing busy, so no-op refreshes never flicker.
            if current.skipIfUnchanged, let compiled = candidate.candidateForReuse,
                let reusedInfo = try? await coreManager.reuseRunningIfUnchanged(
                    compiled: compiled, installation: installation, subscription: subscription)
            {
                if abortIfRequested() { return }
                if !current.silent { lastError = nil }
                let settingsChanged = coreOps.lastSyncedSettings != activeSettings
                await networkManager.reachability.updateTunIPv6(reusedInfo, probed: candidate.probedIPv6)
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
                    do { try await syncNetworkBindings(for: reusedInfo, settings: activeSettings) } catch {
                        bindingError = await settleCoreFailure(error)
                    }
                }
                if bindingError == nil {
                    coreOps.lastSyncedSettings = activeSettings
                    coreUpgrader.handleRunningInstallation(installation.id)
                }
                coreOps.completeActiveBatch(with: bindingError)
                if advanceToNextPending() { continue }
                return
            }

            var stepError: String?
            await runCoreBusy(clearError: !current.silent, showErrorToast: false) {
                do {
                    let net = self.networkManager
                    let binaryPath = installation.binaryPath
                    let previous = current.allowHotReload ? self.coreState.runningInfo?.subscriptionID : nil
                    if let previous { self.proxySession.markReplaying(subscriptionID: previous) }
                    defer { if let previous { self.proxySession.clearReplayingIfMatching(previous) } }
                    let outcome = try await self.coreManager.start(
                        installation: installation,
                        subscription: subscription,
                        subscriptionYAML: candidate.subYAML,
                        overrideYAMLs: candidate.overrideYAMLs,
                        settings: activeSettings,
                        ipv6Available: candidate.probedIPv6,
                        prevalidatedCompiled: candidate.prevalidated,
                        skipIfUnchanged: current.skipIfUnchanged,
                        preferHotReload: current.allowHotReload,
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
                        try await self.syncNetworkBindings(for: info, settings: activeSettings)
                        self.coreOps.lastSyncedSettings = activeSettings
                        self.coreUpgrader.handleRunningInstallation(installation.id)
                        return
                    }

                    defer { self.proxySession.clearReplayingIfMatching(subscription.id) }
                    try await self.syncNetworkBindings(for: info, settings: activeSettings)
                    self.coreOps.lastSyncedSettings = activeSettings
                    self.appendLog(
                        .info,
                        outcome.hotReloaded
                            ? "Core configuration hot-reloaded (\(info.engineID) \(info.version), PID \(info.pid))."
                            : "Core started (\(info.engineID) \(info.version), PID \(info.pid)).")
                    await self.proxySession.loadAndReplay(for: subscription.id)
                    if outcome.hotReloaded && current.closeConnectionsOnHotReload,
                        let session = await self.coreManager.session()
                    {
                        try? await session.closeAllConnections()
                    }
                    if let reason = await self.coreManager.currentState().failureMessage {
                        throw AppError.coreProcessFailed(reason)
                    }
                    self.coreUpgrader.handleRunningInstallation(installation.id)
                } catch {
                    stepError = await self.settleCoreFailure(error)
                }
            }

            coreOps.completeActiveBatch(with: stepError)
            if !advanceToNextPending() { return }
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
        let failedSequence = await coreOps.settingsGate.withLockUncancellable { () -> UInt64? in
            guard isCurrent(), await networkManager.handleHelperSessionInterrupted(epoch: epoch),
                isCurrent(), let info = coreState.runningInfo
            else { return nil }
            appendLog(.warning, "Privileged Helper XPC connection interrupted.", source: "helper")
            if info.tunEnabled { return coreOps.lastStateSequence }
            let sequence = coreOps.lastStateSequence
            await networkManager.reapplyActiveBindings(for: info, settings: coreOps.lastSyncedSettings) {
                [weak self] in
                isCurrent() && self?.coreOps.lastStateSequence == sequence
            }
            return nil
        }
        guard let failedSequence, isCurrent() else { return }
        let message = tr(
            "TUN 所需的特权助手连接已断开。", "The privileged Helper session required by TUN was lost.")
        await failCoreIfCurrent(
            AppError.helper(message), expectedSequence: failedSequence, matchingTunProcess: (pid, endpoint))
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
        let cleanupError = await networkManager.cleanupAll().map {
            "\(tr("网络恢复待确认", "Network restoration is unconfirmed"))\n\($0)"
        }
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
        let failure = await coreOps.settingsGate.withLockUncancellable { () -> (Error, UInt64)? in
            guard !isShuttingDown, !coreOps.stopRequested, !Task.isCancelled,
                coreOps.stopGeneration == stopGeneration
            else { return nil }
            let previous = settings
            let running = coreState.runningInfo
            let effectiveMode = running?.observedConfig.mode ?? previous.mode
            guard effectiveMode != mode || previous.mode != mode else { return nil }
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
                else { return nil }
                if running != nil, effectiveMode != mode {
                    return (error, patchedSequence ?? expectedSequence)
                } else {
                    let message = reportError(error, showToast: false)
                    presentNativeError(message)
                }
            }
            return nil
        }
        if let (error, sequence) = failure, stopGeneration == coreOps.stopGeneration {
            await failCoreIfCurrent(error, expectedSequence: sequence)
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
