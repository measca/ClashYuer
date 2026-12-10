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
        let stopGeneration = coreOps.stopGeneration
        do {
            try await coreOps.settingsGate.withLock {
                guard !isShuttingDown, id != selectedSubscriptionID,
                    subscriptions.contains(where: { $0.id == id })
                else { return }
                coreOps.deferBackgroundSaves()
                defer { resumeBackgroundSaves() }
                var candidate = persistableData
                candidate.selectedSubscriptionID = id
                try await storage.saveStateConfirmed(candidate)
                proxySession.cancelActiveTasks()
                selectedSubscriptionID = id
                let allowHotReload = settings.general.hotReloadOnSubscriptionSwitch
                enqueueCoreActivation(
                    allowHotReload: allowHotReload,
                    closeConnectionsOnHotReload: allowHotReload
                        && settings.general.closeConnectionsOnHotReload,
                    expectedStopGeneration: stopGeneration)
            }
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
        return nil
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
        let stopGeneration = coreOps.stopGeneration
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
        try await appendSubscription(sub, stopGeneration: stopGeneration)
    }

    func addLocalSubscription(
        name: String,
        yaml: String,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID] = []
    ) async throws {
        guard !isShuttingDown else { throw AppError.cancelled }
        let stopGeneration = coreOps.stopGeneration
        let subID = UUID()
        try await SourceFetcher.writeValidatedLocalPayload(
            yaml, ageIdentityKey: Self.normalizedNonEmpty(ageIdentityKey), to: storage, id: subID)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = Subscription(
            id: subID,
            name: trimmedName.isEmpty ? "Local Profile" : trimmedName,
            kind: .local, enabledOverrideIDs: enabledOverrideIDs)
        try await appendSubscription(sub, stopGeneration: stopGeneration)
    }

    private func appendSubscription(_ sub: Subscription, stopGeneration: UInt64) async throws {
        do {
            try await coreOps.settingsGate.withLock {
                guard !isShuttingDown else { throw AppError.cancelled }
                var candidate = persistableData
                let selectFirst = selectedSubscriptionID == nil
                candidate.subscriptions.append(sub)
                if selectFirst { candidate.selectedSubscriptionID = sub.id }
                coreOps.deferBackgroundSaves()
                defer { resumeBackgroundSaves() }
                try await storage.saveStateConfirmed(candidate)
                subscriptions.append(sub)
                if selectFirst {
                    selectedSubscriptionID = sub.id
                    enqueueCoreActivation(expectedStopGeneration: stopGeneration)
                }
            }
        } catch {
            storage.deleteSubscriptionBody(id: sub.id)
            saveData()
            throw error
        }
        if sub.effectiveAutoUpdateIntervalMinutes != nil { rescheduleSubscriptionTimerIfActive() }
    }

    private func commitSubscriptionChange(
        id: UUID, replacementYAML: String?, stopGeneration: UInt64, coldStart: Bool,
        applyMetadata: @escaping @MainActor (_ current: inout Subscription, _ previous: Subscription) -> Void
    ) async throws -> String {
        var activationRequested = false
        defer {
            if !activationRequested { coreOps.clearValidatedCompileIfMatching(subscriptionID: id) }
        }
        return try await coreOps.settingsGate.withLock {
            guard !isShuttingDown, let index = subscriptions.firstIndex(where: { $0.id == id }) else {
                throw AppError.cancelled
            }
            coreOps.deferBackgroundSaves()
            defer { resumeBackgroundSaves() }

            let previous = subscriptions[index]
            var submitted = previous
            applyMetadata(&submitted, previous)
            let backup: AppStorage.SubscriptionBackup =
                if let replacementYAML {
                    try await storage.writeSubscriptionWithBackupAsync(yaml: replacementYAML, id: id)
                } else {
                    .unchanged
                }
            let bodyChanged: Bool
            if case .unchanged = backup { bodyChanged = false } else { bodyChanged = true }
            let inlineChanged = submitted.inlineOverrideYAML != previous.inlineOverrideYAML
            do {
                guard !isShuttingDown else { throw AppError.cancelled }
                var candidate = persistableData
                submitted.selectedNodes = candidate.subscriptions[index].selectedNodes
                candidate.subscriptions[index] = submitted
                try await storage.saveStateConfirmed(candidate)
            } catch {
                let writeError = error
                do {
                    try await storage.restoreSubscriptionAfterRejectedSave(
                        backup, id: id, previousInlineYAML: inlineChanged ? previous.inlineOverrideYAML : nil)
                } catch {
                    throw AppError.storage(
                        [writeError.localizedDescription, error.localizedDescription]
                            .joined(separator: "\n"))
                }
                throw writeError
            }

            submitted.selectedNodes = subscriptions[index].selectedNodes
            subscriptions[index] = submitted
            storage.removeSubscriptionBackup(backup)
            let configChanged =
                bodyChanged || inlineChanged || submitted.enabledOverrideIDs != previous.enabledOverrideIDs
            if configChanged, selectedSubscriptionID == id, !coreOps.stopRequested,
                coreOps.stopGeneration == stopGeneration, coldStart || coreState.isRunning || coreOps.isLocked
            {
                activationRequested = true
                enqueueCoreActivation(
                    allowHotReload: settings.general.hotReloadOnSubscriptionSwitch,
                    expectedStopGeneration: stopGeneration, coldStart: coldStart,
                    allowInteractiveHelper: coldStart)
            }
            return submitted.name
        }
    }

    func updateSubscription(
        _ updated: Subscription, localYAML: String? = nil, originalBindingIDs: [UUID]? = nil
    ) async throws {
        let stopGeneration = coreOps.stopGeneration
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
                current: current, stopGeneration: stopGeneration,
                localYAML: localYAML, remoteFetchParamsChanged: needsRefetch(from: current))
        }
    }

    private func commitUpdatedSubscription(
        _ updated: Subscription, bindingBase: [UUID], current: Subscription, stopGeneration: UInt64,
        localYAML: String?, remoteFetchParamsChanged: Bool
    ) async throws {
        let targetID = updated.id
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

        _ = try await commitSubscriptionChange(
            id: targetID, replacementYAML: hasReplacement ? candidateYAML : nil,
            stopGeneration: stopGeneration, coldStart: true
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
        if fetchedSnapshot != nil { subscriptionScheduler.recordSuccess(id: targetID) }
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
        defer { refreshingSubscriptionIDs.remove(id) }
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
        let stopGeneration = coreOps.stopGeneration
        do {
            guard subscriptions.contains(where: { $0.id == id }) else { return .skipped }
            if selectedSubscriptionID != id || selectedInstallation == nil {
                let storageRef = storage
                try await Task.detached(priority: .userInitiated) {
                    try YAMLCodec.validateMapping(storageRef.readSubscriptionBody(id: id))
                }.value
            }
            guard !isShuttingDown, !Task.isCancelled else { return .cancelled }
            guard let idx = subscriptions.firstIndex(where: { $0.id == id }) else { return .skipped }
            subscriptions[idx].updatedAt = Date()
            subscriptions[idx].lastError = nil
            let updatedName = subscriptions[idx].name
            saveData()
            if selectedSubscriptionID == id {
                enqueueCoreActivation(
                    allowHotReload: settings.general.hotReloadOnSubscriptionSwitch,
                    expectedStopGeneration: stopGeneration)
            }
            appendLog(.info, "Reloaded local subscription '\(updatedName)'.")
            return .updated
        } catch {
            if error is CancellationError || (error as? AppError) == .cancelled || Task.isCancelled {
                return .cancelled
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let idx = subscriptions.firstIndex(where: { $0.id == id }) {
                subscriptions[idx].lastError = message
                saveData()
            }
            appendLog(.error, message)
            return .failed(message)
        }
    }

    private func executeRefreshSubscription(
        _ id: UUID,
        initialSub sub: Subscription,
        url: URL,
        trigger: SubscriptionRefreshTrigger
    ) async -> SubscriptionRefreshOutcome {
        let stopGeneration = coreOps.stopGeneration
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
            let updatedName = try await commitSubscriptionChange(
                id: id, replacementYAML: fetched.yaml, stopGeneration: stopGeneration,
                coldStart: trigger == .manual
            ) { current, _ in
                current.updatedAt = Date()
                current.lastError = nil
                if let usage = fetched.usage {
                    current.usage = usage
                } else {
                    current.usage?.expireAt = nil
                    current.usage?.neverExpires = false
                }
                if let website = fetched.websiteURL { current.websiteURL = website }
                if let interval = fetched.recommendedIntervalMinutes {
                    current.recommendedIntervalMinutes = interval
                }
            }
            subscriptionScheduler.recordSuccess(id: id)
            appendLog(.info, "Refreshed subscription '\(updatedName)'.")
            if trigger == .manual { rescheduleSubscriptionTimerIfActive() }
            return .updated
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
        return await SubscriptionScheduler.runBoundedBatch(targets: remoteTargets) { [weak self] id in
            guard let self else { return .cancelled }
            return await self.refreshSubscription(id)
        }
    }

    @discardableResult
    func deleteSubscription(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        let activationGeneration = coreOps.stopRequested ? nil : coreOps.stopGeneration
        subscriptionScheduler.cancelRefresh(id: id)
        return try? await subscriptionScheduler.withSubscriptionLock(id) {
            await removeSubscription(
                id, activationGeneration: activationGeneration, showErrorToast: showErrorToast)
        }
    }

    private func removeSubscription(
        _ id: UUID, activationGeneration: UInt64?, showErrorToast: Bool
    ) async -> String? {
        do {
            while true {
                let stopRequired = try await coreOps.settingsGate.withLock { () -> Bool in
                    guard !isShuttingDown else { throw AppError.cancelled }
                    guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { return false }
                    // Decide whether to stop using the list that will actually be committed.
                    if subscriptions.count == 1,
                        isCoreVisuallyActive || coreState.isStopUnconfirmed || coreOps.isLocked
                            || coreOps.activationTask != nil || coreOps.pendingActivation != nil
                    {
                        return true
                    }

                    coreOps.deferBackgroundSaves()
                    defer { resumeBackgroundSaves() }
                    let wasActive = isActiveOrStartingSubscription(id)
                    var candidate = persistableData
                    candidate.subscriptions.remove(at: index)
                    if selectedSubscriptionID == id {
                        candidate.selectedSubscriptionID = candidate.subscriptions.first?.id
                    }
                    try await storage.saveStateConfirmed(candidate, deletingSubscription: id)
                    subscriptions.remove(at: index)
                    selectedSubscriptionID = candidate.selectedSubscriptionID
                    if wasActive, selectedSubscriptionID != nil, let activationGeneration {
                        enqueueCoreActivation(
                            allowHotReload: settings.general.hotReloadOnSubscriptionSwitch,
                            expectedStopGeneration: activationGeneration)
                    }
                    return false
                }
                guard stopRequired else { break }
                // The startup worker can be waiting to read its inputs under settingsGate.
                if let error = await stopCore(showErrorToast: showErrorToast) { return error }
            }
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
        subscriptionScheduler.removeSubscriptionState(id: id)
        rescheduleSubscriptionTimerIfActive()
        return nil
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
