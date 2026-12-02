import Foundation

extension AppState {
    // MARK: - Live Runtime Actions & Hot Patching

    func setMode(_ mode: CoreMode) async {
        let previousPreference = modePreference
        let previousRunning = coreState.runningInfo
        let previousEffectiveMode = previousRunning?.observedConfig.mode ?? previousPreference
        modePatchGeneration &+= 1
        let patchGen = modePatchGeneration

        modePreference = mode
        if let info = previousRunning, info.observedConfig.mode != mode {
            coreState = .running(info.with(observedConfig: info.observedConfig.with(mode: mode)))
        }

        guard let runningAtStart = coreState.runningInfo else {
            lastSyncedCoreSettings.mode = mode
            saveData()
            return
        }
        guard let session = await coreManager.session() else {
            if modePatchGeneration == patchGen {
                modePreference = previousPreference
                if let prev = previousRunning, coreState.runningInfo?.pid == prev.pid {
                    coreState = .running(prev)
                }
            }
            return
        }
        do {
            try await session.setMode(mode)
            if previousEffectiveMode != mode && generalSettings.autoCloseConnections {
                try? await session.closeAllConnections()
            }
            guard modePatchGeneration == patchGen else { return }
            if let latestInfo = await coreManager.currentState().runningInfo,
                latestInfo.pid == runningAtStart.pid
            {
                let patchedObserved = latestInfo.observedConfig.with(mode: mode)
                if let synced = await coreManager.updateActiveCompiledSHA(observedConfig: patchedObserved),
                    synced.info.pid == runningAtStart.pid,
                    modePatchGeneration == patchGen
                {
                    lastCoreStateSequence = max(lastCoreStateSequence, synced.sequence)
                    coreState = .running(synced.info)
                }
            }
            lastSyncedCoreSettings.mode = mode
            saveData()
        } catch {
            if modePatchGeneration == patchGen {
                modePreference = previousPreference
                if let prev = previousRunning, coreState.runningInfo?.pid == prev.pid {
                    coreState = .running(prev)
                }
            }
            reportError(error)
        }
    }

    func syncHotPatchedRunningConfig(session: MihomoSession) async {
        guard let info = coreState.runningInfo else { return }
        let observed = (try? await session.config()) ?? info.observedConfig
        if let updated = await coreManager.updateActiveCompiledSHA(observedConfig: observed),
            updated.info.pid == info.pid
        {
            lastCoreStateSequence = max(lastCoreStateSequence, updated.sequence)
            coreState = .running(updated.info)
        }
    }

    @discardableResult
    func updateLogLevel(_ level: LogLevel, showErrorToast: Bool = true) async -> String? {
        let previousLevel = proxySettings.logLevel
        proxySettings.logLevel = level
        if let session = await coreManager.session() {
            do {
                try await session.setLogLevel(level)
                await syncHotPatchedRunningConfig(session: session)
                lastSyncedCoreSettings.proxy.logLevel = level
                saveData()
                syncLogStream(forceRestart: true)
            } catch {
                proxySettings.logLevel = previousLevel
                return reportError(error, showToast: showErrorToast)
            }
        } else {
            lastSyncedCoreSettings.proxy.logLevel = level
            saveData()
        }
        return nil
    }

    func triggerSelectProxy(group: String, proxy: String) {
        let optimisticSnapshot: (previous: String?, applied: Bool, knownUnchanged: Bool) = {
            guard let idx = proxyGroups.firstIndex(where: { $0.name == group }) else {
                return (nil, false, false)
            }
            let prev = proxyGroups[idx].selected
            guard prev != proxy else { return (prev, false, true) }
            proxyGroups[idx].selected = proxy
            return (prev, true, false)
        }()
        Task { @MainActor [weak self] in
            await self?.performSelectProxy(group: group, proxy: proxy, optimisticSnapshot: optimisticSnapshot)
        }
    }

    func selectProxy(group: String, proxy: String) async {
        let currentSelected =
            proxyGroups.first(where: { $0.name == group })?.selected
            ?? selectedSubscription?.selectedNodes[group]
        await performSelectProxy(
            group: group, proxy: proxy,
            optimisticSnapshot: (previous: nil, applied: false, knownUnchanged: currentSelected == proxy))
    }

    private func performSelectProxy(
        group: String,
        proxy: String,
        optimisticSnapshot: (previous: String?, applied: Bool, knownUnchanged: Bool)
    ) async {
        func rollbackOptimisticSelectionIfNeeded() {
            guard optimisticSnapshot.applied,
                let idx = proxyGroups.firstIndex(where: { $0.name == group }),
                proxyGroups[idx].selected == proxy
            else { return }
            proxyGroups[idx].selected = optimisticSnapshot.previous
        }

        let targetSubID = coreState.runningInfo?.subscriptionID ?? selectedSubscriptionID
        guard let session = await coreManager.session() else {
            rollbackOptimisticSelectionIfNeeded()
            return
        }
        do {
            try await session.selectProxy(group: group, proxy: proxy)
            if !optimisticSnapshot.knownUnchanged && generalSettings.autoCloseConnections {
                let targetGroup = generalSettings.autoCloseGroupConnectionsOnly ? group : nil
                try? await session.closeConnections(inGroup: targetGroup)
            }
            if let subID = targetSubID,
                let idx = subscriptions.firstIndex(where: { $0.id == subID }),
                subscriptions[idx].selectedNodes[group] != proxy
            {
                subscriptions[idx].selectedNodes[group] = proxy
                saveData()
            }
            await refreshProxyGroups()
        } catch {
            rollbackOptimisticSelectionIfNeeded()
            reportError(error)
        }
    }

    private func publishOrDropProxyGroups(_ groups: [ProxyGroup], keepWhenHidden: Bool = false) {
        if releaseIdlePopoverDataWhenHidden && !isPopoverVisible && !keepWhenHidden {
            if !proxyGroups.isEmpty { proxyGroups.removeAll(keepingCapacity: false) }
        } else {
            proxyGroups = groups
        }
    }

    func loadAndReplayProxyGroups(for subscriptionID: UUID) async {
        defer {
            if replayingSubscriptionID == subscriptionID { replayingSubscriptionID = nil }
        }
        guard let session = await coreManager.session() else {
            proxyGroups = []
            return
        }
        isRefreshingProxyGroups = true
        defer { isRefreshingProxyGroups = false }
        do {
            var fetchedGroups = try await session.proxyGroups()
            if let sub = subscriptions.first(where: { $0.id == subscriptionID }) {
                let pendingSelections: [(group: String, proxy: String)] = fetchedGroups.compactMap { group in
                    guard group.isSelectable else { return nil }
                    if let desired = sub.selectedNodes[group.name] {
                        guard desired != group.selected,
                            group.nodes.contains(where: { $0.name == desired })
                        else { return nil }
                        return (group.name, desired)
                    }
                    guard let defaultFirst = group.nodes.first?.name,
                        defaultFirst != "COMPATIBLE",
                        group.selected != defaultFirst
                    else { return nil }
                    return (group.name, defaultFirst)
                }
                if !pendingSelections.isEmpty {
                    let replayedAny = await withTaskGroup(of: Bool.self) { taskGroup in
                        for item in pendingSelections {
                            taskGroup.addTask {
                                (try? await session.selectProxy(group: item.group, proxy: item.proxy)) != nil
                            }
                        }
                        var anySucceeded = false
                        for await ok in taskGroup where ok { anySucceeded = true }
                        return anySucceeded
                    }
                    if replayedAny, let postReplay = try? await session.proxyGroups() {
                        fetchedGroups = postReplay
                    }
                }
            }
            let merged = mergeSessionLatencyState(into: fetchedGroups)
            syncLiveSelectedNodes(from: merged, subscriptionID: subscriptionID)
            publishOrDropProxyGroups(merged)
        } catch {
            appendLog(.warning, "Failed to load proxy groups: \(error.localizedDescription)")
        }
    }

    func refreshProxyGroups(
        syncSelectionRecord: Bool = true,
        keepWhenHidden: Bool = false
    ) async {
        guard let session = await coreManager.session() else {
            proxyGroups = []
            return
        }
        isRefreshingProxyGroups = true
        defer { isRefreshingProxyGroups = false }
        do {
            let merged = mergeSessionLatencyState(into: try await session.proxyGroups())
            if syncSelectionRecord,
                let runningSubID = coreState.runningInfo?.subscriptionID,
                replayingSubscriptionID != runningSubID
            {
                syncLiveSelectedNodes(from: merged, subscriptionID: runningSubID)
            }
            publishOrDropProxyGroups(merged, keepWhenHidden: keepWhenHidden)
        } catch {
            appendLog(.warning, "Failed to load proxy groups: \(error.localizedDescription)")
        }
    }

    private func mergeSessionLatencyState(into fetchedGroups: [ProxyGroup]) -> [ProxyGroup] {
        for group in fetchedGroups {
            for node in group.nodes where node.delayMs != nil {
                sessionTimedOutNodes.remove(node.name)
            }
        }
        guard !sessionTimedOutNodes.isEmpty else { return fetchedGroups }
        return fetchedGroups.map { group in
            var copy = group
            var groupChanged = false
            copy.nodes = group.nodes.map { node -> ProxyNode in
                guard !node.isBuiltInPolicy, node.delayMs == nil, !node.timedOut, node.alive,
                    sessionTimedOutNodes.contains(node.name)
                else { return node }
                groupChanged = true
                return ProxyNode(name: node.name, type: node.type, alive: false, delayMs: nil, timedOut: true)
            }
            return groupChanged ? copy : group
        }
    }

    private func syncLiveSelectedNodes(from groups: [ProxyGroup], subscriptionID: UUID) {
        guard let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else { return }
        var updatedMap = subscriptions[idx].selectedNodes
        var changed = false
        if !groups.isEmpty {
            let validSelectableNames = Set(groups.lazy.filter(\.isSelectable).map(\.name))
            let beforeCount = updatedMap.count
            updatedMap = updatedMap.filter { validSelectableNames.contains($0.key) }
            if updatedMap.count != beforeCount { changed = true }
        }
        for group in groups where group.isSelectable {
            guard let liveSelected = group.selected, !liveSelected.isEmpty else { continue }
            if liveSelected == "COMPATIBLE", updatedMap[group.name] != nil { continue }
            if let existing = updatedMap[group.name],
                existing != liveSelected,
                !group.nodes.contains(where: { $0.name == existing }),
                group.nodes.count == 1,
                group.nodes[0].name == "COMPATIBLE" || group.nodes[0].name == "DIRECT"
            {
                continue
            }
            if updatedMap[group.name] != liveSelected {
                updatedMap[group.name] = liveSelected
                changed = true
            }
        }
        if changed {
            subscriptions[idx].selectedNodes = updatedMap
            saveData()
        }
    }

    // MARK: - Latency Testing

    var effectiveLatencyConcurrency: Int {
        let configured = generalSettings.latencyConcurrency
        return GeneralSettings.latencyConcurrencyRange.contains(configured)
            ? configured : GeneralSettings.defaultLatencyConcurrency
    }

    func effectiveLatencyTestURL(groupURL: String? = nil) -> String {
        let configured = generalSettings.latencyTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedConfigured =
            GeneralSettings.isValidLatencyTestURL(configured)
            ? configured : GeneralSettings.defaultLatencyTestURL
        if normalizedConfigured != GeneralSettings.defaultLatencyTestURL { return normalizedConfigured }
        let trimmedGroup = groupURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return GeneralSettings.isValidLatencyTestURL(trimmedGroup) ? trimmedGroup : normalizedConfigured
    }

    func effectiveLatencyTimeoutMs(groupTimeout: Int? = nil) -> Int {
        let configured =
            (500...30000).contains(generalSettings.latencyTimeoutMs)
            ? generalSettings.latencyTimeoutMs : GeneralSettings.defaultLatencyTimeoutMs
        if configured != GeneralSettings.defaultLatencyTimeoutMs { return configured }
        if let groupTimeout, groupTimeout > 0 { return min(30000, max(500, groupTimeout)) }
        return configured
    }

    static func isExpectedLatencyTimeout(_ error: Error) -> Bool {
        if let urlErr = error as? URLError, urlErr.code == .timedOut { return true }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut { return true }
        if let code = (error as? AppError)?.httpStatusCode, [408, 502, 503, 504].contains(code) {
            return true
        }
        let desc = error.localizedDescription
        return desc.contains("Timeout") || desc.contains("timed out")
    }

    private struct LeafLatencyTarget: Sendable {
        let name: String
        let url: String
        let timeoutMs: Int
    }

    private func collectUniqueLeafNodes(
        from groups: [ProxyGroup],
        groupsByName: [String: ProxyGroup]
    ) -> [LeafLatencyTarget] {
        var visitedGroups: Set<String> = []
        var seenNodes: Set<String> = []
        var results: [LeafLatencyTarget] = []

        func walk(_ group: ProxyGroup, inheritedURL: String?, inheritedTimeout: Int?) {
            guard visitedGroups.insert(group.name).inserted else { return }
            let url =
                (group.testURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? group.testURL : inheritedURL
            let timeout = (group.timeoutMs ?? 0) > 0 ? group.timeoutMs : inheritedTimeout

            for node in group.nodes {
                if let nested = groupsByName[node.name] {
                    walk(nested, inheritedURL: url, inheritedTimeout: timeout)
                } else if !node.isBuiltInPolicy, seenNodes.insert(node.name).inserted {
                    results.append(
                        LeafLatencyTarget(
                            name: node.name,
                            url: effectiveLatencyTestURL(groupURL: url),
                            timeoutMs: effectiveLatencyTimeoutMs(groupTimeout: timeout)))
                }
            }
        }

        for group in groups { walk(group, inheritedURL: group.testURL, inheritedTimeout: group.timeoutMs) }
        return results
    }

    func patchNodeLatenciesBatch(_ updates: [String: Int?]) {
        guard !updates.isEmpty else { return }
        for (name, maybeDelay) in updates {
            if maybeDelay.map({ $0 >= 0 }) ?? false {
                sessionTimedOutNodes.remove(name)
            } else {
                sessionTimedOutNodes.insert(name)
            }
        }
        var changed = false
        var updatedGroups = proxyGroups
        for gIdx in updatedGroups.indices {
            var nodes = updatedGroups[gIdx].nodes
            var groupChanged = false
            for nIdx in nodes.indices {
                let name = nodes[nIdx].name
                guard let maybeDelay = updates[name] else { continue }
                let old = nodes[nIdx]
                let isAlive = maybeDelay.map { $0 >= 0 } ?? false
                nodes[nIdx] = ProxyNode(
                    name: old.name, type: old.type, alive: isAlive,
                    delayMs: isAlive ? maybeDelay.map { max(1, $0) } : nil, timedOut: !isAlive)
                groupChanged = true
            }
            if groupChanged {
                updatedGroups[gIdx].nodes = nodes
                changed = true
            }
        }
        if changed { proxyGroups = updatedGroups }
    }

    private func runConcurrentNodeLatencyTests(
        _ targets: [LeafLatencyTarget],
        session: MihomoSession,
        generation: UInt64,
        maxConcurrency: Int,
        onFlushCompleted: (@MainActor ([String]) -> Void)? = nil
    ) async {
        guard !targets.isEmpty else { return }
        var nextIndex = 0
        var pendingUpdates: [String: Int?] = [:]
        var nextFlushAt = ContinuousClock.now + .milliseconds(120)

        await withTaskGroup(of: (String, Int?, Error?).self) { taskGroup in
            func spawnNext() {
                let target = targets[nextIndex]
                nextIndex += 1
                taskGroup.addTask {
                    do {
                        let delay = try await session.testLatency(
                            proxy: target.name, url: target.url, timeoutMs: target.timeoutMs)
                        return (target.name, delay, nil)
                    } catch {
                        return (target.name, nil, error)
                    }
                }
            }
            while nextIndex < min(maxConcurrency, targets.count) { spawnNext() }

            for await (name, delay, error) in taskGroup {
                guard self.latencyGeneration == generation else {
                    taskGroup.cancelAll()
                    return
                }
                if let error {
                    if !(error is CancellationError) {
                        if !Self.isExpectedLatencyTimeout(error) {
                            appendLog(.warning, "Latency test error: \(error.localizedDescription)")
                        }
                        pendingUpdates[name] = .some(nil)
                    }
                } else {
                    pendingUpdates[name] = .some(delay)
                }

                let now = ContinuousClock.now
                if !pendingUpdates.isEmpty && now >= nextFlushAt && self.latencyGeneration == generation {
                    let completedNames = Array(pendingUpdates.keys)
                    patchNodeLatenciesBatch(pendingUpdates)
                    onFlushCompleted?(completedNames)
                    pendingUpdates.removeAll(keepingCapacity: true)
                    nextFlushAt = now + .milliseconds(120)
                }

                if !Task.isCancelled && self.latencyGeneration == generation && nextIndex < targets.count {
                    spawnNext()
                }
            }
        }

        if !pendingUpdates.isEmpty && !Task.isCancelled && latencyGeneration == generation {
            let completedNames = Array(pendingUpdates.keys)
            patchNodeLatenciesBatch(pendingUpdates)
            onFlushCompleted?(completedNames)
        }
    }

    private func beginTestingProxies(_ names: [String]) {
        guard !names.isEmpty else { return }
        var updated = testingProxies
        for name in names {
            testingProxyCounts[name] = (testingProxyCounts[name] ?? 0) + 1
            updated.insert(name)
        }
        if updated != testingProxies { testingProxies = updated }
    }

    private func endTestingProxies(_ names: [String]) {
        guard !names.isEmpty else { return }
        var updated = testingProxies
        for name in names {
            let remaining = (testingProxyCounts[name] ?? 1) - 1
            if remaining <= 0 {
                testingProxyCounts.removeValue(forKey: name)
                updated.remove(name)
            } else {
                testingProxyCounts[name] = remaining
            }
        }
        if updated != testingProxies { testingProxies = updated }
    }

    func cancelActiveLatencyTasks() {
        latencyGeneration &+= 1
        for task in activeLatencyTasks.values { task.cancel() }
        activeLatencyTasks.removeAll()
        testingProxyCounts.removeAll()
        if !testingProxies.isEmpty { testingProxies = [] }
        if isTestingAllGroups { isTestingAllGroups = false }
    }

    private func runTrackedLatencyTask(_ operation: @escaping @MainActor () async -> Void) async {
        let token = UUID()
        let task = Task { @MainActor in await operation() }
        activeLatencyTasks[token] = task
        await task.value
        activeLatencyTasks.removeValue(forKey: token)
    }

    func testLatency(proxy: String, testURL: String? = nil, timeoutMs: Int? = nil) async {
        guard !isTestingAllGroups, !testingProxies.contains(proxy) else { return }
        if var nestedGroup = proxyGroups.first(where: { $0.name == proxy }) {
            nestedGroup.testURL = nestedGroup.testURL ?? testURL
            nestedGroup.timeoutMs = nestedGroup.timeoutMs ?? timeoutMs
            await testGroupLatency(group: nestedGroup)
            return
        }
        if ProxyNode.isBuiltInPolicy(name: proxy) { return }

        let gen = latencyGeneration
        beginTestingProxies([proxy])
        guard let session = await coreManager.session(), latencyGeneration == gen, !Task.isCancelled else {
            if latencyGeneration == gen { endTestingProxies([proxy]) }
            return
        }

        await runTrackedLatencyTask { [weak self] in
            guard let self else { return }
            defer { if self.latencyGeneration == gen { self.endTestingProxies([proxy]) } }
            let url = self.effectiveLatencyTestURL(groupURL: testURL)
            let timeout = self.effectiveLatencyTimeoutMs(groupTimeout: timeoutMs)
            var measured: Int?
            do {
                measured = try await session.testLatency(proxy: proxy, url: url, timeoutMs: timeout)
            } catch {
                if !Task.isCancelled && !(error is CancellationError), !Self.isExpectedLatencyTimeout(error) {
                    self.appendLog(
                        .warning, "Latency test failed for '\(proxy)': \(error.localizedDescription)")
                }
            }
            if !Task.isCancelled && self.latencyGeneration == gen {
                self.patchNodeLatenciesBatch([proxy: measured])
                let referencedByAutoGroup = self.proxyGroups.contains { grp in
                    !grp.isSelectable && grp.nodes.contains(where: { $0.name == proxy })
                }
                if referencedByAutoGroup { await self.refreshProxyGroups() }
            }
        }
    }

    func testGroupLatency(group: ProxyGroup) async {
        guard !isTestingAllGroups, !testingProxies.contains(group.name) else { return }
        await runLeafLatencyBatch(
            groups: [group],
            extraTrackedNames: [group.name],
            markTestingAll: false,
            forceRefreshOnFinish: !group.isSelectable)
    }

    func testAllGroupsLatency() async {
        guard !isTestingAllGroups, testingProxies.isEmpty, activeMode != .direct else { return }
        let targets: [ProxyGroup] =
            switch activeMode {
            case .direct: []
            case .global: proxyGroups.filter { $0.name.caseInsensitiveCompare("GLOBAL") == .orderedSame }
            case .rule:
                proxyGroups.filter { !$0.hidden && $0.name.caseInsensitiveCompare("GLOBAL") != .orderedSame }
            }
        guard !targets.isEmpty else { return }
        await runLeafLatencyBatch(
            groups: targets,
            extraTrackedNames: [],
            markTestingAll: true,
            forceRefreshOnFinish: false)
    }

    private func runLeafLatencyBatch(
        groups: [ProxyGroup],
        extraTrackedNames: [String],
        markTestingAll: Bool,
        forceRefreshOnFinish: Bool
    ) async {
        let groupsByName = Dictionary(
            proxyGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let leafTargets = collectUniqueLeafNodes(from: groups, groupsByName: groupsByName)
        guard !leafTargets.isEmpty else { return }

        var remainingNodes = Set(leafTargets.map(\.name))
        let initialTracked = extraTrackedNames + Array(remainingNodes)
        let gen = latencyGeneration
        if markTestingAll { isTestingAllGroups = true }
        beginTestingProxies(initialTracked)

        guard let session = await coreManager.session(), latencyGeneration == gen, !Task.isCancelled else {
            if latencyGeneration == gen {
                endTestingProxies(initialTracked)
                if markTestingAll { isTestingAllGroups = false }
            }
            return
        }

        await runTrackedLatencyTask { [weak self] in
            guard let self else { return }
            defer {
                if self.latencyGeneration == gen {
                    let tail = extraTrackedNames + Array(remainingNodes)
                    if !tail.isEmpty { self.endTestingProxies(tail) }
                    if markTestingAll { self.isTestingAllGroups = false }
                }
            }
            await self.runConcurrentNodeLatencyTests(
                leafTargets,
                session: session,
                generation: gen,
                maxConcurrency: self.effectiveLatencyConcurrency
            ) { completedNames in
                let finished = completedNames.filter { remainingNodes.remove($0) != nil }
                if !finished.isEmpty { self.endTestingProxies(finished) }
            }
            if !Task.isCancelled && self.latencyGeneration == gen,
                forceRefreshOnFinish || self.proxyGroups.contains(where: { !$0.isSelectable })
            {
                await self.refreshProxyGroups()
            }
        }
    }

    // MARK: - Maintenance & Cache Actions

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
        guard !isGeoUpdating else { return nil }
        guard await coreManager.session() != nil else {
            return reportError(
                AppError.coreProcessFailed(tr("内核未运行。", "Core is not running.")),
                showToast: showErrorToast)
        }
        isGeoUpdating = true
        defer { isGeoUpdating = false }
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

    // MARK: - Core Installation & Upgrade Management

    var availableCoreUpdate: CoreReleaseInfo? {
        guard let release = latestRelease,
            let selected = selectedInstallation,
            !release.assets.isEmpty
        else { return nil }
        return Self.isVersion(release.version, newerThan: selected.version) ? release : nil
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        CoreVersionComparator.isVersion(candidate, newerThan: current)
    }

    @discardableResult
    func checkLatestCoreRelease(showErrorToast: Bool = true) async -> String? {
        guard !isCheckingCoreUpdate else { return nil }
        isCheckingCoreUpdate = true
        defer { isCheckingCoreUpdate = false }
        lastError = nil
        do {
            latestRelease = try await driver.latestRelease(
                architecture: .current,
                runningListeners: coreState.runningInfo?.listeners)
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    @discardableResult
    func installCoreRelease(
        _ release: CoreReleaseInfo,
        asset: CoreReleaseAsset,
        showErrorToast: Bool = true
    ) async -> String? {
        guard !isDownloadingCore else { return nil }
        isDownloadingCore = true
        coreDownloadGeneration &+= 1
        let downloadGen = coreDownloadGeneration
        coreDownloadProgress = 0
        lastError = nil

        var installedRecord: CoreInstallation?
        var downloadError: String?
        do {
            let id = UUID()
            let dest = storage.coreBinaryURL(engineID: driver.id, id: id)
            let sha = try await driver.downloadAndExtract(
                asset: asset,
                to: dest,
                runningListeners: coreState.runningInfo?.listeners
            ) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.coreDownloadGeneration == downloadGen else { return }
                    self.coreDownloadProgress = fraction
                }
            }

            if let existing = installations.first(where: { $0.sha256 == sha }) {
                try? FileManager.default.removeItem(at: dest)
                appendLog(.info, "Mihomo \(existing.version) is already installed.")
                showToast(
                    tr("已安装相同版本：\(existing.version)", "Already installed: \(existing.version)"),
                    style: .info)
                installedRecord = existing
            } else {
                let version: String
                do {
                    version = try await driver.probeVersion(binaryURL: dest)
                } catch {
                    try? FileManager.default.removeItem(at: dest)
                    throw error
                }
                let record = CoreInstallation(
                    id: id, engineID: driver.id, version: version, binaryPath: dest.path, sha256: sha)
                installations.append(record)
                saveData()
                appendLog(.info, "Installed Mihomo \(version).")
                installedRecord = record
            }
        } catch {
            downloadError = reportError(error, showToast: showErrorToast)
        }

        if coreDownloadGeneration == downloadGen { coreDownloadProgress = nil }
        isDownloadingCore = false
        if let downloadError { return downloadError }
        guard let record = installedRecord else { return nil }

        let previousInstallationID = selectedInstallationID
        var switchError: String?
        if coreState.isRunning {
            switchError = await selectInstallation(record.id, showErrorToast: showErrorToast)
        } else {
            selectedInstallationID = record.id
            saveData()
            if selectedSubscription != nil {
                switchError = await startCore(showErrorToast: showErrorToast)
                if coreState.runningInfo?.installationID != record.id,
                    let previousInstallationID,
                    previousInstallationID != record.id
                {
                    selectedInstallationID = previousInstallationID
                    saveData()
                }
            }
        }
        let newVersionActive =
            selectedInstallationID == record.id
            && (selectedSubscription == nil || coreState.runningInfo?.installationID == record.id)
        if newVersionActive {
            let superseded = installations.filter { $0.id != record.id }
            for old in superseded { try? FileManager.default.removeItem(atPath: old.binaryPath) }
            if !superseded.isEmpty {
                installations.removeAll { $0.id != record.id }
                saveData()
            }
            if latestRelease?.version == release.version { latestRelease = nil }
        } else if previousInstallationID != record.id {
            try? FileManager.default.removeItem(atPath: record.binaryPath)
            installations.removeAll { $0.id == record.id }
            saveData()
        }
        return switchError
    }

    @discardableResult
    func selectInstallation(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        if coreOps.isLocked { await coreOps.waitUntilIdle(timeout: .seconds(8)) }
        guard !isShuttingDown, !coreOps.stopRequested else {
            return CoreOperationCoordinator.abortedSyncError
        }
        guard id != selectedInstallationID, installations.contains(where: { $0.id == id }) else { return nil }
        let previous = selectedInstallationID
        selectedInstallationID = id
        saveData()
        if coreState.isRunning || coreOps.isLocked {
            let err = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast)
            if err != nil
                || (!isShuttingDown && coreState.isRunning && coreState.runningInfo?.installationID != id)
            {
                selectedInstallationID = previous
                saveData()
            }
            return err
        }
        return nil
    }
}
