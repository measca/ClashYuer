import ClashYuerHelperProtocol
import Darwin
import Dispatch
import Foundation
import Synchronization

enum CoreRunState: Equatable, Sendable {
    struct SessionIdentity: Equatable, Hashable, Sendable {
        let pid: pid_t
        let subscriptionID: UUID
        let endpoint: CoreControllerEndpoint
    }

    struct RoutingIdentity: Equatable, Hashable, Sendable {
        let pid: pid_t
        let subscriptionID: UUID
        let hotPatchBaseSHA256: String
        let mode: CoreMode
    }

    case stopped
    case starting
    case running(RunningCoreInfo)
    case stopping
    case failed(String)

    var isRunning: Bool {
        if case .running = self { true } else { false }
    }

    var runningInfo: RunningCoreInfo? {
        if case .running(let info) = self { info } else { nil }
    }

    var sessionIdentity: SessionIdentity? {
        guard case .running(let info) = self else { return nil }
        return SessionIdentity(pid: info.pid, subscriptionID: info.subscriptionID, endpoint: info.endpoint)
    }

    var routingIdentity: RoutingIdentity? {
        guard case .running(let info) = self else { return nil }
        return RoutingIdentity(
            pid: info.pid,
            subscriptionID: info.subscriptionID,
            hotPatchBaseSHA256: info.hotPatchBaseSHA256,
            mode: info.observedConfig.mode)
    }
}

struct RunningCoreInfo: Equatable, Sendable {
    let pid: pid_t
    let engineID: String
    let installationID: UUID
    let subscriptionID: UUID
    var compiledSHA256: String
    let hotPatchBaseSHA256: String
    let version: String
    let endpoint: CoreControllerEndpoint
    var controllerAllowLAN: Bool = false
    var controllerAllowedOrigins: [String] = []
    let listeners: ListenerSettings
    let tunEnabled: Bool
    let tunDeviceName: String?
    let autoDNSAllowed: Bool
    let tunDNSServers: [String]
    var providerPaths: [String: String] = [:]
    var observedConfig: CoreObservedConfig

    func with(compiledSHA256: String? = nil, observedConfig: CoreObservedConfig? = nil) -> RunningCoreInfo {
        var copy = self
        if let compiledSHA256 { copy.compiledSHA256 = compiledSHA256 }
        if let observedConfig { copy.observedConfig = observedConfig }
        return copy
    }
}

struct CoreStartOutcome: Sendable {
    let info: RunningCoreInfo
    let reusedRunning: Bool
    var hotReloaded: Bool = false
    var sequence: UInt64 = 0
}

struct PreparedTunHandoff: Sendable {
    let sessionID: UUID
    let deviceName: String
    let fileHandle: FileHandle
}

/// Serializes proxy core process lifecycle operations (validate-before-stop, start, stop, orphan cleanup).
actor CoreManager {
    static let inheritedTunFD: Int32 = 3

    private let storage: AppStorage
    nonisolated let driver: MihomoDriver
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

    init(
        storage: AppStorage,
        driver: MihomoDriver = MihomoDriver(),
        onStateChangeSequenced: (@Sendable (UInt64, CoreRunState) -> Void)? = nil,
        onSequencedUnexpectedExit: @escaping @Sendable (UInt64, Int32, String) -> Void = { _, _, _ in }
    ) {
        self.storage = storage
        self.driver = driver
        self.onStateChangeSequenced = onStateChangeSequenced
        self.onUnexpectedExit = onSequencedUnexpectedExit
    }

    func currentState() -> CoreRunState { stateStorage }
    func currentStateSequence() -> UInt64 { stateSequence }
    func session() -> MihomoSession? { activeSession }

    static func decodeWaitStatus(_ rawStatus: Int32) -> Int32 {
        POSIXSpawn.decodeWaitStatus(rawStatus)
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        return POSIXSpawn.waitpidNoEINTR(pid, &status, WNOHANG) == 0 && kill(pid, 0) == 0
    }

    func requestPreemptiveStop() {
        preemptEpoch &+= 1
        lifecycleGeneration &+= 1
        startupSession?.close()
        startupSession = nil
        let validations = Array(activeValidations.values)
        activeValidations.removeAll()
        for cancel in validations { cancel() }
    }

    func markShuttingDown() {
        isShuttingDown = true
        requestPreemptiveStop()
    }

    private func registerValidation(_ id: UUID, cancel: @escaping @Sendable () -> Void) {
        activeValidations[id] = cancel
    }

    private func unregisterValidation(_ id: UUID) {
        activeValidations.removeValue(forKey: id)
    }

    nonisolated private func verifyInstallation(_ installation: CoreInstallation) throws -> URL {
        let binaryURL = URL(fileURLWithPath: installation.binaryPath)
        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            throw AppError.notFound("Core binary is missing or not executable: \(binaryURL.path)")
        }
        return binaryURL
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

    func cleanupOrphanCoreProcess() async {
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

        await POSIXSpawn.terminateEventDriven(
            pid: pid,
            termTimeoutSeconds: 1.5,
            killTimeoutSeconds: 0.8,
            reverifyBeforeKill: { Self.isProcessInsidePrefix(pid, prefix: coresPrefix) })
    }

    nonisolated func validateCandidate(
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
        let binaryURL = try verifyInstallation(installation)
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
            Self.matchesRunningConfig(
                runningInfo, compiled: compiled, installation: installation, subscriptionID: subscriptionID)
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

    nonisolated private static func matchesRunningConfig(
        _ running: RunningCoreInfo,
        compiled: CompiledCoreConfig,
        installation: CoreInstallation,
        subscriptionID: UUID
    ) -> Bool {
        running.installationID == installation.id
            && running.subscriptionID == subscriptionID
            && (running.compiledSHA256 == compiled.sha256
                || (running.hotPatchBaseSHA256 == compiled.hotPatchBaseSHA256
                    && running.observedConfig.mode == compiled.effectiveMode
                    && running.observedConfig.logLevel == compiled.effectiveLogLevel))
    }

    func reuseRunningIfUnchanged(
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
            Self.matchesRunningConfig(
                running, compiled: compiled, installation: installation, subscriptionID: subscription.id)
        else { return nil }
        if running.compiledSHA256 != compiled.sha256 {
            _ = updateActiveCompiledSHA(compiled.sha256)
        }
        return CoreStartOutcome(
            info: state.runningInfo ?? running, reusedRunning: true, sequence: stateSequence)
    }

    func start(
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
        let binaryURL = try verifyInstallation(installation)
        try storage.ensureDirectories()
        let engineDriver = driver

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
                "Unable to build TUN network plan for current settings (check MTU / fake-ip-range / routes).")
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
            if let reused { return reused }
        }

        if prevalidatedCompiled == nil {
            let runtimeDir = storage.runtimeDir
            let candidateURL = runtimeDir.appendingPathComponent("config.candidate-\(UUID().uuidString).yaml")
            try AppStorage.writePrivateStringAtomically(compiled.yaml, to: candidateURL, durable: false)
            let validationID = UUID()
            let validationTask = Task.detached(priority: Task.currentPriority) {
                try await engineDriver.validate(
                    binaryURL: binaryURL, configURL: candidateURL, workDir: runtimeDir)
            }
            registerValidation(validationID) { validationTask.cancel() }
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
                if error is CancellationError { throw AppError.cancelled }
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
                running.installationID == installation.id,
                running.endpoint == compiled.controllerEndpoint,
                running.controllerAllowLAN == compiled.controllerAllowLAN,
                running.controllerAllowedOrigins == compiled.controllerAllowedOrigins,
                running.tunEnabled == compiled.tunEnabled,
                !compiled.tunEnabled
                    || (running.tunDeviceName != nil
                        && self.activeTunPlan == compiled.tunPlan
                        && self.activeTunSection == compiled.tunSection)
            {
                if Self.isProcessAlive(pid) {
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
                        let observed =
                            (try? await session.config(timeoutSeconds: 3.0))
                            ?? CoreObservedConfig(
                                mode: compiled.effectiveMode,
                                tunEnabled: compiled.tunEnabled,
                                allowLAN: compiled.listeners.hasProxyListener
                                    ? settings.proxy.allowLAN : false,
                                ipv6: compiled.effectiveIPv6,
                                logLevel: compiled.effectiveLogLevel,
                                mixedPort: compiled.listeners.mixed.enabled
                                    ? compiled.listeners.mixed.number : 0,
                                httpPort: compiled.listeners.http.enabled
                                    ? compiled.listeners.http.number : 0,
                                socksPort: compiled.listeners.socks.enabled
                                    ? compiled.listeners.socks.number : 0)
                        if Self.isProcessAlive(pid) {
                            let info = self.makeRunningInfo(
                                pid: pid, installation: installation, subscription: subscription,
                                compiled: compiled, version: running.version,
                                tunDeviceName: running.tunDeviceName, observed: observed)
                            self.activeTunPlan = compiled.tunEnabled ? compiled.tunPlan : nil
                            self.activeTunSection = compiled.tunEnabled ? compiled.tunSection : nil
                            self.state = .running(info)
                            return CoreStartOutcome(
                                info: info, reusedRunning: false, hotReloaded: true,
                                sequence: self.stateSequence)
                        }
                    } catch {
                        if error is CancellationError || (error as? AppError) == .cancelled
                            || self.isShuttingDown || self.preemptEpoch != entryPreemptEpoch
                        {
                            if let previousRuntimeYAML {
                                try? AppStorage.writePrivateStringAtomically(
                                    previousRuntimeYAML, to: configURL, durable: false)
                            }
                            throw AppError.cancelled
                        }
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
                try AppStorage.writePrivateStringAtomically(
                    launchSpec.configOverrideYAML ?? compiled.yaml, to: configURL, durable: false)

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
                        session: session, pid: pid, generation: gen,
                        capture: capture, reapedFlag: &spawnedPIDReaped)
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
                let version =
                    installation.version.isEmpty
                    ? ((try? await session.version()) ?? "unknown") : installation.version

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
                if let startupCrash = await self.reapDeadStartupProcess(
                    pid: pid, capture: capture, reapedFlag: &spawnedPIDReaped,
                    defaultMessage: "Core exited immediately after startup.", prefixWithStartup: false)
                {
                    session.close()
                    if self.outputCapture === capture { self.outputCapture = nil }
                    throw startupCrash
                }

                let info = self.makeRunningInfo(
                    pid: pid, installation: installation, subscription: subscription,
                    compiled: compiled, version: version,
                    tunDeviceName: preparedTun?.deviceName, observed: observed)
                self.activeSession = session
                self.activeTunPlan = compiled.tunEnabled ? compiled.tunPlan : nil
                self.activeTunSection = compiled.tunEnabled ? compiled.tunSection : nil
                self.state = .running(info)
                return CoreStartOutcome(info: info, reusedRunning: false, sequence: self.stateSequence)
            } catch {
                try? preparedTun?.fileHandle.close()
                capture?.close()
                if self.outputCapture === capture { self.outputCapture = nil }
                if self.lifecycleGeneration == gen {
                    if spawnedPIDReaped, let pid = spawnedPID, self.currentProcess == pid {
                        self.clearCurrentProcessRecord()
                    } else {
                        await self.terminateCurrentProcess()
                    }
                } else if !spawnedPIDReaped, let pid = spawnedPID {
                    if self.currentProcess == pid {
                        await self.terminateCurrentProcess()
                    } else {
                        await POSIXSpawn.terminateEventDriven(pid: pid)
                    }
                }
                if let tun = preparedTun {
                    if let cleanupFailedTunSession {
                        await cleanupFailedTunSession(tun.sessionID)
                    } else {
                        await releaseOldTun()
                    }
                }
                if self.lifecycleGeneration == gen {
                    if error is CancellationError || (error as? AppError) == .cancelled {
                        self.state = .stopped
                    } else {
                        self.state = .failed(
                            (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    }
                } else if case .starting = self.stateStorage {
                    self.state = .stopped
                }
                throw error
            }
        }
    }

    private func makeRunningInfo(
        pid: pid_t,
        installation: CoreInstallation,
        subscription: Subscription,
        compiled: CompiledCoreConfig,
        version: String,
        tunDeviceName: String?,
        observed: CoreObservedConfig
    ) -> RunningCoreInfo {
        RunningCoreInfo(
            pid: pid,
            engineID: installation.engineID,
            installationID: installation.id,
            subscriptionID: subscription.id,
            compiledSHA256: compiled.sha256,
            hotPatchBaseSHA256: compiled.hotPatchBaseSHA256,
            version: version,
            endpoint: compiled.controllerEndpoint,
            controllerAllowLAN: compiled.controllerAllowLAN,
            controllerAllowedOrigins: compiled.controllerAllowedOrigins,
            listeners: compiled.listeners,
            tunEnabled: compiled.tunEnabled,
            tunDeviceName: tunDeviceName,
            autoDNSAllowed: compiled.autoDNSAllowed,
            tunDNSServers: compiled.tunDNSServers,
            providerPaths: compiled.providerPaths,
            observedConfig: observed)
    }

    @discardableResult
    func updateActiveCompiledSHA(
        _ sha256: String? = nil, observedConfig: CoreObservedConfig? = nil
    ) -> (sequence: UInt64, info: RunningCoreInfo)? {
        guard let info = stateStorage.runningInfo else { return nil }
        let updated = info.with(compiledSHA256: sha256, observedConfig: observedConfig)
        stateSequence &+= 1
        stateStorage = .running(updated)
        return (stateSequence, updated)
    }

    func stop() async {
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

    func stopAndMarkFailed(_ reason: String) async {
        requestPreemptiveStop()
        await lifecycleGate.withLockUncancellable {
            if self.currentProcess != nil || self.state.runningInfo != nil {
                self.state = .stopping
                await self.terminateCurrentProcess()
            }
            self.state = .failed(reason)
        }
    }

    private func clearCurrentProcessRecord() {
        exitSource?.cancel()
        exitSource = nil
        currentProcess = nil
        try? FileManager.default.removeItem(at: storage.corePIDURL)
    }

    private func collectAndPersistCrashTail(from capture: CoreOutputRingCapture?) -> String {
        let captured = (capture ?? outputCapture)?.recentText() ?? ""
        if !captured.isEmpty { storage.appendCoreStderrCrashTail(captured) }
        return captured
    }

    private func reapDeadStartupProcess(
        pid: pid_t,
        capture: CoreOutputRingCapture?,
        reapedFlag: inout Bool,
        defaultMessage: String,
        prefixWithStartup: Bool
    ) async -> AppError? {
        var status: Int32 = 0
        let reaped = POSIXSpawn.waitpidNoEINTR(pid, &status, WNOHANG)
        guard reaped == pid || (reaped < 0 && errno == ECHILD) || (kill(pid, 0) != 0 && errno == ESRCH) else {
            return nil
        }
        reapedFlag = true
        if currentProcess == pid { clearCurrentProcessRecord() }
        await capture?.drainAndClose()
        let detail = collectAndPersistCrashTail(from: capture)
        if detail.isEmpty { return .coreProcessFailed(defaultMessage) }
        return .coreProcessFailed(prefixWithStartup ? "Core exited during startup: \(detail)" : detail)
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
            if let crash = await reapDeadStartupProcess(
                pid: pid, capture: capture, reapedFlag: &reapedFlag,
                defaultMessage: "Core process exited unexpectedly during startup.", prefixWithStartup: true)
            {
                throw crash
            }
            do {
                let config = try await session.config(timeoutSeconds: 1.5)
                if Self.isProcessAlive(pid) { return config }
                if let crash = await reapDeadStartupProcess(
                    pid: pid, capture: capture, reapedFlag: &reapedFlag,
                    defaultMessage: "Core process exited unexpectedly during startup.",
                    prefixWithStartup: true)
                {
                    throw crash
                }
            } catch let appErr as AppError where appErr.httpStatusCode == 401 {
                throw AppError.coreProcessFailed(
                    "Controller port is already occupied by another process (HTTP 401).")
            } catch {}

            guard !isShuttingDown, lifecycleGeneration == generation else { throw AppError.cancelled }
            try await Task.sleep(for: .milliseconds(sleepMs))
            sleepMs = min(120, sleepMs * 2)
        }
        let detail = collectAndPersistCrashTail(from: capture)
        throw AppError.coreProcessFailed(
            detail.isEmpty
                ? "Timed out waiting for core controller API." : "Timed out waiting for core API: \(detail)")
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
            var reaped = POSIXSpawn.waitpidNoEINTR(pid, &rawStatus, WNOHANG)
            if reaped == 0 {
                for _ in 0..<5 {
                    try? await Task.sleep(for: .milliseconds(10))
                    guard self.currentProcess == pid else { return }
                    reaped = POSIXSpawn.waitpidNoEINTR(pid, &rawStatus, WNOHANG)
                    if reaped != 0 { break }
                }
            }
            let decodedStatus = reaped == pid ? Self.decodeWaitStatus(rawStatus) : -1
            self.clearCurrentProcessRecord()
            self.activeSession?.close()
            self.activeSession = nil
            self.activeTunPlan = nil
            self.activeTunSection = nil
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
            self.onUnexpectedExit(self.stateSequence, decodedStatus, stderrTail)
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
        await POSIXSpawn.terminateEventDriven(
            pid: pid,
            termTimeoutSeconds: isShuttingDown ? 1.5 : 3.0,
            killTimeoutSeconds: isShuttingDown ? 0.5 : 1.0)
        cap?.close()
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
        let pid = try POSIXSpawn.launch(
            executable: executable,
            arguments: arguments,
            workDir: workDir,
            environment: env,
            stdinFD: devNull,
            stdoutFD: outPipe[1],
            stderrFD: outPipe[1],
            extraDup2: dupTun.map { [(sourceFD: $0, targetFD: inheritedTunFD)] } ?? [])

        Darwin.close(outPipe[1])
        outPipe[1] = -1
        pipeTransferred = true
        return (pid, CoreOutputRingCapture(readFD: outPipe[0]))
    }
}
