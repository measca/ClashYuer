import Foundation

extension AppState {
    // MARK: - Candidate Prevalidation & Staged Overrides Commit

    func clearValidatedCompileIfMatching(subscriptionID: UUID? = nil) {
        if let subscriptionID {
            if pendingValidatedCompile?.subscriptionID == subscriptionID { pendingValidatedCompile = nil }
        } else {
            pendingValidatedCompile = nil
        }
    }

    func prevalidateAndCacheCandidate(
        installation: CoreInstallation,
        subscriptionID: UUID,
        subscriptionYAML: String,
        preparsedSubscription: YAMLMapping? = nil,
        overrideYAMLs: [String],
        settings: AppSettings
    ) async throws {
        let ipv6Hint: Bool? =
            settings.tunEnabled
            ? await Task.detached(priority: .userInitiated) { MihomoTunIPv6.available() }.value
            : nil
        let compiled = try await coreManager.validateCandidate(
            installation: installation,
            subscriptionID: subscriptionID,
            runningInfo: coreState.runningInfo,
            subscriptionYAML: subscriptionYAML,
            preparsedSubscription: preparsedSubscription,
            overrideYAMLs: overrideYAMLs,
            settings: settings,
            ipv6Available: ipv6Hint)
        if coreState.isRunning || coreOps.isLocked {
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

    struct StagedOverridesCommit {
        let activeOverridesChanged: Bool
        let rollback: @MainActor () async -> Void
    }

    func stageOverridesDraft(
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
            (oldActiveIDs != newActiveIDs) || newActiveIDs.contains(where: { relevantEdits[$0] != nil })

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
                else { return nil }
                var yamls = newActiveIDs.map { id in
                    relevantEdits[id] ?? storageRef.readOverrideBody(id: id)
                }
                if !candidateInlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    yamls.append(candidateInlineYAML)
                }
                return (subYAML, yamls)
            }.value

        if let loadedCandidate, let install = selectedInstallation, let sub = candidateSub {
            var effectiveSettings = candidateSettings ?? settings
            if effectiveSettings.systemProxy.enabled && !effectiveSettings.proxy.listeners.hasProxyListener {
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
                for id in backupTargetIDs { backups[id] = storageRef.readOverrideBody(id: id) }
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
                for removed in removedIDs { storageRef.deleteOverrideBody(id: removed) }
                return backups
            }.value
        } catch {
            pendingValidatedCompile = nil
            throw error
        }

        if isShuttingDown {
            pendingValidatedCompile = nil
            await Task.detached(priority: .userInitiated) {
                for (id, prev) in backupYAMLs { try? storageRef.restoreOverrideBody(prev, id: id) }
                for id in newlyCreatedIDs { storageRef.deleteOverrideBody(id: id) }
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
            }
            return OverrideItem(id: entry.id, name: entry.name, updatedAt: now)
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
                    for (id, prev) in backupYAMLs { try? storageRef.restoreOverrideBody(prev, id: id) }
                    for id in newlyCreatedIDs { storageRef.deleteOverrideBody(id: id) }
                }.value
                self.saveData()
            })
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

    func loadEffectiveOverrideYAMLsAsync(for subscription: Subscription) async -> [String] {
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
}
