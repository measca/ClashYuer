import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation

extension AppState {
    // MARK: - Subscriptions & Scheduler Wiring

    private func isActiveOrStartingSubscription(_ id: UUID) -> Bool {
        coreState.runningInfo?.subscriptionID == id || (coreOps.isLocked && selectedSubscriptionID == id)
    }

    @discardableResult
    func selectSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown, !coreOps.stopRequested else { return nil }
        guard id != selectedSubscriptionID, subscriptions.contains(where: { $0.id == id }) else { return nil }
        let wasStopped = !coreState.isRunning && !coreOps.isLocked
        let recovery = CoreRecoveryPoint(state: self)
        let previous = selectedSubscriptionID
        let completedStop = coreOps.completedStopGeneration
        proxySession.cancelActiveTasks()
        selectedSubscriptionID = id
        saveData()
        guard selectedInstallation != nil else { return nil }
        let allowHotReload = settings.general.hotReloadOnSubscriptionSwitch
        let closeOnHotReload = allowHotReload && settings.general.closeConnectionsOnHotReload
        let err = await performCoreStartOrSync(
            skipIfUnchanged: false,
            stopCurrentOnFailure: false,
            allowHotReload: allowHotReload,
            closeConnectionsOnHotReload: closeOnHotReload,
            showErrorToast: showErrorToast)
        if err == CoreOperationCoordinator.abortedSyncError {
            await coreOps.waitForStopCompletion()
            if !isShuttingDown, coreOps.completedStopGeneration == completedStop, selectedSubscriptionID == id
            {
                selectedSubscriptionID = coreState.runningInfo?.subscriptionID ?? previous
                saveData()
            }
            return nil
        }
        if let err, selectedSubscriptionID == id, !isShuttingDown, !coreOps.stopRequested {
            if wasStopped, coreState.runningInfo?.subscriptionID == id, let failure = await stopCore(),
                coreState.isRunning
            {
                return err + "\n" + failure
            }
            guard selectedSubscriptionID == id else { return err }
            selectedSubscriptionID = previous
            saveData()
            return await recovery.recover(after: err, in: self, restoreChangedConfig: true)
        }
        return err
    }

    static func normalizedNonEmpty(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func addRemoteSubscription(
        name: String,
        url: URL,
        userAgent: String = "",
        authorization: String? = nil,
        timeoutSeconds: Int? = nil,
        proxyRoute: SubscriptionProxyRoute = .direct,
        autoUpdateMinutes: Int = 0,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        let normalizedAuth = Self.normalizedNonEmpty(authorization)
        let normalizedAge = Self.normalizedNonEmpty(ageIdentityKey)
        let fetched = try await SourceFetcher.fetch(
            url: url, userAgent: userAgent, coreVersion: selectedInstallation?.version,
            authorization: normalizedAuth, timeoutSeconds: timeoutSeconds, proxyRoute: proxyRoute,
            runningListeners: coreState.runningInfo?.listeners,
            ageIdentityKey: normalizedAge, retainParsedMapping: false)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = Subscription(
            name: trimmedName.isEmpty ? (fetched.suggestedName ?? url.host ?? "Subscription") : trimmedName,
            kind: .remote, url: url,
            userAgent: userAgent.trimmingCharacters(in: .whitespacesAndNewlines),
            authorization: normalizedAuth, proxyRoute: proxyRoute,
            autoUpdateEnabled: autoUpdateMinutes > 0 || (fetched.recommendedIntervalMinutes ?? 0) > 0,
            autoUpdateIntervalMinutes: autoUpdateMinutes,
            recommendedIntervalMinutes: fetched.recommendedIntervalMinutes,
            timeoutSeconds: timeoutSeconds, ageIdentityKey: normalizedAge,
            enabledOverrideIDs: enabledOverrideIDs,
            usage: fetched.usage, websiteURL: fetched.websiteURL)
        guard !isShuttingDown else { throw AppError.cancelled }
        try await storage.writeSubscriptionBodyAsync(fetched.yaml, id: sub.id)
        try await appendAndAutoStartIfFirst(sub)
    }

    func addLocalSubscription(
        name: String,
        yaml: String,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        guard !isShuttingDown else { throw AppError.cancelled }
        let subID = UUID()
        try await SourceFetcher.writeValidatedLocalPayload(
            yaml, ageIdentityKey: Self.normalizedNonEmpty(ageIdentityKey), to: storage, id: subID)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = Subscription(
            id: subID,
            name: trimmedName.isEmpty ? "Local Profile" : trimmedName,
            kind: .local, enabledOverrideIDs: enabledOverrideIDs)
        try await appendAndAutoStartIfFirst(sub)
    }

    private func appendAndAutoStartIfFirst(_ sub: Subscription) async throws {
        let stopGeneration = coreOps.stopGeneration
        let autoSelectedFirst: Bool
        do {
            autoSelectedFirst = try await coreOps.settingsGate.withLock {
                guard !isShuttingDown else { throw AppError.cancelled }
                var candidate = persistableData
                let selectFirst = candidate.selectedSubscriptionID == nil
                candidate.subscriptions.append(sub)
                if selectFirst { candidate.selectedSubscriptionID = sub.id }
                // A background save from another window must include the result of this commit.
                coreOps.backgroundSaveState = .deferred
                defer {
                    let requested = coreOps.backgroundSaveState == .requested
                    coreOps.backgroundSaveState = .idle
                    if requested { saveData() }
                }
                try await storage.saveStateConfirmed(candidate)
                subscriptions.append(sub)
                if selectFirst && selectedSubscriptionID == nil { selectedSubscriptionID = sub.id }
                if selectedSubscriptionID != candidate.selectedSubscriptionID { saveData() }
                return selectFirst
            }
        } catch {
            storage.deleteSubscriptionBody(id: sub.id)
            saveData()
            throw error
        }
        guard !isShuttingDown else { return }
        if sub.effectiveAutoUpdateIntervalMinutes != nil { rescheduleSubscriptionTimerIfActive() }
        if autoSelectedFirst, selectedSubscriptionID == sub.id, selectedInstallation != nil,
            !coreState.isRunning, !coreOps.stopRequested, coreOps.stopGeneration == stopGeneration
        {
            await startCore()
        }
    }

    private enum SubscriptionCommitOutcome {
        case committed(name: String)
        case skippedOrAborted
        case syncFailed(String)
    }

    private func withSubscriptionBackupRollback(
        id: UUID, replacementYAML: String?,
        silentSync: Bool, showErrorToast: Bool,
        persistSyncErrorOnRollback: Bool,
        previousSHARequiringSync: String?,
        applyMetadata: @escaping @MainActor (_ current: inout Subscription, _ previous: Subscription) -> Void
    ) async throws -> SubscriptionCommitOutcome {
        try Task.checkCancellation()
        let recovery = CoreRecoveryPoint(state: self)
        let stopGeneration = coreOps.stopGeneration
        // The caller holds the subscription's lock until this task finishes. Editing may cancel
        // the fetch, but must never detach an in-flight core sync from its disk rollback.
        return try await Task { @MainActor in
            let backup: AppStorage.SubscriptionBackup =
                if let replacementYAML {
                    try await storage.writeSubscriptionWithBackupAsync(yaml: replacementYAML, id: id)
                } else {
                    .unchanged
                }
            guard let latestIdx = subscriptions.firstIndex(where: { $0.id == id }) else {
                storage.removeSubscriptionBackup(backup)
                if replacementYAML != nil { storage.deleteSubscriptionBody(id: id) }
                throw AppError.notFound("Subscription was deleted while updating.")
            }
            if isShuttingDown {
                try await storage.restoreSubscriptionBackupAsync(backup, id: id)
                throw AppError.cancelled
            }

            let previousRecord = subscriptions[latestIdx]
            applyMetadata(&subscriptions[latestIdx], previousRecord)
            let submitted = subscriptions[latestIdx]
            let syncError: String?
            var metadataCommitted = false
            do {
                try await coreOps.settingsGate.withLock {
                    try await storage.saveStateConfirmed(persistableData)
                }
                metadataCommitted = true
                syncError =
                    isActiveOrStartingSubscription(id)
                    ? await syncRunningCoreIfNeeded(silent: silentSync, showErrorToast: showErrorToast) : nil
            } catch {
                syncError = error.localizedDescription
            }
            let interrupted =
                metadataCommitted
                && (syncError == CoreOperationCoordinator.abortedSyncError
                    || stopGeneration != coreOps.stopGeneration
                    || coreOps.stopRequested || isShuttingDown)
            if interrupted {
                await coreOps.waitForStopCompletion()
                guard !isShuttingDown, let previousSHARequiringSync, let running = coreState.runningInfo,
                    running.subscriptionID == id, running.compiledSHA256 == previousSHARequiringSync
                else {
                    storage.removeSubscriptionBackup(backup)
                    return .skippedOrAborted
                }
            }
            if interrupted || syncError != nil {
                let syncErr = syncError ?? CoreOperationCoordinator.abortedSyncError
                do {
                    try await storage.restoreSubscriptionBackupAsync(backup, id: id)
                } catch {
                    throw AppError.storage("\(syncErr)\n\(error.localizedDescription)")
                }
                guard let rollbackIdx = subscriptions.firstIndex(where: { $0.id == id }) else {
                    return .skippedOrAborted
                }
                var restored = previousRecord.rebasingBindings(
                    from: submitted.enabledOverrideIDs, onto: subscriptions[rollbackIdx], in: overrides)
                restored.selectedNodes = subscriptions[rollbackIdx].selectedNodes
                if persistSyncErrorOnRollback && metadataCommitted && !interrupted {
                    restored.lastError = syncErr
                }
                subscriptions[rollbackIdx] = restored
                var failure = syncErr
                var rollbackSaveFailed = false
                do {
                    try await coreOps.settingsGate.withLock {
                        try await storage.saveStateConfirmed(persistableData)
                    }
                } catch {
                    rollbackSaveFailed = true
                    if error.localizedDescription != syncErr { failure += "\n" + error.localizedDescription }
                }
                if metadataCommitted && !interrupted {
                    failure = await recovery.recover(after: failure, in: self, restoreChangedConfig: true)
                }
                if !metadataCommitted || rollbackSaveFailed { throw AppError.storage(failure) }
                if interrupted { throw CancellationError() }
                if stopGeneration != coreOps.stopGeneration || isShuttingDown {
                    return .skippedOrAborted
                }
                return .syncFailed(failure)
            }
            storage.removeSubscriptionBackup(backup)
            return .committed(name: submitted.name)
        }.value
    }

    func updateSubscription(
        _ updated: Subscription, localYAML: String? = nil, originalBindingIDs: [UUID]? = nil
    ) async throws {
        guard let initialRecord = subscriptions.first(where: { $0.id == updated.id }) else {
            throw AppError.notFound("Subscription not found.")
        }
        func needsRefetch(from current: Subscription) -> Bool {
            updated.kind == .remote && localYAML == nil
                && (current.url != updated.url || current.authorization != updated.authorization
                    || current.userAgent != updated.userAgent
                    || current.ageIdentityKey != updated.ageIdentityKey)
        }
        if localYAML != nil || needsRefetch(from: initialRecord) {
            subscriptionScheduler.cancelRefresh(id: updated.id)
        }
        try await subscriptionScheduler.withSubscriptionLock(updated.id) {
            guard let current = subscriptions.first(where: { $0.id == updated.id }) else {
                throw AppError.notFound("Subscription was deleted while updating.")
            }
            if current.inlineOverrideYAML != updated.inlineOverrideYAML {
                try storage.requireReadableInlineOverride(for: updated.id)
            }
            try await commitUpdatedSubscription(
                updated, bindingBase: originalBindingIDs ?? initialRecord.enabledOverrideIDs,
                current: current,
                localYAML: localYAML, remoteFetchParamsChanged: needsRefetch(from: current))
        }
    }

    private func commitUpdatedSubscription(
        _ updated: Subscription, bindingBase: [UUID], current: Subscription, localYAML: String?,
        remoteFetchParamsChanged: Bool
    ) async throws {
        let targetID = updated.id
        defer { coreOps.clearValidatedCompileIfMatching(subscriptionID: targetID) }
        let inlineYAML = updated.inlineOverrideYAML
        let inlineTrimmed = inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines)
        let isActiveOrStartingSub = isActiveOrStartingSubscription(updated.id)
        let needAST = isActiveOrStartingSub && selectedInstallation != nil
        let orderedIDs = orderedEnabledOverrideIDs(
            for: updated.rebasingBindings(from: bindingBase, onto: current, in: overrides))
        let ageKey = updated.ageIdentityKey
        let storageRef = storage

        var remoteFetched: FetchedSubscription?
        if remoteFetchParamsChanged {
            guard let remoteURL = updated.url else {
                throw AppError.invalidInput("Subscription URL cannot be empty.")
            }
            if !inlineTrimmed.isEmpty { _ = try YAMLCodec.parseOptionalMapping(inlineYAML) }
            remoteFetched = try await SourceFetcher.fetch(
                url: remoteURL, userAgent: updated.userAgent,
                coreVersion: selectedInstallation?.version,
                authorization: updated.authorization, timeoutSeconds: updated.timeoutSeconds,
                proxyRoute: updated.proxyRoute,
                runningListeners: coreState.runningInfo?.listeners,
                ageIdentityKey: ageKey, retainParsedMapping: needAST)
        }

        let hasReplacement = localYAML != nil || remoteFetched != nil
        let fetchedSnapshot = remoteFetched

        let (candidateYAML, parsedCandidate, candidateOverrides): (String, YAMLMapping?, [String]) =
            try await Task.detached(priority: .userInitiated) {
                if !inlineTrimmed.isEmpty { _ = try YAMLCodec.parseOptionalMapping(inlineYAML) }
                var loadedOverrides: [String] = []
                if needAST {
                    try storageRef.requireReadableInlineOverride(for: targetID)
                    loadedOverrides = try orderedIDs.map { try storageRef.readRequiredOverrideBody(id: $0) }
                    if !inlineTrimmed.isEmpty { loadedOverrides.append(inlineYAML) }
                }
                if let fetchedSnapshot {
                    return (fetchedSnapshot.yaml, fetchedSnapshot.parsedMapping, loadedOverrides)
                }
                if let localYAML {
                    let decoded = try SourceFetcher.decodeValidatedLocalPayload(
                        localYAML, retainParsedMapping: needAST)
                    return (decoded.yaml, decoded.parsedMapping, needAST ? loadedOverrides : [])
                }
                let existingRaw = needAST ? try storageRef.readSubscriptionBody(id: targetID) : ""
                return (existingRaw, nil, loadedOverrides)
            }.value

        var previousSHARequiringSync: String?
        if isActiveOrStartingSub, let install = selectedInstallation, !candidateYAML.isEmpty {
            previousSHARequiringSync = try await prevalidateAndCacheCandidate(
                installation: install,
                subscriptionID: updated.id,
                subscriptionYAML: candidateYAML,
                preparsedSubscription: parsedCandidate,
                overrideYAMLs: candidateOverrides,
                settings: settings)
        }

        guard !isShuttingDown else { throw AppError.cancelled }
        guard subscriptions.contains(where: { $0.id == updated.id }) else {
            throw AppError.notFound("Subscription was deleted while updating.")
        }

        let outcome = try await withSubscriptionBackupRollback(
            id: targetID,
            replacementYAML: hasReplacement ? candidateYAML : nil,
            silentSync: false,
            showErrorToast: false,
            persistSyncErrorOnRollback: false,
            previousSHARequiringSync: previousSHARequiringSync
        ) { current, previousRecord in
            var record = updated.rebasingBindings(from: bindingBase, onto: previousRecord, in: self.overrides)
            if record.kind == .local { record.ageIdentityKey = nil }
            record.selectedNodes = previousRecord.selectedNodes
            if let fetchedSnapshot {
                record.updatedAt = Date()
                record.lastError = nil
                record.usage = fetchedSnapshot.usage
                record.websiteURL = fetchedSnapshot.websiteURL
                record.recommendedIntervalMinutes = fetchedSnapshot.recommendedIntervalMinutes
            } else {
                record.recommendedIntervalMinutes =
                    previousRecord.recommendedIntervalMinutes ?? record.recommendedIntervalMinutes
                if previousRecord.updatedAt > record.updatedAt {
                    record.updatedAt = previousRecord.updatedAt
                    record.usage = previousRecord.usage
                    record.websiteURL = previousRecord.websiteURL ?? record.websiteURL
                    record.lastError = previousRecord.lastError
                }
                if hasReplacement {
                    record.updatedAt = Date()
                    record.lastError = nil
                }
            }
            current = record
        }
        defer { rescheduleSubscriptionTimerIfActive() }
        if case .committed = outcome, fetchedSnapshot != nil {
            subscriptionScheduler.recordSuccess(id: targetID)
        }
        if case .syncFailed(let syncErr) = outcome {
            if fetchedSnapshot != nil { subscriptionScheduler.recordFailure(id: targetID) }
            throw AppError.coreProcessFailed(syncErr)
        }
    }

    @discardableResult
    func refreshSubscription(
        _ id: UUID, notifyError: Bool = true, showErrorToast: Bool = true,
        showSuccessToast: Bool = true,
        fromScheduler: Bool = false
    ) async -> String? {
        guard !isShuttingDown, !refreshingSubscriptionIDs.contains(id) else { return nil }
        guard let sub = subscriptions.first(where: { $0.id == id }) else { return nil }
        guard sub.kind != .local || !fromScheduler else { return nil }
        if notifyError { lastError = nil }
        refreshingSubscriptionIDs.insert(id)
        defer {
            refreshingSubscriptionIDs.remove(id)
            coreOps.clearValidatedCompileIfMatching(subscriptionID: id)
        }
        return await subscriptionScheduler.runTrackedRefresh(id: id) { [weak self] in
            guard let self else { return nil }
            do {
                return try await subscriptionScheduler.withSubscriptionLock(id) {
                    guard !isShuttingDown, let current = subscriptions.first(where: { $0.id == id }) else {
                        return nil
                    }
                    if fromScheduler && !subscriptionScheduler.isDue(current) { return nil }
                    if current.kind == .local {
                        return await reloadLocalSubscription(
                            id, notifyError: notifyError, showErrorToast: showErrorToast,
                            showSuccessToast: showSuccessToast)
                    }
                    guard let url = current.url else { return nil }
                    return await executeRefreshSubscription(
                        id, initialSub: current, url: url, notifyError: notifyError,
                        showErrorToast: showErrorToast, showSuccessToast: showSuccessToast,
                        fromScheduler: fromScheduler)
                }
            } catch { return nil }  // Only gate acquisition can throw here, on cancellation.
        }
    }

    private func reloadLocalSubscription(
        _ id: UUID, notifyError: Bool, showErrorToast: Bool, showSuccessToast: Bool
    ) async -> String? {
        do {
            guard let sub = subscriptions.first(where: { $0.id == id }) else { return nil }
            let isActive = isActiveOrStartingSubscription(id)
            let needAST = isActive && selectedInstallation != nil
            let storageRef = storage
            let (body, parsed): (String, YAMLMapping?) = try await Task.detached(priority: .userInitiated) {
                let raw = try storageRef.readSubscriptionBody(id: id)
                if needAST { return (raw, try YAMLCodec.parseMapping(raw)) }
                try YAMLCodec.validateMapping(raw)
                return (raw, nil)
            }.value

            if isActive, let install = selectedInstallation {
                let candidateOverrides = try await loadEffectiveOverrideYAMLsAsync(for: sub)
                try await prevalidateAndCacheCandidate(
                    installation: install, subscriptionID: id, subscriptionYAML: body,
                    preparsedSubscription: parsed, overrideYAMLs: candidateOverrides, settings: settings)
            }
            guard !isShuttingDown, let idx = subscriptions.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            subscriptions[idx].updatedAt = Date()
            subscriptions[idx].lastError = nil
            let updatedName = subscriptions[idx].name
            saveData()

            if isActiveOrStartingSubscription(id),
                let syncErr = await syncRunningCoreIfNeeded(
                    silent: !notifyError, showErrorToast: showErrorToast)
            {
                if let failIdx = subscriptions.firstIndex(where: { $0.id == id }),
                    syncErr != CoreOperationCoordinator.abortedSyncError
                {
                    subscriptions[failIdx].lastError = syncErr
                    saveData()
                }
                return syncErr == CoreOperationCoordinator.abortedSyncError ? nil : syncErr
            }
            appendLog(.info, "Reloaded local subscription '\(updatedName)'.")
            if notifyError && showSuccessToast {
                showToast(tr("已重新加载「\(updatedName)」", "Reloaded '\(updatedName)'."))
            }
            return nil
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let idx = subscriptions.firstIndex(where: { $0.id == id }) {
                subscriptions[idx].lastError = msg
                saveData()
            }
            if notifyError { return reportError(error, showToast: showErrorToast) }
            appendLog(.error, msg)
            return msg
        }
    }

    private func executeRefreshSubscription(
        _ id: UUID,
        initialSub sub: Subscription,
        url: URL,
        notifyError: Bool,
        showErrorToast: Bool,
        showSuccessToast: Bool,
        fromScheduler: Bool
    ) async -> String? {
        var beganCommit = false
        do {
            let isRunningActive = isActiveOrStartingSubscription(id) && selectedInstallation != nil
            let fetched = try await SourceFetcher.fetch(
                url: url,
                userAgent: sub.userAgent,
                coreVersion: selectedInstallation?.version,
                authorization: sub.authorization,
                timeoutSeconds: sub.timeoutSeconds,
                proxyRoute: sub.proxyRoute,
                runningListeners: coreState.runningInfo?.listeners,
                ageIdentityKey: sub.ageIdentityKey,
                retainParsedMapping: isRunningActive)

            guard !isShuttingDown, !Task.isCancelled,
                let currentSub = subscriptions.first(where: { $0.id == id }), currentSub.url == url
            else { return nil }

            var previousSHARequiringSync: String?
            if isActiveOrStartingSubscription(id), let install = selectedInstallation {
                let candidateOverrides = try await loadEffectiveOverrideYAMLsAsync(for: currentSub)
                previousSHARequiringSync = try await prevalidateAndCacheCandidate(
                    installation: install, subscriptionID: id, subscriptionYAML: fetched.yaml,
                    preparsedSubscription: fetched.parsedMapping, overrideYAMLs: candidateOverrides,
                    settings: settings)
            }

            guard !isShuttingDown, !Task.isCancelled,
                let verifySub = subscriptions.first(where: { $0.id == id }), verifySub.url == url
            else { return nil }

            beganCommit = true
            let outcome = try await withSubscriptionBackupRollback(
                id: id,
                replacementYAML: fetched.yaml,
                silentSync: !notifyError,
                showErrorToast: showErrorToast,
                persistSyncErrorOnRollback: true,
                previousSHARequiringSync: previousSHARequiringSync
            ) { current, _ in
                current.updatedAt = Date()
                current.lastError = nil
                if let usage = fetched.usage { current.usage = usage }
                if let website = fetched.websiteURL { current.websiteURL = website }
                if let interval = fetched.recommendedIntervalMinutes {
                    current.recommendedIntervalMinutes = interval
                }
            }
            switch outcome {
            case .skippedOrAborted:
                return nil
            case .syncFailed(let syncError):
                subscriptionScheduler.recordFailure(id: id)
                if !fromScheduler { rescheduleSubscriptionTimerIfActive() }
                return syncError
            case .committed(let updatedName):
                subscriptionScheduler.recordSuccess(id: id)
                appendLog(.info, "Refreshed subscription '\(updatedName)'.")
                if !fromScheduler { rescheduleSubscriptionTimerIfActive() }
                if notifyError && showSuccessToast {
                    showToast(tr("已刷新「\(updatedName)」", "Refreshed '\(updatedName)'."))
                }
                return nil
            }
        } catch {
            if error is CancellationError || (!beganCommit && Task.isCancelled)
                || (error as? URLError)?.code == .cancelled
                || isShuttingDown || !subscriptions.contains(where: { $0.id == id })
            {
                return nil
            }
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            subscriptionScheduler.recordFailure(id: id)
            if let currentIndex = subscriptions.firstIndex(where: { $0.id == id }) {
                subscriptions[currentIndex].lastError = msg
                saveData()
            }
            if !fromScheduler { rescheduleSubscriptionTimerIfActive() }
            if notifyError { return reportError(error, showToast: showErrorToast) }
            appendLog(.error, msg)
            return msg
        }
    }

    @discardableResult
    func refreshAllSubscriptions(
        notifyError: Bool = true,
        showErrorToast: Bool = true,
        showSuccessToast: Bool = true
    ) async -> String? {
        let remoteTargets = subscriptions.filter { $0.kind == .remote }.map { (id: $0.id, name: $0.name) }
        let combined = await SubscriptionScheduler.runBoundedBatch(targets: remoteTargets) {
            [weak self] id in
            await self?.refreshSubscription(
                id, notifyError: notifyError, showErrorToast: showErrorToast,
                showSuccessToast: showSuccessToast)
        }
        if let combined, notifyError { lastError = combined }
        return combined
    }

    @discardableResult
    func deleteSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        subscriptionScheduler.cancelRefresh(id: id)
        return try? await subscriptionScheduler.withSubscriptionLock(id) {
            await removeSubscription(id, showErrorToast: showErrorToast)
        }
    }

    private func removeSubscription(_ id: UUID, showErrorToast: Bool) async -> String? {
        let wasRunningThisSub = coreState.runningInfo?.subscriptionID == id
        if coreOps.isLocked && isActiveOrStartingSubscription(id) { return nil }
        if wasRunningThisSub, subscriptions.allSatisfy({ $0.id == id }), let stopError = await stopCore() {
            return stopError
        }
        let generation = coreOps.stopGeneration
        do {
            try await coreOps.settingsGate.withLock {
                guard !isShuttingDown,
                    !isActiveOrStartingSubscription(id)
                        || (!coreOps.isLocked && wasRunningThisSub && subscriptions.count > 1)
                else { throw AppError.cancelled }
                guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { return }
                let removed = subscriptions.remove(at: index)
                let wasSelected = selectedSubscriptionID == id
                if wasSelected { selectedSubscriptionID = subscriptions.first?.id }
                let replacement = selectedSubscriptionID
                do { try await storage.saveStateConfirmed(persistableData, deletingSubscription: id) } catch {
                    subscriptions.insert(removed, at: min(index, subscriptions.count))
                    if wasSelected && selectedSubscriptionID == replacement { selectedSubscriptionID = id }
                    saveData()
                    throw error
                }
            }
        } catch {
            var message = error.localizedDescription
            if wasRunningThisSub, !coreState.isRunning, !coreOps.stopRequested, !isShuttingDown,
                generation == coreOps.stopGeneration, selectedSubscriptionID == id,
                let restartError = await startCore(showErrorToast: false)
            {
                message += "\n" + restartError
            }
            return reportError(AppError.storage(message), showToast: showErrorToast)
        }
        subscriptionScheduler.removeSubscriptionState(id: id)
        rescheduleSubscriptionTimerIfActive()

        await coreOps.waitForStopCompletion()
        guard wasRunningThisSub, selectedSubscriptionID != nil,
            coreState.runningInfo?.subscriptionID == id, !isShuttingDown
        else { return nil }
        let err = await performCoreStartOrSync(
            skipIfUnchanged: false, stopCurrentOnFailure: true, showErrorToast: showErrorToast)
        return err == CoreOperationCoordinator.abortedSyncError ? nil : err
    }

    private func refreshDueSubscription(_ id: UUID) async {
        _ = await refreshSubscription(
            id, notifyError: false, showErrorToast: false, showSuccessToast: false, fromScheduler: true)
    }

    func startSubscriptionScheduler() {
        subscriptionScheduler.start(
            subscriptionsProvider: { [weak self] in self?.subscriptions ?? [] },
            isShuttingDown: { [weak self] in self?.isShuttingDown ?? true },
            refreshDue: { [weak self] id in await self?.refreshDueSubscription(id) })
    }

    func rescheduleSubscriptionTimerIfActive() {
        subscriptionScheduler.reschedule(
            subscriptionsProvider: { [weak self] in self?.subscriptions ?? [] },
            isShuttingDown: { [weak self] in self?.isShuttingDown ?? true },
            refreshDue: { [weak self] id in await self?.refreshDueSubscription(id) })
    }

    // MARK: - Candidate Prevalidation & Staged Overrides Commit

    /// Returns the running config's fingerprint when the candidate still needs to be applied.
    @discardableResult
    func prevalidateAndCacheCandidate(
        installation: CoreInstallation, subscriptionID: UUID, subscriptionYAML: String,
        preparsedSubscription: YAMLMapping? = nil, overrideYAMLs: [String], settings: AppSettings
    ) async throws -> String? {
        let ipv6Hint: Bool? =
            settings.tunEnabled
            ? await Task.detached(priority: .userInitiated) { MihomoTunIPv6.available() }.value
            : nil
        let compiled = try await coreManager.validateCandidate(
            installation: installation, subscriptionID: subscriptionID, runningInfo: coreState.runningInfo,
            subscriptionYAML: subscriptionYAML, preparsedSubscription: preparsedSubscription,
            overrideYAMLs: overrideYAMLs, settings: settings, ipv6Available: ipv6Hint)
        if coreState.isRunning || coreOps.isLocked {
            coreOps.pendingValidatedCompile = ValidatedCompileCache(
                installationID: installation.id, subscriptionID: subscriptionID,
                subscriptionYAMLSHA256: AppStorage.sha256Hex(subscriptionYAML),
                overrideYAMLs: overrideYAMLs, settings: settings, ipv6Available: ipv6Hint, compiled: compiled)
        }
        guard let running = coreState.runningInfo, running.subscriptionID == subscriptionID,
            !CoreManager.matchesRunningConfig(
                running, compiled: compiled, installation: installation, subscriptionID: subscriptionID)
        else { return nil }
        return running.compiledSHA256
    }

    func orderedEnabledOverrideIDs(
        for subscription: Subscription,
        globalIDs: [UUID]? = nil,
        knownIDs: Set<UUID>? = nil
    ) -> [UUID] {
        let valid = knownIDs ?? Set(overrides.map(\.id))
        let globals = globalIDs ?? resolvedGlobalOverrideIDs
        var seen: Set<UUID> = []
        return (globals + subscription.enabledOverrideIDs).filter {
            valid.contains($0) && seen.insert($0).inserted
        }
    }

    func loadEffectiveOverrideYAMLsAsync(for subscription: Subscription) async throws -> [String] {
        let orderedIDs = orderedEnabledOverrideIDs(for: subscription)
        let inlineYAML = subscription.inlineOverrideYAML
        let storageRef = storage
        return try await Task.detached(priority: .userInitiated) {
            try storageRef.requireReadableInlineOverride(for: subscription.id)
            var yamls = try orderedIDs.map { try storageRef.readRequiredOverrideBody(id: $0) }
            if !inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                yamls.append(inlineYAML)
            }
            return yamls
        }.value
    }
}
