import Foundation

/// Manages in-flight remote subscription refresh task tracking, exponential failure backoff
/// (5m → 15m → 60m), and the low-overhead background auto-update sleep loop.
@MainActor
final class SubscriptionScheduler {
    private var transactions: [UUID: (gate: AsyncSerialGate, users: Int)] = [:]

    func withSubscriptionLock<T: Sendable>(_ id: UUID, _ operation: () async throws -> T) async throws -> T {
        let gate = transactions[id]?.gate ?? AsyncSerialGate()
        transactions[id] = (gate, (transactions[id]?.users ?? 0) + 1)
        defer {
            if transactions[id]?.users == 1 { transactions[id] = nil } else { transactions[id]?.users -= 1 }
        }
        return try await gate.withLock { try await operation() }
    }

    func hasQueuedTransactionForTesting(_ id: UUID) -> Bool { (transactions[id]?.users ?? 0) > 1 }

    private var activeRefreshTasks: [UUID: Task<String?, Never>] = [:]
    private var retryAfter: [UUID: Date] = [:]
    private var failureCount: [UUID: Int] = [:]
    private var scheduleTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?

    var isScheduledForTesting: Bool { scheduleTask != nil }

    func runTrackedRefresh(
        id: UUID,
        operation: @escaping @MainActor () async -> String?
    ) async -> String? {
        let task = Task<String?, Never> { @MainActor in
            await operation()
        }
        activeRefreshTasks[id] = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeRefreshTasks[id] == task {
            activeRefreshTasks.removeValue(forKey: id)
        }
        return result
    }

    func cancelRefresh(id: UUID) {
        activeRefreshTasks.removeValue(forKey: id)?.cancel()
    }

    static func runBoundedBatch(
        targets: [(id: UUID, name: String)],
        maxConcurrency: Int = 3,
        operation: @escaping @MainActor (UUID) async -> String?
    ) async -> String? {
        guard !targets.isEmpty else { return nil }
        var nextIdx = 0
        var errorByIndex: [Int: String] = [:]
        await withTaskGroup(of: (Int, String?).self) { group in
            func launchNext() {
                let idx = nextIdx
                let target = targets[idx]
                nextIdx += 1
                group.addTask {
                    let err = await operation(target.id)
                    return (idx, err)
                }
            }
            while nextIdx < min(maxConcurrency, targets.count) { launchNext() }
            for await (idx, err) in group {
                if let err, !err.isEmpty { errorByIndex[idx] = "\(targets[idx].name): \(err)" }
                if !Task.isCancelled && nextIdx < targets.count { launchNext() }
            }
        }
        let errors = errorByIndex.keys.sorted().compactMap { errorByIndex[$0] }
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    func removeSubscriptionState(id: UUID) {
        cancelRefresh(id: id)
        retryAfter.removeValue(forKey: id)
        failureCount.removeValue(forKey: id)
    }

    func recordSuccess(id: UUID) {
        failureCount.removeValue(forKey: id)
        retryAfter.removeValue(forKey: id)
    }

    func recordFailure(id: UUID, now: Date = Date()) {
        let failures = (failureCount[id] ?? 0) + 1
        failureCount[id] = failures
        let backoffSeconds: TimeInterval =
            switch failures {
            case 1: 5 * 60
            case 2: 15 * 60
            default: 60 * 60
            }
        retryAfter[id] = now.addingTimeInterval(backoffSeconds)
    }

    func nextDueDate(for sub: Subscription) -> Date? {
        guard let intervalMinutes = sub.effectiveAutoUpdateIntervalMinutes, intervalMinutes > 0 else {
            return nil
        }
        let normalDue = sub.updatedAt.addingTimeInterval(Double(intervalMinutes) * 60)
        return max(normalDue, retryAfter[sub.id] ?? .distantPast)
    }

    func isDue(_ sub: Subscription, at now: Date = Date()) -> Bool {
        nextDueDate(for: sub).map { $0 <= now } ?? false
    }

    func start(
        subscriptionsProvider: @escaping @MainActor () -> [Subscription],
        isShuttingDown: @escaping @MainActor () -> Bool,
        refreshDue: @escaping @MainActor (UUID) async -> Void
    ) {
        sleepTask?.cancel()
        sleepTask = nil
        scheduleTask?.cancel()
        scheduleTask = nil
        let hasAutoUpdate = subscriptionsProvider().contains {
            ($0.effectiveAutoUpdateIntervalMinutes ?? 0) > 0
        }
        guard !isShuttingDown(), hasAutoUpdate else { return }

        scheduleTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.sleepTask = nil
                    self?.scheduleTask = nil
                }
            }
            while !Task.isCancelled {
                guard let self, !isShuttingDown() else { break }
                let now = Date()
                for sub in subscriptionsProvider() {
                    if Task.isCancelled || isShuttingDown() { break }
                    if self.isDue(sub, at: now) {
                        await refreshDue(sub.id)
                    }
                }
                if Task.isCancelled || isShuttingDown() { break }

                guard let nextDue = subscriptionsProvider().compactMap({ self.nextDueDate(for: $0) }).min()
                else {
                    break
                }
                let waitSeconds = min(1800, max(15, nextDue.timeIntervalSinceNow))
                let nextSleep = Task<Void, Never> {
                    _ = try? await Task.sleep(for: .seconds(waitSeconds))
                }
                self.sleepTask = nextSleep
                await nextSleep.value
                if Task.isCancelled { break }
                self.sleepTask = nil
            }
        }
    }

    func reschedule(
        subscriptionsProvider: @escaping @MainActor () -> [Subscription],
        isShuttingDown: @escaping @MainActor () -> Bool,
        refreshDue: @escaping @MainActor (UUID) async -> Void
    ) {
        guard !isShuttingDown() else { return }
        let hasAutoUpdate = subscriptionsProvider().contains {
            ($0.effectiveAutoUpdateIntervalMinutes ?? 0) > 0
        }
        if !hasAutoUpdate {
            sleepTask?.cancel()
            sleepTask = nil
            scheduleTask?.cancel()
            scheduleTask = nil
            return
        }
        if scheduleTask != nil {
            sleepTask?.cancel()
            sleepTask = nil
        } else {
            start(
                subscriptionsProvider: subscriptionsProvider,
                isShuttingDown: isShuttingDown,
                refreshDue: refreshDue)
        }
    }

    func stop() {
        for refreshTask in activeRefreshTasks.values { refreshTask.cancel() }
        activeRefreshTasks.removeAll()
        sleepTask?.cancel()
        sleepTask = nil
        scheduleTask?.cancel()
        scheduleTask = nil
    }
}
