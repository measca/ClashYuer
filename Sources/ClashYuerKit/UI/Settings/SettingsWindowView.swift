import AppKit
import Observation
import SwiftUI

extension SettingsTab {
    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .tun: "network"
        case .systemProxy: "arrow.left.arrow.right"
        case .overrides: "square.stack.3d.up"
        case .resources: "externaldrive"
        case .controller: "server.rack"
        }
    }

    @MainActor
    func title(state: AppState) -> String {
        let en = state.language == .english
        return switch self {
        case .general: state.t("settings.general", fallback: en ? "General" : "通用")
        case .tun: state.t("settings.tun", fallback: en ? "TUN" : "虚拟网卡")
        case .systemProxy: state.t("settings.systemProxy", fallback: en ? "System Proxy" : "系统代理")
        case .overrides: state.t("settings.overrides", fallback: en ? "Overrides" : "覆写")
        case .resources: state.t("settings.resources", fallback: en ? "External Resources" : "外部资源")
        case .controller: state.t("settings.controller", fallback: en ? "Controller" : "管理接口")
        }
    }

    var hasHeaderSaveButton: Bool { true }
}

/// Isolates Overrides tab draft mutations and lazy YAML loading from `SettingsWindowView` (`[4.8]`, `[5.3]`):
/// untouched override bodies on disk are never read into RAM until opened in `OverrideEditorSheet`.
@Observable
@MainActor
final class OverridesDraftModel {
    private(set) var isLoaded = false
    private(set) var isDirty = false
    private(set) var library: [OverrideDraftItem] = []
    private(set) var globalIDs: [UUID] = []

    @ObservationIgnored private var savedLibrary: [OverrideDraftItem] = []
    @ObservationIgnored private var savedGlobalIDs: [UUID] = []
    @ObservationIgnored private var initialSavedYAMLByID: [UUID: String] = [:]
    @ObservationIgnored private(set) var editedYAMLByID: [UUID: String] = [:]

    func loadIfNeeded(from state: AppState) {
        guard !isLoaded else { return }
        applySnapshot(from: state)
    }

    func syncIfClean(from state: AppState) {
        guard isLoaded, !isDirty else { return }
        applySnapshot(from: state)
    }

    func markSaved(from state: AppState) {
        applySnapshot(from: state)
    }

    private func applySnapshot(from state: AppState) {
        let items = state.overrides.map { OverrideDraftItem(id: $0.id, name: $0.name) }
        let globals = state.resolvedGlobalOverrideIDs
        savedLibrary = items
        savedGlobalIDs = globals
        initialSavedYAMLByID.removeAll()
        editedYAMLByID.removeAll()
        if library != items { library = items }
        if globalIDs != globals { globalIDs = globals }
        if !isLoaded { isLoaded = true }
        if isDirty { isDirty = false }
    }

    func yamlForEditing(id: UUID, storage: AppStorage) -> String {
        if let edited = editedYAMLByID[id] {
            return edited
        }
        if let cached = initialSavedYAMLByID[id] {
            return cached
        }
        let loaded = storage.readOverrideBody(id: id)
        initialSavedYAMLByID[id] = loaded
        return loaded
    }

    func setGlobalIDs(_ newIDs: [UUID]) {
        let validIDs = Set(library.map(\.id))
        var seen: Set<UUID> = []
        let cleaned = newIDs.filter { validIDs.contains($0) && seen.insert($0).inserted }
        if globalIDs != cleaned {
            globalIDs = cleaned
        }
        recomputeDirty()
    }

    func removeFromGlobal(_ id: UUID) {
        setGlobalIDs(globalIDs.filter { $0 != id })
    }

    func reorderLibrary(_ orderedIDs: [UUID]) {
        let byID = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        var reordered = orderedIDs.compactMap { byID[$0] }
        let included = Set(reordered.map(\.id))
        reordered.append(contentsOf: library.filter { !included.contains($0.id) })
        if library != reordered {
            library = reordered
        }
        recomputeDirty()
    }

    func upsertOverride(id: UUID?, name: String, yaml: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? "Override" : trimmedName
        if let existingID = id, let idx = library.firstIndex(where: { $0.id == existingID }) {
            if library[idx].name != resolvedName {
                library[idx].name = resolvedName
            }
            let wasOriginallySaved = savedLibrary.contains { $0.id == existingID }
            if wasOriginallySaved, let originalYAML = initialSavedYAMLByID[existingID], originalYAML == yaml {
                editedYAMLByID.removeValue(forKey: existingID)
            } else {
                editedYAMLByID[existingID] = yaml
            }
        } else {
            let newID = id ?? UUID()
            library.append(OverrideDraftItem(id: newID, name: resolvedName))
            editedYAMLByID[newID] = yaml
        }
        recomputeDirty()
    }

    func deleteFromLibrary(_ id: UUID) {
        library.removeAll { $0.id == id }
        globalIDs.removeAll { $0 == id }
        editedYAMLByID.removeValue(forKey: id)
        if !savedLibrary.contains(where: { $0.id == id }) {
            initialSavedYAMLByID.removeValue(forKey: id)
        }
        recomputeDirty()
    }

    private func recomputeDirty() {
        guard isLoaded else {
            if isDirty { isDirty = false }
            return
        }
        let nextDirty =
            library != savedLibrary
            || globalIDs != savedGlobalIDs
            || !editedYAMLByID.isEmpty
        if isDirty != nextDirty {
            isDirty = nextDirty
        }
    }
}

/// Isolates PAC script keystrokes from `SettingsWindowView` root state (`[4.8]`):
/// `SettingsWindowView` only observes `isDirty` (changing at most once when crossing clean <-> dirty),
/// never re-evaluating the entire window on every character typed in `NativeYAMLEditor`.
@Observable
@MainActor
final class PACScriptDraftModel {
    private(set) var isLoaded = false
    private(set) var isDirty = false
    private(set) var isDefault = true
    private(set) var externalRevision = 0

    @ObservationIgnored private(set) var currentScript: String = ""
    @ObservationIgnored private var savedSnapshot: String = ""
    @ObservationIgnored private let defaultScript: String = AppStorage.defaultPACScript()

    func loadIfNeeded(from storage: AppStorage) {
        guard !isLoaded else { return }
        let loaded = storage.readPACScript()
        savedSnapshot = loaded
        currentScript = loaded
        isLoaded = true
        isDirty = false
        isDefault = (loaded == defaultScript)
        externalRevision &+= 1
    }

    func updateFromEditor(_ newValue: String) {
        currentScript = newValue
        let nextDirty = isLoaded && (newValue != savedSnapshot)
        if isDirty != nextDirty { isDirty = nextDirty }
        let nextDefault = (newValue == defaultScript)
        if isDefault != nextDefault { isDefault = nextDefault }
    }

    func resetToDefault() {
        currentScript = defaultScript
        let nextDirty = isLoaded && (defaultScript != savedSnapshot)
        if isDirty != nextDirty { isDirty = nextDirty }
        if !isDefault { isDefault = true }
        externalRevision &+= 1
    }

    var previousSavedScript: String { savedSnapshot }

    func markSaved() {
        savedSnapshot = currentScript
        if isDirty { isDirty = false }
    }

    func restoreSavedSnapshot(_ previous: String) {
        savedSnapshot = previous
        let nextDirty = isLoaded && (currentScript != previous)
        if isDirty != nextDirty { isDirty = nextDirty }
    }
}

enum SettingsValidationField: String, Hashable {
    case mixedPort
    case httpPort
    case socksPort
    case latencyTestURL
    case latencyConcurrency
    case latencyTimeout
    case tunDevice
    case tunMTU
    case geoIPURL
    case geoSiteURL
    case mmdbURL
    case asnURL
    case geoInterval
    case controllerPort

    var tab: SettingsTab {
        switch self {
        case .mixedPort, .httpPort, .socksPort, .latencyTestURL, .latencyConcurrency, .latencyTimeout:
            .general
        case .tunDevice, .tunMTU: .tun
        case .geoIPURL, .geoSiteURL, .mmdbURL, .asnURL, .geoInterval: .resources
        case .controllerPort: .controller
        }
    }

    var sortOrder: Int {
        switch self {
        case .mixedPort: 0
        case .httpPort: 1
        case .socksPort: 2
        case .latencyTestURL: 3
        case .latencyConcurrency: 4
        case .latencyTimeout: 5
        case .tunDevice: 6
        case .tunMTU: 7
        case .geoIPURL: 8
        case .geoSiteURL: 9
        case .mmdbURL: 10
        case .asnURL: 11
        case .geoInterval: 12
        case .controllerPort: 13
        }
    }

    func label(en: Bool) -> String {
        switch self {
        case .mixedPort: en ? "Mixed Port" : "混合端口"
        case .httpPort: "HTTP"
        case .socksPort: "SOCKS"
        case .latencyTestURL: en ? "Latency Test URL" : "测速地址"
        case .latencyConcurrency: en ? "Latency Concurrency" : "延迟测试并发数"
        case .latencyTimeout: en ? "Latency Timeout" : "测速超时"
        case .tunDevice: en ? "Device Name" : "网卡设备名"
        case .tunMTU: "MTU"
        case .geoIPURL: "GeoIP"
        case .geoSiteURL: "GeoSite"
        case .mmdbURL: "MMDB"
        case .asnURL: "ASN"
        case .geoInterval: en ? "Update Interval" : "更新间隔"
        case .controllerPort: en ? "Controller Port" : "管理接口端口"
        }
    }
}

struct SettingsValidationIssue: Identifiable, Equatable {
    let id: String
    let tab: SettingsTab
    let field: String
    let message: String
}

@MainActor
private final class SettingsCloseGuardState {
    var hasUnsavedState = false
    var en = false
    var allowCloseWithoutPrompt = false
    var isConfirmingUnsavedClose = false
}

public struct SettingsWindowView: View {
    public let state: AppState
    @Bindable public var selection: SettingsTabBox
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.featureWindowActions) private var windowActions

    @State private var draft: AppSettings = .init()
    @State private var pacDraft = PACScriptDraftModel()
    @State private var overridesDraft = OverridesDraftModel()
    @State private var didLoadDraft = false
    @State private var closeGuard = SettingsCloseGuardState()
    @State private var addressCommitCoordinator = AddressInputCommitCoordinator()
    @State private var isSaving = false
    @State private var isCommittingSettings = false
    @State private var savedFeedback = TransientFeedback()
    @State private var presentedError: String?
    @State private var rawFieldTexts: [SettingsValidationField: String] = [:]
    @State private var rawFieldErrors: [SettingsValidationField: String] = [:]
    @State private var pendingAddressEditors: [String: SettingsTab] = [:]
    @State private var showingValidationPopover = false

    public init(state: AppState, selection: SettingsTabBox) {
        self.state = state
        self.selection = selection
    }

    private struct SavedFormSettingsSnapshot: Equatable {
        var general: GeneralSettings
        var proxy: ProxySettings
        var tun: TunSettings
        var systemProxy: SystemProxySettings
        var geo: GeoSettings
        var controller: ControllerSettings
    }

    private var savedFormSnapshot: SavedFormSettingsSnapshot {
        SavedFormSettingsSnapshot(
            general: state.generalSettings,
            proxy: state.proxySettings,
            tun: state.tunSettings,
            systemProxy: state.systemProxySettings,
            geo: state.geoSettings,
            controller: state.controllerSettings)
    }

    private var en: Bool { state.language == .english }

    private var tabsWithPendingInput: Set<SettingsTab> {
        Set(pendingAddressEditors.values)
    }

    private var dirtyTabs: Set<SettingsTab> {
        guard didLoadDraft else { return [] }
        let saved = savedFormSnapshot
        var result: Set<SettingsTab> = []
        if draft.general != saved.general || draft.proxy != saved.proxy {
            result.insert(.general)
        }
        if draft.tun != saved.tun {
            result.insert(.tun)
        }
        if draft.systemProxy.mode != saved.systemProxy.mode
            || draft.systemProxy.bypass != saved.systemProxy.bypass
            || pacDraft.isDirty
        {
            result.insert(.systemProxy)
        }
        if overridesDraft.isDirty {
            result.insert(.overrides)
        }
        if draft.geo != saved.geo {
            result.insert(.resources)
        }
        if draft.controller != saved.controller {
            result.insert(.controller)
        }
        return result
    }

    private var modifiedOrPendingTabs: Set<SettingsTab> {
        dirtyTabs.union(tabsWithPendingInput)
    }

    private var hasUnsavedWindowState: Bool {
        !modifiedOrPendingTabs.isEmpty || !rawFieldErrors.isEmpty
    }

    private var effectivePreviewSettings: AppSettings {
        guard didLoadDraft else { return state.settings }
        var syncedSysProxy = draft.systemProxy
        syncedSysProxy.enabled = state.systemProxySettings.enabled
        return AppSettings(
            general: draft.general,
            proxy: draft.proxy,
            controller: draft.controller,
            tun: draft.tun,
            systemProxy: syncedSysProxy,
            geo: draft.geo,
            mode: draft.mode,
            tunEnabled: draft.tunEnabled)
    }

    private var listenerEntries: [(SettingsValidationField, ListenerPort)] {
        [
            (.mixedPort, draft.proxy.listeners.mixed),
            (.httpPort, draft.proxy.listeners.http),
            (.socksPort, draft.proxy.listeners.socks),
        ]
    }

    private var conflictingGeneralFields: Set<SettingsValidationField> {
        guard didLoadDraft else { return [] }
        var used: [Int: SettingsValidationField] = [:]
        var conflicts: Set<SettingsValidationField> = []
        let controllerPortValid = rawFieldErrors[.controllerPort] == nil
        let controllerPort = draft.controller.port
        for (field, port) in listenerEntries where port.enabled && rawFieldErrors[field] == nil {
            if controllerPortValid && port.number == controllerPort {
                conflicts.insert(field)
            }
            if let existing = used[port.number] {
                conflicts.insert(existing)
                conflicts.insert(field)
            } else {
                used[port.number] = field
            }
        }
        return conflicts
    }

    private var controllerPortConflict: Bool {
        guard didLoadDraft, rawFieldErrors[.controllerPort] == nil else { return false }
        return listenerEntries.contains {
            rawFieldErrors[$0.0] == nil && $0.1.enabled && $0.1.number == draft.controller.port
        }
    }

    private var allValidationIssues: [SettingsValidationIssue] {
        guard didLoadDraft else { return [] }
        var issues: [SettingsValidationIssue] =
            rawFieldErrors
            .sorted { $0.key.sortOrder < $1.key.sortOrder }
            .map { field, message in
                SettingsValidationIssue(
                    id: "raw-\(field.rawValue)",
                    tab: field.tab,
                    field: "\(field.tab.title(state: state)) · \(field.label(en: en))",
                    message: message)
            }

        // Reuse `AppSettings.collectValidationEntries` as the single source of truth (`[1.9]`).
        let rawErrorKeys = Set(rawFieldErrors.keys.map(\.rawValue))
        for entry in effectivePreviewSettings.collectValidationEntries(ignoringKeys: rawErrorKeys) {
            let (tab, fieldLabel): (SettingsTab, String) =
                if let field = SettingsValidationField(rawValue: entry.fieldKey) {
                    (field.tab, field.label(en: en))
                } else {
                    (.controller, en ? "Secret" : "访问密钥")
                }
            issues.append(
                SettingsValidationIssue(
                    id: entry.id,
                    tab: tab,
                    field: "\(tab.title(state: state)) · \(fieldLabel)",
                    message: entry.message))
        }

        return issues
    }

    public var body: some View {
        let issues = allValidationIssues
        let issueTabs = Set(issues.map(\.tab))
        let currentDirtyTabs = dirtyTabs
        let modifiedTabs = currentDirtyTabs.union(tabsWithPendingInput)

        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                pageContent()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: WindowTitleMetrics.height)
            }
            .padding(.leading, SettingsFormMetrics.sidebarWidth)

            headerOverlay(issues: issues, modifiedTabs: modifiedTabs)
            floatingSidebar(issueTabs: issueTabs, modifiedTabs: modifiedTabs)
        }
        .environment(\.addressInputCommitCoordinator, addressCommitCoordinator)
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            if !didLoadDraft {
                draft = state.settings
                didLoadDraft = true
            }
            loadLazyTabStateIfNeeded(for: selection.tab)
            syncCloseGuardState()
            installCloseGuard()
        }
        .onDisappear {
            savedFeedback.cancel()
            windowActions?.shouldClose = nil
        }
        .onChange(of: selection.tab) { _, newTab in
            loadLazyTabStateIfNeeded(for: newTab)
            showingValidationPopover = false
        }
        .onChange(of: draft.proxy.ipv6) { _, ipv6On in
            let minMTU = ipv6On ? 1280 : 576
            let candidateText = rawFieldTexts[.tunMTU] ?? String(draft.tun.mtu)
            if let parsed = Int(candidateText.trimmingCharacters(in: .whitespaces)),
                (minMTU...65535).contains(parsed)
            {
                draft.tun.mtu = parsed
                rawFieldTexts.removeValue(forKey: .tunMTU)
                rawFieldErrors.removeValue(forKey: .tunMTU)
            } else {
                rawFieldTexts[.tunMTU] = candidateText
                rawFieldErrors[.tunMTU] =
                    en
                    ? "MTU must be \(minMTU)–65535"
                    : "MTU 范围需为 \(minMTU)–65535"
            }
        }
        .onChange(of: issues.isEmpty) { _, isEmpty in
            if isEmpty {
                showingValidationPopover = false
            }
            syncCloseGuardState()
        }
        .onChange(of: hasUnsavedWindowState) { _, hasUnsaved in
            if hasUnsaved && savedFeedback.isActive {
                savedFeedback.cancel()
            }
            syncCloseGuardState()
        }
        .onChange(of: state.language) { _, _ in
            syncCloseGuardState()
        }
        .onChange(of: state.overrides) { _, _ in
            guard !isCommittingSettings else { return }
            overridesDraft.syncIfClean(from: state)
        }
        .onChange(of: state.globalOverrideIDs) { _, _ in
            guard !isCommittingSettings else { return }
            overridesDraft.syncIfClean(from: state)
        }
        .onChange(of: savedFormSnapshot) { oldValue, newValue in
            // Never clobber user draft edits when `commitAllDirtyTabs()` rolls `state.settings` back on error (`[2.11]`).
            guard !isCommittingSettings else { return }

            if draft.general == oldValue.general {
                draft.general = newValue.general
            }
            if draft.proxy == oldValue.proxy {
                draft.proxy = newValue.proxy
            }
            if draft.tun == oldValue.tun { draft.tun = newValue.tun }
            draft.systemProxy.enabled = newValue.systemProxy.enabled
            if draft.systemProxy.mode == oldValue.systemProxy.mode {
                draft.systemProxy.mode = newValue.systemProxy.mode
            }
            if draft.systemProxy.bypass == oldValue.systemProxy.bypass {
                draft.systemProxy.bypass = newValue.systemProxy.bypass
            }
            if draft.geo == oldValue.geo { draft.geo = newValue.geo }
            if draft.controller == oldValue.controller { draft.controller = newValue.controller }
        }
        .alert(
            en ? "Error" : "操作失败",
            isPresented: Binding(
                get: { presentedError != nil },
                set: { if !$0 { dismissPresentedError() } })
        ) {
            Button(en ? "Copy Error" : "复制错误") {
                if let msg = presentedError {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(msg, forType: .string)
                }
                dismissPresentedError()
            }
            Button(en ? "OK" : "确认", role: .cancel) {
                dismissPresentedError()
            }
        } message: {
            Text(presentedError ?? "")
        }
    }

    private func loadLazyTabStateIfNeeded(for tab: SettingsTab) {
        switch tab {
        case .systemProxy:
            pacDraft.loadIfNeeded(from: state.storage)
        case .overrides:
            overridesDraft.loadIfNeeded(from: state)
        default:
            break
        }
    }

    private func syncCloseGuardState() {
        closeGuard.hasUnsavedState = hasUnsavedWindowState
        closeGuard.en = en
    }

    private func installCloseGuard() {
        let guardBox = closeGuard
        windowActions?.shouldClose = { [weak guardBox] window in
            guard let guardBox else { return true }
            guard !guardBox.allowCloseWithoutPrompt, guardBox.hasUnsavedState else { return true }
            guard !guardBox.isConfirmingUnsavedClose else { return false }
            guardBox.isConfirmingUnsavedClose = true
            let en = guardBox.en
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = en ? "Unsaved Settings Changes" : "有未保存的设置修改"
            alert.informativeText =
                en
                ? "You have unsaved changes in Settings. Closing this window will discard them."
                : "当前设置窗口包含尚未保存的修改，关闭窗口将丢弃这些改动。"
            alert.addButton(withTitle: en ? "Keep Editing" : "继续编辑")
            alert.addButton(withTitle: en ? "Discard & Close" : "放弃并关闭")
            alert.beginSheetModal(for: window) { [weak guardBox] response in
                Task { @MainActor in
                    guard let guardBox else { return }
                    guardBox.isConfirmingUnsavedClose = false
                    if response == .alertSecondButtonReturn {
                        guardBox.allowCloseWithoutPrompt = true
                        window.close()
                    } else {
                        windowActions?.onClosePromptCancelled?()
                    }
                }
            }
            return false
        }
    }

    private func setPendingAddressInput(id: String, tab: SettingsTab, pending: Bool) {
        if pending {
            pendingAddressEditors[id] = tab
        } else {
            pendingAddressEditors.removeValue(forKey: id)
        }
    }

    private func presentLocalError(_ message: String) {
        guard !message.isEmpty else { return }
        presentedError = message
    }

    private func presentLocalError(_ error: Error) {
        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        presentLocalError(msg)
    }

    private func dismissPresentedError() {
        let dismissed = presentedError
        presentedError = nil
        if state.lastError == dismissed {
            state.lastError = nil
        }
    }

    // MARK: - Page Router

    @ViewBuilder
    private func pageContent() -> some View {
        switch selection.tab {
        case .general:
            GeneralSettingsPage(
                state: state,
                draft: $draft,
                rawFieldTexts: $rawFieldTexts,
                rawFieldErrors: $rawFieldErrors,
                conflictingFields: conflictingGeneralFields)
        case .tun:
            TunSettingsPage(
                state: state,
                draft: $draft.tun,
                ipv6Enabled: draft.proxy.ipv6,
                rawFieldTexts: $rawFieldTexts,
                rawFieldErrors: $rawFieldErrors,
                onPendingInputChange: { key, pending in
                    setPendingAddressInput(id: key, tab: .tun, pending: pending)
                })
        case .systemProxy:
            SystemProxySettingsPage(
                state: state,
                draft: $draft.systemProxy,
                pacDraft: pacDraft,
                onPendingInputChange: { key, pending in
                    setPendingAddressInput(id: key, tab: .systemProxy, pending: pending)
                })
        case .overrides:
            OverridesSettingsPage(state: state, draft: overridesDraft)
        case .resources:
            ResourcesSettingsPage(
                state: state,
                draft: $draft.geo,
                rawFieldTexts: $rawFieldTexts,
                rawFieldErrors: $rawFieldErrors)
        case .controller:
            ControllerSettingsPage(
                state: state,
                draft: $draft.controller,
                rawFieldTexts: $rawFieldTexts,
                rawFieldErrors: $rawFieldErrors,
                hasConflict: controllerPortConflict,
                onPendingInputChange: { key, pending in
                    setPendingAddressInput(id: key, tab: .controller, pending: pending)
                })
        }
    }

    // MARK: - Floating Rounded Sidebar Card

    private func floatingSidebar(issueTabs: Set<SettingsTab>, modifiedTabs: Set<SettingsTab>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())

            List(selection: $selection.tab) {
                Section {
                    sidebarRow(.general, issueTabs: issueTabs, modifiedTabs: modifiedTabs)
                    sidebarRow(.tun, issueTabs: issueTabs, modifiedTabs: modifiedTabs)
                    sidebarRow(.systemProxy, issueTabs: issueTabs, modifiedTabs: modifiedTabs)
                }
                Section {
                    sidebarRow(.overrides, issueTabs: issueTabs, modifiedTabs: modifiedTabs)
                    sidebarRow(.resources, issueTabs: issueTabs, modifiedTabs: modifiedTabs)
                }
                Section {
                    sidebarRow(.controller, issueTabs: issueTabs, modifiedTabs: modifiedTabs)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .padding(.bottom, 8)
        }
        .frame(maxHeight: .infinity)
        .background {
            if #available(macOS 26.0, *) {
                let shape = ConcentricRectangle(corners: .concentric(minimum: 8), isUniform: true)
                shape.fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.075), radius: 12, x: 3)
                    .overlay {
                        shape.stroke(
                            Color.white.opacity(colorScheme == .dark ? 0.10 : 0.9),
                            lineWidth: 1)
                    }
            } else {
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                shape.fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.075), radius: 12, x: 3)
                    .overlay {
                        shape.stroke(
                            Color.white.opacity(colorScheme == .dark ? 0.10 : 0.9),
                            lineWidth: 1)
                    }
            }
        }
        .padding(.leading, 8)
        .padding(.vertical, 8)
        .frame(width: SettingsFormMetrics.sidebarWidth)
    }

    private func sidebarRow(
        _ tab: SettingsTab,
        issueTabs: Set<SettingsTab>,
        modifiedTabs: Set<SettingsTab>
    ) -> some View {
        let hasIssue = issueTabs.contains(tab)
        let changed = modifiedTabs.contains(tab)
        let title = tab.title(state: state)
        return HStack(spacing: 8) {
            Label {
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
            } icon: {
                Image(systemName: tab.symbol)
            }
            Spacer(minLength: 0)
            if hasIssue || changed {
                Circle()
                    .fill(hasIssue ? Color.red : Color.orange)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .tag(tab)
        .help(title)
    }

    // MARK: - NativeHeaderMaterial Top Bar + Window-Wide Save Control

    private var saveButtonTitle: String {
        if isSaving {
            return en ? "Saving…" : "保存中…"
        }
        if savedFeedback.isActive {
            return en ? "Saved" : "已保存"
        }
        return state.t("action.save", fallback: en ? "Save" : "保存")
    }

    private func headerOverlay(
        issues: [SettingsValidationIssue],
        modifiedTabs: Set<SettingsTab>
    ) -> some View {
        let showSaveChrome =
            selection.tab.hasHeaderSaveButton || !modifiedTabs.isEmpty || !issues.isEmpty
        return HStack(spacing: 8) {
            HStack(spacing: 0) {
                Text(selection.tab.title(state: state))
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())

            if showSaveChrome {
                if !issues.isEmpty {
                    SettingsValidationErrorButton(
                        issues: issues,
                        en: en,
                        isPresented: $showingValidationPopover)
                }
                Button {
                    Task { await commitAllDirtyTabs() }
                } label: {
                    Text(saveButtonTitle)
                        .contentTransition(.opacity)
                }
                .buttonStyle(SettingsHeaderSaveStyle(isSavedFeedback: savedFeedback.isActive && !isSaving))
                .disabled(
                    isSaving || modifiedTabs.isEmpty || !issues.isEmpty || state.isCoreLifecycleBusy
                )
                .keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(.leading, SettingsFormMetrics.sidebarWidth + SettingsFormMetrics.titleInset)
        .padding(.trailing, WindowListLayout.tableInset)
        .frame(height: WindowTitleMetrics.height)
        .background(alignment: .top) {
            NativeHeaderMaterial()
                .frame(height: WindowTitleMetrics.height + 16)
                .allowsHitTesting(false)
        }
    }

    private func commitAllDirtyTabs() async {
        savedFeedback.cancel()
        // Synchronously flush uncommitted address inputs before inspecting dirtyTabs (`[2.11]`).
        addressCommitCoordinator.commitAll()
        NSApp.keyWindow?.makeFirstResponder(nil)

        guard allValidationIssues.isEmpty else { return }
        let tabsToSave = dirtyTabs
        guard !tabsToSave.isEmpty else { return }

        withAnimation(.easeInOut(duration: 0.15)) {
            isSaving = true
        }
        defer {
            withAnimation(.easeInOut(duration: 0.15)) {
                isSaving = false
            }
        }

        let previous = state.settings
        var candidate = previous
        candidate.general = draft.general
        candidate.proxy = draft.proxy
        candidate.tun = draft.tun
        candidate.systemProxy.mode = draft.systemProxy.mode
        candidate.systemProxy.bypass = draft.systemProxy.bypass
        candidate.geo = draft.geo
        candidate.controller = draft.controller

        let settingsChanged = candidate != previous
        let pacChanged = pacDraft.isDirty
        let overridesChanged = overridesDraft.isDirty

        if settingsChanged {
            do {
                try candidate.validate()
            } catch {
                state.reportError(error, showToast: false)
                presentLocalError(error)
                return
            }
        }

        let previousPAC = pacDraft.previousSavedScript
        if pacChanged {
            do {
                try await state.savePACScript(pacDraft.currentScript)
                pacDraft.markSaved()
            } catch {
                state.reportError(error, showToast: false)
                presentLocalError(error)
                return
            }
        }

        let loginItemChanged =
            settingsChanged && candidate.general.launchAtLogin != previous.general.launchAtLogin
        if loginItemChanged {
            do {
                try SystemServices.setLoginItemEnabled(candidate.general.launchAtLogin)
            } catch {
                if pacChanged {
                    try? await state.savePACScript(previousPAC)
                    pacDraft.restoreSavedSnapshot(previousPAC)
                }
                candidate.general.launchAtLogin = previous.general.launchAtLogin
                draft.general.launchAtLogin = previous.general.launchAtLogin
                state.reportError(error, showToast: false)
                presentLocalError(error)
                return
            }
        }

        isCommittingSettings = true
        defer { isCommittingSettings = false }

        func rollbackSideEffects() async {
            if loginItemChanged {
                do {
                    try SystemServices.setLoginItemEnabled(previous.general.launchAtLogin)
                } catch {
                    let actualEnabled = SystemServices.isLoginItemEnabled()
                    state.generalSettings.launchAtLogin = actualEnabled
                    draft.general.launchAtLogin = actualEnabled
                    state.saveData()
                }
            }
            if pacChanged {
                try? await state.savePACScript(previousPAC)
                pacDraft.restoreSavedSnapshot(previousPAC)
            }
        }

        var stagedOverrides: AppState.StagedOverridesCommit?
        if overridesChanged {
            do {
                stagedOverrides = try await state.stageOverridesDraft(
                    library: overridesDraft.library,
                    editedYAMLByID: overridesDraft.editedYAMLByID,
                    globalIDs: overridesDraft.globalIDs,
                    candidateSettings: settingsChanged ? candidate : nil)
            } catch {
                await rollbackSideEffects()
                state.reportError(error, showToast: false)
                presentLocalError(error)
                return
            }
        }

        if !settingsChanged {
            if let stagedOverrides, stagedOverrides.activeOverridesChanged {
                let syncErr = await state.syncRunningCoreIfNeeded(showErrorToast: false)
                state.pendingValidatedCompile = nil
                if let syncErr, !syncErr.isEmpty {
                    await stagedOverrides.rollback()
                    await rollbackSideEffects()
                    presentLocalError(syncErr)
                    return
                }
            } else {
                state.pendingValidatedCompile = nil
            }
            if overridesChanged {
                overridesDraft.markSaved(from: state)
            }
            savedFeedback.trigger()
            return
        }

        state.settings = candidate
        let forceCoreSync = stagedOverrides?.activeOverridesChanged ?? false
        let syncErr = await state.saveSettingsAndSyncCore(
            forceCoreSync: forceCoreSync,
            showErrorToast: false,
            showSavedToast: false)
        state.pendingValidatedCompile = nil
        if let err = syncErr, !err.isEmpty {
            if let stagedOverrides {
                await stagedOverrides.rollback()
            }
            await rollbackSideEffects()
            presentLocalError(err)
        } else {
            if overridesChanged {
                overridesDraft.markSaved(from: state)
            }
            rawFieldTexts.removeAll()
            savedFeedback.trigger()
        }
    }
}

@MainActor
private struct SettingsValidationErrorButton: View {
    let issues: [SettingsValidationIssue]
    let en: Bool
    @Binding var isPresented: Bool
    @State private var hovered = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.red.opacity(hovered || isPresented ? 1.0 : 0.88))
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .help(en ? "View form validation errors" : "查看表单配置错误")
        .accessibilityLabel(en ? "Form validation errors" : "表单配置错误")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(en ? "Invalid Settings" : "配置项有误")
                        .font(.system(size: 12.5, weight: .semibold))
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(issues) { issue in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(issue.field)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                            Text(issue.message)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(14)
            .frame(minWidth: 220, maxWidth: 290, alignment: .leading)
        }
    }
}

@MainActor
struct SettingsHeaderSaveStyle: ButtonStyle {
    var isSavedFeedback = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(
                enabled
                    ? Color.white
                    : isSavedFeedback
                        ? Color.green
                        : Color.secondary.opacity(0.65)
            )
            .padding(.horizontal, 10)
            .frame(minWidth: 64, minHeight: 28)
            .background(
                enabled
                    ? AppTheme.accentFill(for: colorScheme)
                    : isSavedFeedback
                        ? Color.green.opacity(0.12)
                        : Color.primary.opacity(0.055),
                in: shape
            )
            .overlay {
                if enabled {
                    shape.fill(Color.black.opacity(configuration.isPressed ? 0.16 : hovered ? 0.07 : 0))
                }
            }
            .contentShape(shape)
            .focusEffectDisabled()
            .onHover { hovered = $0 }
    }
}
