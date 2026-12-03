import Foundation
import Observation

/// Owns Popover proxy-group session state, optimistic node selection, selection replay, and the
/// bounded-concurrency latency testing pool (`@Observable` updates stay isolated to `NodesPanelView`).
@Observable
@MainActor
final class ProxySessionStore {
    var groups: [ProxyGroup] = []
    private(set) var testingProxies: Set<String> = []
    private(set) var isTestingAllGroups = false
    private(set) var isRefreshing = false

    @ObservationIgnored private weak var state: AppState?
    @ObservationIgnored var releaseWhenHidden = false
    @ObservationIgnored private(set) var replayingSubscriptionID: UUID?
    @ObservationIgnored private var latencyGeneration: UInt64 = 0
    @ObservationIgnored private var sessionTimedOutNodes: Set<String> = []
    @ObservationIgnored private var testingProxyCounts: [String: Int] = [:]
    @ObservationIgnored private var activeLatencyTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private(set) var cachedRuleGroupCount = 0
    @ObservationIgnored private(set) var cachedHasGlobalGroup = false

    var hasSessionTimedOutNodesForTesting: Bool { !sessionTimedOutNodes.isEmpty }

    func bind(to state: AppState) {
        self.state = state
    }

    func markRefreshingForOpen() {
        isRefreshing = true
    }

    func markReplaying(subscriptionID: UUID?) {
        replayingSubscriptionID = subscriptionID
    }

    func clearReplayingIfMatching(_ subscriptionID: UUID) {
        if replayingSubscriptionID == subscriptionID {
            replayingSubscriptionID = nil
        }
    }

    func resetSessionTimeouts() {
        sessionTimedOutNodes.removeAll()
        cachedRuleGroupCount = 0
        cachedHasGlobalGroup = false
    }

    func releaseTransientData() {
        cancelActiveTasks()
        if isRefreshing { isRefreshing = false }
        if !groups.isEmpty { groups.removeAll(keepingCapacity: false) }
        GroupIconCache.shared.purgeMemoryCache()
    }

    // MARK: - Selection & Replay

    func triggerSelectProxy(group: String, proxy: String) {
        let optimisticSnapshot: (previous: String?, applied: Bool, knownUnchanged: Bool) = {
            guard let idx = groups.firstIndex(where: { $0.name == group }) else {
                return (nil, false, false)
            }
            let prev = groups[idx].selected
            guard prev != proxy else { return (prev, false, true) }
            groups[idx].selected = proxy
            return (prev, true, false)
        }()
        Task { @MainActor [weak self] in
            await self?.performSelectProxy(
                group: group, proxy: proxy, optimisticSnapshot: optimisticSnapshot)
        }
    }

    func selectProxy(group: String, proxy: String) async {
        let currentSelected =
            groups.first(where: { $0.name == group })?.selected
            ?? state?.selectedSubscription?.selectedNodes[group]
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
                let idx = groups.firstIndex(where: { $0.name == group }),
                groups[idx].selected == proxy
            else { return }
            groups[idx].selected = optimisticSnapshot.previous
        }

        guard let state else {
            rollbackOptimisticSelectionIfNeeded()
            return
        }
        let targetSubID = state.coreState.runningInfo?.subscriptionID ?? state.selectedSubscriptionID
        guard let session = await state.coreManager.session() else {
            rollbackOptimisticSelectionIfNeeded()
            return
        }
        do {
            try await session.selectProxy(group: group, proxy: proxy)
            if !optimisticSnapshot.knownUnchanged && state.settings.general.autoCloseConnections {
                let targetGroup = state.settings.general.autoCloseGroupConnectionsOnly ? group : nil
                try? await session.closeConnections(inGroup: targetGroup)
            }
            if let subID = targetSubID,
                let idx = state.subscriptions.firstIndex(where: { $0.id == subID }),
                state.subscriptions[idx].selectedNodes[group] != proxy
            {
                state.subscriptions[idx].selectedNodes[group] = proxy
                state.saveData()
            }
            await refresh()
        } catch {
            rollbackOptimisticSelectionIfNeeded()
            state.reportError(error)
        }
    }

    private func publishOrDropGroups(_ nextGroups: [ProxyGroup]) {
        cachedRuleGroupCount = nextGroups.reduce(into: 0) { count, group in
            if !group.hidden && group.name.caseInsensitiveCompare("GLOBAL") != .orderedSame {
                count += 1
            }
        }
        cachedHasGlobalGroup = nextGroups.contains {
            $0.name.caseInsensitiveCompare("GLOBAL") == .orderedSame
        }
        let isPopoverVisible = state?.isPopoverVisible ?? false
        if releaseWhenHidden && !isPopoverVisible {
            if !groups.isEmpty { groups.removeAll(keepingCapacity: false) }
        } else {
            groups = nextGroups
        }
    }

    func loadAndReplay(for subscriptionID: UUID) async {
        defer { clearReplayingIfMatching(subscriptionID) }
        guard let state, let session = await state.coreManager.session() else {
            groups = []
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            var fetchedGroups = try await session.proxyGroups()
            if let sub = state.subscriptions.first(where: { $0.id == subscriptionID }) {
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
            publishOrDropGroups(merged)
        } catch {
            state.appendLog(.warning, "Failed to load proxy groups: \(error.localizedDescription)")
        }
    }

    func refresh(syncSelectionRecord: Bool = true) async {
        guard let state, let session = await state.coreManager.session() else {
            isRefreshing = false
            groups = []
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let merged = mergeSessionLatencyState(into: try await session.proxyGroups())
            if syncSelectionRecord,
                let runningSubID = state.coreState.runningInfo?.subscriptionID,
                replayingSubscriptionID != runningSubID
            {
                syncLiveSelectedNodes(from: merged, subscriptionID: runningSubID)
            }
            publishOrDropGroups(merged)
        } catch {
            state.appendLog(.warning, "Failed to load proxy groups: \(error.localizedDescription)")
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
                return ProxyNode(
                    name: node.name, type: node.type, alive: false, delayMs: nil, timedOut: true)
            }
            return groupChanged ? copy : group
        }
    }

    private func syncLiveSelectedNodes(from liveGroups: [ProxyGroup], subscriptionID: UUID) {
        guard let state, let idx = state.subscriptions.firstIndex(where: { $0.id == subscriptionID }) else {
            return
        }
        var updatedMap = state.subscriptions[idx].selectedNodes
        var changed = false
        if !liveGroups.isEmpty {
            let validSelectableNames = Set(liveGroups.lazy.filter(\.isSelectable).map(\.name))
            let beforeCount = updatedMap.count
            updatedMap = updatedMap.filter { validSelectableNames.contains($0.key) }
            if updatedMap.count != beforeCount { changed = true }
        }
        for group in liveGroups where group.isSelectable {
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
            state.subscriptions[idx].selectedNodes = updatedMap
            state.saveData()
        }
    }

    // MARK: - Latency Testing Pool

    private var effectiveLatencyConcurrency: Int {
        let configured =
            state?.settings.general.latencyConcurrency ?? GeneralSettings.defaultLatencyConcurrency
        return GeneralSettings.latencyConcurrencyRange.contains(configured)
            ? configured : GeneralSettings.defaultLatencyConcurrency
    }

    private func effectiveLatencyTestURL(groupURL: String? = nil) -> String {
        let raw = state?.settings.general.latencyTestURL ?? GeneralSettings.defaultLatencyTestURL
        let configured = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedConfigured =
            GeneralSettings.isValidLatencyTestURL(configured)
            ? configured : GeneralSettings.defaultLatencyTestURL
        if normalizedConfigured != GeneralSettings.defaultLatencyTestURL { return normalizedConfigured }
        let trimmedGroup = groupURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return GeneralSettings.isValidLatencyTestURL(trimmedGroup) ? trimmedGroup : normalizedConfigured
    }

    private func effectiveLatencyTimeoutMs(groupTimeout: Int? = nil) -> Int {
        let raw = state?.settings.general.latencyTimeoutMs ?? GeneralSettings.defaultLatencyTimeoutMs
        let configured = (500...30000).contains(raw) ? raw : GeneralSettings.defaultLatencyTimeoutMs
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
        from targetGroups: [ProxyGroup],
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

        for group in targetGroups {
            walk(group, inheritedURL: group.testURL, inheritedTimeout: group.timeoutMs)
        }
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
        var updatedGroups = groups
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
        if changed { groups = updatedGroups }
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
                            state?.appendLog(.warning, "Latency test error: \(error.localizedDescription)")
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

    func cancelActiveTasks() {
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
        if var nestedGroup = groups.first(where: { $0.name == proxy }) {
            nestedGroup.testURL = nestedGroup.testURL ?? testURL
            nestedGroup.timeoutMs = nestedGroup.timeoutMs ?? timeoutMs
            await testGroupLatency(group: nestedGroup)
            return
        }
        if ProxyNode.isBuiltInPolicy(name: proxy) { return }

        let gen = latencyGeneration
        beginTestingProxies([proxy])
        guard let state, let session = await state.coreManager.session(),
            latencyGeneration == gen, !Task.isCancelled
        else {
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
                    self.state?.appendLog(
                        .warning, "Latency test failed for '\(proxy)': \(error.localizedDescription)")
                }
            }
            if !Task.isCancelled && self.latencyGeneration == gen {
                self.patchNodeLatenciesBatch([proxy: measured])
                let referencedByAutoGroup = self.groups.contains { grp in
                    !grp.isSelectable && grp.nodes.contains(where: { $0.name == proxy })
                }
                if referencedByAutoGroup { await self.refresh() }
            }
        }
    }

    func testGroupLatency(group: ProxyGroup) async {
        guard !isTestingAllGroups, !testingProxies.contains(group.name) else { return }
        await runLeafLatencyBatch(
            targetGroups: [group],
            extraTrackedNames: [group.name],
            markTestingAll: false,
            forceRefreshOnFinish: !group.isSelectable)
    }

    func testAllGroupsLatency() async {
        let activeMode = state?.activeMode ?? .rule
        guard !isTestingAllGroups, testingProxies.isEmpty, activeMode != .direct else { return }
        let targets: [ProxyGroup] =
            switch activeMode {
            case .direct: []
            case .global: groups.filter { $0.name.caseInsensitiveCompare("GLOBAL") == .orderedSame }
            case .rule:
                groups.filter { !$0.hidden && $0.name.caseInsensitiveCompare("GLOBAL") != .orderedSame }
            }
        guard !targets.isEmpty else { return }
        await runLeafLatencyBatch(
            targetGroups: targets,
            extraTrackedNames: [],
            markTestingAll: true,
            forceRefreshOnFinish: false)
    }

    private func runLeafLatencyBatch(
        targetGroups: [ProxyGroup],
        extraTrackedNames: [String],
        markTestingAll: Bool,
        forceRefreshOnFinish: Bool
    ) async {
        let groupsByName = Dictionary(
            groups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let leafTargets = collectUniqueLeafNodes(from: targetGroups, groupsByName: groupsByName)
        guard !leafTargets.isEmpty else { return }

        var remainingNodes = Set(leafTargets.map(\.name))
        let initialTracked = extraTrackedNames + Array(remainingNodes)
        let gen = latencyGeneration
        if markTestingAll { isTestingAllGroups = true }
        beginTestingProxies(initialTracked)

        guard let state, let session = await state.coreManager.session(),
            latencyGeneration == gen, !Task.isCancelled
        else {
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
                forceRefreshOnFinish || self.groups.contains(where: { !$0.isSelectable })
            {
                await self.refresh()
            }
        }
    }
}
