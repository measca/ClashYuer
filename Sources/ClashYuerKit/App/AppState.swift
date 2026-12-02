import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Observation
import Synchronization

enum ToastStyle: Equatable, Sendable {
    case success, info, warning, error
}

struct StatusToast: Equatable, Sendable {
    var id = UUID()
    var message: String
    var style: ToastStyle = .success
}

@Observable
@MainActor
final class AppState {
    static var isRunningUnderXCTest: Bool { NSClassFromString("XCTestCase") != nil }

    let storage: AppStorage
    let coreManager: CoreManager
    let networkManager: SystemNetworkManager
    let telemetry: TelemetryStore
    let proxySession: ProxySessionStore
    let coreUpgrader: CoreUpgradeController

    @ObservationIgnored let coreOps = CoreOperationCoordinator()
    @ObservationIgnored let subscriptionScheduler = SubscriptionScheduler()

    var settings: AppSettings {
        didSet {
            if oldValue.general.menuDisplay != settings.general.menuDisplay {
                updateTelemetryStreams()
            }
        }
    }
    var subscriptions: [Subscription]
    var selectedSubscriptionID: UUID?
    var overrides: [OverrideItem]
    var globalOverrideIDs: [UUID]?
    var installations: [CoreInstallation]
    var selectedInstallationID: UUID?

    var coreState: CoreRunState = .stopped
    var helperState = HelperInstallState()
    var isCoreLifecycleBusy = false
    var refreshingSubscriptionIDs: Set<UUID> = []
    var lastError: String?
    var activeToast: StatusToast?

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored var onAppearanceChanged: (@MainActor (NSAppearance?) -> Void)?
    @ObservationIgnored var onHelperPrompt: (@MainActor (HelperPrompt, NSWindow?) -> Void)?

    var isShuttingDown: Bool { coreOps.isShuttingDown }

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

    var data: PersistedData {
        get {
            var snapshot = PersistedData()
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
            if settings != newValue.settings { settings = newValue.settings }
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

    var language: AppLanguage { settings.general.language }
    var selectedSubscription: Subscription? { subscriptions.first { $0.id == selectedSubscriptionID } }
    var selectedInstallation: CoreInstallation? { installations.first { $0.id == selectedInstallationID } }
    var activeMode: CoreMode { coreState.runningInfo?.observedConfig.mode ?? settings.mode }
    var activeTunEnabled: Bool { coreState.runningInfo?.tunEnabled ?? settings.tunEnabled }
    var displayTunEnabled: Bool { isCoreLifecycleBusy ? settings.tunEnabled : activeTunEnabled }
    var isCoreVisuallyActive: Bool { coreState.isRunning || coreState == .starting }
    var hasProxyListener: Bool {
        (coreState.runningInfo?.listeners ?? settings.proxy.listeners).hasProxyListener
    }

    var resolvedAppearance: NSAppearance? {
        switch settings.general.appearance {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }

    init(storage: AppStorage = AppStorage(), driver: MihomoDriver = MihomoDriver()) {
        self.storage = storage
        self.telemetry = TelemetryStore()
        self.proxySession = ProxySessionStore()
        self.coreUpgrader = CoreUpgradeController()
        let loaded = storage.loadStateWithNotice()
        let initial = loaded.data
        self.settings = initial.settings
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
        self.coreOps.lastSyncedSettings = initial.settings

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
        proxySession.bind(to: self)
        coreUpgrader.bind(to: self)
        _ = GroupIconCache.shared

        if let notice = loaded.recoveryNotice {
            lastError = notice
            appendLog(.warning, notice)
        }
    }

    // MARK: - Lifecycle & Persistence

    func bootstrap() async {
        guard !isShuttingDown, !Task.isCancelled else { return }
        try? storage.ensureDirectories()
        if Bundle.main.bundlePath.hasSuffix(".app") {
            let actualLoginItem = SystemServices.isLoginItemEnabled()
            if settings.general.launchAtLogin != actualLoginItem {
                settings.general.launchAtLogin = actualLoginItem
                coreOps.lastSyncedSettings.general.launchAtLogin = actualLoginItem
                saveData()
            }
        }
        applyAppearance()
        refreshHelperStatus()

        let hadOrphanPID = Darwin.access(storage.corePIDURL.path, F_OK) == 0
        await coreManager.cleanupOrphanCoreProcess()
        guard !isShuttingDown, !Task.isCancelled else { return }

        let shouldAutoStart = selectedInstallation != nil && selectedSubscription != nil
        await networkManager.restoreResidualIfNeededOnLaunch(hadOrphanPID: hadOrphanPID)
        guard !isShuttingDown, !Task.isCancelled else { return }

        appendLog(.info, "ClashYuer initialized.")
        installWakeObserver()

        if shouldAutoStart, !isShuttingDown, !Task.isCancelled {
            if !Self.isRunningUnderXCTest && (settings.tunEnabled || settings.systemProxy.enabled) {
                _ = await ensureHelperReady(
                    featureZh: settings.tunEnabled ? "TUN" : "系统代理",
                    featureEn: settings.tunEnabled ? "TUN" : "System Proxy",
                    interactive: true)
            }
            await startCore()
        }
        if !isShuttingDown, !Task.isCancelled {
            startSubscriptionScheduler()
        }
    }

    func prepareShutdown() -> (CoreManager, SystemNetworkManager) {
        coreOps.abortForShutdown()
        networkManager.reachability.stopAll()
        subscriptionScheduler.stop()
        toastTask?.cancel()
        toastTask = nil
        proxySession.releaseTransientData()
        ConfigPreviewReader.clearCachedProviderPaths()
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
            coreOps.pendingValidatedCompile = nil
            var restored = coreOps.lastSyncedSettings
            restored.general = settings.general
            settings = restored
            return reportError(error, showToast: showErrorToast)
        }
        let previousSynced = coreOps.lastSyncedSettings
        var autoDisabledSystemProxy = false
        if settings.systemProxy.enabled && !settings.proxy.listeners.hasProxyListener {
            settings.systemProxy.enabled = false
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
            syncError = await updateLogLevel(settings.proxy.logLevel, showErrorToast: showErrorToast)
        } else if forceCoreSync || !coreSettingsUnchanged || autoDisabledSystemProxy {
            syncError = await syncRunningCoreIfNeeded(showErrorToast: showErrorToast)
        }

        if let syncError {
            var rollback = previousSynced
            rollback.general = settings.general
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
        coreOps.lastSyncedSettings = settings
        if autoDisabledSystemProxy {
            showToast(
                tr("已保存，无可用代理端口已自动关闭系统代理", "Saved. System proxy disabled (no proxy listener enabled)."),
                style: .info)
        } else if showSavedToast {
            showToast(t("state.saved", fallback: "Saved"))
        }
        return nil
    }

    // MARK: - Privileged Helper, System Proxy, PAC & TUN

    func refreshHelperStatus() {
        Task { @MainActor [weak self] in
            let snap = await SystemServices.helperStatusSnapshotAsync()
            guard let self, !self.isShuttingDown else { return }
            self.helperState.applySnapshot(snap)
        }
    }

    func authorizeHelperInteractive(anchorWindow: NSWindow? = nil) async {
        guard !helperState.isBusy else { return }
        let wasRunningCore = coreState.isRunning || coreOps.isLocked
        let wasTunPreferred = settings.tunEnabled
        let ready = await ensureHelperReady(
            featureZh: "特权助手",
            featureEn: "Privileged Helper",
            interactive: true,
            forceReauthorizeIfEnabled: true,
            anchorWindow: anchorWindow)
        guard ready, !isShuttingDown, !coreOps.stopRequested else { return }
        if wasRunningCore && wasTunPreferred {
            _ = await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: false)
        } else if let info = coreState.runningInfo {
            await syncNetworkBindings(for: info)
        }
    }

    @discardableResult
    func uninstallHelperInteractive() async -> String? {
        guard !helperState.isBusy else { return nil }
        helperState.isBusy = true
        defer { helperState.isBusy = false }

        await coreOps.waitUntilIdle()
        if coreState.runningInfo?.tunEnabled == true { await stopCore() }
        await networkManager.cleanupAll()
        try? await networkManager.restoreResidualOnLaunch(timeoutSeconds: 5)
        settings.systemProxy.enabled = false
        settings.tunEnabled = false
        coreOps.lastSyncedSettings = settings
        saveData()

        let result = await SystemServices.uninstallHelperInteractive(english: language == .english)
        helperState.applyUpdatedStatus(result.status)

        if result.cancelled { return nil }
        if let err = result.error {
            appendLog(.error, "Helper uninstall failed: \(err)", source: "helper")
            return reportError(AppError.helper(err), showToast: false)
        }
        appendLog(.info, "Privileged Helper uninstalled.", source: "helper")
        showToast(tr("特权助手已卸载", "Privileged Helper uninstalled."))
        return nil
    }

    @discardableResult
    func ensureHelperReady(
        featureZh: String,
        featureEn: String,
        interactive: Bool = true,
        forceReauthorizeIfEnabled: Bool = false,
        anchorWindow: NSWindow? = nil
    ) async -> Bool {
        if let override = helperState.testingReadyOverride { return override }
        helperState.applySnapshot(await SystemServices.helperStatusSnapshotAsync())
        let en = language == .english
        let featureName = en ? featureEn : featureZh

        var needsProtocolUpgradeReinstall = forceReauthorizeIfEnabled && helperState.status == .enabled
        if !needsProtocolUpgradeReinstall && helperState.status == .enabled && !helperState.hasLegacyLocal,
            await networkManager.probeHelperProtocolMismatch()
        {
            guard interactive else {
                appendLog(
                    .warning,
                    "Privileged Helper protocol mismatch detected during non-interactive check; re-authorization required.",
                    source: "helper")
                return false
            }
            needsProtocolUpgradeReinstall = true
        }

        if interactive,
            helperState.status == .notInstalled || helperState.hasLegacyLocal || needsProtocolUpgradeReinstall
        {
            guard !helperState.isBusy else { return false }
            helperState.isBusy = true
            defer { helperState.isBusy = false }
            let (updated, cancelled) = await SystemServices.authorizeHelperInteractive(
                english: en, forceReinstall: needsProtocolUpgradeReinstall)
            helperState.applyUpdatedStatus(updated)
            if cancelled {
                appendLog(.info, "Privileged Helper authorization cancelled by user.", source: "helper")
                return false
            }
            if updated == .enabled {
                lastError = nil
                helperState.lastPrompt = nil
                appendLog(.info, "Privileged Helper authorized.", source: "helper")
                showToast(tr("特权助手授权成功", "Privileged Helper authorized."))
                return true
            }
            if case .error(let detail) = updated {
                appendLog(.error, "Privileged Helper authorization failed: \(detail)", source: "helper")
            }
        }

        guard
            let failure = HelperPrompt.notReadyFailure(
                status: helperState.status, featureName: featureName, language: language)
        else {
            helperState.lastPrompt = nil
            return true
        }
        lastError = failure.errorMessage
        if interactive {
            presentHelperPrompt(failure.prompt, anchorWindow: anchorWindow)
        }
        return false
    }

    func presentHelperPrompt(_ prompt: HelperPrompt, anchorWindow: NSWindow? = nil) {
        helperState.lastPrompt = prompt
        if activeToast?.style == .error { dismissToast() }
        onHelperPrompt?(prompt, anchorWindow)
    }

    @discardableResult
    func restoreSystemNetwork(showErrorToast: Bool = true, showSuccessToast: Bool = true) async -> String? {
        guard !helperState.isRecoveryBusy else { return nil }
        guard !coreOps.isLocked else {
            return reportError(
                AppError.coreProcessFailed(
                    tr("内核正在切换状态，请稍后再试。", "Core is currently changing state. Please try again in a moment.")),
                showToast: showErrorToast)
        }
        helperState.isRecoveryBusy = true
        defer { helperState.isRecoveryBusy = false }

        if coreState.runningInfo?.tunEnabled == true { await stopCore() }
        lastError = nil
        do {
            try await networkManager.restoreAll()
            settings.systemProxy.enabled = false
            coreOps.lastSyncedSettings.systemProxy.enabled = false
            saveData()
            appendLog(.info, "System network settings restored.", source: "helper")
            if showSuccessToast { showToast(tr("系统网络已恢复", "System network restored.")) }
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    func syncNetworkBindings(for info: RunningCoreInfo) async {
        if settings.systemProxy.enabled {
            if !info.listeners.hasProxyListener {
                settings.systemProxy.enabled = false
                saveData()
                await networkManager.clearSystemProxy()
                appendLog(
                    .info, "System proxy disabled because no HTTP, SOCKS, or Mixed listener is enabled.")
            } else {
                do {
                    try await networkManager.applySystemProxy(
                        settings: settings.systemProxy, listeners: info.listeners)
                } catch {
                    settings.systemProxy.enabled = false
                    saveData()
                    await networkManager.clearSystemProxy()
                    appendLog(
                        .warning, "System proxy disabled after apply failure: \(error.localizedDescription)")
                    showToast(
                        tr(
                            "系统代理已自动关闭：\(error.localizedDescription)",
                            "System proxy disabled: \(error.localizedDescription)"),
                        style: .error)
                }
            }
        } else {
            await networkManager.clearSystemProxy()
        }
        await networkManager.applyAutoDNSIfNeeded(
            enabled: settings.tun.autoDNS,
            allowed: info.autoDNSAllowed,
            dnsServers: info.tunDNSServers)
    }

    func reapplyActiveNetworkBindings(for info: RunningCoreInfo) async {
        await networkManager.reapplyActiveBindings(for: info, settings: settings)
    }

    func setSystemProxyEnabled(_ enabled: Bool) async {
        guard !coreOps.isSystemProxyInFlight else { return }
        coreOps.isSystemProxyInFlight = true
        defer { coreOps.isSystemProxyInFlight = false }

        if enabled {
            let listeners = coreState.runningInfo?.listeners ?? settings.proxy.listeners
            guard listeners.hasProxyListener else {
                showToast(
                    tr(
                        "请先在通用设置中启用混合、HTTP 或 SOCKS 入站端口。",
                        "Enable at least one Mixed, HTTP, or SOCKS port in General Settings first."),
                    style: .warning)
                return
            }
            guard await ensureHelperReady(featureZh: "系统代理", featureEn: "System Proxy", interactive: true)
            else {
                return
            }
        }

        let previous = settings.systemProxy.enabled
        settings.systemProxy.enabled = enabled
        saveData()
        guard let info = coreState.runningInfo else {
            coreOps.lastSyncedSettings.systemProxy.enabled = enabled
            if enabled {
                showToast(
                    t("ui.savedPendingCore", fallback: "Saved. Will apply when core starts."), style: .info)
            } else {
                await networkManager.clearSystemProxy()
            }
            return
        }
        do {
            try await networkManager.applySystemProxy(
                settings: settings.systemProxy, listeners: info.listeners)
            coreOps.lastSyncedSettings.systemProxy.enabled = enabled
        } catch {
            settings.systemProxy.enabled = previous
            coreOps.lastSyncedSettings.systemProxy.enabled = previous
            saveData()
            reportError(error, showToast: false)
            let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            presentHelperPrompt(.error(title: tr("无法启用系统代理", "System Proxy Failed"), message: raw))
        }
    }

    func savePACScript(_ template: String) async throws {
        let listeners = coreState.runningInfo?.listeners ?? settings.proxy.listeners
        let applyLive =
            coreState.isRunning && settings.systemProxy.enabled && settings.systemProxy.mode == .pac
            && listeners.hasProxyListener
        try await networkManager.savePACScript(template, listeners: listeners, applyLive: applyLive)
        appendLog(.info, "PAC script validated and saved.")
    }

    func setTunEnabled(_ enabled: Bool) async {
        guard !coreOps.isTunToggleInFlight else { return }
        coreOps.isTunToggleInFlight = true
        defer { coreOps.isTunToggleInFlight = false }

        if enabled {
            guard await ensureHelperReady(featureZh: "TUN", featureEn: "TUN", interactive: true) else {
                return
            }
        }
        if coreOps.isLocked { await coreOps.waitUntilIdle(timeout: .seconds(6)) }
        guard !isShuttingDown, !coreOps.stopRequested else { return }

        let previous = settings.tunEnabled
        let willPresentTunAlertOnFailure = enabled && !previous
        settings.tunEnabled = enabled
        saveData()
        if coreState.isRunning || coreOps.isLocked {
            let syncErr = await syncRunningCoreIfNeeded(showErrorToast: !willPresentTunAlertOnFailure)
            if let info = coreState.runningInfo, info.tunEnabled != enabled {
                settings.tunEnabled = previous
                saveData()
                if willPresentTunAlertOnFailure,
                    let syncErr, !syncErr.isEmpty, syncErr != CoreOperationCoordinator.abortedSyncError
                {
                    presentHelperPrompt(
                        .tunEnableFailed(errText: syncErr, restoredNormalProxy: true, language: language))
                }
            } else if !isShuttingDown, !Task.isCancelled, case .failed(let failMsg) = coreState {
                let errText: String? = syncErr ?? (failMsg.isEmpty ? lastError : failMsg)
                if willPresentTunAlertOnFailure {
                    settings.tunEnabled = previous
                    saveData()
                    let restoreErr = await performCoreStartOrSync(
                        skipIfUnchanged: false, showErrorToast: false)
                    presentHelperPrompt(
                        .tunEnableFailed(
                            errText: errText,
                            restoredNormalProxy: restoreErr == nil && coreState.isRunning,
                            language: language))
                }
            }
        } else {
            coreOps.lastSyncedSettings.tunEnabled = settings.tunEnabled
            if enabled {
                showToast(
                    t("ui.savedPendingCore", fallback: "Saved. Will apply when core starts."), style: .info)
            }
        }
    }

    func installWakeObserver() {
        networkManager.reachability.startWakeMonitoring { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            self.rescheduleSubscriptionTimerIfActive()
            guard self.coreState.isRunning else { return }
            self.updateTelemetryStreams(forceRestart: true)
            if self.isPopoverVisible { await self.proxySession.refresh() }
            guard let latestInfo = self.coreState.runningInfo else { return }
            await self.reapplyActiveNetworkBindings(for: latestInfo)
        }
    }

    func startNetworkPathMonitorIfNeeded() {
        guard !isShuttingDown else { return }
        networkManager.reachability.startPathMonitoringIfNeeded(
            isCoreRunning: { [weak self] in
                guard let self, !self.isShuttingDown else { return false }
                return self.coreState.isRunning
            },
            onDebouncedChange: { [weak self] in
                guard let self, !self.isShuttingDown, let info = self.coreState.runningInfo else { return }
                if info.tunEnabled {
                    let ipv6Now = await Task.detached(priority: .utility) {
                        MihomoTunIPv6.available()
                    }.value
                    guard !Task.isCancelled, !self.isShuttingDown else { return }
                    let prev = self.networkManager.reachability.lastObservedTunIPv6Available
                    self.networkManager.reachability.lastObservedTunIPv6Available = ipv6Now
                    if let prev, prev != ipv6Now {
                        _ = await self.syncRunningCoreIfNeeded(showErrorToast: false)
                        return
                    }
                }
                await self.reapplyActiveNetworkBindings(for: info)
            })
    }

    // MARK: - Telemetry Stream Coordination & Shared Utilities

    func appendLog(_ level: LogLevel, _ message: String, source: String = "app") {
        telemetry.appendLog(level, message, source: source, storage: storage)
    }

    func updateTelemetryStreams(forceRestart: Bool = false) {
        let effectiveLevel = coreState.runningInfo?.observedConfig.logLevel ?? settings.proxy.logLevel
        telemetry.updateStreams(
            coreManager: coreManager, storage: storage, isRunning: coreState.isRunning,
            menuDisplay: settings.general.menuDisplay, configuredLogLevel: effectiveLevel,
            forceRestart: forceRestart)
    }

    func syncLogStream(forceRestart: Bool = false) {
        let effectiveLevel = coreState.runningInfo?.observedConfig.logLevel ?? settings.proxy.logLevel
        telemetry.syncLogStream(
            coreManager: coreManager, storage: storage, isRunning: coreState.isRunning,
            configuredLogLevel: effectiveLevel, forceRestart: forceRestart)
    }

    func copyTerminalProxyCommand(host: String = "127.0.0.1", shell: TerminalProxyShell = .bashZsh) {
        let listeners = coreState.runningInfo?.listeners ?? settings.proxy.listeners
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
        let toast = StatusToast(message: message, style: style)
        activeToast = toast
        let currentID = toast.id
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.activeToast?.id == currentID else { return }
            self.activeToast = nil
            self.toastTask = nil
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        activeToast = nil
    }

    @discardableResult
    func reportError(_ error: Error, showToast: Bool = true) -> String {
        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = msg
        appendLog(.error, msg)
        if showToast { self.showToast(msg, style: .error, duration: .seconds(4)) }
        return msg
    }
}
