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

    init(
        storage: AppStorage = AppStorage(), driver: MihomoDriver = MihomoDriver(),
        proxyPreferences: (any SystemProxyPreferences)? = nil, helper: HelperClient? = nil
    ) {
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
        let helperClient =
            helper
            ?? HelperClient(onSequencedInterrupted: { interruptedEpoch in
                Task { @MainActor in
                    guard let state = weakBox.value, !state.isShuttingDown else { return }
                    state.appendLog(
                        .warning,
                        "Privileged Helper XPC connection interrupted; re-syncing network bindings.",
                        source: "helper")
                    await state.coreOps.settingsGate.withLockUncancellable {
                        guard
                            await state.networkManager.handleHelperSessionInterrupted(
                                epoch: interruptedEpoch),
                            !state.isShuttingDown, !state.coreOps.stopRequested,
                            let info = state.coreState.runningInfo
                        else { return }
                        if info.tunEnabled {
                            _ = await state.restartCore(showErrorToast: false)
                        } else {
                            await state.networkManager.reapplyActiveBindings(
                                for: info, settings: state.settings)
                        }
                    }
                }
            })
        self.networkManager = SystemNetworkManager(
            helper: helperClient,
            proxyPreferences: proxyPreferences,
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
        return (coreManager, networkManager)
    }

    func persistFinalState() async {
        await coreOps.discardSettingsWindowSaveAndWait()
        await coreOps.settingsGate.withLockUncancellable {
            do { try await storage.saveStateConfirmed(persistableData) } catch {
                appendLog(.error, error.localizedDescription)
            }
        }
        storage.flushLogsSync()
    }

    func shutdown() async {
        let (core, net) = prepareShutdown()
        await persistFinalState()
        await core.markShuttingDown()
        await core.stop()
        await net.cleanupAll(finalShutdown: true)
    }

    var persistableData: PersistedData {
        var snapshot = data
        if let settings = coreOps.settingsForBackgroundSaves { snapshot.settings = settings }
        return snapshot
    }

    func saveData() {
        guard !isShuttingDown else { return }
        if coreOps.backgroundSaveState != .idle {
            coreOps.backgroundSaveState = .requested
            return
        }
        storage.saveStateAsync(persistableData) { [weak self] error in
            Task { @MainActor [weak self] in self?.reportError(error) }
        }
    }

    func confirmSettingsSave() async throws {
        // Any metadata writes queued after this confirmation must include the same settings.
        coreOps.settingsForBackgroundSaves = settings
        try await storage.saveStateConfirmed(data)
    }

    func applyAppearance() {
        if NSApplication.shared.appearance != nil {
            NSApplication.shared.appearance = nil
        }
        onAppearanceChanged?(resolvedAppearance)
    }

    @discardableResult
    func saveSettingsAndSyncCore(
        applying edit: (@MainActor (inout AppSettings) -> Void)? = nil,
        forceCoreSync: Bool = false, pacScript: String? = nil, showErrorToast: Bool = true,
        showSavedToast: Bool = true, fromSettingsWindow: Bool = false,
        rollbackStagedChanges: (@MainActor () async -> (overrides: String?, loginItem: String?))? = nil
    ) async -> String? {
        let stopGeneration = coreOps.stopGeneration
        return await coreOps.settingsGate.withLockUncancellable {
            let previous = coreOps.lastSyncedSettings
            edit?(&settings)
            let originalInfo = coreState.runningInfo
            let recovery = CoreRecoveryPoint(state: self)
            @MainActor func stillCurrent() -> Bool {
                !isShuttingDown && !Task.isCancelled && !coreOps.stopRequested
                    && stopGeneration == coreOps.stopGeneration
            }
            @MainActor func checkCommit() throws {
                guard stillCurrent(), !(fromSettingsWindow && coreOps.discardSettingsWindowSaveRequested)
                else { throw AppError.cancelled }
            }
            var previousPAC: String?
            var previousLiveLogLevel: (level: LogLevel, sequence: UInt64)?
            let proxyTransaction = SettingsProxyTransaction()
            coreOps.settingsProxyTransaction = proxyTransaction
            coreOps.settingsForBackgroundSaves = previous
            defer { coreOps.settingsForBackgroundSaves = nil }
            lastError = nil
            do {
                try checkCommit()
                try settings.validate()
                if let pacScript {
                    let original = try storage.readPACScript()
                    try await savePACScript(pacScript, applyLiveIfRunning: false)
                    previousPAC = original
                    try checkCommit()
                }
                var coreSettings = settings
                coreSettings.general = previous.general
                coreSettings.systemProxy = previous.systemProxy
                let coreChanges = coreSettings != previous || forceCoreSync
                if coreChanges {
                    let activeOverrides =
                        selectedSubscription.map {
                            !orderedEnabledOverrideIDs(for: $0).isEmpty
                                || !$0.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines)
                                    .isEmpty
                        } ?? false
                    let logLevel = coreSettings.proxy.logLevel
                    coreSettings.proxy.logLevel = previous.proxy.logLevel
                    let onlyLog =
                        !forceCoreSync && !activeOverrides && coreState.isRunning && coreSettings == previous
                    let error =
                        onlyLog
                        ? await updateLogLevel(logLevel, showErrorToast: false)
                        : await syncRunningCoreIfNeeded(showErrorToast: false)
                    if let error { throw AppError.coreProcessFailed(error) }
                    if onlyLog, let originalInfo {
                        previousLiveLogLevel = (
                            originalInfo.observedConfig.logLevel, coreOps.lastStateSequence
                        )
                    }
                }
                try checkCommit()
                let target = settings.systemProxy
                let refreshBinding =
                    target.enabled && (coreChanges || (pacScript != nil && target.mode == .pac))
                let autoDisable = try await proxyTransaction.commit(
                    in: self, forceBinding: target != previous.systemProxy || refreshBinding,
                    checkCommit: checkCommit)
                coreOps.lastSyncedSettings = settings
                applyAppearance()
                updateTelemetryStreams()
                if autoDisable {
                    showToast(
                        tr(
                            "已保存，无可用代理端口已自动关闭系统代理",
                            "Saved. System proxy disabled (no proxy listener enabled)."), style: .info)
                } else if showSavedToast {
                    showToast(t("state.saved", fallback: "Saved"))
                }
                return nil
            } catch {
                settings = previous
                coreOps.settingsForBackgroundSaves = previous
                coreOps.pendingValidatedCompile = nil
                let rollback = await rollbackStagedChanges?()
                var rollbackErrors = [rollback?.overrides, rollback?.loginItem].compactMap { $0 }
                if let previousPAC {
                    do { try await storage.writePACScriptAsync(previousPAC) } catch {
                        rollbackErrors.append(error.localizedDescription)
                    }
                }
                let primary = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                var message = ([primary] + rollbackErrors).joined(separator: "\n")
                // A rejected proxy cleanup leaves the candidate core running and still needing rollback.
                await coreOps.waitForStopCompletion()
                if rollback?.overrides == nil {
                    message = await recovery.recover(after: message, in: self, restoreChangedConfig: true)
                }
                if let previousLiveLogLevel, previousLiveLogLevel.sequence == coreOps.lastStateSequence,
                    recovery.canRestoreRunningService(in: self)
                {
                    do {
                        try await applyHotPatch(
                            .logLevel(previousLiveLogLevel.level),
                            expectedSequence: previousLiveLogLevel.sequence)
                    } catch { message += "\n" + error.localizedDescription }
                }
                do {
                    _ = try await proxyTransaction.commit(
                        in: self, forceBinding: proxyTransaction.attemptedWrite, restoring: true)
                } catch {
                    let detail = error.localizedDescription
                    if detail != primary { message += "\n" + detail }
                }
                coreOps.lastSyncedSettings = settings
                applyAppearance()
                updateTelemetryStreams()
                return reportError(AppError.coreProcessFailed(message), showToast: showErrorToast)
            }
        }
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
            do { try await syncNetworkBindings(for: info) } catch { reportError(error) }
        }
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
        helperState.isRecoveryBusy = true
        defer { helperState.isRecoveryBusy = false }
        return await coreOps.settingsGate.withLockUncancellable {
            guard !coreOps.isLocked, !isShuttingDown else {
                let busy = tr("内核正在切换状态，请稍后再试。", "Core is changing state. Please try again shortly.")
                return reportError(AppError.coreProcessFailed(busy), showToast: showErrorToast)
            }
            lastError = nil
            let retry = helperState.recoveryNeedsSave
            do {
                if coreState.runningInfo?.tunEnabled == true {
                    if let failure = await stopCore(forNetworkRecovery: !retry) { return failure }
                } else {
                    try await networkManager.restoreAll(retryingPreferenceSave: retry)
                }
            } catch { return reportError(error, showToast: showErrorToast) }
            helperState.recoveryNeedsSave = true
            settings.systemProxy.enabled = false
            coreOps.lastSyncedSettings.systemProxy.enabled = false
            do { try await storage.saveStateConfirmed(persistableData) } catch {
                let hint = tr("系统网络已恢复，保存偏好失败。请重试。", "System network restored. Retry saving preferences.")
                return reportError(
                    AppError.storage("\(hint) \(error.localizedDescription)"), showToast: showErrorToast)
            }
            helperState.recoveryNeedsSave = false
            appendLog(.info, "System network settings restored.", source: "helper")
            if showSuccessToast { showToast(tr("系统网络已恢复", "System network restored.")) }
            return nil
        }
    }

    func syncNetworkBindings(for info: RunningCoreInfo) async throws {
        if let transaction = coreOps.settingsProxyTransaction {
            transaction.needsSync = true
        } else {
            let requested = settings.systemProxy
            var target = requested
            if !info.listeners.hasProxyListener { target.enabled = false }
            try await networkManager.applySystemProxy(settings: target, listeners: info.listeners)
            if requested != target, settings.systemProxy == requested,
                coreState.runningInfo?.listeners.hasProxyListener == false
            {
                settings.systemProxy = target
                coreOps.lastSyncedSettings.systemProxy = target
                saveData()
            }
        }
        coreOps.settingsProxyTransaction?.attemptedDNSSync = true
        try await networkManager.applyAutoDNSIfNeeded(
            enabled: settings.tun.autoDNS, allowed: info.autoDNSAllowed, dnsServers: info.tunDNSServers)
    }

    func setSystemProxyEnabled(_ enabled: Bool) async {
        guard !coreOps.isSystemProxyInFlight else { return }
        let stopGeneration = coreOps.stopGeneration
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

        guard !isShuttingDown, !coreOps.stopRequested, stopGeneration == coreOps.stopGeneration else {
            return
        }
        if let error = await saveSettingsAndSyncCore(
            applying: { $0.systemProxy.enabled = enabled }, showErrorToast: false, showSavedToast: false)
        {
            if error != CoreOperationCoordinator.abortedSyncError {
                presentHelperPrompt(.error(title: tr("无法更改系统代理", "System Proxy Failed"), message: error))
            }
        } else if enabled && !coreState.isRunning {
            showToast(t("ui.savedPendingCore", fallback: "Saved. Will apply when core starts."), style: .info)
        }
    }

    func savePACScript(_ template: String, applyLiveIfRunning: Bool = true) async throws {
        let listeners = coreState.runningInfo?.listeners ?? settings.proxy.listeners
        let applyLive =
            applyLiveIfRunning && !isShuttingDown && !coreOps.stopRequested && coreState.isRunning
            && settings.systemProxy.enabled && settings.systemProxy.mode == .pac
            && listeners.hasProxyListener
        try await networkManager.savePACScript(template, listeners: listeners, applyLive: applyLive)
        appendLog(.info, "PAC script validated and saved.")
    }

    func setTunEnabled(_ enabled: Bool) async {
        guard !coreOps.isTunToggleInFlight else { return }
        coreOps.isTunToggleInFlight = true
        defer { coreOps.isTunToggleInFlight = false }

        let stopGeneration = coreOps.stopGeneration
        if enabled {
            guard await ensureHelperReady(featureZh: "TUN", featureEn: "TUN", interactive: true) else {
                return
            }
        }
        guard !isShuttingDown, !coreOps.stopRequested, stopGeneration == coreOps.stopGeneration else {
            return
        }
        let error = await saveSettingsAndSyncCore(
            applying: { $0.tunEnabled = enabled }, showErrorToast: !enabled, showSavedToast: false)
        if let error {
            if enabled, error != CoreOperationCoordinator.abortedSyncError {
                presentHelperPrompt(
                    .tunEnableFailed(
                        errText: error,
                        restoredNormalProxy: coreState.runningInfo?.tunEnabled == false, language: language))
            }
        } else if enabled && !coreState.isRunning {
            showToast(t("ui.savedPendingCore", fallback: "Saved. Will apply when core starts."), style: .info)
        }
    }

    func installWakeObserver() {
        networkManager.reachability.startWakeMonitoring { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            self.rescheduleSubscriptionTimerIfActive()
            guard self.coreState.isRunning else { return }
            self.updateTelemetryStreams(forceRestart: true)
            if self.isPopoverVisible {
                await self.proxySession.refresh()
            } else {
                await self.proxySession.retryPendingSelections()
            }
            await self.reapplyCurrentNetworkBindings()
        }
    }

    private func reapplyCurrentNetworkBindings() async {
        await coreOps.settingsGate.withLockUncancellable {
            guard !isShuttingDown, !coreOps.stopRequested, let info = coreState.runningInfo else { return }
            await networkManager.reapplyActiveBindings(for: info, settings: settings)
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
                await self.reapplyCurrentNetworkBindings()
                await self.proxySession.retryPendingSelections()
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
