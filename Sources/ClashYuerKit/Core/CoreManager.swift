import ClashYuerHelperProtocol
import Darwin
import Dispatch
import Foundation
import Synchronization

public enum CoreRunState: Equatable, Sendable {
    public struct SessionIdentity: Equatable, Hashable, Sendable {
        public let pid: pid_t
        public let subscriptionID: UUID
        public let endpoint: CoreControllerEndpoint
    }

    public struct RoutingIdentity: Equatable, Hashable, Sendable {
        public let pid: pid_t
        public let subscriptionID: UUID
        public let hotPatchBaseSHA256: String
        public let mode: CoreMode
    }

    case stopped
    case starting
    case running(RunningCoreInfo)
    case stopping
    case failed(String)

    public var isRunning: Bool {
        if case .running = self { true } else { false }
    }

    public var runningInfo: RunningCoreInfo? {
        if case .running(let info) = self { info } else { nil }
    }

    public var sessionIdentity: SessionIdentity? {
        guard case .running(let info) = self else { return nil }
        return SessionIdentity(
            pid: info.pid, subscriptionID: info.subscriptionID, endpoint: info.endpoint)
    }

    public var routingIdentity: RoutingIdentity? {
        guard case .running(let info) = self else { return nil }
        return RoutingIdentity(
            pid: info.pid,
            subscriptionID: info.subscriptionID,
            hotPatchBaseSHA256: info.hotPatchBaseSHA256,
            mode: info.observedConfig.mode)
    }
}

public struct RunningCoreInfo: Equatable, Sendable {
    public let pid: pid_t
    public let engineID: String
    public let installationID: UUID
    public let subscriptionID: UUID
    public let compiledSHA256: String
    public let hotPatchBaseSHA256: String
    public let version: String
    public let endpoint: CoreControllerEndpoint
    public let controllerAllowLAN: Bool
    public let listeners: ListenerSettings
    public let tunEnabled: Bool
    public let tunDeviceName: String?
    public let autoDNSAllowed: Bool
    public let tunDNSServers: [String]
    public let providerPaths: [String: String]
    public let observedConfig: CoreObservedConfig

    public init(
        pid: pid_t,
        engineID: String,
        installationID: UUID,
        subscriptionID: UUID,
        compiledSHA256: String,
        hotPatchBaseSHA256: String? = nil,
        version: String,
        endpoint: CoreControllerEndpoint,
        controllerAllowLAN: Bool = false,
        listeners: ListenerSettings,
        tunEnabled: Bool,
        tunDeviceName: String?,
        autoDNSAllowed: Bool,
        tunDNSServers: [String],
        providerPaths: [String: String] = [:],
        observedConfig: CoreObservedConfig
    ) {
        self.pid = pid
        self.engineID = engineID
        self.installationID = installationID
        self.subscriptionID = subscriptionID
        self.compiledSHA256 = compiledSHA256
        self.hotPatchBaseSHA256 = hotPatchBaseSHA256 ?? compiledSHA256
        self.version = version
        self.endpoint = endpoint
        self.controllerAllowLAN = controllerAllowLAN
        self.listeners = listeners
        self.tunEnabled = tunEnabled
        self.tunDeviceName = tunDeviceName
        self.autoDNSAllowed = autoDNSAllowed
        self.tunDNSServers = tunDNSServers
        self.providerPaths = providerPaths
        self.observedConfig = observedConfig
    }

    public func with(observedConfig: CoreObservedConfig) -> RunningCoreInfo {
        RunningCoreInfo(
            pid: pid,
            engineID: engineID,
            installationID: installationID,
            subscriptionID: subscriptionID,
            compiledSHA256: compiledSHA256,
            hotPatchBaseSHA256: hotPatchBaseSHA256,
            version: version,
            endpoint: endpoint,
            controllerAllowLAN: controllerAllowLAN,
            listeners: listeners,
            tunEnabled: tunEnabled,
            tunDeviceName: tunDeviceName,
            autoDNSAllowed: autoDNSAllowed,
            tunDNSServers: tunDNSServers,
            providerPaths: providerPaths,
            observedConfig: observedConfig)
    }
}

public struct CoreStartOutcome: Sendable {
    public let info: RunningCoreInfo
    public let reusedRunning: Bool
    public let hotReloaded: Bool

    public init(info: RunningCoreInfo, reusedRunning: Bool, hotReloaded: Bool = false) {
        self.info = info
        self.reusedRunning = reusedRunning
        self.hotReloaded = hotReloaded
    }
}

public struct PreparedTunHandoff: Sendable {
    public let sessionID: UUID
    public let deviceName: String
    public let fileHandle: FileHandle

    public init(sessionID: UUID, deviceName: String, fileHandle: FileHandle) {
        self.sessionID = sessionID
        self.deviceName = deviceName
        self.fileHandle = fileHandle
    }
}

/// Non-blocking bounded ring capture of merged core `stdout + stderr` over `DispatchIO`,
/// ensuring Mihomo `logrus` fatal `stdout` errors and Go `stderr` panics are captured without unbounded log growth (`[2.6]`).
private final class CoreOutputRingCapture: Sendable {
    private static let capacity = 16 * 1024

    private struct State {
        var ring = [UInt8](repeating: 0, count: capacity)
        var head = 0
        var count = 0
        var didWrap = false
        var isDone = false
        var channel: DispatchIO?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.clashyuer.core.output", qos: .utility)

    init(readFD: Int32) {
        let ch = DispatchIO(type: .stream, fileDescriptor: readFD, queue: queue) { _ in
            Darwin.close(readFD)
        }
        ch.setLimit(lowWater: 1)
        state.withLock { $0.channel = ch }
        ch.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, _ in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.append(data)
            }
            if done {
                self.finishDrainAndClose(stopImmediately: false)
            }
        }
    }

    private func append(_ data: DispatchData) {
        state.withLock { s in
            for region in data.regions {
                region.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let n = raw.count
                    guard n > 0 else { return }
                    if n >= Self.capacity {
                        let start = n - Self.capacity
                        s.ring.withUnsafeMutableBufferPointer { dst in
                            dst.baseAddress?.update(from: base.advanced(by: start), count: Self.capacity)
                        }
                        s.head = 0
                        s.count = Self.capacity
                        s.didWrap = true
                    } else {
                        let writeStart = (s.head + s.count) % Self.capacity
                        let firstChunk = min(n, Self.capacity - writeStart)
                        let secondChunk = n - firstChunk
                        s.ring.withUnsafeMutableBufferPointer { dst in
                            guard let dstBase = dst.baseAddress else { return }
                            dstBase.advanced(by: writeStart).update(from: base, count: firstChunk)
                            if secondChunk > 0 {
                                dstBase.update(from: base.advanced(by: firstChunk), count: secondChunk)
                            }
                        }
                        if s.count + n <= Self.capacity {
                            s.count += n
                        } else {
                            let overflow = (s.count + n) - Self.capacity
                            s.head = (s.head + overflow) % Self.capacity
                            s.count = Self.capacity
                            s.didWrap = true
                        }
                    }
                }
            }
        }
    }

    func recentText(maxLines: Int = 6) -> String {
        let (bytes, wrapped): ([UInt8], Bool) = state.withLock { s in
            guard s.count > 0 else { return ([], false) }
            var out: [UInt8] = []
            out.reserveCapacity(s.count)
            let firstLen = min(s.count, Self.capacity - s.head)
            out.append(contentsOf: s.ring[s.head..<(s.head + firstLen)])
            let secondLen = s.count - firstLen
            if secondLen > 0 {
                out.append(contentsOf: s.ring[0..<secondLen])
            }
            if s.didWrap {
                var dropCount = 0
                while dropCount < out.count && (out[dropCount] & 0b1100_0000) == 0b1000_0000 {
                    dropCount += 1
                }
                if dropCount > 0 {
                    out.removeFirst(dropCount)
                }
            }
            return (out, s.didWrap)
        }
        guard !bytes.isEmpty else { return "" }
        let rawText = String(decoding: bytes, as: UTF8.self)
        var lines = rawText.split(whereSeparator: \.isNewline).map(String.init)
        if wrapped && lines.count > 1 {
            lines.removeFirst()
        }
        let filtered =
            lines
            .filter { !$0.hasPrefix("=== [") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(maxLines)
        return filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func drainAndClose(timeoutMs: Int = 60) async {
        let alreadyDone = state.withLock { $0.isDone || $0.channel == nil }
        if alreadyDone {
            close()
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(max(5, timeoutMs)))
            timer.setEventHandler { [weak self] in
                timer.cancel()
                self?.finishDrainAndClose(stopImmediately: true)
            }
            let waitNow = state.withLock { s -> Bool in
                if s.isDone || s.channel == nil {
                    return false
                }
                s.drainWaiters.append(continuation)
                return true
            }
            if waitNow {
                timer.resume()
            } else {
                timer.cancel()
                continuation.resume()
            }
        }
    }

    func close() {
        finishDrainAndClose(stopImmediately: true)
    }

    private func finishDrainAndClose(stopImmediately: Bool) {
        let (ch, waiters) = state.withLock { s -> (DispatchIO?, [CheckedContinuation<Void, Never>]) in
            s.isDone = true
            let current = s.channel
            s.channel = nil
            let pending = s.drainWaiters
            s.drainWaiters.removeAll()
            return (current, pending)
        }
        if stopImmediately {
            ch?.close(flags: .stop)
        } else {
            ch?.close()
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}

/// Serializes proxy core process lifecycle operations (validate-before-stop, start, stop, orphan cleanup).
public actor CoreManager {
    public static let inheritedTunFD: Int32 = 3

    private let storage: AppStorage
    public nonisolated let driver: MihomoDriver
    private let lifecycleGate = AsyncSerialGate()
    private let onUnexpectedExit: @Sendable (UInt64, Int32, String) -> Void
    private let onStateChangeSequenced: (@Sendable (UInt64, CoreRunState) -> Void)?

    private var currentProcess: pid_t?
    private var outputCapture: CoreOutputRingCapture?
    private var exitSource: DispatchSourceProcess?
    private var startupSession: MihomoSession?
    private var activeSession: MihomoSession?
    private var activeTunPlan: HelperTunNetworkPlan?
    private var activeTunSection: YAMLMapping?
    private var activeValidations: [UUID: @Sendable () -> Void] = [:]
    private var preemptEpoch: UInt64 = 0
    private var lifecycleGeneration: UInt64 = 0
    private var isShuttingDown = false
    private var stateSequence: UInt64 = 0
    private var stateStorage: CoreRunState = .stopped
    private var state: CoreRunState {
        get { stateStorage }
        set {
            stateStorage = newValue
            stateSequence &+= 1
            onStateChangeSequenced?(stateSequence, newValue)
        }
    }

    public init(
        storage: AppStorage,
        driver: MihomoDriver = MihomoDriver(),
        onStateChangeSequenced: (@Sendable (UInt64, CoreRunState) -> Void)? = nil,
        onUnexpectedExit: @escaping @Sendable (Int32, String) -> Void = { _, _ in }
    ) {
        self.storage = storage
        self.driver = driver
        self.onStateChangeSequenced = onStateChangeSequenced
        self.onUnexpectedExit = { _, status, tail in
            onUnexpectedExit(status, tail)
        }
    }

    public init(
        storage: AppStorage,
        driver: MihomoDriver = MihomoDriver(),
        onStateChangeSequenced: (@Sendable (UInt64, CoreRunState) -> Void)? = nil,
        onSequencedUnexpectedExit: @escaping @Sendable (UInt64, Int32, String) -> Void
    ) {
        self.storage = storage
        self.driver = driver
        self.onStateChangeSequenced = onStateChangeSequenced
        self.onUnexpectedExit = onSequencedUnexpectedExit
    }

    public func currentState() -> CoreRunState { stateStorage }
    public func session() -> MihomoSession? { activeSession }

    /// Immediately interrupts any in-flight `-t` validation or `waitForReady` startup poll without waiting for `lifecycleGate`.
    public func requestPreemptiveStop() {
        preemptEpoch &+= 1
        lifecycleGeneration &+= 1
        startupSession?.close()
        startupSession = nil
        let validations = Array(activeValidations.values)
        activeValidations.removeAll()
        for cancel in validations {
            cancel()
        }
    }

    public func markShuttingDown() {
        isShuttingDown = true
        requestPreemptiveStop()
    }

    private func registerValidation(_ id: UUID, cancel: @escaping @Sendable () -> Void) {
        activeValidations[id] = cancel
    }

    private func unregisterValidation(_ id: UUID) {
        activeValidations.removeValue(forKey: id)
    }

    private func resolveDriver(for engineID: String) throws -> MihomoDriver {
        guard engineID == driver.id else {
            throw AppError.unsupported("Unknown core engine: \(engineID)")
        }
        return driver
    }

    private var resolvedCoresPrefix: String {
        var prefix = storage.coresDir.resolvingSymlinksInPath().path
        if !prefix.hasSuffix("/") { prefix += "/" }
        return prefix
    }

    private static func isProcessInsidePrefix(_ pid: pid_t, prefix: String) -> Bool {
        guard pid > 1 else { return false }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(MAXPATHLEN) * 4) { buf in
            guard let base = buf.baseAddress else { return false }
            let len = proc_pidpath(pid, base, UInt32(buf.count))
            guard len > 0 else { return false }
            let rawSlice = UnsafeBufferPointer(start: base, count: Int(len))
            let path = URL(fileURLWithPath: String(decoding: rawSlice, as: UTF8.self))
                .resolvingSymlinksInPath().path
            return path.hasPrefix(prefix)
        }
    }

    public func cleanupOrphanCoreProcess() async {
        guard
            let raw = try? String(contentsOf: storage.corePIDURL, encoding: .utf8).trimmingCharacters(
                in: .whitespacesAndNewlines),
            let pid = pid_t(raw), pid > 1
        else {
            try? FileManager.default.removeItem(at: storage.corePIDURL)
            return
        }
        defer { try? FileManager.default.removeItem(at: storage.corePIDURL) }

        let coresPrefix = resolvedCoresPrefix
        guard Self.isProcessInsidePrefix(pid, prefix: coresPrefix) else { return }

        await Self.terminatePIDEventDriven(
            pid: pid,
            termTimeoutSeconds: 1.5,
            killTimeoutSeconds: 0.8,
            reverifyBeforeKill: { Self.isProcessInsidePrefix(pid, prefix: coresPrefix) })
    }

    /// Validates a candidate configuration off the actor executor without `fsync`ing ephemeral files.
    public nonisolated func validateCandidate(
        installation: CoreInstallation,
        subscriptionID: UUID? = nil,
        runningInfo: RunningCoreInfo? = nil,
        subscriptionYAML: String,
        preparsedSubscription: YAMLMapping? = nil,
        overrideYAMLs: [String],
        settings: AppSettings,
        ipv6Available: Bool? = nil
    ) async throws -> CompiledCoreConfig {
        try settings.validate()
        guard installation.engineID == driver.id else {
            throw AppError.unsupported("Unknown core engine: \(installation.engineID)")
        }
        let binaryURL = URL(fileURLWithPath: installation.binaryPath)
        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            throw AppError.notFound("Core binary is missing or not executable: \(binaryURL.path)")
        }
        try storage.ensureDirectories()
        let compiled = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: subscriptionYAML,
                preparsedSubscription: preparsedSubscription,
                overrideYAMLs: overrideYAMLs,
                settings: settings,
                ipv6Available: ipv6Available))
        if let runningInfo,
            let subscriptionID,
            runningInfo.engineID == installation.engineID,
            runningInfo.installationID == installation.id,
            runningInfo.subscriptionID == subscriptionID,
            runningInfo.compiledSHA256 == compiled.sha256
                || (runningInfo.hotPatchBaseSHA256 == compiled.hotPatchBaseSHA256
                    && runningInfo.observedConfig.mode == compiled.effectiveMode
                    && runningInfo.observedConfig.logLevel == compiled.effectiveLogLevel)
        {
            return compiled
        }
        let candidateURL = storage.runtimeDir.appendingPathComponent(
            "config.candidate-\(UUID().uuidString).yaml")
        try AppStorage.writePrivateStringAtomically(compiled.yaml, to: candidateURL, durable: false)
        defer { try? FileManager.default.removeItem(at: candidateURL) }
        try await driver.validate(binaryURL: binaryURL, configURL: candidateURL, workDir: storage.runtimeDir)
        return compiled
    }

    public func reuseRunningIfUnchanged(
        compiled: CompiledCoreConfig,
        installation: CoreInstallation,
        subscription: Subscription
    ) async throws -> RunningCoreInfo? {
        guard !isShuttingDown else { throw AppError.cancelled }
        let entryPreemptEpoch = preemptEpoch
        return try await lifecycleGate.withLock {
            try Task.checkCancellation()
            guard !self.isShuttingDown, self.preemptEpoch == entryPreemptEpoch else {
                throw AppError.cancelled
            }
            return self.tryReuseRunningIfUnchanged(
                compiled: compiled, installation: installation, subscription: subscription)?.info
        }
    }

    private func tryReuseRunningIfUnchanged(
        compiled: CompiledCoreConfig,
        installation: CoreInstallation,
        subscription: Subscription
    ) -> CoreStartOutcome? {
        guard
            let running = state.runningInfo,
            currentProcess != nil,
            running.engineID == installation.engineID,
            running.installationID == installation.id,
            running.subscriptionID == subscription.id,
            running.compiledSHA256 == compiled.sha256
                || (running.hotPatchBaseSHA256 == compiled.hotPatchBaseSHA256
                    && running.observedConfig.mode == compiled.effectiveMode
                    && running.observedConfig.logLevel == compiled.effectiveLogLevel)
        else {
            return nil
        }
        if running.compiledSHA256 != compiled.sha256 {
            updateActiveCompiledSHA(compiled.sha256)
        }
        return CoreStartOutcome(info: state.runningInfo ?? running, reusedRunning: true)
    }

    public func start(
        installation: CoreInstallation,
        subscription: Subscription,
        subscriptionYAML: String,
        overrideYAMLs: [String],
        settings: AppSettings,
        ipv6Available: Bool? = nil,
        prevalidatedCompiled: CompiledCoreConfig? = nil,
        skipIfUnchanged: Bool = false,
        preferHotReload: Bool = false,
        releaseOldTun: @Sendable () async -> Void = {},
        prepareNewTun: @Sendable (HelperTunNetworkPlan) async throws -> PreparedTunHandoff? = { _ in nil },
        onProcessSpawned: (@Sendable (pid_t) async -> Void)? = nil,
        activateNewTun: @Sendable (UUID) async throws -> Void = { _ in },
        cleanupFailedTunSession: (@Sendable (UUID) async -> Void)? = nil
    ) async throws -> CoreStartOutcome {
        guard !isShuttingDown else { throw AppError.cancelled }
        let entryPreemptEpoch = preemptEpoch
        try settings.validate()
        let engineDriver = try resolveDriver(for: installation.engineID)
        let binaryURL = URL(fileURLWithPath: installation.binaryPath)
        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            throw AppError.notFound("Core binary is missing or not executable: \(binaryURL.path)")
        }
        try storage.ensureDirectories()

        let compiled: CompiledCoreConfig
        if let prevalidatedCompiled {
            compiled = prevalidatedCompiled
        } else {
            compiled = try await Task.detached(priority: Task.currentPriority) {
                try engineDriver.compile(
                    CoreCompileInput(
                        subscriptionYAML: subscriptionYAML,
                        overrideYAMLs: overrideYAMLs,
                        settings: settings,
                        ipv6Available: ipv6Available))
            }.value
        }

        if compiled.tunEnabled, compiled.tunPlan == nil {
            throw AppError.invalidInput(
                "Unable to build TUN network plan for current settings (check MTU / fake-ip-range / routes)."
            )
        }

        if skipIfUnchanged {
            let reused = try await lifecycleGate.withLock { () -> CoreStartOutcome? in
                try Task.checkCancellation()
                guard !self.isShuttingDown, self.preemptEpoch == entryPreemptEpoch else {
                    throw AppError.cancelled
                }
                return self.tryReuseRunningIfUnchanged(
                    compiled: compiled, installation: installation, subscription: subscription)
            }
            if let reused {
                return reused
            }
        }

        if prevalidatedCompiled == nil {
            let runtimeDir = storage.runtimeDir
            let candidateURL = runtimeDir.appendingPathComponent(
                "config.candidate-\(UUID().uuidString).yaml")
            try AppStorage.writePrivateStringAtomically(compiled.yaml, to: candidateURL, durable: false)
            let validationID = UUID()
            let validationTask = Task.detached(priority: Task.currentPriority) {
                try await engineDriver.validate(
                    binaryURL: binaryURL, configURL: candidateURL, workDir: runtimeDir)
            }
            registerValidation(validationID) {
                validationTask.cancel()
            }
            do {
                try await withTaskCancellationHandler {
                    try await validationTask.value
                } onCancel: {
                    validationTask.cancel()
                }
                unregisterValidation(validationID)
                try? FileManager.default.removeItem(at: candidateURL)
            } catch {
                unregisterValidation(validationID)
                try? FileManager.default.removeItem(at: candidateURL)
                if error is CancellationError {
                    throw AppError.cancelled
                }
                throw error
            }
        }
        try Task.checkCancellation()
        guard !isShuttingDown, preemptEpoch == entryPreemptEpoch else { throw AppError.cancelled }

        return try await lifecycleGate.withLock {
            try Task.checkCancellation()
            guard !self.isShuttingDown, self.preemptEpoch == entryPreemptEpoch else {
                throw AppError.cancelled
            }

            if skipIfUnchanged,
                let reused = self.tryReuseRunningIfUnchanged(
                    compiled: compiled, installation: installation, subscription: subscription)
            {
                return reused
            }

            if preferHotReload,
                let running = self.state.runningInfo,
                let pid = self.currentProcess,
                let session = self.activeSession,
                running.engineID == installation.engineID,
                running.installationID == installation.id,
                running.endpoint == compiled.controllerEndpoint,
                running.controllerAllowLAN == compiled.controllerAllowLAN,
                running.tunEnabled == compiled.tunEnabled,
                !compiled.tunEnabled
                    || (running.tunDeviceName != nil
                        && self.activeTunPlan == compiled.tunPlan
                        && self.activeTunSection == compiled.tunSection)
            {
                var aliveStatus: Int32 = 0
                let aliveReap = Self.waitpidNoEINTR(pid, &aliveStatus, WNOHANG)
                if aliveReap == 0 && kill(pid, 0) == 0 {
                    let configURL = self.storage.runtimeConfigURL
                    let previousRuntimeYAML = try? String(contentsOf: configURL, encoding: .utf8)
                    let launchSpec = try engineDriver.launchSpec(
                        binaryURL: binaryURL,
                        configURL: configURL,
                        workDir: self.storage.runtimeDir,
                        compiled: compiled,
                        inheritedTunFD: compiled.tunEnabled ? Self.inheritedTunFD : nil,
                        tunDeviceName: compiled.tunEnabled ? running.tunDeviceName : nil)
                    let finalYAML = launchSpec.configOverrideYAML ?? compiled.yaml
                    try AppStorage.writePrivateStringAtomically(finalYAML, to: configURL, durable: false)
                    do {
                        try await session.reloadConfig(path: configURL.path, force: true)
                        let anyListenerEnabled =
                            compiled.listeners.mixed.enabled
                            || compiled.listeners.http.enabled
                            || compiled.listeners.socks.enabled
                        let observed =
                            (try? await session.config(timeoutSeconds: 3.0))
                            ?? CoreObservedConfig(
                                mode: compiled.effectiveMode,
                                tunEnabled: compiled.tunEnabled,
                                allowLAN: anyListenerEnabled ? settings.proxy.allowLAN : false,
                                ipv6: settings.proxy.ipv6,
                                logLevel: compiled.effectiveLogLevel,
                                mixedPort: compiled.listeners.mixed.enabled
                                    ? compiled.listeners.mixed.number : 0,
                                httpPort: compiled.listeners.http.enabled
                                    ? compiled.listeners.http.number : 0,
                                socksPort: compiled.listeners.socks.enabled
                                    ? compiled.listeners.socks.number : 0)
                        var postStatus: Int32 = 0
                        let postReap = Self.waitpidNoEINTR(pid, &postStatus, WNOHANG)
                        if postReap == 0 && kill(pid, 0) == 0 {
                            let info = RunningCoreInfo(
                                pid: pid,
                                engineID: installation.engineID,
                                installationID: installation.id,
                                subscriptionID: subscription.id,
                                compiledSHA256: compiled.sha256,
                                hotPatchBaseSHA256: compiled.hotPatchBaseSHA256,
                                version: running.version,
                                endpoint: compiled.controllerEndpoint,
                                controllerAllowLAN: compiled.controllerAllowLAN,
                                listeners: compiled.listeners,
                                tunEnabled: compiled.tunEnabled,
                                tunDeviceName: running.tunDeviceName,
                                autoDNSAllowed: compiled.autoDNSAllowed,
                                tunDNSServers: compiled.tunDNSServers,
                                providerPaths: compiled.providerPaths,
                                observedConfig: observed)
                            self.activeTunPlan = compiled.tunEnabled ? compiled.tunPlan : nil
                            self.activeTunSection = compiled.tunEnabled ? compiled.tunSection : nil
                            self.state = .running(info)
                            return CoreStartOutcome(info: info, reusedRunning: false, hotReloaded: true)
                        }
                    } catch {
                        if error is CancellationError
                            || (error as? AppError) == .cancelled
                            || self.isShuttingDown
                            || self.preemptEpoch != entryPreemptEpoch
                        {
                            if let previousRuntimeYAML {
                                try? AppStorage.writePrivateStringAtomically(
                                    previousRuntimeYAML, to: configURL, durable: false)
                            }
                            throw AppError.cancelled
                        }
                        // Fall back to clean process restart below if controller rejected hot-reload or core exited.
                    }
                }
            }

            self.lifecycleGeneration &+= 1
            let gen = self.lifecycleGeneration

            if self.currentProcess != nil || self.state.runningInfo != nil {
                await self.terminateCurrentProcess()
            }
            await releaseOldTun()
            guard !self.isShuttingDown, self.lifecycleGeneration == gen else { throw AppError.cancelled }

            self.state = .starting
            var preparedTun: PreparedTunHandoff?
            var spawnedPID: pid_t?
            var spawnedPIDReaped = false
            var capture: CoreOutputRingCapture?

            do {
                if compiled.tunEnabled, let tunPlan = compiled.tunPlan {
                    preparedTun = try await prepareNewTun(tunPlan)
                }
                guard !self.isShuttingDown, self.lifecycleGeneration == gen else { throw AppError.cancelled }

                let configURL = self.storage.runtimeConfigURL
                let launchSpec = try engineDriver.launchSpec(
                    binaryURL: binaryURL,
                    configURL: configURL,
                    workDir: self.storage.runtimeDir,
                    compiled: compiled,
                    inheritedTunFD: preparedTun == nil ? nil : Self.inheritedTunFD,
                    tunDeviceName: preparedTun?.deviceName)
                let finalYAML = launchSpec.configOverrideYAML ?? compiled.yaml
                try AppStorage.writePrivateStringAtomically(finalYAML, to: configURL, durable: false)

                let pid: pid_t
                do {
                    defer { try? preparedTun?.fileHandle.close() }
                    let spawned = try Self.spawnProcess(
                        executable: launchSpec.executableURL,
                        arguments: launchSpec.arguments,
                        workDir: launchSpec.workingDirectory,
                        tunHandle: preparedTun?.fileHandle)
                    pid = spawned.pid
                    capture = spawned.capture
                }
                spawnedPID = pid
                self.currentProcess = pid
                self.outputCapture = capture
                try? AppStorage.writePrivateStringAtomically(
                    "\(pid)\n", to: self.storage.corePIDURL, durable: false)
                if compiled.tunEnabled {
                    await onProcessSpawned?(pid)
                }

                let session = engineDriver.makeSession(endpoint: compiled.controllerEndpoint)
                self.startupSession = session
                let observed: CoreObservedConfig
                do {
                    observed = try await self.waitForReady(
                        session: session,
                        pid: pid,
                        generation: gen,
                        capture: capture,
                        reapedFlag: &spawnedPIDReaped)
                    self.startupSession = nil
                } catch {
                    self.startupSession = nil
                    session.close()
                    throw error
                }
                guard !self.isShuttingDown, self.lifecycleGeneration == gen else {
                    session.close()
                    throw AppError.cancelled
                }
                let version: String
                if !installation.version.isEmpty {
                    version = installation.version
                } else {
                    version = (try? await session.version()) ?? "unknown"
                }

                if let tun = preparedTun {
                    do {
                        try await activateNewTun(tun.sessionID)
                    } catch {
                        session.close()
                        throw error
                    }
                }
                guard !self.isShuttingDown, self.lifecycleGeneration == gen else {
                    session.close()
                    throw AppError.cancelled
                }

                self.installExitMonitor(pid: pid)
                var probeStatus: Int32 = 0
                let probe = Self.waitpidNoEINTR(pid, &probeStatus, WNOHANG)
                if probe == pid || (probe < 0 && errno == ECHILD)
                    || (kill(pid, 0) != 0 && errno == ESRCH)
                {
                    spawnedPIDReaped = true
                    if self.currentProcess == pid {
                        self.exitSource?.cancel()
                        self.exitSource = nil
                        self.currentProcess = nil
                        try? FileManager.default.removeItem(at: self.storage.corePIDURL)
                    }
                    session.close()
                    await capture?.drainAndClose()
                    let detail = self.collectAndPersistCrashTail(from: capture)
                    if self.outputCapture === capture { self.outputCapture = nil }
                    throw AppError.coreProcessFailed(
                        detail.isEmpty ? "Core exited immediately after startup." : detail)
                }

                let info = RunningCoreInfo(
                    pid: pid,
                    engineID: installation.engineID,
                    installationID: installation.id,
                    subscriptionID: subscription.id,
                    compiledSHA256: compiled.sha256,
                    hotPatchBaseSHA256: compiled.hotPatchBaseSHA256,
                    version: version,
                    endpoint: compiled.controllerEndpoint,
                    controllerAllowLAN: compiled.controllerAllowLAN,
                    listeners: compiled.listeners,
                    tunEnabled: compiled.tunEnabled,
                    tunDeviceName: preparedTun?.deviceName,
                    autoDNSAllowed: compiled.autoDNSAllowed,
                    tunDNSServers: compiled.tunDNSServers,
                    providerPaths: compiled.providerPaths,
                    observedConfig: observed)
                self.activeSession = session
                self.activeTunPlan = compiled.tunEnabled ? compiled.tunPlan : nil
                self.activeTunSection = compiled.tunEnabled ? compiled.tunSection : nil
                self.state = .running(info)
                return CoreStartOutcome(info: info, reusedRunning: false)
            } catch {
                try? preparedTun?.fileHandle.close()
                capture?.close()
                if self.outputCapture === capture { self.outputCapture = nil }
                if self.lifecycleGeneration == gen {
                    if spawnedPIDReaped, let pid = spawnedPID, self.currentProcess == pid {
                        self.exitSource?.cancel()
                        self.exitSource = nil
                        self.currentProcess = nil
                        try? FileManager.default.removeItem(at: self.storage.corePIDURL)
                    } else {
                        await self.terminateCurrentProcess()
                    }
                    if let tun = preparedTun {
                        if let cleanupFailedTunSession {
                            await cleanupFailedTunSession(tun.sessionID)
                        } else {
                            await releaseOldTun()
                        }
                    }
                    if error is CancellationError || (error as? AppError) == .cancelled {
                        self.state = .stopped
                    } else {
                        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        self.state = .failed(msg)
                    }
                } else {
                    if !spawnedPIDReaped, let pid = spawnedPID {
                        if self.currentProcess == pid {
                            await self.terminateCurrentProcess()
                        } else {
                            await Self.terminatePIDEventDriven(pid: pid)
                        }
                    }
                    if let tun = preparedTun {
                        if let cleanupFailedTunSession {
                            await cleanupFailedTunSession(tun.sessionID)
                        } else {
                            await releaseOldTun()
                        }
                    }
                    if case .starting = self.stateStorage {
                        self.state = .stopped
                    }
                }
                throw error
            }
        }
    }

    public func updateActiveCompiledSHA(_ sha256: String? = nil, observedConfig: CoreObservedConfig? = nil) {
        guard let info = stateStorage.runningInfo else { return }
        let updated = RunningCoreInfo(
            pid: info.pid,
            engineID: info.engineID,
            installationID: info.installationID,
            subscriptionID: info.subscriptionID,
            compiledSHA256: sha256 ?? info.compiledSHA256,
            hotPatchBaseSHA256: info.hotPatchBaseSHA256,
            version: info.version,
            endpoint: info.endpoint,
            controllerAllowLAN: info.controllerAllowLAN,
            listeners: info.listeners,
            tunEnabled: info.tunEnabled,
            tunDeviceName: info.tunDeviceName,
            autoDNSAllowed: info.autoDNSAllowed,
            tunDNSServers: info.tunDNSServers,
            providerPaths: info.providerPaths,
            observedConfig: observedConfig ?? info.observedConfig)
        // Update observed/compiled metadata in place without bumping `stateSequence` or faking a process restart.
        stateStorage = .running(updated)
    }

    public func stop() async {
        requestPreemptiveStop()
        await lifecycleGate.withLockUncancellable {
            guard self.currentProcess != nil || self.state.runningInfo != nil else {
                self.state = .stopped
                return
            }
            self.state = .stopping
            await self.terminateCurrentProcess()
            self.state = .stopped
        }
    }

    public func stopAndMarkFailed(_ reason: String) async {
        requestPreemptiveStop()
        await lifecycleGate.withLockUncancellable {
            if self.currentProcess != nil || self.state.runningInfo != nil {
                self.state = .stopping
                await self.terminateCurrentProcess()
            }
            self.state = .failed(reason)
        }
    }

    private func collectAndPersistCrashTail(from capture: CoreOutputRingCapture?) -> String {
        let captured = (capture ?? outputCapture)?.recentText() ?? ""
        if !captured.isEmpty {
            storage.appendCoreStderrCrashTail(captured)
        }
        return captured
    }

    private static func waitpidNoEINTR(_ pid: pid_t, _ status: inout Int32, _ options: Int32) -> pid_t {
        while true {
            let rc = waitpid(pid, &status, options)
            if rc < 0 && errno == EINTR { continue }
            return rc
        }
    }

    static func decodeWaitStatus(_ rawStatus: Int32) -> Int32 {
        let signal = rawStatus & 0x7f
        if signal == 0 {
            return (rawStatus >> 8) & 0xff
        }
        return -signal
    }

    // MARK: - Process Management

    private func waitForReady(
        session: MihomoSession,
        pid: pid_t,
        generation: UInt64,
        capture: CoreOutputRingCapture?,
        reapedFlag: inout Bool
    ) async throws -> CoreObservedConfig {
        let deadline = ContinuousClock.now + .seconds(8)
        var sleepMs = 15
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard !isShuttingDown, lifecycleGeneration == generation else { throw AppError.cancelled }
            var status: Int32 = 0
            let reaped = Self.waitpidNoEINTR(pid, &status, WNOHANG)
            if reaped == pid || (reaped < 0 && errno == ECHILD) || (kill(pid, 0) != 0 && errno == ESRCH) {
                reapedFlag = true
                if currentProcess == pid {
                    exitSource?.cancel()
                    exitSource = nil
                    currentProcess = nil
                    try? FileManager.default.removeItem(at: storage.corePIDURL)
                }
                await capture?.drainAndClose()
                let detail = collectAndPersistCrashTail(from: capture)
                let msg =
                    detail.isEmpty
                    ? "Core process exited unexpectedly during startup."
                    : "Core exited during startup: \(detail)"
                throw AppError.coreProcessFailed(msg)
            }
            do {
                let config = try await session.config(timeoutSeconds: 1.5)
                // Re-verify our spawned PID is STILL alive so we never adopt a foreign process on port conflict (`[3.4]`).
                var postStatus: Int32 = 0
                let postReap = Self.waitpidNoEINTR(pid, &postStatus, WNOHANG)
                if postReap == 0 && kill(pid, 0) == 0 {
                    return config
                }
                if postReap == pid || (postReap < 0 && errno == ECHILD)
                    || (kill(pid, 0) != 0 && errno == ESRCH)
                {
                    reapedFlag = true
                    if currentProcess == pid {
                        exitSource?.cancel()
                        exitSource = nil
                        currentProcess = nil
                        try? FileManager.default.removeItem(at: storage.corePIDURL)
                    }
                    await capture?.drainAndClose()
                    let detail = collectAndPersistCrashTail(from: capture)
                    let msg =
                        detail.isEmpty
                        ? "Core process exited unexpectedly during startup."
                        : "Core exited during startup: \(detail)"
                    throw AppError.coreProcessFailed(msg)
                }
            } catch let appErr as AppError {
                if appErr.httpStatusCode == 401 {
                    // Another instance with a different secret is occupying controller.port (`[3.4]`).
                    throw AppError.coreProcessFailed(
                        "Controller port is already occupied by another process (HTTP 401).")
                }
            } catch {}

            guard !isShuttingDown, lifecycleGeneration == generation else { throw AppError.cancelled }
            try await Task.sleep(for: .milliseconds(sleepMs))
            sleepMs = min(120, sleepMs * 2)
        }
        let detail = collectAndPersistCrashTail(from: capture)
        let msg =
            detail.isEmpty
            ? "Timed out waiting for core controller API."
            : "Timed out waiting for core API: \(detail)"
        throw AppError.coreProcessFailed(msg)
    }

    private func installExitMonitor(pid: pid_t) {
        exitSource?.cancel()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { [weak self] in
            Task { await self?.handleProcessExit(pid: pid) }
        }
        exitSource = source
        source.resume()
    }

    private func handleProcessExit(pid: pid_t) async {
        guard currentProcess == pid else { return }
        await lifecycleGate.withLockUncancellable {
            guard self.currentProcess == pid else { return }
            var rawStatus: Int32 = 0
            var reaped = Self.waitpidNoEINTR(pid, &rawStatus, WNOHANG)
            if reaped == 0 {
                for _ in 0..<5 {
                    try? await Task.sleep(for: .milliseconds(10))
                    guard self.currentProcess == pid else { return }
                    reaped = Self.waitpidNoEINTR(pid, &rawStatus, WNOHANG)
                    if reaped != 0 { break }
                }
            }
            let decodedStatus = reaped == pid ? Self.decodeWaitStatus(rawStatus) : -1
            self.exitSource?.cancel()
            self.exitSource = nil
            self.currentProcess = nil
            self.activeSession?.close()
            self.activeSession = nil
            self.activeTunPlan = nil
            self.activeTunSection = nil
            try? FileManager.default.removeItem(at: self.storage.corePIDURL)
            let cap = self.outputCapture
            self.outputCapture = nil
            await cap?.drainAndClose()
            let stderrTail = self.collectAndPersistCrashTail(from: cap)
            if decodedStatus != 0 {
                let reason =
                    stderrTail.isEmpty
                    ? "Core exited unexpectedly (code \(decodedStatus))."
                    : "Core exited (code \(decodedStatus)): \(stderrTail)"
                self.state = .failed(reason)
            } else {
                self.state = .stopped
            }
            let seq = self.stateSequence
            self.onUnexpectedExit(seq, decodedStatus, stderrTail)
        }
    }

    private func terminateCurrentProcess() async {
        exitSource?.cancel()
        exitSource = nil
        startupSession?.close()
        startupSession = nil
        activeSession?.close()
        activeSession = nil
        activeTunPlan = nil
        activeTunSection = nil
        let cap = outputCapture
        outputCapture = nil
        try? FileManager.default.removeItem(at: storage.corePIDURL)

        guard let pid = currentProcess else {
            cap?.close()
            return
        }
        currentProcess = nil
        await Self.terminatePIDEventDriven(
            pid: pid,
            termTimeoutSeconds: isShuttingDown ? 1.5 : 3.0,
            killTimeoutSeconds: isShuttingDown ? 0.5 : 1.0)
        cap?.close()
    }

    /// Event-driven `NOTE_EXIT` kqueue process termination with zero `usleep` polling or blocked GCD threads (`[5.6]`).
    private static func terminatePIDEventDriven(
        pid: pid_t,
        termTimeoutSeconds: Double = 3.0,
        killTimeoutSeconds: Double = 1.0,
        reverifyBeforeKill: (@Sendable () -> Bool)? = nil
    ) async {
        guard pid > 1 else { return }
        var initialStatus: Int32 = 0
        let initialCheck = Self.waitpidNoEINTR(pid, &initialStatus, WNOHANG)
        if initialCheck == pid { return }
        if kill(pid, 0) != 0 && (errno == ESRCH || errno == EPERM) { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "com.clashyuer.core.reap.\(pid)", qos: .userInitiated)
            final class ReapState: Sendable {
                struct Inner {
                    var finished = false
                    var procSource: DispatchSourceProcess?
                    var killTimer: DispatchSourceTimer?
                    var finalTimer: DispatchSourceTimer?
                    var pollTimer: DispatchSourceTimer?
                }
                let inner = Mutex(Inner())
                let continuation: CheckedContinuation<Void, Never>
                init(_ continuation: CheckedContinuation<Void, Never>) {
                    self.continuation = continuation
                }
                func complete() {
                    let shouldResume = inner.withLock { s -> Bool in
                        guard !s.finished else { return false }
                        s.finished = true
                        s.procSource?.cancel()
                        s.procSource = nil
                        s.killTimer?.cancel()
                        s.killTimer = nil
                        s.finalTimer?.cancel()
                        s.finalTimer = nil
                        s.pollTimer?.cancel()
                        s.pollTimer = nil
                        return true
                    }
                    if shouldResume {
                        continuation.resume()
                    }
                }
            }

            let reapState = ReapState(continuation)

            @Sendable func checkExited() -> Bool {
                var st: Int32 = 0
                let w = Self.waitpidNoEINTR(pid, &st, WNOHANG)
                if w == pid { return true }
                if kill(pid, 0) != 0 && (errno == ESRCH || errno == EPERM) { return true }
                return false
            }

            queue.async {
                if checkExited() {
                    reapState.complete()
                    return
                }

                let procSource = DispatchSource.makeProcessSource(
                    identifier: pid, eventMask: .exit, queue: queue)
                procSource.setEventHandler {
                    if checkExited() {
                        reapState.complete()
                    }
                }

                // Fallback lightweight timer for non-child orphan processes or microsecond NOTE_EXIT race.
                let pollTimer = DispatchSource.makeTimerSource(queue: queue)
                pollTimer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
                pollTimer.setEventHandler {
                    if checkExited() {
                        reapState.complete()
                    }
                }

                let killTimer = DispatchSource.makeTimerSource(queue: queue)
                killTimer.schedule(deadline: .now() + termTimeoutSeconds)
                killTimer.setEventHandler {
                    if checkExited() {
                        reapState.complete()
                        return
                    }
                    if let reverifyBeforeKill, !reverifyBeforeKill() {
                        reapState.complete()
                        return
                    }
                    if getpgid(pid) == pid { _ = Darwin.kill(-pid, SIGKILL) }
                    _ = Darwin.kill(pid, SIGKILL)
                }

                let finalTimer = DispatchSource.makeTimerSource(queue: queue)
                finalTimer.schedule(deadline: .now() + termTimeoutSeconds + killTimeoutSeconds)
                finalTimer.setEventHandler {
                    _ = checkExited()
                    reapState.complete()
                }

                reapState.inner.withLock { s in
                    s.procSource = procSource
                    s.pollTimer = pollTimer
                    s.killTimer = killTimer
                    s.finalTimer = finalTimer
                }
                procSource.resume()
                pollTimer.resume()
                killTimer.resume()
                finalTimer.resume()

                if getpgid(pid) == pid { _ = Darwin.kill(-pid, SIGTERM) }
                _ = Darwin.kill(pid, SIGTERM)

                if checkExited() {
                    reapState.complete()
                }
            }
        }
    }

    private static func spawnProcess(
        executable: URL,
        arguments: [String],
        workDir: URL,
        tunHandle: FileHandle?
    ) throws -> (pid: pid_t, capture: CoreOutputRingCapture) {
        var dupTun: Int32?
        if let tunHandle {
            let src = tunHandle.fileDescriptor
            guard src > STDERR_FILENO else {
                throw AppError.coreProcessFailed("Invalid TUN file descriptor.")
            }
            let dup = fcntl(src, F_DUPFD_CLOEXEC, inheritedTunFD + 1)
            guard dup >= 0 else {
                throw AppError.coreProcessFailed("Failed to duplicate TUN file descriptor.")
            }
            dupTun = dup
        }
        defer { if let dupTun { Darwin.close(dupTun) } }

        let devNull = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard devNull >= 0 else { throw AppError.coreProcessFailed("Could not open /dev/null.") }
        defer { Darwin.close(devNull) }

        var outPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&outPipe) == 0 else {
            throw AppError.coreProcessFailed("Could not allocate core output pipe.")
        }
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[1], F_SETFD, FD_CLOEXEC)

        var pipeTransferred = false
        defer {
            if outPipe[1] >= 0 { Darwin.close(outPipe[1]) }
            if !pipeTransferred && outPipe[0] >= 0 { Darwin.close(outPipe[0]) }
        }

        let env = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
        ]
        let extraDup2: [(sourceFD: Int32, targetFD: Int32)] =
            dupTun.map { [(sourceFD: $0, targetFD: inheritedTunFD)] } ?? []
        let pid = try POSIXSpawn.launch(
            executable: executable,
            arguments: arguments,
            workDir: workDir,
            environment: env,
            stdinFD: devNull,
            stdoutFD: outPipe[1],
            stderrFD: outPipe[1],
            extraDup2: extraDup2)

        Darwin.close(outPipe[1])
        outPipe[1] = -1
        pipeTransferred = true
        let capture = CoreOutputRingCapture(readFD: outPipe[0])
        return (pid, capture)
    }
}
