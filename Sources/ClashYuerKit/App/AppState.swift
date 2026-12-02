import AppKit
import ClashYuerHelperProtocol
import CryptoKit
import Foundation
import Network
import Observation
import Synchronization

enum HelperPrompt: Equatable, Sendable {
    case needsApproval(featureName: String)
    case unsignedBuild(featureName: String)
    case error(title: String, message: String)
}

struct SubscriptionPreviewContext: Equatable, Sendable {
    var replacementYAML: String? = nil
    var replacementData: Data? = nil
    var ageIdentityKey: String? = nil
    var enabledOverrideIDs: [UUID]? = nil
    var inlineOverrideYAML: String? = nil
    var overrideLibrary: [UUID: String]? = nil
    var globalOverrideIDs: [UUID]? = nil
    var settings: AppSettings? = nil
}

enum ToastStyle: Equatable, Sendable {
    case success, info, warning, error
}

struct ValidatedCompileCache {
    let installationID: UUID
    let subscriptionID: UUID
    let subscriptionYAMLSHA256: String
    let overrideYAMLs: [String]
    let settings: AppSettings
    let ipv6Available: Bool?
    let compiled: CompiledCoreConfig
}

@Observable
@MainActor
final class AppState {
    static let maxBufferedLogs = TelemetryStore.maxBufferedLogs
    static var isRunningUnderXCTest: Bool { NSClassFromString("XCTestCase") != nil }

    let storage: AppStorage
    let driver: MihomoDriver
    let coreManager: CoreManager
    let networkManager: SystemNetworkManager
    let telemetry: TelemetryStore

    @ObservationIgnored var schemaVersionStorage: Int
    var generalSettings: GeneralSettings
    var proxySettings: ProxySettings
    var controllerSettings: ControllerSettings
    var tunSettings: TunSettings
    var systemProxySettings: SystemProxySettings
    var geoSettings: GeoSettings
    var modePreference: CoreMode
    var tunEnabledPreference: Bool
    var subscriptions: [Subscription]
    var selectedSubscriptionID: UUID?
    var overrides: [OverrideItem]
    var globalOverrideIDs: [UUID]?
    var installations: [CoreInstallation]
    var selectedInstallationID: UUID?

    var coreState: CoreRunState = .stopped
    var proxyGroups: [ProxyGroup] = []
    var helperAuthStatus: HelperAuthorizationStatus = .notConfigured
    var latestRelease: CoreReleaseInfo?

    var traffic: TrafficSample {
        get { telemetry.traffic }
        set { telemetry.traffic = newValue }
    }

    var trafficHistory: [TrafficSample] {
        get { telemetry.trafficHistory }
        set { telemetry.setTrafficHistory(newValue) }
    }

    var memory: MemorySample {
        get { telemetry.memory }
        set { telemetry.memory = newValue }
    }

    var logs: [LogEntry] {
        get { telemetry.logs }
        set { telemetry.logs = newValue }
    }

    var isCoreLifecycleBusy = false
    var isCheckingCoreUpdate = false
    var isDownloadingCore = false
    var isGeoUpdating = false
    var isNetworkRecoveryBusy = false
    var isHelperAuthBusy = false
    var hasLegacyLocalHelperDaemon = false
    var hasInstalledLocalHelper = false
    var isBusy: Bool {
        isCoreLifecycleBusy || isCheckingCoreUpdate || isDownloadingCore || isGeoUpdating
            || isNetworkRecoveryBusy
    }
    var coreDownloadProgress: Double?
    var lastError: String?
    var statusToast: String?
    var statusToastStyle: ToastStyle = .success
    var statusToastID = UUID()
    var lastHelperPrompt: HelperPrompt?
    var testingProxies: Set<String> = []
    var isTestingAllGroups = false
    var isRefreshingProxyGroups = false
    var refreshingSubscriptionIDs: Set<UUID> = []

    @ObservationIgnored var isPopoverVisible: Bool {
        get { telemetry.isPopoverVisible }
        set {
            if telemetry.isPopoverVisible != newValue {
                telemetry.isPopoverVisible = newValue
                updateTelemetryStreams()
            }
        }
    }

    @ObservationIgnored var isLogsWindowOpen: Bool {
        get { telemetry.isLogsWindowOpen }
        set {
            if telemetry.isLogsWindowOpen != newValue {
                telemetry.isLogsWindowOpen = newValue
                if !newValue {
                    telemetry.isLogsWindowVisible = false
                    telemetry.trimLogsWhenWindowClosed(keepCount: 200)
                }
                syncLogStream()
            }
        }
    }

    @ObservationIgnored var isLogsWindowVisible: Bool {
        get { telemetry.isLogsWindowVisible }
        set {
            if newValue && !telemetry.isLogsWindowOpen {
                telemetry.isLogsWindowOpen = true
                syncLogStream()
            }
            if telemetry.isLogsWindowVisible != newValue {
                telemetry.isLogsWindowVisible = newValue
                if !newValue { telemetry.releaseLogsSnapshotCache() }
            }
        }
    }

    @ObservationIgnored let coreOps = CoreOperationCoordinator()
    @ObservationIgnored private(set) var isShuttingDown = false
    @ObservationIgnored var systemProxyOperationInFlight = false
    @ObservationIgnored var lastCoreStateSequence: UInt64 = 0
    var activeHelperPrompt: HelperPromptPresentation?
    @ObservationIgnored var helperPromptPresenter: ((HelperPromptPresentation) -> Void)?
    @ObservationIgnored var helperReadyOverrideForTesting: Bool?
    @ObservationIgnored var onAppearanceChanged: (@MainActor (NSAppearance?) -> Void)?
    @ObservationIgnored var coreDownloadGeneration: UInt64 = 0
    @ObservationIgnored var modePatchGeneration: UInt64 = 0
    @ObservationIgnored var latencyGeneration: UInt64 = 0
    @ObservationIgnored var sessionTimedOutNodes: Set<String> = []
    @ObservationIgnored var replayingSubscriptionID: UUID?
    @ObservationIgnored var testingProxyCounts: [String: Int] = [:]
    @ObservationIgnored var activeLatencyTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var activeSubscriptionRefreshTasks: [UUID: Task<String?, Never>] = [:]
    @ObservationIgnored var subscriptionRetryAfter: [UUID: Date] = [:]
    @ObservationIgnored var subscriptionFailureCount: [UUID: Int] = [:]
    @ObservationIgnored var lastNetworkPathFingerprint: String?
    @ObservationIgnored var lastObservedTunIPv6Available: Bool?
    @ObservationIgnored var pendingValidatedCompile: ValidatedCompileCache?
    @ObservationIgnored var lastSyncedCoreSettings: AppSettings = .init()
    @ObservationIgnored var cachedProviderPathsKey: String?
    @ObservationIgnored var cachedProviderPaths: [String: URL] = [:]
    @ObservationIgnored var releaseIdlePopoverDataWhenHidden = false
    @ObservationIgnored var toastTask: Task<Void, Never>?
    @ObservationIgnored var scheduleTask: Task<Void, Never>?
    @ObservationIgnored var schedulerSleepTask: Task<Void, Never>?
    @ObservationIgnored var pathDebounceTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) var pathMonitor: NWPathMonitor?
    @ObservationIgnored nonisolated(unsafe) var wakeObserver: NSObjectProtocol?

    var settings: AppSettings {
        get {
            AppSettings(
                general: generalSettings, proxy: proxySettings, controller: controllerSettings,
                tun: tunSettings, systemProxy: systemProxySettings, geo: geoSettings,
                mode: modePreference, tunEnabled: tunEnabledPreference)
        }
        set {
            let menuDisplayChanged = generalSettings.menuDisplay != newValue.general.menuDisplay
            if generalSettings != newValue.general { generalSettings = newValue.general }
            if proxySettings != newValue.proxy { proxySettings = newValue.proxy }
            if controllerSettings != newValue.controller { controllerSettings = newValue.controller }
            if tunSettings != newValue.tun { tunSettings = newValue.tun }
            if systemProxySettings != newValue.systemProxy { systemProxySettings = newValue.systemProxy }
            if geoSettings != newValue.geo { geoSettings = newValue.geo }
            if modePreference != newValue.mode { modePreference = newValue.mode }
            if tunEnabledPreference != newValue.tunEnabled { tunEnabledPreference = newValue.tunEnabled }
            if menuDisplayChanged { updateTelemetryStreams() }
        }
    }

    var data: PersistedData {
        get {
            var snapshot = PersistedData()
            snapshot.schemaVersion = schemaVersionStorage
            snapshot.settings = settings
            snapshot.subscriptions = subscriptions
            snapshot.selectedSubscriptionID = selectedSubscriptionID
            snapshot.overrides = overrides
            snapshot.globalOverrideIDs = globalOverrideIDs
            snapshot.installations = installations
            snapshot.selectedInstallationID = selectedInstallationID
            return snapshot
        }
        set {
            if schemaVersionStorage != newValue.schemaVersion {
                schemaVersionStorage = newValue.schemaVersion
            }
            settings = newValue.settings
            if subscriptions != newValue.subscriptions { subscriptions = newValue.subscriptions }
            if selectedSubscriptionID != newValue.selectedSubscriptionID {
                selectedSubscriptionID = newValue.selectedSubscriptionID
            }
            applyNormalizedOverrides(newValue.overrides, explicitGlobalIDs: newValue.globalOverrideIDs)
            if installations != newValue.installations { installations = newValue.installations }
            if selectedInstallationID != newValue.selectedInstallationID {
                selectedInstallationID = newValue.selectedInstallationID
            }
        }
    }

    func applyNormalizedOverrides(_ items: [OverrideItem], explicitGlobalIDs: [UUID]?) {
        let resolvedGlobals = PersistedData.resolveGlobalOverrideIDs(
            overrides: items, explicit: explicitGlobalIDs)
        let resolvedGlobalSet = Set(resolvedGlobals)
        let normalizedOverrides = items.map { item in
            var copy = item
            copy.enabledGlobally = resolvedGlobalSet.contains(item.id)
            return copy
        }
        if overrides != normalizedOverrides { overrides = normalizedOverrides }
        if globalOverrideIDs != resolvedGlobals { globalOverrideIDs = resolvedGlobals }
    }

    var resolvedGlobalOverrideIDs: [UUID] {
        PersistedData.resolveGlobalOverrideIDs(overrides: overrides, explicit: globalOverrideIDs)
    }

    var language: AppLanguage { generalSettings.language }
    var selectedSubscription: Subscription? { subscriptions.first { $0.id == selectedSubscriptionID } }
    var selectedInstallation: CoreInstallation? { installations.first { $0.id == selectedInstallationID } }
    var activeMode: CoreMode { coreState.runningInfo?.observedConfig.mode ?? modePreference }
    var activeTunEnabled: Bool { coreState.runningInfo?.tunEnabled ?? tunEnabledPreference }
    var displayTunEnabled: Bool { isCoreLifecycleBusy ? tunEnabledPreference : activeTunEnabled }
    var isCoreVisuallyActive: Bool { coreState.isRunning || coreState == .starting }
    var hasProxyListener: Bool {
        (coreState.runningInfo?.listeners ?? proxySettings.listeners).hasProxyListener
    }

    var resolvedAppearance: NSAppearance? {
        switch generalSettings.appearance {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }

    init(storage: AppStorage = AppStorage(), driver: MihomoDriver = MihomoDriver()) {
        self.storage = storage
        self.driver = driver
        self.telemetry = TelemetryStore()
        let loaded = storage.loadStateWithNotice()
        let initial = loaded.data
        self.schemaVersionStorage = initial.schemaVersion
        self.generalSettings = initial.settings.general
        self.proxySettings = initial.settings.proxy
        self.controllerSettings = initial.settings.controller
        self.tunSettings = initial.settings.tun
        self.systemProxySettings = initial.settings.systemProxy
        self.geoSettings = initial.settings.geo
        self.modePreference = initial.settings.mode
        self.tunEnabledPreference = initial.settings.tunEnabled
        self.subscriptions = initial.subscriptions
        self.selectedSubscriptionID = initial.selectedSubscriptionID
        let resolvedGlobals = PersistedData.resolveGlobalOverrideIDs(
            overrides: initial.overrides, explicit: initial.globalOverrideIDs)
        let resolvedGlobalSet = Set(resolvedGlobals)
        self.overrides = initial.overrides.map { item in
            var copy = item
            copy.enabledGlobally = resolvedGlobalSet.contains(item.id)
            return copy
        }
        self.globalOverrideIDs = initial.globalOverrideIDs ?? resolvedGlobals
        self.installations = initial.installations
        self.selectedInstallationID = initial.selectedInstallationID
        self.lastSyncedCoreSettings = initial.settings

        final class WeakRef: Sendable {
            private struct Box: @unchecked Sendable { weak var value: AppState? }
            private let mutex = Mutex(Box())
            var value: AppState? {
                get { mutex.withLock { $0.value } }
                set { mutex.withLock { $0.value = newValue } }
            }
        }
        let weakBox = WeakRef()
        let helperClient = HelperClient(onSequencedInterrupted: { interruptedEpoch in
            Task { @MainActor in
                guard let state = weakBox.value, !state.isShuttingDown else { return }
                state.appendLog(
                    .warning, "Privileged Helper XPC connection interrupted; re-syncing network bindings.",
                    source: "helper")
                await state.networkManager.handleHelperSessionInterrupted(epoch: interruptedEpoch)
                if let info = state.coreState.runningInfo {
                    if info.tunEnabled {
                        _ = await state.restartCore(showErrorToast: false)
                    } else {
                        await state.reapplyActiveNetworkBindings(for: info)
                    }
                }
            }
        })
        self.networkManager = SystemNetworkManager(
            helper: helperClient,
            storage: storage,
            onHelperLog: { level, message in
                Task { @MainActor in weakBox.value?.appendLog(level, message, source: "helper") }
            })
        self.coreManager = CoreManager(
            storage: storage,
            driver: driver,
            onStateChangeSequenced: { seq, newState in
                Task { @MainActor in
                    weakBox.value?.handleSequencedCoreStateChange(sequence: seq, newState: newState)
                }
            },
            onSequencedUnexpectedExit: { seq, status, stderrTail in
                Task { @MainActor in
                    weakBox.value?.handleSequencedUnexpectedExit(
                        sequence: seq, status: status, stderrTail: stderrTail)
                }
            })
        weakBox.value = self
        _ = GroupIconCache.shared

        if let notice = loaded.recoveryNotice {
            lastError = notice
            appendLog(.warning, notice)
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        pathMonitor?.cancel()
    }

    // MARK: - Lifecycle & Persistence

    func bootstrap() async {
        guard !isShuttingDown, !Task.isCancelled else { return }
        try? storage.ensureDirectories()
        if Bundle.main.bundlePath.hasSuffix(".app") {
            let actualLoginItem = SystemServices.isLoginItemEnabled()
            if generalSettings.launchAtLogin != actualLoginItem {
                generalSettings.launchAtLogin = actualLoginItem
                lastSyncedCoreSettings.general.launchAtLogin = actualLoginItem
                saveData()
            }
        }
        applyAppearance()
        refreshHelperStatus()

        let hadOrphanPID = Darwin.access(storage.corePIDURL.path, F_OK) == 0
        await coreManager.cleanupOrphanCoreProcess()
        guard !isShuttingDown, !Task.isCancelled else { return }

        let shouldAutoStart = selectedInstallation != nil && selectedSubscription != nil
        let baselinePath = "/Library/Application Support/ClashYuerHelper/baseline.json"
        if Darwin.access(baselinePath, F_OK) == 0 || hadOrphanPID,
            let status = try? await networkManager.helperStatus(),
            status.hasActiveProxyOverride || status.hasActiveDNSOverride || status.activeTunDevice != nil
        {
            do {
                try await networkManager.restoreResidualOnLaunch()
                appendLog(
                    .warning, "Restored leftover system proxy/DNS/TUN state from an unclean shutdown.",
                    source: "helper")
            } catch {
                appendLog(
                    .error, "Failed to restore leftover Helper network state: \(error.localizedDescription)",
                    source: "helper")
            }
        }
        guard !isShuttingDown, !Task.isCancelled else { return }

        appendLog(.info, "ClashYuer initialized.")
        installWakeObserver()

        if shouldAutoStart, !isShuttingDown, !Task.isCancelled {
            if !Self.isRunningUnderXCTest && (tunEnabledPreference || systemProxySettings.enabled) {
                _ = await ensureHelperReady(
                    featureZh: tunEnabledPreference ? "TUN" : "系统代理",
                    featureEn: tunEnabledPreference ? "TUN" : "System Proxy",
                    interactive: true)
            }
            await startCore()
        }
        if !isShuttingDown, !Task.isCancelled {
            startSubscriptionScheduler()
        }
    }

    func prepareShutdown() -> (CoreManager, SystemNetworkManager) {
        isShuttingDown = true
        coreOps.abortForShutdown()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        stopNetworkPathMonitor()
        cancelActiveLatencyTasks()
        for refreshTask in activeSubscriptionRefreshTasks.values { refreshTask.cancel() }
        activeSubscriptionRefreshTasks.removeAll()
        toastTask?.cancel()
        toastTask = nil
        schedulerSleepTask?.cancel()
        schedulerSleepTask = nil
        scheduleTask?.cancel()
        scheduleTask = nil
        pendingValidatedCompile = nil
        releasePopoverTransientData()
        clearCachedProviderPaths()
        telemetry.stopAllStreams()
        MemoryReclamation.shared.notify(.shutdown)
        storage.flushLogsSync()
        try? storage.saveState(data)
        return (coreManager, networkManager)
    }

    func shutdown() async {
        let (core, net) = prepareShutdown()
        await core.markShuttingDown()
        await core.stop()
        await net.cleanupAll()
    }

    func saveData() {
        guard !isShuttingDown else { return }
        let snapshot = data
        storage.saveStateAsync(snapshot) { [weak self] error in
            Task { @MainActor [weak self] in self?.reportError(error) }
        }
    }

    func applyAppearance() {
        if NSApplication.shared.appearance != nil {
            NSApplication.shared.appearance = nil
        }
        onAppearanceChanged?(resolvedAppearance)
    }

    @discardableResult
    func saveSettingsAndSyncCore(
        forceCoreSync: Bool = false,
        showErrorToast: Bool = true,
        showSavedToast: Bool = true
    ) async -> String? {
        lastError = nil
        do {
            try settings.validate()
        } catch {
            pendingValidatedCompile = nil
            var restored = lastSyncedCoreSettings
            restored.general = generalSettings
            settings = restored
            return reportError(error, showToast: showErrorToast)
        }
        let previousSynced = lastSyncedCoreSettings
        var autoDisabledSystemProxy = false
        if systemProxySettings.enabled && !proxySettings.listeners.hasProxyListener {
            systemProxySettings.enabled = false
            autoDisabledSystemProxy = true
        }
        applyAppearance()
        updateTelemetryStreams()
        if autoDisabledSystemProxy {
            await networkManager.clearSystemProxy()
            appendLog(
                .info,
                "System proxy disabled automatically because no HTTP, SOCKS, or Mixed listener is enabled.")
        }

        let currentSettings = settings
        var curWithoutGeneral = currentSettings
        curWithoutGeneral.general = previousSynced.general
        let coreSettingsUnchanged = curWithoutGeneral == previousSynced

        let hasActiveOverrides: Bool = {
            guard let sub = selectedSubscription else { return !resolvedGlobalOverrideIDs.isEmpty }
            return !resolvedGlobalOverrideIDs.isEmpty
                || !sub.enabledOverrideIDs.isEmpty
                || !sub.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }()

        let onlyLogLevelChanged: Bool = {
            guard coreState.isRunning, !coreSettingsUnchanged, !hasActiveOverrides else { return false }
            var probe = curWithoutGeneral
            probe.proxy.logLevel = previousSynced.proxy.logLevel
            return probe == previousSynced && currentSettings.proxy.logLevel != previousSynced.proxy.logLevel
        }()

        var syncError: String?
        if !forceCoreSync && onlyLogLevelChanged {
            syncError = await updateLogLevel(proxySettings.logLevel, showErrorToast: showErrorToast)
        } else if forceCoreSync || !coreSettingsUnchanged || autoDisabledSystemProxy {
            syncError = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast)
        }

        if let syncError {
            var rollback = previousSynced
            rollback.general = generalSettings
            settings = rollback
            applyAppearance()
            updateTelemetryStreams()
            if autoDisabledSystemProxy,
                rollback.systemProxy.enabled,
                let info = coreState.runningInfo,
                info.listeners.hasProxyListener
            {
                try? await networkManager.applySystemProxy(
                    settings: rollback.systemProxy, listeners: info.listeners)
            }
            saveData()
            return syncError
        }

        saveData()
        lastSyncedCoreSettings = settings
        if autoDisabledSystemProxy {
            showToast(
                tr("已保存，无可用代理端口已自动关闭系统代理", "Saved. System proxy disabled (no proxy listener enabled)."),
                style: .info)
        } else if showSavedToast {
            showToast(t("state.saved", fallback: "Saved"))
        }
        return nil
    }

    // MARK: - Telemetry & Utilities

    func ingestTrafficSample(_ sample: TrafficSample) { telemetry.ingestTrafficSample(sample) }
    func ingestMemorySample(_ sample: MemorySample) { telemetry.ingestMemorySample(sample) }
    func clearDisplayedLogs() { telemetry.clearDisplayedLogs() }

    func appendLog(_ level: LogLevel, _ message: String, source: String = "app") {
        telemetry.appendLog(level, message, source: source, storage: storage)
    }

    func updateTelemetryStreams(forceRestart: Bool = false) {
        let effectiveLevel = coreState.runningInfo?.observedConfig.logLevel ?? proxySettings.logLevel
        telemetry.updateStreams(
            coreManager: coreManager, storage: storage, isRunning: coreState.isRunning,
            menuDisplay: generalSettings.menuDisplay, configuredLogLevel: effectiveLevel,
            forceRestart: forceRestart)
    }

    func syncLogStream(forceRestart: Bool = false) {
        let effectiveLevel = coreState.runningInfo?.observedConfig.logLevel ?? proxySettings.logLevel
        telemetry.syncLogStream(
            coreManager: coreManager, storage: storage, isRunning: coreState.isRunning,
            configuredLogLevel: effectiveLevel, forceRestart: forceRestart)
    }

    func copyTerminalProxyCommand(host: String = "127.0.0.1", shell: TerminalProxyShell = .bashZsh) {
        let listeners = coreState.runningInfo?.listeners ?? proxySettings.listeners
        let command = AppSettings.terminalProxyCommand(for: listeners, host: host, shell: shell)
        guard !command.isEmpty else {
            let msg = tr(
                "请先启用至少一个 HTTP、SOCKS 或混合入站端口。",
                "No HTTP, SOCKS, or Mixed listener is enabled.")
            lastError = msg
            showToast(msg, style: .warning)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        showToast(tr("已复制 \(shell.displayTitle)（\(host)）", "Copied \(shell.displayTitle) (\(host))"))
    }

    enum AppDirectoryKind: Sendable {
        case sources, logs, installations, applicationData
    }

    func openDirectory(_ kind: AppDirectoryKind) {
        try? storage.ensureDirectories()
        let url: URL =
            switch kind {
            case .sources: storage.subscriptionsDir
            case .logs: storage.logsDir
            case .installations: storage.coresDir
            case .applicationData: storage.rootURL
            }
        NSWorkspace.shared.open(url)
    }

    func readSubscriptionBody(id: UUID) -> String? {
        try? storage.readSubscriptionBody(id: id)
    }

    func clearCachedProviderPaths() {
        cachedProviderPathsKey = nil
        cachedProviderPaths.removeAll(keepingCapacity: false)
    }

    func releasePopoverTransientData() {
        cancelActiveLatencyTasks()
        if !proxyGroups.isEmpty { proxyGroups.removeAll(keepingCapacity: false) }
        GroupIconCache.shared.purgeMemoryCache()
    }

    func t(_ key: String, fallback: String? = nil) -> String {
        L10n.text(key, language: language, fallback: fallback)
    }

    func tr(_ zh: String, _ en: String) -> String {
        language == .english ? en : zh
    }

    func showToast(
        _ message: String, style: ToastStyle = .success, duration: Duration = .milliseconds(2400)
    ) {
        toastTask?.cancel()
        toastTask = nil
        statusToastID = UUID()
        statusToastStyle = style
        statusToast = message
        let currentID = statusToastID
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.statusToastID == currentID else { return }
            self.statusToast = nil
            self.toastTask = nil
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        statusToast = nil
    }

    @discardableResult
    func reportError(_ error: Error, showToast: Bool = true) -> String {
        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = msg
        appendLog(.error, msg)
        if showToast { self.showToast(msg, style: .error, duration: .seconds(4)) }
        return msg
    }

    nonisolated static func sha256Hex(_ text: String) -> String {
        var hasher = SHA256()
        var copy = text
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return HexEncoding.lowercaseHex(hasher.finalize(), count: 32)
    }
}
