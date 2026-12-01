import AppKit
import ClashYuerHelperProtocol
import CryptoKit
import Foundation
import Network
import Observation
import Synchronization

public enum HelperPrompt: Equatable, Sendable {
    case needsApproval(featureName: String)
    case unsignedBuild(featureName: String)
    case error(title: String, message: String)
}

public struct SubscriptionPreviewContext: Equatable, Sendable {
    public var replacementYAML: String?
    public var replacementData: Data?
    public var ageIdentityKey: String?
    public var enabledOverrideIDs: [UUID]?
    public var inlineOverrideYAML: String?
    public var overrideLibrary: [UUID: String]?
    public var globalOverrideIDs: [UUID]?
    public var settings: AppSettings?

    public init(
        replacementYAML: String? = nil,
        replacementData: Data? = nil,
        ageIdentityKey: String? = nil,
        enabledOverrideIDs: [UUID]? = nil,
        inlineOverrideYAML: String? = nil,
        overrideLibrary: [UUID: String]? = nil,
        globalOverrideIDs: [UUID]? = nil,
        settings: AppSettings? = nil
    ) {
        self.replacementYAML = replacementYAML
        self.replacementData = replacementData
        self.ageIdentityKey = ageIdentityKey
        self.enabledOverrideIDs = enabledOverrideIDs
        self.inlineOverrideYAML = inlineOverrideYAML
        self.overrideLibrary = overrideLibrary
        self.globalOverrideIDs = globalOverrideIDs
        self.settings = settings
    }
}

public enum ToastStyle: Equatable, Sendable {
    case success
    case info
    case warning
    case error
}

internal struct ValidatedCompileCache {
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
public final class AppState {
    public static let maxBufferedLogs = TelemetryStore.maxBufferedLogs
    internal static var isRunningUnderXCTest: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    public let storage: AppStorage
    public let driver: MihomoDriver
    public let coreManager: CoreManager
    public let networkManager: SystemNetworkManager
    public let telemetry: TelemetryStore

    // Fine-grained persisted @Observable domains
    @ObservationIgnored internal var schemaVersionStorage: Int
    public var generalSettings: GeneralSettings
    public var proxySettings: ProxySettings
    public var controllerSettings: ControllerSettings
    public var tunSettings: TunSettings
    public var systemProxySettings: SystemProxySettings
    public var geoSettings: GeoSettings
    public var modePreference: CoreMode
    public var tunEnabledPreference: Bool
    public var subscriptions: [Subscription]
    public var selectedSubscriptionID: UUID?
    public var overrides: [OverrideItem]
    public var globalOverrideIDs: [UUID]?
    public var installations: [CoreInstallation]
    public var selectedInstallationID: UUID?

    // Live runtime state
    public var coreState: CoreRunState = .stopped
    public var proxyGroups: [ProxyGroup] = []
    public var helperAuthStatus: HelperAuthorizationStatus = .notConfigured
    public var latestRelease: CoreReleaseInfo?

    // Telemetry forwarding properties (tracked via TelemetryStore's independent ObservationRegistrar)
    public var traffic: TrafficSample {
        get { telemetry.traffic }
        set { telemetry.traffic = newValue }
    }

    public var trafficHistory: [TrafficSample] {
        get { telemetry.trafficHistory }
        set { telemetry.setTrafficHistory(newValue) }
    }

    public var memory: MemorySample {
        get { telemetry.memory }
        set { telemetry.memory = newValue }
    }

    public var logs: [LogEntry] {
        get { telemetry.logs }
        set { telemetry.logs = newValue }
    }

    // UI transient state
    public var isCoreLifecycleBusy: Bool = false
    public var isCheckingCoreUpdate: Bool = false
    public var isDownloadingCore: Bool = false
    public var isGeoUpdating: Bool = false
    public var isNetworkRecoveryBusy: Bool = false
    public var isHelperAuthBusy: Bool = false
    public var hasLegacyLocalHelperDaemon: Bool = false
    public var hasInstalledLocalHelper: Bool = false
    public var isBusy: Bool {
        isCoreLifecycleBusy || isCheckingCoreUpdate || isDownloadingCore || isGeoUpdating
            || isNetworkRecoveryBusy
    }
    public var coreDownloadProgress: Double?
    public var lastError: String?
    public var statusToast: String?
    public var statusToastStyle: ToastStyle = .success
    public var statusToastID = UUID()
    public var lastHelperPrompt: HelperPrompt?
    public var testingProxies: Set<String> = []
    public var isTestingAllGroups: Bool = false
    public internal(set) var isRefreshingProxyGroups: Bool = false
    public var refreshingSubscriptionIDs: Set<UUID> = []

    @ObservationIgnored public var isPopoverVisible: Bool {
        get { telemetry.isPopoverVisible }
        set {
            if telemetry.isPopoverVisible != newValue {
                telemetry.isPopoverVisible = newValue
                updateTelemetryStreams()
            }
        }
    }

    @ObservationIgnored public var isLogsWindowOpen: Bool {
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

    @ObservationIgnored public var isLogsWindowVisible: Bool {
        get { telemetry.isLogsWindowVisible }
        set {
            if newValue && !telemetry.isLogsWindowOpen {
                telemetry.isLogsWindowOpen = true
                syncLogStream()
            }
            if telemetry.isLogsWindowVisible != newValue {
                telemetry.isLogsWindowVisible = newValue
                if !newValue {
                    telemetry.releaseLogsSnapshotCache()
                }
            }
        }
    }

    // Internal coordination state shared across AppState+*.swift extensions
    @ObservationIgnored internal let coreOps = CoreOperationCoordinator()
    @ObservationIgnored internal private(set) var isShuttingDown = false
    @ObservationIgnored internal var systemProxyOperationInFlight = false
    @ObservationIgnored internal var lastCoreStateSequence: UInt64 = 0
    internal var activeHelperPrompt: HelperPromptPresentation?
    @ObservationIgnored internal var helperPromptPresenter: ((HelperPromptPresentation) -> Void)?
    @ObservationIgnored internal var helperReadyOverrideForTesting: Bool?
    @ObservationIgnored internal var onAppearanceChanged: (@MainActor (NSAppearance?) -> Void)?
    @ObservationIgnored internal var coreDownloadGeneration: UInt64 = 0
    @ObservationIgnored internal var modePatchGeneration: UInt64 = 0
    @ObservationIgnored internal var latencyGeneration: UInt64 = 0
    @ObservationIgnored internal var sessionTimedOutNodes: Set<String> = []
    @ObservationIgnored internal var testingProxyCounts: [String: Int] = [:]
    @ObservationIgnored internal var activeLatencyTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored internal var activeSubscriptionRefreshTasks: [UUID: Task<String?, Never>] = [:]
    @ObservationIgnored internal var subscriptionRetryAfter: [UUID: Date] = [:]
    @ObservationIgnored internal var subscriptionFailureCount: [UUID: Int] = [:]
    @ObservationIgnored internal var lastNetworkPathFingerprint: String?
    @ObservationIgnored internal var lastObservedTunIPv6Available: Bool?
    @ObservationIgnored internal var pendingValidatedCompile: ValidatedCompileCache?
    @ObservationIgnored internal var lastSyncedCoreSettings: AppSettings = .init()
    @ObservationIgnored internal var cachedProviderPathsKey: String?
    @ObservationIgnored internal var cachedProviderPaths: [String: URL] = [:]
    @ObservationIgnored internal var releaseIdlePopoverDataWhenHidden = false
    @ObservationIgnored internal var toastTask: Task<Void, Never>?
    @ObservationIgnored internal var scheduleTask: Task<Void, Never>?
    @ObservationIgnored internal var schedulerSleepTask: Task<Void, Never>?
    @ObservationIgnored internal var pathDebounceTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) internal var pathMonitor: NWPathMonitor?
    @ObservationIgnored nonisolated(unsafe) internal var wakeObserver: NSObjectProtocol?

    public var settings: AppSettings {
        get {
            AppSettings(
                general: generalSettings,
                proxy: proxySettings,
                controller: controllerSettings,
                tun: tunSettings,
                systemProxy: systemProxySettings,
                geo: geoSettings,
                mode: modePreference,
                tunEnabled: tunEnabledPreference)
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
            if menuDisplayChanged {
                updateTelemetryStreams()
            }
        }
    }

    public var data: PersistedData {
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

    internal func applyNormalizedOverrides(_ items: [OverrideItem], explicitGlobalIDs: [UUID]?) {
        let resolvedGlobals = PersistedData.resolveGlobalOverrideIDs(
            overrides: items, explicit: explicitGlobalIDs)
        let resolvedGlobalSet = Set(resolvedGlobals)
        let normalizedOverrides = items.map { item in
            var copy = item
            copy.enabledGlobally = resolvedGlobalSet.contains(item.id)
            return copy
        }
        let normalizedGlobalIDs = explicitGlobalIDs.map { _ in resolvedGlobals } ?? resolvedGlobals
        if overrides != normalizedOverrides { overrides = normalizedOverrides }
        if globalOverrideIDs != normalizedGlobalIDs { globalOverrideIDs = normalizedGlobalIDs }
    }

    public var resolvedGlobalOverrideIDs: [UUID] {
        PersistedData.resolveGlobalOverrideIDs(overrides: overrides, explicit: globalOverrideIDs)
    }

    public var language: AppLanguage { generalSettings.language }

    public var selectedSubscription: Subscription? {
        subscriptions.first { $0.id == selectedSubscriptionID }
    }

    public var selectedInstallation: CoreInstallation? {
        installations.first { $0.id == selectedInstallationID }
    }

    public var activeMode: CoreMode {
        if let observed = coreState.runningInfo?.observedConfig.mode {
            return observed
        }
        return modePreference
    }

    public var activeTunEnabled: Bool {
        if let info = coreState.runningInfo {
            return info.tunEnabled
        }
        return tunEnabledPreference
    }

    /// Reflects target TUN preference immediately during an active lifecycle sync (`-t` pre-validation / `.starting`)
    /// so clicking the TUN pill gives instant visual feedback and rolls back cleanly on failure.
    public var displayTunEnabled: Bool {
        isCoreLifecycleBusy ? tunEnabledPreference : activeTunEnabled
    }

    /// Keeps status chrome (dot, aurora backdrop, rate labels) visually steady across transient `.starting`
    /// hot restarts while interactive controls remain gated by `coreState.isRunning`.
    public var isCoreVisuallyActive: Bool {
        coreState.isRunning || coreState == .starting
    }

    public var hasProxyListener: Bool {
        (coreState.runningInfo?.listeners ?? proxySettings.listeners).hasProxyListener
    }

    public var resolvedAppearance: NSAppearance? {
        switch generalSettings.appearance {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }

    public init(storage: AppStorage = AppStorage(), driver: MihomoDriver = MihomoDriver()) {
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
                Task { @MainActor in
                    weakBox.value?.appendLog(level, message, source: "helper")
                }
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

    public func bootstrap() async {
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
            await startCore()
        }
        if !isShuttingDown, !Task.isCancelled {
            startSubscriptionScheduler()
        }
    }

    public func prepareShutdown() -> (CoreManager, SystemNetworkManager) {
        isShuttingDown = true
        coreOps.abortForShutdown()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        stopNetworkPathMonitor()
        cancelActiveLatencyTasks()
        for refreshTask in activeSubscriptionRefreshTasks.values {
            refreshTask.cancel()
        }
        activeSubscriptionRefreshTasks.removeAll()
        toastTask?.cancel()
        toastTask = nil
        schedulerSleepTask?.cancel()
        schedulerSleepTask = nil
        scheduleTask?.cancel()
        scheduleTask = nil
        pendingValidatedCompile = nil
        telemetry.stopAllStreams()
        storage.flushLogsSync()
        try? storage.saveState(data)
        return (coreManager, networkManager)
    }

    public func shutdown() async {
        let (core, net) = prepareShutdown()
        await core.markShuttingDown()
        await core.stop()
        await net.cleanupAll()
    }

    public func saveData() {
        guard !isShuttingDown else { return }
        let snapshot = data
        storage.saveStateAsync(snapshot) { [weak self] error in
            Task { @MainActor [weak self] in
                self?.reportError(error)
            }
        }
    }

    public func applyAppearance() {
        // Leave `NSApplication.shared.appearance` nil so the macOS menu bar `NSStatusBarButton`
        // preserves native menu bar contrast against arbitrary desktop wallpapers.
        if NSApplication.shared.appearance != nil {
            NSApplication.shared.appearance = nil
        }
        onAppearanceChanged?(resolvedAppearance)
    }

    @discardableResult
    public func saveSettingsAndSyncCore(
        forceCoreSync: Bool = false,
        showErrorToast: Bool = true,
        showSavedToast: Bool = true
    ) async -> String? {
        lastError = nil
        let candidateSettings = settings
        do {
            try candidateSettings.validate()
        } catch {
            pendingValidatedCompile = nil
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
        let coreSettingsUnchanged =
            currentSettings.proxy == previousSynced.proxy
            && currentSettings.controller == previousSynced.controller
            && currentSettings.tun == previousSynced.tun
            && currentSettings.systemProxy == previousSynced.systemProxy
            && currentSettings.geo == previousSynced.geo
            && currentSettings.mode == previousSynced.mode
            && currentSettings.tunEnabled == previousSynced.tunEnabled

        let onlyLogLevelChanged: Bool = {
            guard coreState.isRunning, !coreSettingsUnchanged else { return false }
            var proxyWithoutLog = currentSettings.proxy
            proxyWithoutLog.logLevel = previousSynced.proxy.logLevel
            return proxyWithoutLog == previousSynced.proxy
                && currentSettings.proxy.logLevel != previousSynced.proxy.logLevel
                && currentSettings.controller == previousSynced.controller
                && currentSettings.tun == previousSynced.tun
                && currentSettings.systemProxy == previousSynced.systemProxy
                && currentSettings.geo == previousSynced.geo
                && currentSettings.mode == previousSynced.mode
                && currentSettings.tunEnabled == previousSynced.tunEnabled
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
                    settings: rollback.systemProxy,
                    listeners: info.listeners)
            }
            saveData()
            return syncError
        }

        saveData()
        lastSyncedCoreSettings = settings
        if autoDisabledSystemProxy {
            let en = language == .english
            showToast(
                en
                    ? "Saved. System proxy disabled (no proxy listener enabled)."
                    : "已保存，无可用代理端口已自动关闭系统代理", style: .info)
        } else if showSavedToast {
            showToast(t("state.saved", fallback: "Saved"))
        }
        return nil
    }

    // MARK: - Telemetry & Utilities

    public func ingestTrafficSample(_ sample: TrafficSample) {
        telemetry.ingestTrafficSample(sample)
    }

    public func ingestMemorySample(_ sample: MemorySample) {
        telemetry.ingestMemorySample(sample)
    }

    public func clearDisplayedLogs() {
        telemetry.clearDisplayedLogs()
    }

    public func appendLog(_ level: LogLevel, _ message: String, source: String = "app") {
        telemetry.appendLog(level, message, source: source, storage: storage)
    }

    internal func updateTelemetryStreams(forceRestart: Bool = false) {
        telemetry.updateStreams(
            coreManager: coreManager,
            storage: storage,
            isRunning: coreState.isRunning,
            menuDisplay: generalSettings.menuDisplay,
            configuredLogLevel: proxySettings.logLevel,
            forceRestart: forceRestart)
    }

    internal func syncLogStream(forceRestart: Bool = false) {
        telemetry.syncLogStream(
            coreManager: coreManager,
            storage: storage,
            isRunning: coreState.isRunning,
            configuredLogLevel: proxySettings.logLevel,
            forceRestart: forceRestart)
    }

    public func copyTerminalProxyCommand(host: String = "127.0.0.1", shell: TerminalProxyShell = .bashZsh) {
        let listeners = coreState.runningInfo?.listeners ?? proxySettings.listeners
        let command = AppSettings.terminalProxyCommand(for: listeners, host: host, shell: shell)
        guard !command.isEmpty else {
            let msg =
                language == .english
                ? "No HTTP, SOCKS, or Mixed listener is enabled."
                : "请先启用至少一个 HTTP、SOCKS 或混合入站端口。"
            lastError = msg
            showToast(msg, style: .warning)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        let toast =
            language == .english
            ? "Copied \(shell.displayTitle) (\(host))"
            : "已复制 \(shell.displayTitle)（\(host)）"
        showToast(toast)
    }

    public enum AppDirectoryKind: Sendable {
        case sources, logs, installations, applicationData
    }

    public func openDirectory(_ kind: AppDirectoryKind) {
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

    public func readSubscriptionBody(id: UUID) -> String? {
        try? storage.readSubscriptionBody(id: id)
    }

    internal func clearCachedProviderPaths() {
        cachedProviderPathsKey = nil
        cachedProviderPaths.removeAll(keepingCapacity: false)
    }

    internal func releasePopoverTransientData() {
        cancelActiveLatencyTasks()
        if !proxyGroups.isEmpty {
            proxyGroups.removeAll(keepingCapacity: false)
        }
        GroupIconCache.shared.purgeMemoryCache()
    }

    public func t(_ key: String, fallback: String? = nil) -> String {
        L10n.text(key, language: language, fallback: fallback)
    }

    public func showToast(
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

    public func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        statusToast = nil
    }

    @discardableResult
    public func reportError(_ error: Error, showToast: Bool = true) -> String {
        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = msg
        appendLog(.error, msg)
        if showToast {
            self.showToast(msg, style: .error, duration: .seconds(4))
        }
        return msg
    }

    nonisolated internal static func sha256Hex(_ text: String) -> String {
        var hasher = SHA256()
        var copy = text
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return HexEncoding.lowercaseHex(hasher.finalize(), count: 32)
    }
}
