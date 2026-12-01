import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation

extension AppState {
    // MARK: - Subscriptions & Overrides

    @discardableResult
    public func selectSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        guard !isShuttingDown, !coreOps.stopRequested else { return nil }
        guard id != selectedSubscriptionID else { return nil }
        guard subscriptions.contains(where: { $0.id == id }) else { return nil }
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
            return nil
        }
        if err != nil,
            let runningSub = coreState.runningInfo?.subscriptionID,
            runningSub != id
        {
            selectedSubscriptionID = previous
            saveData()
        }
        return err
    }

    public func addRemoteSubscription(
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
        let trimmedAuth = authorization?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAuth = trimmedAuth?.isEmpty == true ? nil : trimmedAuth
        let trimmedAge = ageIdentityKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAge = trimmedAge?.isEmpty == true ? nil : trimmedAge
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
        let finalName =
            trimmedName.isEmpty
            ? (fetched.suggestedName ?? url.host ?? "Subscription")
            : trimmedName
        let sub = Subscription(
            name: finalName,
            kind: .remote,
            url: url,
            userAgent: userAgent.trimmingCharacters(in: .whitespacesAndNewlines),
            authorization: normalizedAuth,
            proxyRoute: proxyRoute,
            autoUpdateIntervalMinutes: autoUpdateMinutes,
            recommendedIntervalMinutes: fetched.recommendedIntervalMinutes,
            timeoutSeconds: timeoutSeconds,
            ageIdentityKey: normalizedAge,
            enabledOverrideIDs: enabledOverrideIDs,
            updatedAt: Date(),
            usage: fetched.usage,
            websiteURL: fetched.websiteURL)
        try await storage.writeSubscriptionBodyAsync(fetched.yaml, id: sub.id)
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

    public func addLocalSubscription(
        name: String,
        yaml: String,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        if yaml.utf8.count <= YAMLCodec.maxBytes,
            !yaml.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(
                "-----BEGIN AGE ENCRYPTED FILE-----"),
            !yaml.hasPrefix("age-encryption.org/v1\n")
        {
            let storageRef = storage
            let subID = UUID()
            try await Task.detached(priority: .userInitiated) {
                try YAMLCodec.validateMapping(yaml)
                try storageRef.writeSubscriptionBody(yaml, id: subID)
            }.value
            try await finishAddingLocalSubscription(
                id: subID, name: name, enabledOverrideIDs: enabledOverrideIDs)
            return
        }
        try await addLocalSubscription(
            name: name,
            data: Data(yaml.utf8),
            ageIdentityKey: ageIdentityKey,
            enabledOverrideIDs: enabledOverrideIDs)
    }

    public func addLocalSubscription(
        name: String,
        data: Data,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        let isArmoredOrBinaryEncrypted = AgeDecryptor.isEncrypted(data)
        let maxWire = isArmoredOrBinaryEncrypted ? 22 * 1024 * 1024 : YAMLCodec.maxBytes
        guard data.count <= maxWire else {
            throw AppError.invalidInput(
                isArmoredOrBinaryEncrypted
                    ? "Encrypted subscription file exceeds 22 MB limit."
                    : "Subscription file exceeds 16 MB limit.")
        }
        let trimmedAge = ageIdentityKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAge = trimmedAge?.isEmpty == true ? nil : trimmedAge
        let storageRef = storage
        let subID = UUID()
        try await Task.detached(priority: .userInitiated) {
            try storageRef.ensureDirectories()
            if !isArmoredOrBinaryEncrypted {
                guard let plain = String(data: data, encoding: .utf8) else {
                    throw AppError.decryption("Subscription payload is not valid UTF-8.")
                }
                try YAMLCodec.validateMapping(plain)
                try storageRef.writeSubscriptionBody(plain, id: subID)
            } else {
                let destURL = storageRef.subscriptionFileURL(id: subID)
                try AgeDecryptor.decryptToFileIfNeeded(data, identityKey: normalizedAge, to: destURL)
                do {
                    let plain = try storageRef.readSubscriptionBody(id: subID)
                    try YAMLCodec.validateMapping(plain)
                } catch {
                    storageRef.deleteSubscriptionBody(id: subID)
                    throw error
                }
            }
        }.value
        try await finishAddingLocalSubscription(
            id: subID, name: name, enabledOverrideIDs: enabledOverrideIDs)
    }

    private func finishAddingLocalSubscription(
        id subID: UUID,
        name: String,
        enabledOverrideIDs: [UUID]
    ) async throws {
        // Drop one-shot `ageIdentityKey` once local subscription is decrypted to disk (`[1.2]`).
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = Subscription(
            id: subID,
            name: trimmedName.isEmpty ? "Local Profile" : trimmedName,
            kind: .local,
            ageIdentityKey: nil,
            enabledOverrideIDs: enabledOverrideIDs,
            updatedAt: Date())
        subscriptions.append(sub)
        let autoSelectedFirst = selectedSubscriptionID == nil
        if autoSelectedFirst { selectedSubscriptionID = sub.id }
        saveData()
        if autoSelectedFirst, selectedInstallation != nil, !coreState.isRunning {
            await startCore()
        }
    }

    public func updateSubscription(
        _ updated: Subscription,
        localYAML: String? = nil,
        localData: Data? = nil
    ) async throws {
        guard subscriptions.contains(where: { $0.id == updated.id }) else {
            throw AppError.notFound("Subscription not found.")
        }
        let targetID = updated.id
        defer { clearValidatedCompileIfMatching(subscriptionID: targetID) }

        let inlineYAML = updated.inlineOverrideYAML
        let inlineTrimmed = inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines)
        let directPayload: Data? = localData ?? localYAML.map { Data($0.utf8) }
        let hasReplacement = directPayload != nil
        let ageKey = updated.ageIdentityKey
        let storageRef = storage
        let needAST = coreState.runningInfo?.subscriptionID == updated.id && selectedInstallation != nil
        let orderedIDs = orderedEnabledOverrideIDs(for: updated)

        let (candidateYAML, parsedCandidate, candidateOverrides): (String, YAMLMapping?, [String]) =
            try await Task.detached(priority: .userInitiated) {
                if !inlineTrimmed.isEmpty {
                    _ = try YAMLCodec.parseOptionalMapping(inlineYAML)
                }
                let replacementBytes: Data? = directPayload

                var loadedOverrides: [String] = []
                if needAST {
                    loadedOverrides = orderedIDs.map { storageRef.readOverrideBody(id: $0) }
                    if !inlineTrimmed.isEmpty {
                        loadedOverrides.append(inlineYAML)
                    }
                }

                if let replacementBytes {
                    let isEncrypted = AgeDecryptor.isEncrypted(replacementBytes)
                    let maxWire = isEncrypted ? 22 * 1024 * 1024 : YAMLCodec.maxBytes
                    guard replacementBytes.count <= maxWire else {
                        throw AppError.invalidInput(
                            isEncrypted
                                ? "Encrypted subscription file exceeds 22 MB limit."
                                : "Subscription file exceeds 16 MB limit.")
                    }
                    let decrypted = try AgeDecryptor.decryptIfNeeded(
                        replacementBytes, identityKey: ageKey)
                    if needAST {
                        let parsed = try YAMLCodec.parseMapping(decrypted)
                        return (decrypted, parsed, loadedOverrides)
                    } else {
                        try YAMLCodec.validateMapping(decrypted)
                        return (decrypted, nil, [])
                    }
                }
                let existingRaw = needAST ? ((try? storageRef.readSubscriptionBody(id: targetID)) ?? "") : ""
                return (existingRaw, nil, loadedOverrides)
            }.value

        if coreState.runningInfo?.subscriptionID == updated.id,
            let install = selectedInstallation,
            !candidateYAML.isEmpty
        {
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
        var backupCloneURL: URL?
        if hasReplacement {
            backupCloneURL = try await Task.detached(priority: .userInitiated) {
                let clone = storageRef.cloneSubscriptionBackup(id: targetID)
                try storageRef.writeSubscriptionBody(candidateYAML, id: targetID)
                return clone
            }.value
        }
        guard let latestIdx = subscriptions.firstIndex(where: { $0.id == updated.id }) else {
            if let backupCloneURL {
                Task.detached(priority: .utility) { storageRef.removeSubscriptionBackup(backupCloneURL) }
            }
            storageRef.deleteSubscriptionBody(id: targetID)
            throw AppError.notFound("Subscription was deleted while updating.")
        }
        if isShuttingDown {
            if let backupCloneURL {
                await Task.detached(priority: .userInitiated) {
                    storageRef.restoreSubscriptionBackup(backupCloneURL, id: targetID)
                }.value
            }
            throw AppError.cancelled
        }
        let previousRecord = subscriptions[latestIdx]
        var record = updated
        if record.kind == .local {
            record.ageIdentityKey = nil
        }
        record.selectedNodes = previousRecord.selectedNodes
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
        subscriptions[latestIdx] = record
        saveData()
        rescheduleSubscriptionTimerIfActive()

        if coreState.runningInfo?.subscriptionID == updated.id {
            if let syncErr = await syncRunningCoreIfNeeded(showErrorToast: false) {
                // Roll back record & zero-copy APFS clone backup on core sync failure (`[2.19]`, `[3.2]`).
                guard !isShuttingDown,
                    let rollbackIdx = subscriptions.firstIndex(where: { $0.id == updated.id })
                else {
                    if let backupCloneURL {
                        Task.detached(priority: .utility) {
                            storageRef.removeSubscriptionBackup(backupCloneURL)
                        }
                    }
                    return
                }
                subscriptions[rollbackIdx] = previousRecord
                if let backupCloneURL {
                    await Task.detached(priority: .userInitiated) {
                        storageRef.restoreSubscriptionBackup(backupCloneURL, id: targetID)
                    }.value
                }
                saveData()
                throw AppError.coreProcessFailed(syncErr)
            }
        }
        if let backupCloneURL {
            Task.detached(priority: .utility) {
                storageRef.removeSubscriptionBackup(backupCloneURL)
            }
        }
    }

    @discardableResult
    public func refreshSubscription(
        _ id: UUID,
        notifyError: Bool = true,
        showErrorToast: Bool = true,
        showSuccessToast: Bool = true
    ) async -> String? {
        await performRefreshSubscription(
            id,
            notifyError: notifyError,
            showErrorToast: showErrorToast,
            showSuccessToast: showSuccessToast,
            fromScheduler: false)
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
        guard sub.kind == .remote, let url = sub.url else { return nil }

        if notifyError {
            lastError = nil
        }
        refreshingSubscriptionIDs.insert(id)
        defer {
            refreshingSubscriptionIDs.remove(id)
            // Only clear cache if this subscription owned it (`[3.7]`).
            clearValidatedCompileIfMatching(subscriptionID: id)
        }

        let task = Task<String?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            return await self.executeRefreshSubscription(
                id,
                initialSub: sub,
                url: url,
                notifyError: notifyError,
                showErrorToast: showErrorToast,
                showSuccessToast: showSuccessToast,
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
            let isRunningActive = coreState.runningInfo?.subscriptionID == id && selectedInstallation != nil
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
                let currentSub = subscriptions.first(where: { $0.id == id })
            else { return nil }

            if coreState.runningInfo?.subscriptionID == id, let install = selectedInstallation {
                let candidateOverrides = await loadEffectiveOverrideYAMLsAsync(for: currentSub)
                try await prevalidateAndCacheCandidate(
                    installation: install,
                    subscriptionID: id,
                    subscriptionYAML: fetched.yaml,
                    preparsedSubscription: fetched.parsedMapping,
                    overrideYAMLs: candidateOverrides,
                    settings: settings)
            }

            guard !isShuttingDown, !Task.isCancelled,
                subscriptions.contains(where: { $0.id == id })
            else { return nil }
            let storageRef = storage
            let fetchedYAML = fetched.yaml
            let backupCloneURL = try await Task.detached(priority: .userInitiated) {
                let clone = storageRef.cloneSubscriptionBackup(id: id)
                try storageRef.writeSubscriptionBody(fetchedYAML, id: id)
                return clone
            }.value
            guard !isShuttingDown, let currentIndex = subscriptions.firstIndex(where: { $0.id == id }) else {
                if let backupCloneURL {
                    Task.detached(priority: .utility) { storageRef.removeSubscriptionBackup(backupCloneURL) }
                }
                if !subscriptions.contains(where: { $0.id == id }) {
                    storageRef.deleteSubscriptionBody(id: id)
                }
                return nil
            }
            let previousRecord = subscriptions[currentIndex]
            subscriptions[currentIndex].updatedAt = Date()
            subscriptions[currentIndex].lastError = nil
            if let usage = fetched.usage { subscriptions[currentIndex].usage = usage }
            if let website = fetched.websiteURL { subscriptions[currentIndex].websiteURL = website }
            if let interval = fetched.recommendedIntervalMinutes {
                subscriptions[currentIndex].recommendedIntervalMinutes = interval
            }
            let updatedName = subscriptions[currentIndex].name
            subscriptionFailureCount.removeValue(forKey: id)
            subscriptionRetryAfter.removeValue(forKey: id)
            saveData()
            var syncError: String?
            if coreState.runningInfo?.subscriptionID == id {
                syncError = await syncRunningCoreIfNeeded(
                    silent: !notifyError, showErrorToast: showErrorToast)
            }
            if let syncError {
                guard !isShuttingDown,
                    let rollbackIdx = subscriptions.firstIndex(where: { $0.id == id })
                else {
                    if let backupCloneURL {
                        Task.detached(priority: .utility) {
                            storageRef.removeSubscriptionBackup(backupCloneURL)
                        }
                    }
                    return nil
                }
                var restored = previousRecord
                if syncError != CoreOperationCoordinator.abortedSyncError {
                    restored.lastError = syncError
                }
                subscriptions[rollbackIdx] = restored
                if let backupCloneURL {
                    await Task.detached(priority: .userInitiated) {
                        storageRef.restoreSubscriptionBackup(backupCloneURL, id: id)
                    }.value
                }
                saveData()
                return syncError == CoreOperationCoordinator.abortedSyncError ? nil : syncError
            }
            if let backupCloneURL {
                Task.detached(priority: .utility) {
                    storageRef.removeSubscriptionBackup(backupCloneURL)
                }
            }
            appendLog(.info, "Refreshed subscription '\(updatedName)'.")
            if !fromScheduler {
                rescheduleSubscriptionTimerIfActive()
            }
            if notifyError && showSuccessToast {
                let toast =
                    language == .english
                    ? "Refreshed '\(updatedName)'."
                    : "已刷新「\(updatedName)」"
                showToast(toast)
            }
            return nil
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
            if !fromScheduler {
                rescheduleSubscriptionTimerIfActive()
            }
            if notifyError {
                return reportError(error, showToast: showErrorToast)
            } else {
                appendLog(.error, msg)
                return msg
            }
        }
    }

    @discardableResult
    public func refreshAllSubscriptions(
        notifyError: Bool = true,
        showErrorToast: Bool = true,
        showSuccessToast: Bool = true
    ) async -> String? {
        let remoteTargets = subscriptions.filter { $0.kind == .remote }.map { (id: $0.id, name: $0.name) }
        guard !remoteTargets.isEmpty else { return nil }

        let maxConcurrency = 3
        var nextIdx = 0
        var errorByIndex: [Int: String] = [:]

        let appState = self
        await withTaskGroup(of: (Int, String?).self) { group in
            while nextIdx < min(maxConcurrency, remoteTargets.count) {
                let idx = nextIdx
                let target = remoteTargets[idx]
                nextIdx += 1
                group.addTask {
                    let err = await appState.refreshSubscription(
                        target.id,
                        notifyError: notifyError,
                        showErrorToast: showErrorToast,
                        showSuccessToast: showSuccessToast)
                    return (idx, err)
                }
            }

            for await (idx, err) in group {
                if let err, !err.isEmpty {
                    errorByIndex[idx] = "\(remoteTargets[idx].name): \(err)"
                }
                if !Task.isCancelled && nextIdx < remoteTargets.count {
                    let launchIdx = nextIdx
                    let target = remoteTargets[launchIdx]
                    nextIdx += 1
                    group.addTask {
                        let subErr = await appState.refreshSubscription(
                            target.id,
                            notifyError: notifyError,
                            showErrorToast: showErrorToast,
                            showSuccessToast: showSuccessToast)
                        return (launchIdx, subErr)
                    }
                }
            }
        }

        let errors = errorByIndex.keys.sorted().compactMap { errorByIndex[$0] }
        if !errors.isEmpty {
            let combined = errors.joined(separator: "\n")
            if notifyError {
                lastError = combined
            }
            return combined
        }
        return nil
    }

    @discardableResult
    public func deleteSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        let wasRunningThisSub = coreState.runningInfo?.subscriptionID == id
        let isStartingThisSub = coreOps.isLocked && selectedSubscriptionID == id
        if (wasRunningThisSub && coreOps.isLocked) || isStartingThisSub {
            return nil
        }
        if let inFlight = activeSubscriptionRefreshTasks.removeValue(forKey: id) {
            inFlight.cancel()
        }
        subscriptionRetryAfter.removeValue(forKey: id)
        subscriptionFailureCount.removeValue(forKey: id)
        subscriptions.removeAll { $0.id == id }
        storage.deleteSubscriptionBody(id: id)
        if selectedSubscriptionID == id {
            selectedSubscriptionID = subscriptions.first?.id
        }
        saveData()
        rescheduleSubscriptionTimerIfActive()

        guard wasRunningThisSub else { return nil }
        if selectedSubscriptionID != nil {
            let err = await performCoreStartOrSync(
                skipIfUnchanged: false, stopCurrentOnFailure: true, showErrorToast: showErrorToast)
            return err == CoreOperationCoordinator.abortedSyncError ? nil : err
        } else {
            await stopCore()
            return nil
        }
    }

    public func previewCompiledConfig(for subscriptionID: UUID) throws -> String {
        guard let sub = subscriptions.first(where: { $0.id == subscriptionID }) else {
            throw AppError.notFound("Subscription not found.")
        }
        let body = try storage.readSubscriptionBody(id: sub.id)
        return try driver.compile(
            CoreCompileInput(
                subscriptionYAML: body,
                overrideYAMLs: effectiveOverrideYAMLs(for: sub),
                settings: settings)
        ).yaml
    }

    // MARK: - Transactional Overrides Management (`[1.9]`, `[2.19]`, `[5.3]`, `[6.5]`)

    private func clearValidatedCompileIfMatching(subscriptionID: UUID? = nil) {
        if let subscriptionID {
            if pendingValidatedCompile?.subscriptionID == subscriptionID {
                pendingValidatedCompile = nil
            }
        } else {
            pendingValidatedCompile = nil
        }
    }

    private func prevalidateAndCacheCandidate(
        installation: CoreInstallation,
        subscriptionID: UUID,
        subscriptionYAML: String,
        preparsedSubscription: YAMLMapping? = nil,
        overrideYAMLs: [String],
        settings: AppSettings
    ) async throws {
        let ipv6Hint = settings.tunEnabled ? lastObservedTunIPv6Available : nil
        let runningSnapshot = coreState.runningInfo
        let compiled = try await coreManager.validateCandidate(
            installation: installation,
            subscriptionID: subscriptionID,
            runningInfo: runningSnapshot,
            subscriptionYAML: subscriptionYAML,
            preparsedSubscription: preparsedSubscription,
            overrideYAMLs: overrideYAMLs,
            settings: settings,
            ipv6Available: ipv6Hint)
        if coreState.isRunning {
            pendingValidatedCompile = ValidatedCompileCache(
                installationID: installation.id,
                subscriptionID: subscriptionID,
                subscriptionYAMLSHA256: Self.sha256Hex(subscriptionYAML),
                overrideYAMLs: overrideYAMLs,
                settings: settings,
                ipv6Available: ipv6Hint,
                compiled: compiled)
        }
    }

    public func addOverride(
        name: String,
        yaml: String,
        enabledGlobally: Bool,
        showErrorToast: Bool = true
    ) async throws {
        defer { pendingValidatedCompile = nil }
        if !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try YAMLCodec.parseOptionalMapping(yaml)
        }
        let item = OverrideItem(name: name.isEmpty ? "Override" : name, enabledGlobally: enabledGlobally)
        if enabledGlobally, let install = selectedInstallation, let sub = selectedSubscription {
            var globals = resolvedGlobalOverrideIDs
            if !globals.contains(item.id) { globals.append(item.id) }
            if let loaded = await loadCandidateInputsAsync(
                for: sub, globalIDs: globals, extraYAMLByID: [item.id: yaml])
            {
                try await prevalidateAndCacheCandidate(
                    installation: install,
                    subscriptionID: sub.id,
                    subscriptionYAML: loaded.subYAML,
                    overrideYAMLs: loaded.overrideYAMLs,
                    settings: settings)
            }
        }
        guard !isShuttingDown else { throw AppError.cancelled }
        try await storage.writeOverrideBodyAsync(yaml, id: item.id)
        if isShuttingDown {
            storage.deleteOverrideBody(id: item.id)
            throw AppError.cancelled
        }
        let prevOverrides = overrides
        let prevGlobals = globalOverrideIDs
        var nextGlobals = resolvedGlobalOverrideIDs
        if enabledGlobally, !nextGlobals.contains(item.id) {
            nextGlobals.append(item.id)
        }
        applyNormalizedOverrides(overrides + [item], explicitGlobalIDs: nextGlobals)
        saveData()
        if enabledGlobally {
            if let err = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast) {
                // Roll back newly added override & file so retrying Save in the sheet never duplicates (`[2.19]`).
                applyNormalizedOverrides(prevOverrides, explicitGlobalIDs: prevGlobals)
                storage.deleteOverrideBody(id: item.id)
                saveData()
                throw AppError.coreProcessFailed(err)
            }
        }
    }

    public func updateOverride(
        _ item: OverrideItem,
        yaml: String,
        showErrorToast: Bool = true,
        showSavedToast: Bool = true
    ) async throws {
        defer { pendingValidatedCompile = nil }
        if !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try YAMLCodec.parseOptionalMapping(yaml)
        }
        let wasEnabledGlobally = resolvedGlobalOverrideIDs.contains(item.id)
        let affectsSelectedSub =
            wasEnabledGlobally
            || item.enabledGlobally
            || (selectedSubscription?.enabledOverrideIDs.contains(item.id) == true)

        if let install = selectedInstallation, let sub = selectedSubscription, affectsSelectedSub {
            var globals = resolvedGlobalOverrideIDs
            if item.enabledGlobally {
                if !globals.contains(item.id) { globals.append(item.id) }
            } else {
                globals.removeAll { $0 == item.id }
            }
            if let loaded = await loadCandidateInputsAsync(
                for: sub, globalIDs: globals, extraYAMLByID: [item.id: yaml])
            {
                try await prevalidateAndCacheCandidate(
                    installation: install,
                    subscriptionID: sub.id,
                    subscriptionYAML: loaded.subYAML,
                    overrideYAMLs: loaded.overrideYAMLs,
                    settings: settings)
            }
        }

        let targetID = item.id
        let storageRef = storage
        let previousYAML = await Task.detached(priority: .userInitiated) {
            storageRef.readOverrideBody(id: targetID)
        }.value
        let previousOverrides = overrides
        let previousGlobals = globalOverrideIDs

        guard !isShuttingDown, overrides.contains(where: { $0.id == item.id }) else {
            throw AppError.cancelled
        }
        try await storage.writeOverrideBodyAsync(yaml, id: item.id)
        if isShuttingDown {
            try? await storage.writeOverrideBodyAsync(previousYAML, id: item.id)
            throw AppError.cancelled
        }
        if let idx = overrides.firstIndex(where: { $0.id == item.id }) {
            var updated = item
            updated.updatedAt = Date()
            var nextOverrides = overrides
            nextOverrides[idx] = updated
            var globals = resolvedGlobalOverrideIDs
            if updated.enabledGlobally {
                if !globals.contains(updated.id) { globals.append(updated.id) }
            } else {
                globals.removeAll { $0 == updated.id }
            }
            applyNormalizedOverrides(nextOverrides, explicitGlobalIDs: globals)
            saveData()
        }
        if affectsSelectedSub {
            if let syncErr = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast) {
                applyNormalizedOverrides(previousOverrides, explicitGlobalIDs: previousGlobals)
                try? await storage.writeOverrideBodyAsync(previousYAML, id: item.id)
                saveData()
                throw AppError.coreProcessFailed(syncErr)
            }
        }
        if showSavedToast {
            showToast(t("state.saved", fallback: "Saved"))
        }
    }

    @discardableResult
    public func deleteOverride(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        let remainingOverrides = overrides.filter { $0.id != id }
        let remainingGlobals = resolvedGlobalOverrideIDs.filter { $0 != id }
        applyNormalizedOverrides(remainingOverrides, explicitGlobalIDs: remainingGlobals)
        for i in subscriptions.indices where subscriptions[i].enabledOverrideIDs.contains(id) {
            subscriptions[i].enabledOverrideIDs.removeAll { $0 == id }
        }
        storage.deleteOverrideBody(id: id)
        saveData()
        return await syncRunningCoreIfNeeded(showErrorToast: showErrorToast)
    }

    /// Updates global override ordering/membership immediately with pre-validation.
    @discardableResult
    public func setGlobalOverrideIDs(_ newGlobalIDs: [UUID], showErrorToast: Bool = false) async throws
        -> String?
    {
        defer { pendingValidatedCompile = nil }
        let validIDs = Set(overrides.map(\.id))
        var seen: Set<UUID> = []
        let cleanGlobalIDs = newGlobalIDs.filter { validIDs.contains($0) && seen.insert($0).inserted }
        guard cleanGlobalIDs != resolvedGlobalOverrideIDs else { return nil }

        if let install = selectedInstallation, let sub = selectedSubscription,
            let loaded = await loadCandidateInputsAsync(
                for: sub, globalIDs: cleanGlobalIDs, extraYAMLByID: [:])
        {
            try await prevalidateAndCacheCandidate(
                installation: install,
                subscriptionID: sub.id,
                subscriptionYAML: loaded.subYAML,
                overrideYAMLs: loaded.overrideYAMLs,
                settings: settings)
        }

        let prevOverrides = overrides
        let prevGlobals = globalOverrideIDs
        applyNormalizedOverrides(overrides, explicitGlobalIDs: cleanGlobalIDs)
        saveData()
        if let err = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast) {
            applyNormalizedOverrides(prevOverrides, explicitGlobalIDs: prevGlobals)
            saveData()
            return err
        }
        return nil
    }

    public func reorderOverrides(orderedIDs: [UUID], persist: Bool = true) {
        let byID = Dictionary(uniqueKeysWithValues: overrides.map { ($0.id, $0) })
        var reordered = orderedIDs.compactMap { byID[$0] }
        let included = Set(reordered.map(\.id))
        reordered.append(contentsOf: overrides.filter { !included.contains($0.id) })
        if overrides != reordered {
            overrides = reordered
        }
        if persist {
            saveData()
        }
    }

    internal struct StagedOverridesCommit {
        let activeOverridesChanged: Bool
        let rollback: @MainActor () async -> Void
    }

    /// Pre-validates and stages an entire Overrides page draft atomically, returning a rollback closure
    /// so window-wide Save can coordinate Overrides + Settings as one transaction (`[1.9]`, `[2.19]`, `[5.3]`).
    internal func stageOverridesDraft(
        library: [OverrideDraftItem],
        editedYAMLByID: [UUID: String],
        globalIDs: [UUID],
        candidateSettings: AppSettings? = nil
    ) async throws -> StagedOverridesCommit {
        var seenLib: Set<UUID> = []
        let cleanLibrary: [OverrideDraftItem] = library.compactMap { entry in
            guard seenLib.insert(entry.id).inserted else { return nil }
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return OverrideDraftItem(id: entry.id, name: trimmed.isEmpty ? "Override" : trimmed)
        }
        let validIDs = Set(cleanLibrary.map(\.id))
        let relevantEdits = editedYAMLByID.filter { validIDs.contains($0.key) }

        var seenGlobal: Set<UUID> = []
        let cleanGlobalIDs = globalIDs.filter { validIDs.contains($0) && seenGlobal.insert($0).inserted }

        let oldActiveIDs = selectedSubscription.map { orderedEnabledOverrideIDs(for: $0) } ?? []
        let newActiveIDs =
            selectedSubscription.map {
                orderedEnabledOverrideIDs(for: $0, globalIDs: cleanGlobalIDs, knownIDs: validIDs)
            } ?? []
        let activeOverridesChanged =
            (oldActiveIDs != newActiveIDs)
            || newActiveIDs.contains(where: { relevantEdits[$0] != nil })

        let storageRef = storage
        let candidateSub =
            (activeOverridesChanged && selectedInstallation != nil) ? selectedSubscription : nil
        let candidateSubID = candidateSub?.id
        let candidateInlineYAML = candidateSub?.inlineOverrideYAML ?? ""

        let loadedCandidate: (subYAML: String, overrideYAMLs: [String])? =
            try await Task.detached(priority: .userInitiated) {
                for (_, yaml) in relevantEdits
                where !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try YAMLCodec.parseOptionalMapping(yaml)
                }
                guard let subID = candidateSubID,
                    let subYAML = try? storageRef.readSubscriptionBody(id: subID)
                else {
                    return nil
                }
                var yamls = newActiveIDs.map { id in
                    relevantEdits[id] ?? storageRef.readOverrideBody(id: id)
                }
                if !candidateInlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    yamls.append(candidateInlineYAML)
                }
                return (subYAML, yamls)
            }.value

        if let loadedCandidate,
            let install = selectedInstallation,
            let sub = candidateSub
        {
            var effectiveSettings = candidateSettings ?? settings
            if effectiveSettings.systemProxy.enabled
                && !effectiveSettings.proxy.listeners.hasProxyListener
            {
                effectiveSettings.systemProxy.enabled = false
            }
            try await prevalidateAndCacheCandidate(
                installation: install,
                subscriptionID: sub.id,
                subscriptionYAML: loadedCandidate.subYAML,
                overrideYAMLs: loadedCandidate.overrideYAMLs,
                settings: effectiveSettings)
        }

        guard !isShuttingDown else {
            pendingValidatedCompile = nil
            throw AppError.cancelled
        }

        let previousOverrides = overrides
        let previousGlobals = globalOverrideIDs
        let oldIDs = Set(previousOverrides.map(\.id))
        let removedIDs = oldIDs.subtracting(validIDs)
        let newlyCreatedIDs = validIDs.subtracting(oldIDs)
        let backupTargetIDs = Set(relevantEdits.keys).intersection(oldIDs).union(removedIDs)
        let orderedWrites: [(UUID, String)] = cleanLibrary.compactMap { entry in
            relevantEdits[entry.id].map { (entry.id, $0) }
        }

        let backupYAMLs: [UUID: String]
        do {
            backupYAMLs = try await Task.detached(priority: .userInitiated) {
                var backups: [UUID: String] = [:]
                for id in backupTargetIDs {
                    backups[id] = storageRef.readOverrideBody(id: id)
                }
                var writtenIDs: [UUID] = []
                do {
                    for (id, yaml) in orderedWrites {
                        try storageRef.writeOverrideBody(yaml, id: id)
                        writtenIDs.append(id)
                    }
                } catch {
                    for id in writtenIDs {
                        if let prev = backups[id] {
                            try? storageRef.restoreOverrideBody(prev, id: id)
                        } else if newlyCreatedIDs.contains(id) {
                            storageRef.deleteOverrideBody(id: id)
                        }
                    }
                    throw error
                }
                for removed in removedIDs {
                    storageRef.deleteOverrideBody(id: removed)
                }
                return backups
            }.value
        } catch {
            pendingValidatedCompile = nil
            throw error
        }

        if isShuttingDown {
            pendingValidatedCompile = nil
            await Task.detached(priority: .userInitiated) {
                for (id, prev) in backupYAMLs {
                    try? storageRef.restoreOverrideBody(prev, id: id)
                }
                for id in newlyCreatedIDs {
                    storageRef.deleteOverrideBody(id: id)
                }
            }.value
            throw AppError.cancelled
        }

        let existingByID = Dictionary(uniqueKeysWithValues: previousOverrides.map { ($0.id, $0) })
        let now = Date()
        let nextOverrides: [OverrideItem] = cleanLibrary.map { entry in
            if var existing = existingByID[entry.id] {
                if existing.name != entry.name || relevantEdits[entry.id] != nil {
                    existing.updatedAt = now
                }
                existing.name = entry.name
                return existing
            } else {
                return OverrideItem(id: entry.id, name: entry.name, updatedAt: now)
            }
        }

        var previousSubRefs: [UUID: [UUID]] = [:]
        if !removedIDs.isEmpty {
            for i in subscriptions.indices
            where subscriptions[i].enabledOverrideIDs.contains(where: { removedIDs.contains($0) }) {
                previousSubRefs[subscriptions[i].id] = subscriptions[i].enabledOverrideIDs
                subscriptions[i].enabledOverrideIDs.removeAll { removedIDs.contains($0) }
            }
        }

        applyNormalizedOverrides(nextOverrides, explicitGlobalIDs: cleanGlobalIDs)
        saveData()

        return StagedOverridesCommit(
            activeOverridesChanged: activeOverridesChanged,
            rollback: { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.pendingValidatedCompile = nil
                self.applyNormalizedOverrides(previousOverrides, explicitGlobalIDs: previousGlobals)
                for (subID, prevRefs) in previousSubRefs {
                    if let idx = self.subscriptions.firstIndex(where: { $0.id == subID }) {
                        self.subscriptions[idx].enabledOverrideIDs = prevRefs
                    }
                }
                await Task.detached(priority: .userInitiated) {
                    for (id, prev) in backupYAMLs {
                        try? storageRef.restoreOverrideBody(prev, id: id)
                    }
                    for id in newlyCreatedIDs {
                        storageRef.deleteOverrideBody(id: id)
                    }
                }.value
                self.saveData()
            })
    }

    /// Atomically validates and commits an entire Overrides page draft before touching disk or syncing core.
    @discardableResult
    public func applyOverridesDraft(
        library: [OverrideDraftItem],
        editedYAMLByID: [UUID: String],
        globalIDs: [UUID],
        candidateSettings: AppSettings? = nil,
        syncCore: Bool = true,
        showErrorToast: Bool = true
    ) async throws -> String? {
        let staged = try await stageOverridesDraft(
            library: library,
            editedYAMLByID: editedYAMLByID,
            globalIDs: globalIDs,
            candidateSettings: candidateSettings)
        guard syncCore else { return nil }
        defer { pendingValidatedCompile = nil }
        guard staged.activeOverridesChanged else { return nil }
        if let err = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast) {
            await staged.rollback()
            return err
        }
        return nil
    }

    public func reorderSubscriptions(orderedIDs: [UUID], persist: Bool = true) {
        let byID = Dictionary(uniqueKeysWithValues: subscriptions.map { ($0.id, $0) })
        var reordered = orderedIDs.compactMap { byID[$0] }
        let included = Set(reordered.map(\.id))
        reordered.append(contentsOf: subscriptions.filter { !included.contains($0.id) })
        if subscriptions != reordered {
            subscriptions = reordered
        }
        if persist {
            saveData()
        }
    }

    /// Returns only the ordered active override IDs for `subscription` so unused override files on disk
    /// are never read into memory (`[5.3]`).
    internal func orderedEnabledOverrideIDs(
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

    private func loadCandidateInputsAsync(
        for subscription: Subscription,
        globalIDs: [UUID],
        extraYAMLByID: [UUID: String]
    ) async -> (subYAML: String, overrideYAMLs: [String])? {
        var validIDs = Set(overrides.map(\.id))
        validIDs.formUnion(extraYAMLByID.keys)
        let orderedIDs = orderedEnabledOverrideIDs(
            for: subscription, globalIDs: globalIDs, knownIDs: validIDs)
        let subID = subscription.id
        let inlineYAML = subscription.inlineOverrideYAML
        let storageRef = storage
        return await Task.detached(priority: .userInitiated) {
            guard let subYAML = try? storageRef.readSubscriptionBody(id: subID) else { return nil }
            var yamls = orderedIDs.map { id in
                extraYAMLByID[id] ?? storageRef.readOverrideBody(id: id)
            }
            if !inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                yamls.append(inlineYAML)
            }
            return (subYAML, yamls)
        }.value
    }

    internal func loadEffectiveOverrideYAMLsAsync(for subscription: Subscription) async -> [String] {
        let orderedIDs = orderedEnabledOverrideIDs(for: subscription)
        let inlineYAML = subscription.inlineOverrideYAML
        let storageRef = storage
        return await Task.detached(priority: .userInitiated) {
            var yamls = orderedIDs.map { storageRef.readOverrideBody(id: $0) }
            if !inlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                yamls.append(inlineYAML)
            }
            return yamls
        }.value
    }

    internal func effectiveOverrideYAMLs(for subscription: Subscription) -> [String] {
        let orderedIDs = orderedEnabledOverrideIDs(for: subscription)
        var yamls = orderedIDs.map { storage.readOverrideBody(id: $0) }
        if !subscription.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            yamls.append(subscription.inlineOverrideYAML)
        }
        return yamls
    }

    // MARK: - Provider & Bounded Preview Readers (`[4.5]`, `[5.3]`)

    nonisolated private static func verifyExistingRegularFileInsideRuntime(
        _ candidateURL: URL, runtimeDir: URL
    ) -> URL? {
        let runtimeRoot = runtimeDir.resolvingSymlinksInPath().path
        let prefix = runtimeRoot.hasSuffix("/") ? runtimeRoot : runtimeRoot + "/"
        let resolved = candidateURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(prefix) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue
        else { return nil }
        return resolved
    }

    nonisolated private static func resolveSandboxedProviderURL(
        _ rawPath: String, runtimeDir: URL
    ) -> URL? {
        guard let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath) else { return nil }
        return verifyExistingRegularFileInsideRuntime(
            runtimeDir.appendingPathComponent(safeRel), runtimeDir: runtimeDir)
    }

    private func resolveProviderFileURLAsync(for provider: ProviderInfo) async -> URL? {
        let sectionKey = provider.kind == .proxy ? "proxy-providers" : "rule-providers"
        let lookupKey = "\(sectionKey)|\(provider.name)"
        let runtimeDir = storage.runtimeDir
        let runtimeConfigURL = storage.runtimeConfigURL

        if let running = coreState.runningInfo {
            guard let rawPath = running.providerPaths[lookupKey], !rawPath.isEmpty else { return nil }
            return await Task.detached(priority: .userInitiated) {
                Self.resolveSandboxedProviderURL(rawPath, runtimeDir: runtimeDir)
            }.value
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: runtimeConfigURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "stopped-\(mtime)"
        let targetURL: URL?
        if cachedProviderPathsKey == cacheKey {
            targetURL = cachedProviderPaths[lookupKey]
        } else {
            let parsed = await Task.detached(priority: .userInitiated) {
                Self.parseProviderFilePaths(runtimeConfigURL: runtimeConfigURL, runtimeDir: runtimeDir)
            }.value
            cachedProviderPathsKey = cacheKey
            cachedProviderPaths = parsed
            targetURL = parsed[lookupKey]
        }
        guard let targetURL else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.verifyExistingRegularFileInsideRuntime(targetURL, runtimeDir: runtimeDir)
        }.value
    }

    public func hasProviderFileAsync(for provider: ProviderInfo) async -> Bool {
        await resolveProviderFileURLAsync(for: provider) != nil
    }

    public func providerFileURL(for provider: ProviderInfo) -> URL? {
        let sectionKey = provider.kind == .proxy ? "proxy-providers" : "rule-providers"
        let lookupKey = "\(sectionKey)|\(provider.name)"
        if let running = coreState.runningInfo {
            guard let rawPath = running.providerPaths[lookupKey], !rawPath.isEmpty else { return nil }
            return Self.resolveSandboxedProviderURL(rawPath, runtimeDir: storage.runtimeDir)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: storage.runtimeConfigURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "stopped-\(mtime)"
        if cachedProviderPathsKey != cacheKey {
            cachedProviderPathsKey = cacheKey
            cachedProviderPaths = Self.parseProviderFilePaths(
                runtimeConfigURL: storage.runtimeConfigURL, runtimeDir: storage.runtimeDir)
        }
        guard let url = cachedProviderPaths[lookupKey] else { return nil }
        return Self.verifyExistingRegularFileInsideRuntime(url, runtimeDir: storage.runtimeDir)
    }

    nonisolated private static func parseProviderFilePaths(
        runtimeConfigURL: URL, runtimeDir: URL
    ) -> [String: URL] {
        guard
            case .success(let configData) = SafeFileIO.readRegularFile(
                atPath: runtimeConfigURL.path, maxBytes: YAMLCodec.maxBytes),
            let rawConfig = String(data: configData, encoding: .utf8),
            let parsed = try? YAMLCodec.parseMapping(rawConfig)
        else { return [:] }
        var map: [String: URL] = [:]
        for sectionKey in ["proxy-providers", "rule-providers"] {
            guard case .mapping(let providersMap) = parsed[sectionKey] else { continue }
            for (name, val) in providersMap {
                guard case .mapping(let entry) = val,
                    case .scalar(.string(let rawPath)) = entry["path"],
                    let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath)
                else { continue }
                map["\(sectionKey)|\(name)"] = runtimeDir.appendingPathComponent(safeRel)
            }
        }
        return map
    }

    public func readProviderContentAsync(for provider: ProviderInfo, maxBytes: Int = 512 * 1024) async -> (
        text: String, isMonospaced: Bool
    )? {
        let format = provider.format
        let en = language == .english
        guard let resolvedURL = await resolveProviderFileURLAsync(for: provider) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.loadBoundedProviderContent(
                url: resolvedURL, format: format, maxBytes: maxBytes, english: en)
        }.value
    }

    public func readSubscriptionPreviewAsync(
        id: UUID,
        context: SubscriptionPreviewContext? = nil,
        maxBytes: Int = 512 * 1024
    ) async -> (rawText: String, compiledText: String) {
        let en = language == .english
        let fileURL = storage.subscriptionFileURL(id: id)
        var effectiveSub = subscriptions.first { $0.id == id }
        if var sub = effectiveSub {
            if let enabledIDs = context?.enabledOverrideIDs {
                sub.enabledOverrideIDs = enabledIDs
            }
            if let inlineYAML = context?.inlineOverrideYAML {
                sub.inlineOverrideYAML = inlineYAML
            }
            if let ageKey = context?.ageIdentityKey {
                let trimmed = ageKey.trimmingCharacters(in: .whitespacesAndNewlines)
                sub.ageIdentityKey = trimmed.isEmpty ? nil : trimmed
            }
            effectiveSub = sub
        }
        let settingsSnap = context?.settings ?? settings
        let directPayload: Data? =
            context?.replacementData ?? context?.replacementYAML.map { Data($0.utf8) }
        let globalIDs = context?.globalOverrideIDs ?? resolvedGlobalOverrideIDs
        let preloadedLibrary = context?.overrideLibrary
        let knownOverrideIDs =
            preloadedLibrary.map { Set($0.keys) } ?? Set(overrides.map(\.id))
        let orderedIDs: [UUID] =
            effectiveSub.map {
                orderedEnabledOverrideIDs(for: $0, globalIDs: globalIDs, knownIDs: knownOverrideIDs)
            } ?? []
        let effectiveSubSnap = effectiveSub
        let ageIdentityKey = effectiveSub?.ageIdentityKey
        let hasSub = effectiveSub != nil
        let driverRef = driver
        let storageRef = storage

        return await Task.detached(priority: .userInitiated) {
            guard hasSub else {
                let rawFallback =
                    Self.loadBoundedProviderContent(
                        url: fileURL,
                        format: "yaml",
                        maxBytes: maxBytes,
                        english: en)?.text ?? ""
                let msg = en ? "# Subscription not found.\n" : "# 未找到该订阅。\n"
                return (rawFallback, msg)
            }

            var overridesSnap: [String] = orderedIDs.map { oid in
                preloadedLibrary?[oid] ?? storageRef.readOverrideBody(id: oid)
            }
            if let sub = effectiveSubSnap,
                !sub.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                overridesSnap.append(sub.inlineOverrideYAML)
            }

            let fullRaw: String
            let rawPreview: String
            if let replacementPayload = directPayload {
                do {
                    let decrypted = try AgeDecryptor.decryptIfNeeded(
                        replacementPayload, identityKey: ageIdentityKey)
                    fullRaw = decrypted
                    rawPreview = Self.truncateUTF8Preview(decrypted, maxBytes: maxBytes, english: en)
                } catch {
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let errText =
                        en
                        ? "# Failed to read replacement configuration:\n# \(reason)\n"
                        : "# 读取替换配置失败：\n# \(reason)\n"
                    return (errText, errText)
                }
            } else {
                do {
                    fullRaw = try storageRef.readSubscriptionBody(id: id)
                    rawPreview = Self.truncateUTF8Preview(fullRaw, maxBytes: maxBytes, english: en)
                } catch {
                    let fallbackPreview =
                        Self.loadBoundedProviderContent(
                            url: fileURL,
                            format: "yaml",
                            maxBytes: maxBytes,
                            english: en)?.text ?? ""
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let errText =
                        en
                        ? "# Failed to compile configuration preview:\n# \(reason)\n"
                        : "# 配置编译预览失败：\n# \(reason)\n"
                    return (fallbackPreview, errText)
                }
            }

            do {
                let (compiledSlice, wasTruncated) = try driverRef.compilePreview(
                    CoreCompileInput(
                        subscriptionYAML: fullRaw,
                        overrideYAMLs: overridesSnap,
                        settings: settingsSnap),
                    maxPreviewBytes: maxBytes)
                let boundedCompiled: String
                if wasTruncated {
                    let shownSize = L10n.formatBytes(Int64(maxBytes))
                    let footer =
                        en
                        ? "\n\n# --- Truncated: showing first \(shownSize) ---"
                        : "\n\n# --- 已截断：仅显示前 \(shownSize) ---"
                    boundedCompiled = UTF8Truncator.truncate(compiledSlice, maxBytes: maxBytes) + footer
                } else {
                    boundedCompiled = compiledSlice
                }
                return (rawPreview, boundedCompiled)
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let errText =
                    en
                    ? "# Failed to compile configuration preview:\n# \(reason)\n"
                    : "# 配置编译预览失败：\n# \(reason)\n"
                return (rawPreview, errText)
            }
        }.value
    }

    nonisolated static func truncateUTF8Preview(_ text: String, maxBytes: Int, english: Bool) -> String {
        let totalBytes = text.utf8.count
        guard totalBytes > maxBytes else { return text }
        let decoded = UTF8Truncator.truncate(text, maxBytes: maxBytes)
        let shownSize = L10n.formatBytes(Int64(maxBytes))
        let fullSize = L10n.formatBytes(Int64(totalBytes))
        let footer =
            english
            ? "\n\n# --- Truncated: showing first \(shownSize) of \(fullSize) ---"
            : "\n\n# --- 已截断：仅显示前 \(shownSize)（共 \(fullSize)）---"
        return decoded + footer
    }

    nonisolated static func loadBoundedProviderContent(
        url: URL,
        format: String?,
        maxBytes: Int,
        english: Bool = true
    ) -> (text: String, isMonospaced: Bool)? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let totalBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if format?.lowercased() == "mrs" || url.pathExtension.lowercased() == "mrs" {
            let size = L10n.formatBytes(totalBytes)
            return ("MRS · \(size)", false)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var slice = (try? handle.read(upToCount: maxBytes)) ?? Data()
        if slice.contains(0) {
            let size = L10n.formatBytes(totalBytes)
            return (english ? "Binary · \(size)" : "二进制文件 · \(size)", false)
        }
        var decoded = String(data: slice, encoding: .utf8)
        if decoded == nil && totalBytes > Int64(maxBytes) {
            for _ in 0..<3 where !slice.isEmpty {
                slice.removeLast()
                if let valid = String(data: slice, encoding: .utf8) {
                    decoded = valid
                    break
                }
            }
        }
        if let text = decoded {
            if totalBytes > Int64(maxBytes) {
                let shownSize = L10n.formatBytes(Int64(maxBytes))
                let fullSize = L10n.formatBytes(totalBytes)
                let footer =
                    english
                    ? "\n\n# --- Truncated: showing first \(shownSize) of \(fullSize) ---"
                    : "\n\n# --- 已截断：仅显示前 \(shownSize)（共 \(fullSize)）---"
                return (text + footer, true)
            }
            return (text, true)
        }
        let size = L10n.formatBytes(totalBytes)
        return (english ? "Binary · \(size)" : "二进制文件 · \(size)", false)
    }

    @discardableResult
    public func openSubscriptionFile(id: UUID, showErrorToast: Bool = true) -> String? {
        let url = storage.subscriptionFileURL(id: id)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
            return nil
        } else {
            return reportError(
                AppError.notFound(language == .english ? "Subscription source file not found." : "未找到订阅源文件。"),
                showToast: showErrorToast)
        }
    }

    @discardableResult
    public func openProviderFile(_ provider: ProviderInfo, showErrorToast: Bool = true) -> String? {
        guard let url = providerFileURL(for: provider) else {
            return reportError(
                AppError.notFound(
                    language == .english ? "Provider resource file not found." : "未找到该集合的本地资源文件。"),
                showToast: showErrorToast)
        }
        return openResolvedProviderFileURL(url)
    }

    @discardableResult
    public func openProviderFileAsync(_ provider: ProviderInfo, showErrorToast: Bool = true) async -> String?
    {
        guard let url = await resolveProviderFileURLAsync(for: provider) else {
            return reportError(
                AppError.notFound(
                    language == .english ? "Provider resource file not found." : "未找到该集合的本地资源文件。"),
                showToast: showErrorToast)
        }
        return openResolvedProviderFileURL(url)
    }

    private func openResolvedProviderFileURL(_ url: URL) -> String? {
        let blockedExtensions: Set<String> = [
            "app", "command", "tool", "pkg", "dmg", "sh", "action", "workflow",
        ]
        if blockedExtensions.contains(url.pathExtension.lowercased()) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return nil
        }
        NSWorkspace.shared.open(url)
        return nil
    }

    // MARK: - Subscription Auto-Update Scheduler (`[2.13]`)

    private var hasAutoUpdateSubscriptions: Bool {
        subscriptions.contains { ($0.effectiveAutoUpdateIntervalMinutes ?? 0) > 0 }
    }

    internal func rescheduleSubscriptionTimerIfActive() {
        guard !isShuttingDown else { return }
        if !hasAutoUpdateSubscriptions {
            schedulerSleepTask?.cancel()
            schedulerSleepTask = nil
            scheduleTask?.cancel()
            scheduleTask = nil
            return
        }
        if scheduleTask != nil {
            // Wake only the sleep step — NEVER cancel `scheduleTask` mid-refresh!
            schedulerSleepTask?.cancel()
            schedulerSleepTask = nil
        } else {
            startSubscriptionScheduler()
        }
    }

    internal func startSubscriptionScheduler() {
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
                let snapshot = self.subscriptions
                for sub in snapshot {
                    if Task.isCancelled || self.isShuttingDown { break }
                    guard let intervalMinutes = sub.effectiveAutoUpdateIntervalMinutes, intervalMinutes > 0
                    else {
                        continue
                    }
                    let normalDue = sub.updatedAt.addingTimeInterval(Double(intervalMinutes) * 60)
                    let retryDue = self.subscriptionRetryAfter[sub.id] ?? .distantPast
                    let due = max(normalDue, retryDue)
                    if now >= due {
                        await self.performRefreshSubscription(
                            sub.id,
                            notifyError: false,
                            showErrorToast: false,
                            showSuccessToast: false,
                            fromScheduler: true)
                    }
                }
                if Task.isCancelled || self.isShuttingDown { break }

                // Compute `earliestDue` AFTER refreshing due subscriptions so newly updated intervals
                // and 5m/15m failure backoffs are accurately scheduled (`[2.13]`).
                var earliestDue: Date?
                for sub in self.subscriptions {
                    guard let intervalMinutes = sub.effectiveAutoUpdateIntervalMinutes, intervalMinutes > 0
                    else {
                        continue
                    }
                    let normalDue = sub.updatedAt.addingTimeInterval(Double(intervalMinutes) * 60)
                    let retryDue = self.subscriptionRetryAfter[sub.id] ?? .distantPast
                    let due = max(normalDue, retryDue)
                    if earliestDue == nil || due < earliestDue! {
                        earliestDue = due
                    }
                }

                guard let nextDue = earliestDue else {
                    // Zero auto-update subscriptions remain: park completely with zero idle wakeups.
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
