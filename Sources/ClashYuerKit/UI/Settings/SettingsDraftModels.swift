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
        switch self {
        case .general: state.t("settings.general", fallback: state.tr("通用", "General"))
        case .tun: state.t("settings.tun", fallback: state.tr("虚拟网卡", "TUN"))
        case .systemProxy: state.t("settings.systemProxy", fallback: state.tr("系统代理", "System Proxy"))
        case .overrides: state.t("settings.overrides", fallback: state.tr("覆写", "Overrides"))
        case .resources:
            state.t("settings.resources", fallback: state.tr("外部资源", "External Resources"))
        case .controller: state.t("settings.controller", fallback: state.tr("管理接口", "Controller"))
        }
    }

    var hasHeaderSaveButton: Bool { true }
}

/// Isolates Overrides tab draft mutations and lazy YAML loading from `SettingsWindowView`.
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
    @ObservationIgnored private var editedYAMLByID: [UUID: String] = [:]

    func loadIfNeeded(from state: AppState) {
        if !isLoaded { reset(from: state) }
    }

    func syncIfClean(from state: AppState) {
        if isLoaded && !isDirty { reset(from: state) }
    }

    func markSaved(_ submittedEdits: [UUID: String], from state: AppState) {
        savedLibrary = state.overrides.map { OverrideDraftItem(id: $0.id, name: $0.name) }
        savedGlobalIDs = state.resolvedGlobalOverrideIDs
        let currentIDs = Set(library.map(\.id))
        for (id, saved) in submittedEdits {
            // Reverting to the old baseline during the save removes that entry from editedYAMLByID.
            let current = editedYAMLByID[id] ?? initialSavedYAMLByID[id]
            editedYAMLByID[id] = currentIDs.contains(id) && current != saved ? current : nil
            initialSavedYAMLByID[id] = saved
        }
        let savedIDs = Set(savedLibrary.map(\.id))
        initialSavedYAMLByID = initialSavedYAMLByID.filter { savedIDs.contains($0.key) }
        recomputeDirty()
    }

    func reset(from state: AppState) {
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
        if let edited = editedYAMLByID[id] { return edited }
        if let cached = initialSavedYAMLByID[id] { return cached }
        let loaded = storage.readOverrideBody(id: id)
        initialSavedYAMLByID[id] = loaded
        return loaded
    }

    func setGlobalIDs(_ newIDs: [UUID]) {
        let validIDs = Set(library.map(\.id))
        var seen: Set<UUID> = []
        let cleaned = newIDs.filter { validIDs.contains($0) && seen.insert($0).inserted }
        if globalIDs != cleaned { globalIDs = cleaned }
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
        if library != reordered { library = reordered }
        recomputeDirty()
    }

    func upsertOverride(id: UUID?, name: String, yaml: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "Override" : trimmed
        if let existingID = id, let idx = library.firstIndex(where: { $0.id == existingID }) {
            if library[idx].name != resolvedName { library[idx].name = resolvedName }
            if savedLibrary.contains(where: { $0.id == existingID }),
                initialSavedYAMLByID[existingID] == yaml
            {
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
        let nextDirty =
            isLoaded
            && (library != savedLibrary || globalIDs != savedGlobalIDs || !editedYAMLByID.isEmpty)
        if isDirty != nextDirty { isDirty = nextDirty }
    }

    struct StagedCommit {
        let activeOverridesChanged: Bool
        let editedYAML: [UUID: String]
        let rollback: @MainActor () async throws -> Void
    }

    func stage(into state: AppState, candidateSettings: AppSettings? = nil) async throws -> StagedCommit {
        try await Self.stageCommit(
            into: state,
            library: library,
            editedYAMLByID: editedYAMLByID,
            globalIDs: globalIDs,
            candidateSettings: candidateSettings)
    }

    static func stageCommit(
        into state: AppState,
        library: [OverrideDraftItem],
        editedYAMLByID: [UUID: String],
        globalIDs: [UUID],
        candidateSettings: AppSettings? = nil
    ) async throws -> StagedCommit {
        var seenLib: Set<UUID> = []
        let cleanLibrary: [OverrideDraftItem] = library.compactMap { entry in
            guard seenLib.insert(entry.id).inserted else { return nil }
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return OverrideDraftItem(id: entry.id, name: trimmed.isEmpty ? "Override" : trimmed)
        }
        let validIDs = Set(cleanLibrary.map(\.id))
        let relevantEdits = editedYAMLByID.filter { validIDs.contains($0.key) }

        var seenGlobal: Set<UUID> = []
        let cleanGlobalIDs = globalIDs.filter { validIDs.contains($0) && seenGlobal.insert($0).inserted }

        let oldActiveIDs = state.selectedSubscription.map { state.orderedEnabledOverrideIDs(for: $0) } ?? []
        let newActiveIDs =
            state.selectedSubscription.map {
                state.orderedEnabledOverrideIDs(for: $0, globalIDs: cleanGlobalIDs, knownIDs: validIDs)
            } ?? []
        let activeOverridesChanged =
            (oldActiveIDs != newActiveIDs) || newActiveIDs.contains(where: { relevantEdits[$0] != nil })

        let storageRef = state.storage
        let candidateSub =
            (activeOverridesChanged && state.selectedInstallation != nil) ? state.selectedSubscription : nil
        let candidateSubID = candidateSub?.id
        let candidateInlineYAML = candidateSub?.inlineOverrideYAML ?? ""

        let loadedCandidate: (subYAML: String, overrideYAMLs: [String])? =
            try await Task.detached(priority: .userInitiated) {
                for (_, yaml) in relevantEdits
                where !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try YAMLCodec.parseOptionalMapping(yaml)
                }
                guard let subID = candidateSubID else { return nil }
                try storageRef.requireReadableInlineOverride(for: subID)
                let subYAML = try storageRef.readSubscriptionBody(id: subID)
                var yamls = try newActiveIDs.map { id in
                    if let edit = relevantEdits[id] { return edit }
                    return try storageRef.readRequiredOverrideBody(id: id)
                }
                if !candidateInlineYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    yamls.append(candidateInlineYAML)
                }
                return (subYAML, yamls)
            }.value

        if let loadedCandidate, let install = state.selectedInstallation, let sub = candidateSub {
            var effectiveSettings = candidateSettings ?? state.settings
            if effectiveSettings.systemProxy.enabled && !effectiveSettings.proxy.listeners.hasProxyListener {
                effectiveSettings.systemProxy.enabled = false
            }
            try await state.prevalidateAndCacheCandidate(
                installation: install,
                subscriptionID: sub.id,
                subscriptionYAML: loadedCandidate.subYAML,
                overrideYAMLs: loadedCandidate.overrideYAMLs,
                settings: effectiveSettings)
        }

        guard !state.isShuttingDown else {
            state.coreOps.pendingValidatedCompile = nil
            throw AppError.cancelled
        }

        let previousOverrides = state.overrides
        let previousGlobals = state.globalOverrideIDs
        let oldIDs = Set(previousOverrides.map(\.id))
        let removedIDs = oldIDs.subtracting(validIDs)
        let orderedWrites: [(UUID, String)] = cleanLibrary.compactMap { entry in
            relevantEdits[entry.id].map { (entry.id, $0) }
        }

        let backups: [UUID: AppStorage.OverrideBodyBackup]
        do {
            backups = try await storageRef.commitOverrideBodiesAsync(
                orderedWrites: orderedWrites, removedIDs: removedIDs)
        } catch {
            state.coreOps.pendingValidatedCompile = nil
            throw error
        }

        if state.isShuttingDown {
            state.coreOps.pendingValidatedCompile = nil
            try await storageRef.rollbackOverrideBodiesAsync(backups)
            throw AppError.cancelled
        }

        let existingByID = Dictionary(uniqueKeysWithValues: previousOverrides.map { ($0.id, $0) })
        let now = Date()
        let nextOverrides: [OverrideItem] = cleanLibrary.map { entry in
            if var existing = existingByID[entry.id] {
                if existing.name != entry.name || relevantEdits[entry.id] != nil {
                    existing.updatedAt = now
                }
                existing.name = entry.name
                return existing
            }
            return OverrideItem(id: entry.id, name: entry.name, updatedAt: now)
        }

        var previousSubRefs: [UUID: [UUID]] = [:]
        if !removedIDs.isEmpty {
            for i in state.subscriptions.indices
            where state.subscriptions[i].enabledOverrideIDs.contains(where: { removedIDs.contains($0) }) {
                previousSubRefs[state.subscriptions[i].id] = state.subscriptions[i].enabledOverrideIDs
                state.subscriptions[i].enabledOverrideIDs.removeAll { removedIDs.contains($0) }
            }
        }

        state.applyNormalizedOverrides(nextOverrides, explicitGlobalIDs: cleanGlobalIDs)
        let stopGeneration = state.coreOps.stopGeneration

        return StagedCommit(
            activeOverridesChanged: activeOverridesChanged, editedYAML: relevantEdits,
            rollback: { [weak state] in
                guard let state else { return }
                state.coreOps.pendingValidatedCompile = nil
                var bodyError: Error?
                do { try await storageRef.rollbackOverrideBodiesAsync(backups) } catch { bodyError = error }
                let activeIDs = state.selectedSubscription.map { state.orderedEnabledOverrideIDs(for: $0) }
                state.applyNormalizedOverrides(previousOverrides, explicitGlobalIDs: previousGlobals)
                for (subID, prevRefs) in previousSubRefs {
                    if let idx = state.subscriptions.firstIndex(where: { $0.id == subID }) {
                        state.subscriptions[idx].enabledOverrideIDs = Subscription.insertingMissingBindings(
                            from: prevRefs, to: state.subscriptions[idx].enabledOverrideIDs,
                            including: removedIDs)
                    }
                }
                if let bodyError { throw bodyError }
                guard !state.isShuttingDown, !state.coreOps.stopRequested,
                    state.coreOps.stopGeneration == stopGeneration,
                    let running = state.coreState.runningInfo, let selected = state.selectedSubscription,
                    running.subscriptionID == selected.id
                else { return }
                let restoredIDs = state.orderedEnabledOverrideIDs(for: selected)
                if activeIDs != restoredIDs || restoredIDs.contains(where: { relevantEdits[$0] != nil }),
                    let error = await state.syncRunningCoreIfNeeded(silent: true, showErrorToast: false)
                {
                    throw AppError.coreProcessFailed(error)
                }
            })
    }
}

/// Isolates PAC script keystrokes from `SettingsWindowView` root state.
@Observable
@MainActor
final class PACScriptDraftModel {
    private(set) var isLoaded = false
    private(set) var loadError: String?
    private(set) var isDirty = false
    private(set) var isDefault = true
    private(set) var externalRevision = 0

    @ObservationIgnored private(set) var currentScript: String = ""
    @ObservationIgnored private var savedSnapshot: String = ""
    @ObservationIgnored private let defaultScript: String = AppStorage.defaultPACScript()

    func loadIfNeeded(from storage: AppStorage) {
        guard !isLoaded else { return }
        let loaded: String
        do { loaded = try storage.readPACScript() } catch {
            loadError = error.localizedDescription
            return
        }
        loadError = nil
        savedSnapshot = loaded
        currentScript = loaded
        isLoaded = true
        isDirty = false
        isDefault = (loaded == defaultScript)
        externalRevision &+= 1
    }

    func updateFromEditor(_ newValue: String) {
        currentScript = newValue
        syncFlags()
    }

    func resetToDefault() {
        currentScript = defaultScript
        syncFlags()
        externalRevision &+= 1
    }

    func markSaved(_ submitted: String) {
        savedSnapshot = submitted
        syncFlags()
    }

    private func syncFlags() {
        let nextDirty = isLoaded && (currentScript != savedSnapshot)
        if isDirty != nextDirty { isDirty = nextDirty }
        let nextDefault = (currentScript == defaultScript)
        if isDefault != nextDefault { isDefault = nextDefault }
    }
}

enum SettingsValidationField: String, Hashable, CaseIterable {
    case mixedPort, httpPort, socksPort, latencyTestURL, latencyConcurrency, latencyTimeout
    case tunDevice, tunMTU, tunRouteExclude
    case systemProxyBypass
    case geoIPURL, geoSiteURL, mmdbURL, asnURL, geoInterval
    case controllerPort

    var tab: SettingsTab {
        switch self {
        case .mixedPort, .httpPort, .socksPort, .latencyTestURL, .latencyConcurrency, .latencyTimeout:
            .general
        case .tunDevice, .tunMTU, .tunRouteExclude: .tun
        case .systemProxyBypass: .systemProxy
        case .geoIPURL, .geoSiteURL, .mmdbURL, .asnURL, .geoInterval: .resources
        case .controllerPort: .controller
        }
    }

    var sortOrder: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    func label(language: AppLanguage) -> String {
        switch self {
        case .mixedPort: L10n.tr(language, "混合端口", "Mixed Port")
        case .httpPort: "HTTP"
        case .socksPort: "SOCKS"
        case .latencyTestURL: L10n.tr(language, "测速地址", "Latency Test URL")
        case .latencyConcurrency: L10n.tr(language, "延迟测试并发数", "Latency Concurrency")
        case .latencyTimeout: L10n.tr(language, "测速超时", "Latency Timeout")
        case .tunDevice: L10n.tr(language, "网卡设备名", "Device Name")
        case .tunMTU: "MTU"
        case .tunRouteExclude: L10n.tr(language, "排除网段", "Excluded Routes")
        case .systemProxyBypass: L10n.tr(language, "绕过系统代理", "Bypass System Proxy")
        case .geoIPURL: "GeoIP"
        case .geoSiteURL: "GeoSite"
        case .mmdbURL: "MMDB"
        case .asnURL: "ASN"
        case .geoInterval: L10n.tr(language, "更新间隔", "Update Interval")
        case .controllerPort: L10n.tr(language, "管理接口端口", "Controller Port")
        }
    }
}

struct SettingsValidationIssue: Identifiable, Equatable {
    let id: String
    let tab: SettingsTab
    let field: String
    let message: String
}
