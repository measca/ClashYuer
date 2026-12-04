import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation

enum SubscriptionRefreshTrigger: Equatable, Sendable {
    case manual, scheduled
}

enum SubscriptionRefreshOutcome: Equatable, Sendable {
    case updated, skipped, cancelled
    case failed(String)

    var error: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

extension AppState {
    // MARK: - Subscriptions & Scheduler Wiring

    private func isActiveOrStartingSubscription(_ id: UUID) -> Bool {
        coreState.runningInfo?.subscriptionID == id || (coreOps.isLocked && selectedSubscriptionID == id)
    }

    @discardableResult
    func selectSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown, !coreOps.stopRequested else { return nil }
        guard id != selectedSubscriptionID, subscriptions.contains(where: { $0.id == id }) else { return nil }
        proxySession.cancelActiveTasks()
        selectedSubscriptionID = id
        saveData()
        guard selectedInstallation != nil else { return nil }
        let allowHotReload = settings.general.hotReloadOnSubscriptionSwitch
        let error = await performCoreStartOrSync(
            skipIfUnchanged: false,
            allowHotReload: allowHotReload,
            closeConnectionsOnHotReload: allowHotReload && settings.general.closeConnectionsOnHotReload,
            showErrorToast: showErrorToast)
        return error == CoreOperationCoordinator.abortedSyncError ? nil : error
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
        case cancelled
        case syncFailed(String)
    }

    private func commitSubscriptionChange(
        id: UUID, replacementYAML: String?,
        silentSync: Bool, showErrorToast: Bool,
        applyMetadata: @escaping @MainActor (_ current: inout Subscription, _ previous: Subscription) -> Void
    ) async throws -> SubscriptionCommitOutcome {
        try Task.checkCancellation()
        let stopGeneration = coreOps.stopGeneration
        // The subscription lock stays held through disk confirmation and core synchronization.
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
            do {
                try await coreOps.settingsGate.withLock {
                    try await storage.saveStateConfirmed(persistableData)
                }
            } catch {
                let failure = error.localizedDescription
                do {
                    try await storage.restoreSubscriptionBackupAsync(backup, id: id)
                    if let index = subscriptions.firstIndex(where: { $0.id == id }) {
                        var restored = previousRecord.rebasingBindings(
                            from: submitted.enabledOverrideIDs, onto: subscriptions[index], in: overrides)
                        restored.selectedNodes = subscriptions[index].selectedNodes
                        subscriptions[index] = restored
                        try await coreOps.settingsGate.withLock {
                            try await storage.saveStateConfirmed(persistableData)
                        }
                    }
                } catch {
                    throw AppError.storage([failure, error.localizedDescription].joined(separator: "\n"))
                }
                throw AppError.storage(failure)
            }

            storage.removeSubscriptionBackup(backup)
            guard !isShuttingDown, !coreOps.stopRequested, stopGeneration == coreOps.stopGeneration else {
                return .cancelled
            }
            if isActiveOrStartingSubscription(id),
                let error = await syncRunningCoreIfNeeded(
                    silent: silentSync, showErrorToast: showErrorToast)
            {
                if error == CoreOperationCoordinator.abortedSyncError { return .cancelled }
                if let index = subscriptions.firstIndex(where: { $0.id == id }) {
                    subscriptions[index].lastError = error
                    saveData()
                }
                return .syncFailed(error)
            }
            guard !isShuttingDown, stopGeneration == coreOps.stopGeneration else { return .cancelled }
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

        if isActiveOrStartingSub, let install = selectedInstallation, !candidateYAML.isEmpty {
            try await prevalidateAndCacheCandidate(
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

        let outcome = try await commitSubscriptionChange(
            id: targetID,
            replacementYAML: hasReplacement ? candidateYAML : nil,
            silentSync: false,
            showErrorToast: false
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
        _ id: UUID, trigger: SubscriptionRefreshTrigger = .manual
    ) async -> SubscriptionRefreshOutcome {
        guard !isShuttingDown, !Task.isCancelled else { return .cancelled }
        guard !refreshingSubscriptionIDs.contains(id),
            let sub = subscriptions.first(where: { $0.id == id }),
            sub.kind != .local || trigger == .manual
        else { return .skipped }
        refreshingSubscriptionIDs.insert(id)
        defer {
            refreshingSubscriptionIDs.remove(id)
            coreOps.clearValidatedCompileIfMatching(subscriptionID: id)
        }
        return await subscriptionScheduler.runTrackedRefresh(id: id) { [weak self] in
            guard let self else { return .cancelled }
            do {
                return try await subscriptionScheduler.withSubscriptionLock(id) {
                    guard !isShuttingDown, !Task.isCancelled else { return .cancelled }
                    guard let current = subscriptions.first(where: { $0.id == id }) else { return .skipped }
                    if trigger == .scheduled && !subscriptionScheduler.isDue(current) { return .skipped }
                    if current.kind == .local {
                        return await reloadLocalSubscription(id)
                    }
                    guard let url = current.url else { return .skipped }
                    return await executeRefreshSubscription(
                        id, initialSub: current, url: url, trigger: trigger)
                }
            } catch {
                return .cancelled
            }
        }
    }

    private func reloadLocalSubscription(_ id: UUID) async -> SubscriptionRefreshOutcome {
        let sequence = coreOps.lastStateSequence
        let stopGeneration = coreOps.stopGeneration
        do {
            guard let sub = subscriptions.first(where: { $0.id == id }) else { return .skipped }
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
            guard !isShuttingDown, !Task.isCancelled, coreOps.stopGeneration == stopGeneration else {
                return .cancelled
            }
            guard let idx = subscriptions.firstIndex(where: { $0.id == id }) else { return .skipped }
            subscriptions[idx].updatedAt = Date()
            subscriptions[idx].lastError = nil
            let updatedName = subscriptions[idx].name
            saveData()

            if isActiveOrStartingSubscription(id),
                let syncErr = await syncRunningCoreIfNeeded(showErrorToast: false)
            {
                if let failIdx = subscriptions.firstIndex(where: { $0.id == id }),
                    syncErr != CoreOperationCoordinator.abortedSyncError
                {
                    subscriptions[failIdx].lastError = syncErr
                    saveData()
                }
                return syncErr == CoreOperationCoordinator.abortedSyncError ? .cancelled : .failed(syncErr)
            }
            guard !isShuttingDown, !Task.isCancelled, coreOps.stopGeneration == stopGeneration else {
                return .cancelled
            }
            appendLog(.info, "Reloaded local subscription '\(updatedName)'.")
            return .updated
        } catch {
            if error is CancellationError || (error as? AppError) == .cancelled || Task.isCancelled {
                return .cancelled
            }
            let activeFailure =
                coreState.runningInfo?.subscriptionID == id && selectedSubscriptionID == id
                && stopGeneration == coreOps.stopGeneration && sequence == coreOps.lastStateSequence
            let msg =
                activeFailure
                ? await failCoreIfCurrent(error, expectedSequence: sequence)
                : (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let idx = subscriptions.firstIndex(where: { $0.id == id }) {
                subscriptions[idx].lastError = msg
                saveData()
            }
            if !activeFailure { appendLog(.error, msg) }
            return msg == CoreOperationCoordinator.abortedSyncError ? .cancelled : .failed(msg)
        }
    }

    private func executeRefreshSubscription(
        _ id: UUID,
        initialSub sub: Subscription,
        url: URL,
        trigger: SubscriptionRefreshTrigger
    ) async -> SubscriptionRefreshOutcome {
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

            guard !isShuttingDown, !Task.isCancelled else { return .cancelled }
            guard let currentSub = subscriptions.first(where: { $0.id == id }), currentSub.url == url
            else { return .skipped }

            if isActiveOrStartingSubscription(id), let install = selectedInstallation {
                let candidateOverrides = try await loadEffectiveOverrideYAMLsAsync(for: currentSub)
                try await prevalidateAndCacheCandidate(
                    installation: install, subscriptionID: id, subscriptionYAML: fetched.yaml,
                    preparsedSubscription: fetched.parsedMapping, overrideYAMLs: candidateOverrides,
                    settings: settings)
            }

            guard !isShuttingDown, !Task.isCancelled else { return .cancelled }
            guard subscriptions.first(where: { $0.id == id })?.url == url else { return .skipped }

            beganCommit = true
            let outcome = try await commitSubscriptionChange(
                id: id,
                replacementYAML: fetched.yaml,
                silentSync: trigger == .scheduled,
                showErrorToast: false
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
            case .cancelled:
                return .cancelled
            case .syncFailed(let syncError):
                subscriptionScheduler.recordFailure(id: id)
                if trigger == .manual { rescheduleSubscriptionTimerIfActive() }
                return .failed(syncError)
            case .committed(let updatedName):
                subscriptionScheduler.recordSuccess(id: id)
                appendLog(.info, "Refreshed subscription '\(updatedName)'.")
                if trigger == .manual { rescheduleSubscriptionTimerIfActive() }
                return .updated
            }
        } catch {
            if error is CancellationError || (error as? AppError) == .cancelled
                || (!beganCommit && Task.isCancelled)
                || (error as? URLError)?.code == .cancelled
                || isShuttingDown || !subscriptions.contains(where: { $0.id == id })
            {
                return .cancelled
            }
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            subscriptionScheduler.recordFailure(id: id)
            if let currentIndex = subscriptions.firstIndex(where: { $0.id == id }) {
                subscriptions[currentIndex].lastError = msg
                saveData()
            }
            if trigger == .manual { rescheduleSubscriptionTimerIfActive() }
            appendLog(.error, msg)
            return .failed(msg)
        }
    }

    @discardableResult
    func refreshAllSubscriptions() async -> SubscriptionRefreshOutcome {
        let remoteTargets = subscriptions.filter { $0.kind == .remote }.map { (id: $0.id, name: $0.name) }
        var presentedFailure: String?
        let result = await SubscriptionScheduler.runBoundedBatch(targets: remoteTargets) { [weak self] id in
            guard let self else { return .cancelled }
            let outcome = await self.refreshSubscription(id)
            if let message = outcome.error, self.isPresentedCoreFailure(message) {
                presentedFailure = message
                return .cancelled
            }
            return outcome
        }
        if let presentedFailure, result.error == nil { return .failed(presentedFailure) }
        return result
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
            return reportError(error, showToast: showErrorToast)
        }
        subscriptionScheduler.removeSubscriptionState(id: id)
        rescheduleSubscriptionTimerIfActive()

        await coreOps.waitForStopCompletion()
        guard wasRunningThisSub, selectedSubscriptionID != nil,
            coreState.runningInfo?.subscriptionID == id, !isShuttingDown
        else { return nil }
        let err = await performCoreStartOrSync(
            skipIfUnchanged: false, showErrorToast: showErrorToast)
        return err == CoreOperationCoordinator.abortedSyncError ? nil : err
    }

    private func refreshDueSubscription(_ id: UUID) async {
        _ = await refreshSubscription(id, trigger: .scheduled)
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

    func prevalidateAndCacheCandidate(
        installation: CoreInstallation, subscriptionID: UUID, subscriptionYAML: String,
        preparsedSubscription: YAMLMapping? = nil, overrideYAMLs: [String], settings: AppSettings
    ) async throws {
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
    }

    func orderedEnabledOverrideIDs(
        for subscription: Subscription,
        globalIDs: [UUID]? = nil,
        knownIDs: Set<UUID>? = nil
    ) -> [UUID] {
        let valid = knownIDs ?? Set(overrides.map(\.id))
        let globals = globalIDs ?? globalOverrideIDs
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
