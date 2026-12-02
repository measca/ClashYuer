import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation

extension AppState {
    // MARK: - Subscriptions & Transactional Overrides

    private func isActiveOrStartingSubscription(_ id: UUID) -> Bool {
        coreState.runningInfo?.subscriptionID == id || (coreOps.isLocked && selectedSubscriptionID == id)
    }

    @discardableResult
    func selectSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown, !coreOps.stopRequested else { return nil }
        guard id != selectedSubscriptionID, subscriptions.contains(where: { $0.id == id }) else { return nil }
        let previous = selectedSubscriptionID
        cancelActiveLatencyTasks()
        selectedSubscriptionID = id
        saveData()
        guard selectedInstallation != nil else { return nil }
        let allowHotReload = generalSettings.hotReloadOnSubscriptionSwitch
        let closeOnHotReload = allowHotReload && generalSettings.closeConnectionsOnHotReload
        let err = await performCoreStartOrSync(
            skipIfUnchanged: false,
            stopCurrentOnFailure: false,
            allowHotReload: allowHotReload,
            closeConnectionsOnHotReload: closeOnHotReload,
            showErrorToast: showErrorToast)
        if err == CoreOperationCoordinator.abortedSyncError {
            if !isShuttingDown, !coreOps.stopRequested, selectedSubscriptionID == id {
                selectedSubscriptionID = coreState.runningInfo?.subscriptionID ?? previous
                saveData()
            }
            return nil
        }
        if err != nil, selectedSubscriptionID == id {
            if let runningSub = coreState.runningInfo?.subscriptionID {
                if runningSub != id {
                    selectedSubscriptionID = previous
                    saveData()
                }
            } else if let previous, previous != id, !isShuttingDown, !coreOps.stopRequested {
                selectedSubscriptionID = previous
                saveData()
                _ = await performCoreStartOrSync(
                    skipIfUnchanged: false, stopCurrentOnFailure: false, showErrorToast: false)
            }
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
            url: url,
            userAgent: userAgent,
            coreVersion: selectedInstallation?.version,
            authorization: normalizedAuth,
            timeoutSeconds: timeoutSeconds,
            proxyRoute: proxyRoute,
            runningListeners: coreState.runningInfo?.listeners,
            ageIdentityKey: normalizedAge,
            retainParsedMapping: false)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = Subscription(
            name: trimmedName.isEmpty ? (fetched.suggestedName ?? url.host ?? "Subscription") : trimmedName,
            kind: .remote,
            url: url,
            userAgent: userAgent.trimmingCharacters(in: .whitespacesAndNewlines),
            authorization: normalizedAuth,
            proxyRoute: proxyRoute,
            autoUpdateEnabled: autoUpdateMinutes > 0 || (fetched.recommendedIntervalMinutes ?? 0) > 0,
            autoUpdateIntervalMinutes: autoUpdateMinutes,
            recommendedIntervalMinutes: fetched.recommendedIntervalMinutes,
            timeoutSeconds: timeoutSeconds,
            ageIdentityKey: normalizedAge,
            enabledOverrideIDs: enabledOverrideIDs,
            updatedAt: Date(),
            usage: fetched.usage,
            websiteURL: fetched.websiteURL)
        try await storage.writeSubscriptionBodyAsync(fetched.yaml, id: sub.id)
        try await appendAndAutoStartIfFirst(sub)
    }

    func addLocalSubscription(
        name: String,
        yaml: String,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        try await addLocalSubscription(
            name: name, data: Data(yaml.utf8),
            ageIdentityKey: ageIdentityKey, enabledOverrideIDs: enabledOverrideIDs)
    }

    func addLocalSubscription(
        name: String,
        data: Data,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        let isEncrypted = AgeDecryptor.isEncrypted(data)
        let maxWire = isEncrypted ? 22 * 1024 * 1024 : YAMLCodec.maxBytes
        guard data.count <= maxWire else {
            throw AppError.invalidInput(
                isEncrypted
                    ? "Encrypted subscription file exceeds 22 MB limit."
                    : "Subscription file exceeds 16 MB limit.")
        }
        let normalizedAge = Self.normalizedNonEmpty(ageIdentityKey)
        let storageRef = storage
        let subID = UUID()
        try await Task.detached(priority: .userInitiated) {
            try storageRef.ensureDirectories()
            if !isEncrypted {
                guard let plain = String(data: data, encoding: .utf8) else {
                    throw AppError.decryption("Subscription payload is not valid UTF-8.")
                }
                try YAMLCodec.validateMapping(plain)
                try storageRef.writeSubscriptionBody(plain, id: subID)
            } else {
                let destURL = storageRef.subscriptionFileURL(id: subID)
                try AgeDecryptor.decryptToFileIfNeeded(data, identityKey: normalizedAge, to: destURL)
                do {
                    try YAMLCodec.validateMapping(try storageRef.readSubscriptionBody(id: subID))
                } catch {
                    storageRef.deleteSubscriptionBody(id: subID)
                    throw error
                }
            }
        }.value
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = Subscription(
            id: subID,
            name: trimmedName.isEmpty ? "Local Profile" : trimmedName,
            kind: .local,
            ageIdentityKey: nil,
            enabledOverrideIDs: enabledOverrideIDs,
            updatedAt: Date())
        try await appendAndAutoStartIfFirst(sub)
    }

    private func appendAndAutoStartIfFirst(_ sub: Subscription) async throws {
        subscriptions.append(sub)
        let autoSelectedFirst = selectedSubscriptionID == nil
        if autoSelectedFirst { selectedSubscriptionID = sub.id }
        saveData()
        if sub.effectiveAutoUpdateIntervalMinutes != nil {
            rescheduleSubscriptionTimerIfActive()
        }
        if autoSelectedFirst, selectedInstallation != nil, !coreState.isRunning {
            await startCore()
        }
    }

    private func writeSubscriptionWithBackup(yaml: String, id: UUID) async throws -> URL? {
        let storageRef = storage
        return try await Task.detached(priority: .userInitiated) {
            let clone = storageRef.cloneSubscriptionBackup(id: id)
            try storageRef.writeSubscriptionBody(yaml, id: id)
            return clone
        }.value
    }

    private func discardBackupAsync(_ backupCloneURL: URL?) {
        guard let backupCloneURL else { return }
        let storageRef = storage
        Task.detached(priority: .utility) { storageRef.removeSubscriptionBackup(backupCloneURL) }
    }

    private func restoreBackupAsync(_ backupCloneURL: URL?, id: UUID) async {
        guard let backupCloneURL else { return }
        let storageRef = storage
        await Task.detached(priority: .userInitiated) {
            storageRef.restoreSubscriptionBackup(backupCloneURL, id: id)
        }.value
    }

    private enum SubscriptionCommitOutcome {
        case committed(name: String)
        case skippedOrAborted
        case syncFailed(String)
    }

    private func withSubscriptionBackupRollback(
        id: UUID,
        replacementYAML: String?,
        silentSync: Bool,
        showErrorToast: Bool,
        persistSyncErrorOnRollback: Bool,
        throwIfMissingOrCancelled: Bool,
        applyMetadata: (_ current: inout Subscription, _ previous: Subscription) -> Void
    ) async throws -> SubscriptionCommitOutcome {
        let backupCloneURL: URL? =
            if let replacementYAML {
                try await writeSubscriptionWithBackup(yaml: replacementYAML, id: id)
            } else {
                nil
            }
        guard let latestIdx = subscriptions.firstIndex(where: { $0.id == id }) else {
            discardBackupAsync(backupCloneURL)
            if replacementYAML != nil { storage.deleteSubscriptionBody(id: id) }
            if throwIfMissingOrCancelled {
                throw AppError.notFound("Subscription was deleted while updating.")
            }
            return .skippedOrAborted
        }
        if isShuttingDown {
            await restoreBackupAsync(backupCloneURL, id: id)
            if throwIfMissingOrCancelled { throw AppError.cancelled }
            return .skippedOrAborted
        }

        let previousRecord = subscriptions[latestIdx]
        applyMetadata(&subscriptions[latestIdx], previousRecord)
        let committedName = subscriptions[latestIdx].name
        saveData()

        if isActiveOrStartingSubscription(id),
            let syncErr = await syncRunningCoreIfNeeded(
                silent: silentSync, showErrorToast: showErrorToast),
            syncErr != CoreOperationCoordinator.abortedSyncError
        {
            guard !isShuttingDown, let rollbackIdx = subscriptions.firstIndex(where: { $0.id == id })
            else {
                discardBackupAsync(backupCloneURL)
                return .skippedOrAborted
            }
            var restored = previousRecord
            if persistSyncErrorOnRollback { restored.lastError = syncErr }
            subscriptions[rollbackIdx] = restored
            await restoreBackupAsync(backupCloneURL, id: id)
            saveData()
            return .syncFailed(syncErr)
        }
        discardBackupAsync(backupCloneURL)
        return .committed(name: committedName)
    }

    func updateSubscription(
        _ updated: Subscription,
        localYAML: String? = nil,
        localData: Data? = nil
    ) async throws {
        guard let initialRecord = subscriptions.first(where: { $0.id == updated.id }) else {
            throw AppError.notFound("Subscription not found.")
        }
        let targetID = updated.id
        defer { clearValidatedCompileIfMatching(subscriptionID: targetID) }

        let inlineYAML = updated.inlineOverrideYAML
        let inlineTrimmed = inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines)
        let directPayload: Data? = localData ?? localYAML.map { Data($0.utf8) }
        let remoteFetchParamsChanged =
            updated.kind == .remote
            && directPayload == nil
            && (initialRecord.url != updated.url
                || initialRecord.authorization != updated.authorization
                || initialRecord.userAgent != updated.userAgent
                || initialRecord.ageIdentityKey != updated.ageIdentityKey)

        if directPayload != nil || remoteFetchParamsChanged {
            activeSubscriptionRefreshTasks.removeValue(forKey: targetID)?.cancel()
        }

        let isActiveOrStartingSub = isActiveOrStartingSubscription(updated.id)
        let needAST = isActiveOrStartingSub && selectedInstallation != nil
        let orderedIDs = orderedEnabledOverrideIDs(for: updated)
        let ageKey = updated.ageIdentityKey
        let storageRef = storage

        var remoteFetched: FetchedSubscription?
        if remoteFetchParamsChanged {
            guard let remoteURL = updated.url else {
                throw AppError.invalidInput("Subscription URL cannot be empty.")
            }
            if !inlineTrimmed.isEmpty { _ = try YAMLCodec.parseOptionalMapping(inlineYAML) }
            remoteFetched = try await SourceFetcher.fetch(
                url: remoteURL,
                userAgent: updated.userAgent,
                coreVersion: selectedInstallation?.version,
                authorization: updated.authorization,
                timeoutSeconds: updated.timeoutSeconds,
                proxyRoute: updated.proxyRoute,
                runningListeners: coreState.runningInfo?.listeners,
                ageIdentityKey: ageKey,
                retainParsedMapping: needAST)
        }

        let hasReplacement = directPayload != nil || remoteFetched != nil
        let fetchedSnapshot = remoteFetched

        let (candidateYAML, parsedCandidate, candidateOverrides): (String, YAMLMapping?, [String]) =
            try await Task.detached(priority: .userInitiated) {
                if !inlineTrimmed.isEmpty { _ = try YAMLCodec.parseOptionalMapping(inlineYAML) }
                var loadedOverrides: [String] = []
                if needAST {
                    loadedOverrides = orderedIDs.map { storageRef.readOverrideBody(id: $0) }
                    if !inlineTrimmed.isEmpty { loadedOverrides.append(inlineYAML) }
                }
                if let fetchedSnapshot {
                    return (fetchedSnapshot.yaml, fetchedSnapshot.parsedMapping, loadedOverrides)
                }
                if let replacementBytes = directPayload {
                    let isEncrypted = AgeDecryptor.isEncrypted(replacementBytes)
                    let maxWire = isEncrypted ? 22 * 1024 * 1024 : YAMLCodec.maxBytes
                    guard replacementBytes.count <= maxWire else {
                        throw AppError.invalidInput(
                            isEncrypted
                                ? "Encrypted subscription file exceeds 22 MB limit."
                                : "Subscription file exceeds 16 MB limit.")
                    }
                    let decrypted = try AgeDecryptor.decryptIfNeeded(replacementBytes, identityKey: ageKey)
                    if needAST {
                        return (decrypted, try YAMLCodec.parseMapping(decrypted), loadedOverrides)
                    }
                    try YAMLCodec.validateMapping(decrypted)
                    return (decrypted, nil, [])
                }
                let existingRaw = needAST ? ((try? storageRef.readSubscriptionBody(id: targetID)) ?? "") : ""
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

        let outcome = try await withSubscriptionBackupRollback(
            id: targetID,
            replacementYAML: hasReplacement ? candidateYAML : nil,
            silentSync: false,
            showErrorToast: false,
            persistSyncErrorOnRollback: false,
            throwIfMissingOrCancelled: true
        ) { current, previousRecord in
            var record = updated
            if record.kind == .local { record.ageIdentityKey = nil }
            record.selectedNodes = previousRecord.selectedNodes
            if let fetchedSnapshot {
                record.updatedAt = Date()
                record.lastError = nil
                record.usage = fetchedSnapshot.usage
                record.websiteURL = fetchedSnapshot.websiteURL
                record.recommendedIntervalMinutes = fetchedSnapshot.recommendedIntervalMinutes
                subscriptionFailureCount.removeValue(forKey: targetID)
                subscriptionRetryAfter.removeValue(forKey: targetID)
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
        rescheduleSubscriptionTimerIfActive()
        if case .syncFailed(let syncErr) = outcome {
            throw AppError.coreProcessFailed(syncErr)
        }
    }

    @discardableResult
    func refreshSubscription(
        _ id: UUID,
        notifyError: Bool = true,
        showErrorToast: Bool = true,
        showSuccessToast: Bool = true
    ) async -> String? {
        await performRefreshSubscription(
            id, notifyError: notifyError, showErrorToast: showErrorToast,
            showSuccessToast: showSuccessToast, fromScheduler: false)
    }

    @discardableResult
    private func performRefreshSubscription(
        _ id: UUID,
        notifyError: Bool,
        showErrorToast: Bool,
        showSuccessToast: Bool,
        fromScheduler: Bool
    ) async -> String? {
        guard !isShuttingDown, !refreshingSubscriptionIDs.contains(id) else { return nil }
        guard let sub = subscriptions.first(where: { $0.id == id }) else { return nil }
        if sub.kind == .local {
            guard !fromScheduler else { return nil }
            return await reloadLocalSubscription(
                id, notifyError: notifyError, showErrorToast: showErrorToast,
                showSuccessToast: showSuccessToast)
        }
        guard sub.kind == .remote, let url = sub.url else { return nil }

        if notifyError { lastError = nil }
        refreshingSubscriptionIDs.insert(id)
        defer {
            refreshingSubscriptionIDs.remove(id)
            clearValidatedCompileIfMatching(subscriptionID: id)
        }

        let task = Task<String?, Never> { @MainActor [weak self] in
            await self?.executeRefreshSubscription(
                id, initialSub: sub, url: url, notifyError: notifyError,
                showErrorToast: showErrorToast, showSuccessToast: showSuccessToast,
                fromScheduler: fromScheduler)
        }
        activeSubscriptionRefreshTasks[id] = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeSubscriptionRefreshTasks[id] == task {
            activeSubscriptionRefreshTasks.removeValue(forKey: id)
        }
        return result
    }

    private func reloadLocalSubscription(
        _ id: UUID,
        notifyError: Bool,
        showErrorToast: Bool,
        showSuccessToast: Bool
    ) async -> String? {
        if notifyError { lastError = nil }
        refreshingSubscriptionIDs.insert(id)
        defer {
            refreshingSubscriptionIDs.remove(id)
            clearValidatedCompileIfMatching(subscriptionID: id)
        }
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
                let candidateOverrides = await loadEffectiveOverrideYAMLsAsync(for: sub)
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

            if isActiveOrStartingSubscription(id), let install = selectedInstallation {
                let candidateOverrides = await loadEffectiveOverrideYAMLsAsync(for: currentSub)
                try await prevalidateAndCacheCandidate(
                    installation: install, subscriptionID: id, subscriptionYAML: fetched.yaml,
                    preparsedSubscription: fetched.parsedMapping, overrideYAMLs: candidateOverrides,
                    settings: settings)
            }

            guard !isShuttingDown, !Task.isCancelled,
                let verifySub = subscriptions.first(where: { $0.id == id }), verifySub.url == url
            else { return nil }

            let outcome = try await withSubscriptionBackupRollback(
                id: id,
                replacementYAML: fetched.yaml,
                silentSync: !notifyError,
                showErrorToast: showErrorToast,
                persistSyncErrorOnRollback: true,
                throwIfMissingOrCancelled: false
            ) { current, _ in
                current.updatedAt = Date()
                current.lastError = nil
                if let usage = fetched.usage { current.usage = usage }
                if let website = fetched.websiteURL { current.websiteURL = website }
                if let interval = fetched.recommendedIntervalMinutes {
                    current.recommendedIntervalMinutes = interval
                }
                subscriptionFailureCount.removeValue(forKey: id)
                subscriptionRetryAfter.removeValue(forKey: id)
            }
            switch outcome {
            case .skippedOrAborted:
                return nil
            case .syncFailed(let syncError):
                return syncError
            case .committed(let updatedName):
                appendLog(.info, "Refreshed subscription '\(updatedName)'.")
                if !fromScheduler { rescheduleSubscriptionTimerIfActive() }
                if notifyError && showSuccessToast {
                    showToast(tr("已刷新「\(updatedName)」", "Refreshed '\(updatedName)'."))
                }
                return nil
            }
        } catch {
            if error is CancellationError || isShuttingDown || !subscriptions.contains(where: { $0.id == id })
            {
                return nil
            }
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            let failures = (subscriptionFailureCount[id] ?? 0) + 1
            subscriptionFailureCount[id] = failures
            let backoffSeconds: TimeInterval =
                switch failures {
                case 1: 5 * 60
                case 2: 15 * 60
                default: 60 * 60
                }
            subscriptionRetryAfter[id] = Date().addingTimeInterval(backoffSeconds)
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
        guard !remoteTargets.isEmpty else { return nil }

        var nextIdx = 0
        var errorByIndex: [Int: String] = [:]
        let appState = self

        await withTaskGroup(of: (Int, String?).self) { group in
            func launchNext() {
                let idx = nextIdx
                let target = remoteTargets[idx]
                nextIdx += 1
                group.addTask {
                    let err = await appState.refreshSubscription(
                        target.id, notifyError: notifyError, showErrorToast: showErrorToast,
                        showSuccessToast: showSuccessToast)
                    return (idx, err)
                }
            }
            while nextIdx < min(3, remoteTargets.count) { launchNext() }
            for await (idx, err) in group {
                if let err, !err.isEmpty { errorByIndex[idx] = "\(remoteTargets[idx].name): \(err)" }
                if !Task.isCancelled && nextIdx < remoteTargets.count { launchNext() }
            }
        }

        let errors = errorByIndex.keys.sorted().compactMap { errorByIndex[$0] }
        guard !errors.isEmpty else { return nil }
        let combined = errors.joined(separator: "\n")
        if notifyError { lastError = combined }
        return combined
    }

    @discardableResult
    func deleteSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        let wasRunningThisSub = coreState.runningInfo?.subscriptionID == id
        let isStartingThisSub = coreOps.isLocked && selectedSubscriptionID == id
        if (wasRunningThisSub && coreOps.isLocked) || isStartingThisSub { return nil }
        activeSubscriptionRefreshTasks.removeValue(forKey: id)?.cancel()
        subscriptionRetryAfter.removeValue(forKey: id)
        subscriptionFailureCount.removeValue(forKey: id)
        subscriptions.removeAll { $0.id == id }
        storage.deleteSubscriptionBody(id: id)
        if selectedSubscriptionID == id { selectedSubscriptionID = subscriptions.first?.id }
        saveData()
        rescheduleSubscriptionTimerIfActive()

        guard wasRunningThisSub else { return nil }
        if selectedSubscriptionID != nil {
            let err = await performCoreStartOrSync(
                skipIfUnchanged: false, stopCurrentOnFailure: true, showErrorToast: showErrorToast)
            return err == CoreOperationCoordinator.abortedSyncError ? nil : err
        }
        await stopCore()
        return nil
    }

    // MARK: - Subscription Auto-Update Scheduler

    private var hasAutoUpdateSubscriptions: Bool {
        subscriptions.contains { ($0.effectiveAutoUpdateIntervalMinutes ?? 0) > 0 }
    }

    func rescheduleSubscriptionTimerIfActive() {
        guard !isShuttingDown else { return }
        if !hasAutoUpdateSubscriptions {
            schedulerSleepTask?.cancel()
            schedulerSleepTask = nil
            scheduleTask?.cancel()
            scheduleTask = nil
            return
        }
        if scheduleTask != nil {
            schedulerSleepTask?.cancel()
            schedulerSleepTask = nil
        } else {
            startSubscriptionScheduler()
        }
    }

    private func nextDueDate(for sub: Subscription) -> Date? {
        guard let intervalMinutes = sub.effectiveAutoUpdateIntervalMinutes, intervalMinutes > 0 else {
            return nil
        }
        let normalDue = sub.updatedAt.addingTimeInterval(Double(intervalMinutes) * 60)
        return max(normalDue, subscriptionRetryAfter[sub.id] ?? .distantPast)
    }

    func startSubscriptionScheduler() {
        schedulerSleepTask?.cancel()
        schedulerSleepTask = nil
        scheduleTask?.cancel()
        scheduleTask = nil
        guard !isShuttingDown, hasAutoUpdateSubscriptions else { return }
        scheduleTask = Task { [weak self] in
            defer {
                self?.schedulerSleepTask = nil
                self?.scheduleTask = nil
            }
            while !Task.isCancelled {
                guard let self, !self.isShuttingDown else { break }
                let now = Date()
                for sub in self.subscriptions {
                    if Task.isCancelled || self.isShuttingDown { break }
                    if let due = self.nextDueDate(for: sub), now >= due {
                        await self.performRefreshSubscription(
                            sub.id, notifyError: false, showErrorToast: false,
                            showSuccessToast: false, fromScheduler: true)
                    }
                }
                if Task.isCancelled || self.isShuttingDown { break }

                guard let nextDue = self.subscriptions.compactMap({ self.nextDueDate(for: $0) }).min() else {
                    break
                }
                let waitSeconds = min(1800, max(15, nextDue.timeIntervalSinceNow))
                let sleepTask = Task<Void, Never> {
                    _ = try? await Task.sleep(for: .seconds(waitSeconds))
                }
                self.schedulerSleepTask = sleepTask
                await sleepTask.value
                self.schedulerSleepTask = nil
            }
        }
    }
}
