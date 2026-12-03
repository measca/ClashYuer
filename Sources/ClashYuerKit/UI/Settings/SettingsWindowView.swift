import AppKit
import Observation
import SwiftUI

@MainActor
private final class SettingsCloseGuardState {
    var hasUnsavedState = false
    var language: AppLanguage = .simplifiedChinese
    var allowCloseWithoutPrompt = false
    var isConfirmingUnsavedClose = false
}

struct SettingsWindowView: View {
    let state: AppState
    @Bindable var selection: SettingsTabBox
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

    private struct SavedFormSettingsSnapshot: Equatable {
        var general: GeneralSettings
        var proxy: ProxySettings
        var tun: TunSettings
        var systemProxy: SystemProxySettings
        var geo: GeoSettings
        var controller: ControllerSettings
    }

    private var savedFormSnapshot: SavedFormSettingsSnapshot {
        let s = state.settings
        return SavedFormSettingsSnapshot(
            general: s.general,
            proxy: s.proxy,
            tun: s.tun,
            systemProxy: s.systemProxy,
            geo: s.geo,
            controller: s.controller)
    }

    private var dirtyTabs: Set<SettingsTab> {
        guard didLoadDraft else { return [] }
        let saved = savedFormSnapshot
        var result: Set<SettingsTab> = []
        if draft.general != saved.general || draft.proxy != saved.proxy { result.insert(.general) }
        if draft.tun != saved.tun { result.insert(.tun) }
        if draft.systemProxy.mode != saved.systemProxy.mode
            || draft.systemProxy.bypass != saved.systemProxy.bypass
            || pacDraft.isDirty
        {
            result.insert(.systemProxy)
        }
        if overridesDraft.isDirty { result.insert(.overrides) }
        if draft.geo != saved.geo { result.insert(.resources) }
        if draft.controller != saved.controller { result.insert(.controller) }
        return result
    }

    private var modifiedOrPendingTabs: Set<SettingsTab> {
        dirtyTabs.union(Set(pendingAddressEditors.values))
    }

    private var hasPendingEdits: Bool { !modifiedOrPendingTabs.isEmpty || !rawFieldErrors.isEmpty }
    private var hasUnsavedWindowState: Bool { isSaving || hasPendingEdits }

    private var effectivePreviewSettings: AppSettings {
        guard didLoadDraft else { return state.settings }
        var syncedSysProxy = draft.systemProxy
        syncedSysProxy.enabled = state.settings.systemProxy.enabled
        return AppSettings(
            general: draft.general, proxy: draft.proxy, controller: draft.controller,
            tun: draft.tun, systemProxy: syncedSysProxy, geo: draft.geo,
            mode: draft.mode, tunEnabled: draft.tunEnabled)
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
            if controllerPortValid && port.number == controllerPort { conflicts.insert(field) }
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
                    field: "\(field.tab.title(state: state)) · \(field.label(language: state.language))",
                    message: message)
            }

        let rawErrorKeys = Set(rawFieldErrors.keys.map(\.rawValue))
        for entry in effectivePreviewSettings.collectValidationEntries(ignoringKeys: rawErrorKeys) {
            let (tab, fieldLabel): (SettingsTab, String) =
                if let field = SettingsValidationField(rawValue: entry.fieldKey) {
                    (field.tab, field.label(language: state.language))
                } else {
                    (.controller, state.tr("访问密钥", "Secret"))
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

    var body: some View {
        let issues = allValidationIssues
        let issueTabs = Set(issues.map(\.tab))
        let modifiedTabs = modifiedOrPendingTabs

        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) { pageContent() }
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
                rawFieldErrors[.tunMTU] = state.tr(
                    "MTU 范围需为 \(minMTU)–65535", "MTU must be \(minMTU)–65535")
            }
        }
        .onChange(of: issues.isEmpty) { _, isEmpty in
            if isEmpty { showingValidationPopover = false }
            syncCloseGuardState()
        }
        .onChange(of: hasUnsavedWindowState) { _, hasUnsaved in
            if hasUnsaved && savedFeedback.isActive { savedFeedback.cancel() }
            syncCloseGuardState()
        }
        .onChange(of: state.language) { _, _ in syncCloseGuardState() }
        .onChange(of: state.overrides) { _, _ in
            if !isCommittingSettings { overridesDraft.syncIfClean(from: state) }
        }
        .onChange(of: state.globalOverrideIDs) { _, _ in
            if !isCommittingSettings { overridesDraft.syncIfClean(from: state) }
        }
        .onChange(of: savedFormSnapshot) { oldValue, newValue in
            guard !isCommittingSettings else { return }
            if draft.general == oldValue.general { draft.general = newValue.general }
            if draft.proxy == oldValue.proxy { draft.proxy = newValue.proxy }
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
        .localErrorAlert(state: state, presentedError: $presentedError)
    }

    private func loadLazyTabStateIfNeeded(for tab: SettingsTab) {
        switch tab {
        case .systemProxy: pacDraft.loadIfNeeded(from: state.storage)
        case .overrides: overridesDraft.loadIfNeeded(from: state)
        default: break
        }
    }

    private func syncCloseGuardState() {
        closeGuard.hasUnsavedState = hasUnsavedWindowState
        closeGuard.language = state.language
    }

    private func installCloseGuard() {
        let guardBox = closeGuard
        let actions = windowActions
        actions?.shouldClose = { [weak guardBox, weak actions, weak state] window in
            guard let guardBox,
                !guardBox.allowCloseWithoutPrompt,
                guardBox.hasUnsavedState
            else { return true }
            guard !guardBox.isConfirmingUnsavedClose else { return false }
            guardBox.isConfirmingUnsavedClose = true
            let lang = guardBox.language
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.tr(lang, "有未保存的设置修改", "Unsaved Settings Changes")
            alert.informativeText = L10n.tr(
                lang,
                "当前设置窗口包含尚未保存的修改，关闭窗口将丢弃这些改动。",
                "You have unsaved changes in Settings. Closing this window will discard them.")
            alert.addButton(withTitle: L10n.tr(lang, "继续编辑", "Keep Editing"))
            alert.addButton(withTitle: L10n.tr(lang, "放弃并关闭", "Discard & Close"))
            alert.beginSheetModal(for: window) { [weak guardBox, weak actions] response in
                Task { @MainActor in
                    guard let guardBox else { return }
                    if response == .alertSecondButtonReturn {
                        await state?.coreOps.discardSettingsWindowSaveAndWait()
                        guardBox.allowCloseWithoutPrompt = true
                        guardBox.isConfirmingUnsavedClose = false
                        window.close()
                    } else {
                        guardBox.isConfirmingUnsavedClose = false
                        actions?.onClosePromptCancelled?()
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
        if !message.isEmpty { presentedError = message }
    }

    private func presentLocalError(_ error: Error) {
        presentLocalError((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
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
                onPendingInputChange: { setPendingAddressInput(id: $0, tab: .tun, pending: $1) })
        case .systemProxy:
            SystemProxySettingsPage(
                state: state,
                draft: $draft.systemProxy,
                pacDraft: pacDraft,
                onPendingInputChange: { setPendingAddressInput(id: $0, tab: .systemProxy, pending: $1) })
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
                onPendingInputChange: { setPendingAddressInput(id: $0, tab: .controller, pending: $1) })
        }
    }

    // MARK: - Floating Rounded Sidebar Card

    private func sidebarCardBackground(_ shape: some Shape) -> some View {
        shape.fill(Color(nsColor: .controlBackgroundColor))
            .shadow(color: .black.opacity(0.075), radius: 12, x: 3)
            .overlay {
                shape.stroke(Color.white.opacity(colorScheme == .dark ? 0.10 : 0.9), lineWidth: 1)
            }
    }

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
                sidebarCardBackground(ConcentricRectangle(corners: .concentric(minimum: 8), isUniform: true))
            } else {
                sidebarCardBackground(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
        if isSaving { return state.tr("保存中…", "Saving…") }
        if savedFeedback.isActive { return state.tr("已保存", "Saved") }
        return state.t("action.save", fallback: state.tr("保存", "Save"))
    }

    private func headerOverlay(
        issues: [SettingsValidationIssue],
        modifiedTabs: Set<SettingsTab>
    ) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                Text(selection.tab.title(state: state))
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())

            if selection.tab.hasHeaderSaveButton || !modifiedTabs.isEmpty || !issues.isEmpty {
                if !issues.isEmpty {
                    SettingsValidationErrorButton(
                        issues: issues,
                        language: state.language,
                        isPresented: $showingValidationPopover)
                }
                Button {
                    state.coreOps.startSettingsWindowSave { await commitAllDirtyTabs() }
                } label: {
                    Text(saveButtonTitle).contentTransition(.opacity)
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
        addressCommitCoordinator.commitAll()
        NSApp.keyWindow?.makeFirstResponder(nil)

        guard allValidationIssues.isEmpty else {
            showingValidationPopover = true
            return
        }
        guard !dirtyTabs.isEmpty else { return }

        withAnimation(.easeInOut(duration: 0.15)) { isSaving = true }
        defer { withAnimation(.easeInOut(duration: 0.15)) { isSaving = false } }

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
        let submittedPAC = pacDraft.isDirty ? pacDraft.currentScript : nil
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

        let loginItemChanged =
            settingsChanged && candidate.general.launchAtLogin != previous.general.launchAtLogin
        if loginItemChanged {
            do {
                try SystemServices.setLoginItemEnabled(candidate.general.launchAtLogin)
                if candidate.general.launchAtLogin && !SystemServices.isLoginItemEnabled() {
                    candidate.general.launchAtLogin = false
                    draft.general.launchAtLogin = false
                }
            } catch {
                candidate.general.launchAtLogin = previous.general.launchAtLogin
                draft.general.launchAtLogin = previous.general.launchAtLogin
                state.reportError(error, showToast: false)
                presentLocalError(error)
                return
            }
        }

        isCommittingSettings = true
        defer { isCommittingSettings = false }

        func rollbackChanges(_ staged: OverridesDraftModel.StagedCommit? = nil) async
            -> (overrides: String?, loginItem: String?)
        {
            var errors: (overrides: String?, loginItem: String?) = (nil, nil)
            do { try await staged?.rollback() } catch { errors.overrides = error.localizedDescription }
            if loginItemChanged {
                do {
                    try SystemServices.setLoginItemEnabled(previous.general.launchAtLogin)
                    state.settings.general.launchAtLogin = previous.general.launchAtLogin
                } catch {
                    errors.loginItem = error.localizedDescription
                    let actualEnabled = SystemServices.isLoginItemEnabled()
                    state.settings.general.launchAtLogin = actualEnabled
                    draft.general.launchAtLogin = actualEnabled
                }
                state.saveData()
            }
            return errors
        }

        var stagedOverrides: OverridesDraftModel.StagedCommit?
        if overridesChanged {
            do {
                stagedOverrides = try await overridesDraft.stage(
                    into: state,
                    candidateSettings: settingsChanged ? candidate : nil)
            } catch {
                let errors = await rollbackChanges()
                let message = [error.localizedDescription, errors.loginItem].compactMap { $0 }.joined(
                    separator: "\n")
                presentLocalError(state.reportError(AppError.storage(message), showToast: false))
                return
            }
        }

        let syncErr = await state.saveSettingsAndSyncCore(
            applying: { current in
                candidate.systemProxy.enabled = current.systemProxy.enabled
                candidate.tunEnabled = current.tunEnabled
                candidate.mode = current.mode
                if candidate.proxy.logLevel == previous.proxy.logLevel {
                    candidate.proxy.logLevel = current.proxy.logLevel
                }
                current = candidate
            },
            forceCoreSync: stagedOverrides?.activeOverridesChanged ?? false,
            pacScript: submittedPAC,
            showErrorToast: false,
            showSavedToast: false, fromSettingsWindow: true,
            rollbackStagedChanges: { await rollbackChanges(stagedOverrides) })
        state.coreOps.pendingValidatedCompile = nil

        if let err = syncErr {
            if err != CoreOperationCoordinator.abortedSyncError { presentLocalError(err) }
        } else {
            if let submittedPAC { pacDraft.markSaved(submittedPAC) }
            if let stagedOverrides { overridesDraft.markSaved(stagedOverrides.editedYAML, from: state) }
            if !hasPendingEdits { savedFeedback.trigger() }
        }
    }
}

@MainActor
private struct SettingsValidationErrorButton: View {
    let issues: [SettingsValidationIssue]
    let language: AppLanguage
    @Binding var isPresented: Bool
    @State private var hovered = false

    var body: some View {
        AnchoredPopoverButton(
            width: 284,
            isPresented: $isPresented,
            helpText: L10n.tr(language, "查看表单配置错误", "View form validation errors"),
            accessibilityLabelText: L10n.tr(language, "表单配置错误", "Form validation errors")
        ) { isShown in
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.red.opacity(hovered || isShown ? 1.0 : 0.88))
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(L10n.tr(language, "配置项有误", "Invalid Settings"))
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
            .frame(width: 284, alignment: .leading)
        }
        .onHover { hovered = $0 }
        .onDisappear { if isPresented { isPresented = false } }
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
                    : (isSavedFeedback ? Color.green : Color.secondary.opacity(0.65))
            )
            .padding(.horizontal, 10)
            .frame(minWidth: 64, minHeight: 28)
            .background(
                enabled
                    ? AppTheme.accentFill(for: colorScheme)
                    : (isSavedFeedback ? Color.green.opacity(0.12) : Color.primary.opacity(0.055)),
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
