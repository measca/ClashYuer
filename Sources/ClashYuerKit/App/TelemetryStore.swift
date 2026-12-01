import Darwin
import Foundation
import Observation
import Synchronization

/// Fixed-capacity `O(1)` circular ring buffer backed by non-optional contiguous storage (`[4.4]`).
public struct LogRingBuffer<Element: Sendable>: RandomAccessCollection, Sendable {
    private var storage: [Element]
    private var head: Int = 0
    public let capacity: Int

    public init(capacity: Int) {
        self.capacity = Swift.max(1, capacity)
        self.storage = []
    }

    public var count: Int { storage.count }
    public var startIndex: Int { 0 }
    public var endIndex: Int { storage.count }

    public subscript(position: Int) -> Element {
        precondition(position >= 0 && position < storage.count, "Index out of bounds")
        let physical = (head + position) % storage.count
        return storage[physical]
    }

    public mutating func append(_ element: Element) {
        if storage.count < capacity {
            if head != 0 {
                storage = toArray()
                head = 0
            }
            storage.append(element)
        } else {
            storage[head] = element
            head = (head + 1) % capacity
        }
    }

    public mutating func append<S: Sequence>(contentsOf elements: S) where S.Element == Element {
        for item in elements {
            append(item)
        }
    }

    public mutating func replaceAll(_ elements: [Element]) {
        if elements.count <= capacity {
            storage = elements
        } else {
            storage = Array(elements.suffix(capacity))
        }
        head = 0
    }

    public mutating func trimToLatest(_ maxCount: Int) {
        let limit = Swift.max(0, Swift.min(maxCount, capacity))
        guard storage.count > limit else { return }
        if limit == 0 {
            removeAll()
            return
        }
        storage = Array(toArray().suffix(limit))
        head = 0
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: storage.capacity <= 128)
        head = 0
    }

    public func toArray() -> [Element] {
        guard !storage.isEmpty else { return [] }
        if head == 0 {
            return storage
        }
        var result: [Element] = []
        result.reserveCapacity(storage.count)
        result.append(contentsOf: storage[head..<storage.count])
        result.append(contentsOf: storage[0..<head])
        return result
    }
}

/// Dedicated observable store for high-frequency WebSocket telemetry (`/traffic`, `/memory`, `/logs`),
/// featuring lazy waveform materialization (`[5.4]`) and a single generation-guarded 200ms log batcher (`[2.15]`, `[6.5]`).
@Observable
@MainActor
public final class TelemetryStore {
    public static let maxBufferedLogs = 1000
    public static let pausedTrafficStaleThreshold: Duration = .milliseconds(2500)
    private static let maxTrafficHistoryCount = 32
    private static let memoryUpdateThresholdBytes: UInt64 = 64 * 1024

    public var traffic: TrafficSample = .zero
    public private(set) var trafficHistory: [TrafficSample] = []
    public var memory: MemorySample = .zero

    @ObservationIgnored private var logRing = LogRingBuffer<LogEntry>(
        capacity: TelemetryStore.maxBufferedLogs)
    @ObservationIgnored private var cachedLogsSnapshot: [LogEntry]? = []
    private var logsMutationCounter: UInt64 = 0

    public var logs: [LogEntry] {
        get {
            _ = logsMutationCounter
            if let cached = cachedLogsSnapshot {
                return cached
            }
            let materialized = logRing.toArray()
            cachedLogsSnapshot = materialized
            return materialized
        }
        set {
            logRing.replaceAll(newValue)
            cachedLogsSnapshot =
                newValue.count <= Self.maxBufferedLogs
                ? newValue
                : Array(newValue.suffix(Self.maxBufferedLogs))
            logsMutationCounter &+= 1
        }
    }

    @ObservationIgnored public var isPopoverVisible: Bool = false {
        didSet {
            if isPopoverVisible && !oldValue {
                expireStalePausedTrafficIfNeeded()
                let latest = trafficHistoryRing.toArray()
                if trafficHistory != latest {
                    trafficHistory = latest
                }
            }
        }
    }
    @ObservationIgnored public var isLogsWindowOpen: Bool = false
    @ObservationIgnored public var isLogsWindowVisible: Bool = false
    @ObservationIgnored public var onTrafficChanged: (@MainActor (TrafficSample) -> Void)?

    @ObservationIgnored private var trafficHistoryRing = LogRingBuffer<TrafficSample>(capacity: 32)
    @ObservationIgnored private var trafficStreamPausedAt: ContinuousClock.Instant?
    @ObservationIgnored private var memoryWarmupAttempted = false
    @ObservationIgnored private var trafficStreamTask: Task<Void, Never>?
    @ObservationIgnored private var memoryStreamTask: Task<Void, Never>?
    @ObservationIgnored private var logStreamTask: Task<Void, Never>?
    @ObservationIgnored private var activeTrafficTaskToken: UUID?
    @ObservationIgnored private var activeMemoryTaskToken: UUID?
    @ObservationIgnored private var activeLogTaskToken: UUID?
    @ObservationIgnored private var activeLogStreamLevel: LogLevel?
    @ObservationIgnored private let logBatcher = UnifiedLogBatcher(
        maxBuffered: TelemetryStore.maxBufferedLogs)

    internal var isMemoryStreamActiveForTesting: Bool { memoryStreamTask != nil }

    internal func markTrafficStreamPausedForTesting(at instant: ContinuousClock.Instant) {
        trafficStreamPausedAt = instant
    }

    public init() {}

    public func expireStalePausedTrafficIfNeeded(now: ContinuousClock.Instant = .now) {
        guard let pausedAt = trafficStreamPausedAt else { return }
        trafficStreamPausedAt = nil
        if pausedAt.duration(to: now) >= Self.pausedTrafficStaleThreshold {
            if traffic != .zero {
                traffic = .zero
                onTrafficChanged?(.zero)
            }
            if trafficHistoryRing.count > 0 || !trafficHistory.isEmpty {
                trafficHistoryRing.removeAll()
                trafficHistory = []
            }
        }
    }

    public func setTrafficHistory(_ samples: [TrafficSample]) {
        trafficStreamPausedAt = nil
        trafficHistoryRing.replaceAll(samples)
        trafficHistory = trafficHistoryRing.toArray()
    }

    public func releaseLogsSnapshotCache() {
        cachedLogsSnapshot = nil
    }

    public func trimLogsWhenWindowClosed(keepCount: Int = 200) {
        let before = logRing.count
        logRing.trimToLatest(keepCount)
        cachedLogsSnapshot = nil
        if logRing.count != before {
            logsMutationCounter &+= 1
        }
    }

    public func resetLiveMetrics() {
        trafficStreamPausedAt = nil
        memoryWarmupAttempted = false
        if traffic != .zero {
            traffic = .zero
            onTrafficChanged?(.zero)
        }
        if trafficHistoryRing.count > 0 || !trafficHistory.isEmpty {
            trafficHistoryRing.removeAll()
            trafficHistory = []
        }
        if memory != .zero { memory = .zero }
    }

    public func ingestTrafficSample(_ sample: TrafficSample) {
        trafficStreamPausedAt = nil
        if traffic != sample {
            traffic = sample
            onTrafficChanged?(sample)
        }
        let historySaturatedAtZero =
            sample == .zero
            && trafficHistoryRing.count >= Self.maxTrafficHistoryCount
            && trafficHistoryRing.allSatisfy { $0 == .zero }
        if !historySaturatedAtZero {
            trafficHistoryRing.append(sample)
            // Skip allocating & publishing waveform arrays every second while popover is closed (`[5.4]`).
            if isPopoverVisible {
                trafficHistory = trafficHistoryRing.toArray()
            }
        }
    }

    public func ingestMemorySample(_ sample: MemorySample, forcePublish: Bool = false) {
        // Mihomo's `/memory` WebSocket hardcodes `inuse: 0` on the first frame of every new connection
        // (`hub/route/server.go`). Ignore zero-byte frames so reopening the popover never flashes `0 B`.
        guard sample.inUseBytes > 0 else { return }
        let zeroTransition = memory.inUseBytes == 0
        let limitChanged = memory.limitBytes != sample.limitBytes
        let delta =
            sample.inUseBytes >= memory.inUseBytes
            ? sample.inUseBytes - memory.inUseBytes
            : memory.inUseBytes - sample.inUseBytes
        if forcePublish || zeroTransition || limitChanged || delta >= Self.memoryUpdateThresholdBytes {
            memory = sample
        }
    }

    public func clearDisplayedLogs() {
        logBatcher.clearAndAdvanceGeneration()
        logRing.removeAll()
        cachedLogsSnapshot = []
        logsMutationCounter &+= 1
    }

    public func appendLog(_ level: LogLevel, _ message: String, source: String = "app", storage: AppStorage) {
        let entry = LogEntry(level: level, source: source, message: message)
        if source != "core" || level == .warning || level == .error {
            let formattedLine =
                "[\(Self.formatUTCISO8601(entry.timestamp))] [\(source)] [\(level.rawValue.uppercased())] \(message)"
            storage.appendLogLine(formattedLine)
        }
        if source == "app" {
            appendEntriesToRing([entry])
        } else if logBatcher.enqueue(entry) {
            startUnifiedLogFlushLoop()
        }
    }

    private func appendEntriesToRing(_ entries: [LogEntry]) {
        guard !entries.isEmpty else { return }
        logRing.append(contentsOf: entries)
        cachedLogsSnapshot = nil
        logsMutationCounter &+= 1
    }

    nonisolated private func startUnifiedLogFlushLoop() {
        let batcher = logBatcher
        Task.detached(priority: .utility) { [weak self] in
            enum DeliveryOutcome {
                case delivered
                case staleGeneration
                case deallocated
            }
            var ownsActiveFlag = true
            defer {
                if ownsActiveFlag {
                    batcher.cancelFlushLoop()
                }
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let (gen, batch) = batcher.popBatchForDelivery() else {
                    ownsActiveFlag = false
                    return
                }
                let outcome = await MainActor.run { [weak self] () -> DeliveryOutcome in
                    guard let self else { return .deallocated }
                    guard batcher.isCurrentGeneration(gen) else { return .staleGeneration }
                    self.appendEntriesToRing(batch)
                    return .delivered
                }
                if outcome == .deallocated {
                    return
                }
                if !batcher.completeDeliveryAndShouldContinue(forGeneration: gen) {
                    ownsActiveFlag = false
                    return
                }
            }
        }
    }

    public func stopAllStreams() {
        activeTrafficTaskToken = nil
        activeMemoryTaskToken = nil
        activeLogTaskToken = nil
        activeLogStreamLevel = nil
        trafficStreamTask?.cancel()
        trafficStreamTask = nil
        memoryStreamTask?.cancel()
        memoryStreamTask = nil
        logStreamTask?.cancel()
        logStreamTask = nil
        logBatcher.clearAndAdvanceGeneration()
    }

    public func effectiveLogStreamLevel(configuredLevel: LogLevel, isRunning: Bool) -> LogLevel? {
        guard isRunning, configuredLevel != .silent else { return nil }
        if !isLogsWindowOpen && (configuredLevel == .info || configuredLevel == .debug) {
            return .warning
        }
        return configuredLevel
    }

    nonisolated private static func isPermanentAuthFailure(_ error: Error) -> Bool {
        (error as? AppError)?.httpStatusCode == 401
    }

    public func updateStreams(
        coreManager: CoreManager,
        storage: AppStorage,
        isRunning: Bool,
        menuDisplay: MenuDisplayMode,
        configuredLogLevel: LogLevel,
        forceRestart: Bool = false
    ) {
        if forceRestart {
            memoryWarmupAttempted = false
        }
        let shouldStreamTraffic = isRunning && (menuDisplay != .iconOnly || isPopoverVisible)
        let needsMemoryWarmup = isRunning && !memoryWarmupAttempted
        let shouldStreamMemory = isRunning && (isPopoverVisible || needsMemoryWarmup)

        if shouldStreamTraffic {
            expireStalePausedTrafficIfNeeded()
            if forceRestart || trafficStreamTask == nil {
                trafficStreamTask?.cancel()
                let taskToken = UUID()
                let task = Task.detached(priority: .utility) { [weak self] in
                    defer {
                        Task { @MainActor [weak self] in
                            if self?.activeTrafficTaskToken == taskToken {
                                self?.trafficStreamTask = nil
                                self?.activeTrafficTaskToken = nil
                            }
                        }
                    }
                    var consecutiveErrors = 0
                    while !Task.isCancelled {
                        guard let session = await coreManager.session() else { return }
                        do {
                            for try await sample in session.streamTraffic() {
                                if Task.isCancelled { break }
                                consecutiveErrors = 0
                                let keepGoing = await MainActor.run { [weak self] () -> Bool in
                                    guard let self else { return false }
                                    self.ingestTrafficSample(sample)
                                    return true
                                }
                                if !keepGoing { return }
                            }
                        } catch {
                            consecutiveErrors += 1
                            if Self.isPermanentAuthFailure(error) || consecutiveErrors >= 10 {
                                let desc = error.localizedDescription
                                await MainActor.run { [weak self] in
                                    self?.appendLog(
                                        .warning, "Traffic telemetry stream stopped: \(desc)",
                                        storage: storage)
                                }
                                return
                            }
                        }
                        guard !Task.isCancelled, await coreManager.currentState().isRunning else { return }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                activeTrafficTaskToken = taskToken
                trafficStreamTask = task
            }
        } else {
            if isRunning, trafficStreamTask != nil, trafficStreamPausedAt == nil {
                trafficStreamPausedAt = .now
            }
            activeTrafficTaskToken = nil
            trafficStreamTask?.cancel()
            trafficStreamTask = nil
        }

        if shouldStreamMemory {
            if forceRestart || memoryStreamTask == nil {
                memoryStreamTask?.cancel()
                let taskToken = UUID()
                let task = Task.detached(priority: .utility) { [weak self] in
                    defer {
                        Task { @MainActor [weak self] in
                            if self?.activeMemoryTaskToken == taskToken {
                                self?.memoryStreamTask = nil
                                self?.activeMemoryTaskToken = nil
                            }
                        }
                    }
                    var consecutiveErrors = 0
                    while !Task.isCancelled {
                        guard let session = await coreManager.session() else { return }
                        var receivedFreshNonZeroSample = false
                        do {
                            for try await sample in session.streamMemory() {
                                if Task.isCancelled { break }
                                consecutiveErrors = 0
                                let isFirstNonZero = sample.inUseBytes > 0 && !receivedFreshNonZeroSample
                                if isFirstNonZero {
                                    receivedFreshNonZeroSample = true
                                }
                                let keepGoing = await MainActor.run { [weak self] () -> Bool in
                                    guard let self else { return false }
                                    self.ingestMemorySample(sample, forcePublish: isFirstNonZero)
                                    if isFirstNonZero {
                                        self.memoryWarmupAttempted = true
                                    }
                                    if self.memoryWarmupAttempted && !self.isPopoverVisible {
                                        return false
                                    }
                                    return self.isPopoverVisible || !self.memoryWarmupAttempted
                                }
                                if !keepGoing { return }
                            }
                        } catch {
                            consecutiveErrors += 1
                            if Self.isPermanentAuthFailure(error) || consecutiveErrors >= 10 {
                                await MainActor.run { [weak self] in
                                    self?.memoryWarmupAttempted = true
                                }
                                return
                            }
                        }
                        let shouldRetry = await MainActor.run { [weak self] () -> Bool in
                            guard let self else { return false }
                            if !self.isPopoverVisible {
                                self.memoryWarmupAttempted = true
                                return false
                            }
                            return true
                        }
                        if !shouldRetry { return }
                        guard !Task.isCancelled, await coreManager.currentState().isRunning else { return }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                activeMemoryTaskToken = taskToken
                memoryStreamTask = task
            }
        } else {
            activeMemoryTaskToken = nil
            memoryStreamTask?.cancel()
            memoryStreamTask = nil
        }

        syncLogStream(
            coreManager: coreManager,
            storage: storage,
            isRunning: isRunning,
            configuredLogLevel: configuredLogLevel,
            forceRestart: forceRestart)
    }

    public func syncLogStream(
        coreManager: CoreManager,
        storage: AppStorage,
        isRunning: Bool,
        configuredLogLevel: LogLevel,
        forceRestart: Bool = false
    ) {
        guard
            let desiredLevel = effectiveLogStreamLevel(
                configuredLevel: configuredLogLevel, isRunning: isRunning)
        else {
            activeLogTaskToken = nil
            activeLogStreamLevel = nil
            logStreamTask?.cancel()
            logStreamTask = nil
            return
        }

        if !forceRestart, logStreamTask != nil, activeLogStreamLevel == desiredLevel {
            return
        }

        activeLogTaskToken = nil
        logStreamTask?.cancel()
        logStreamTask = nil
        activeLogStreamLevel = desiredLevel

        let taskToken = UUID()
        let batcher = logBatcher
        let task = Task.detached(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    if self?.activeLogTaskToken == taskToken {
                        self?.logStreamTask = nil
                        self?.activeLogTaskToken = nil
                        self?.activeLogStreamLevel = nil
                    }
                }
            }

            var consecutiveErrors = 0
            while !Task.isCancelled {
                guard let session = await coreManager.session() else { return }
                do {
                    for try await entry in session.streamLogs(level: desiredLevel) {
                        if Task.isCancelled { break }
                        consecutiveErrors = 0
                        if entry.level == .warning || entry.level == .error {
                            let formatted =
                                "[\(Self.formatUTCISO8601(entry.timestamp))] [core] [\(entry.level.rawValue.uppercased())] \(entry.message)"
                            storage.appendLogLine(formatted)
                        }
                        if batcher.enqueue(entry) {
                            self?.startUnifiedLogFlushLoop()
                        }
                    }
                } catch {
                    consecutiveErrors += 1
                    if Self.isPermanentAuthFailure(error) || consecutiveErrors >= 10 {
                        return
                    }
                }
                guard !Task.isCancelled, await coreManager.currentState().isRunning else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        activeLogTaskToken = taskToken
        logStreamTask = task
    }

    nonisolated static func formatUTCISO8601(_ date: Date) -> String {
        var secs = time_t(date.timeIntervalSince1970)
        var tmVal = tm()
        gmtime_r(&secs, &tmVal)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            Int(tmVal.tm_year) + 1900,
            Int(tmVal.tm_mon) + 1,
            Int(tmVal.tm_mday),
            Int(tmVal.tm_hour),
            Int(tmVal.tm_min),
            Int(tmVal.tm_sec))
    }
}

/// Single serialized 200ms log batcher shared by `/logs` WebSocket stream and background helper/core logs (`[2.15]`, `[6.5]`).
private final class UnifiedLogBatcher: Sendable {
    private struct State: Sendable {
        var ring: LogRingBuffer<LogEntry>
        var generation: UInt64 = 1
        var loopActive = false

        init(maxBuffered: Int) {
            self.ring = LogRingBuffer(capacity: maxBuffered)
        }
    }

    private let mutex: Mutex<State>

    init(maxBuffered: Int) {
        self.mutex = Mutex(State(maxBuffered: maxBuffered))
    }

    /// Appends `entry` and returns `true` iff the caller must spawn the single flush loop.
    func enqueue(_ entry: LogEntry) -> Bool {
        mutex.withLock { s in
            s.ring.append(entry)
            guard !s.loopActive else { return false }
            s.loopActive = true
            return true
        }
    }

    func clearAndAdvanceGeneration() {
        mutex.withLock { s in
            s.generation &+= 1
            s.ring.removeAll()
        }
    }

    func isCurrentGeneration(_ gen: UInt64) -> Bool {
        mutex.withLock { $0.generation == gen }
    }

    /// Pops the current batch while keeping `loopActive = true` until MainActor delivery finishes
    /// so no second flush task can race out-of-order (`[2.15]`).
    func popBatchForDelivery() -> (generation: UInt64, batch: [LogEntry])? {
        mutex.withLock { s in
            guard s.ring.count > 0 else {
                s.loopActive = false
                return nil
            }
            let batch = s.ring.toArray()
            s.ring.removeAll()
            return (s.generation, batch)
        }
    }

    func completeDeliveryAndShouldContinue(forGeneration gen: UInt64) -> Bool {
        mutex.withLock { s in
            if s.generation != gen {
                if s.ring.count > 0 { return true }
                s.loopActive = false
                return false
            }
            if s.ring.count > 0 {
                return true
            }
            s.loopActive = false
            return false
        }
    }

    func cancelFlushLoop() {
        mutex.withLock { $0.loopActive = false }
    }
}
