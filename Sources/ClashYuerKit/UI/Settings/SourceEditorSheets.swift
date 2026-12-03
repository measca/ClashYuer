import AppKit
import Observation
import SwiftUI

// MARK: - Subscription Creation & Detail Editor Sheets

private enum SourceCreationDefaults {
    static func template(for language: AppLanguage) -> String {
        L10n.tr(
            language,
            "# 在此添加节点或代理资源\nproxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
            "# Add proxies or proxy providers here\nproxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n"
        )
    }

    static func preferProxyHelp(for language: AppLanguage) -> String {
        L10n.tr(
            language,
            "有可用代理端口时优先通过代理拉取；未启用代理端口时自动回退为普通请求（开启 TUN 时自动经由 TUN）。",
            "Uses the local proxy port when available; otherwise falls back to a normal request (automatically routed via TUN when active)."
        )
    }
}

@MainActor
private struct CreationField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 12)).frame(width: 90, alignment: .leading)
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .suppressSystemTextAssistants()
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .font(.system(size: 13))
        }
    }
}

@MainActor
struct SourceCreationSheet: View {
    let state: AppState
    let mode: SourceCreateMode
    var previewSettings: AppSettings? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.featureWindowActions) private var windowActions

    @State private var name = ""
    @State private var urlText = ""
    @State private var authorization = ""
    @State private var userAgent = ""
    @State private var ageKey = ""
    @State private var updateViaProxy = false
    @State private var yamlText = ""
    @State private var initialYAMLText = ""
    @State private var initialName = ""
    @State private var confirmingDiscard = false
    @State private var submitting = false
    @State private var errorText: String?
    @FocusState private var addressFocused: Bool

    private var hasUnsavedInput: Bool {
        switch mode {
        case .remote:
            [urlText, name, authorization, userAgent, ageKey].contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } || updateViaProxy
        case .yaml:
            (!initialYAMLText.isEmpty && yamlText != initialYAMLText)
                || (!initialName.isEmpty && name != initialName)
        }
    }

    private func requestCancel() {
        guard !submitting else { return }
        if hasUnsavedInput { confirmingDiscard = true } else { dismiss() }
    }

    private var presentation:
        (title: String, subtitle: String, action: String, progress: String, width: CGFloat)
    {
        switch mode {
        case .remote:
            (
                state.tr("远程导入", "Remote Import"),
                state.tr("从 HTTP 或 HTTPS 地址导入订阅。", "Import a subscription from an HTTP or HTTPS URL."),
                state.tr("导入", "Import"),
                state.tr("正在下载…", "Downloading…"),
                NativeSheetGeometry.importWidth
            )
        case .yaml:
            (
                state.tr("创建 YAML", "Create YAML"),
                state.tr(
                    "创建一份由 ClashYuer 保存的本地配置。", "Create a local configuration managed by ClashYuer."),
                state.tr("创建", "Create"),
                state.tr("正在校验…", "Validating…"),
                NativeSheetGeometry.newYAMLWidth
            )
        }
    }

    private var canSubmit: Bool {
        switch mode {
        case .remote: GEOAddressRow.validatedHTTPURL(urlText) != nil
        case .yaml:
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !yamlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        let info = presentation
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(info.title).font(.system(size: 16, weight: .semibold)).frame(height: 24)
                    Text(info.subtitle)
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Group {
                    switch mode {
                    case .remote: remoteImportBody
                    case .yaml: yamlCreationBody
                    }
                }
                .disabled(submitting)
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)

            SheetActionFooter {
                if submitting {
                    ProgressView().controlSize(.small)
                    Text(info.progress).font(.system(size: 11)).foregroundStyle(.secondary)
                } else if let errorText {
                    Label(errorText, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(.red).lineLimit(2).help(errorText)
                }
                Spacer(minLength: 8)
                SheetCancelButton(title: state.tr("取消", "Cancel"), action: requestCancel)
                    .disabled(submitting)
                Button(info.action) { Task { await submit() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submitting || !canSubmit)
            }
        }
        .frame(width: info.width)
        .fixedSize(horizontal: false, vertical: true)
        .sheetUnsavedGuard(
            isBusy: submitting, hasUnsaved: hasUnsavedInput,
            confirmingDiscard: $confirmingDiscard, language: state.language,
            onRequestCancel: requestCancel, onDiscard: { dismiss() }
        )
        .onChange(of: [urlText, name, authorization, userAgent, ageKey, yamlText, String(updateViaProxy)]) {
            _, _ in
            errorText = nil
        }
        .onAppear {
            switch mode {
            case .remote:
                DispatchQueue.main.async { addressFocused = true }
            case .yaml:
                if name.isEmpty {
                    name = state.tr("新建配置", "New Profile")
                    initialName = name
                }
                if yamlText.isEmpty {
                    yamlText = SourceCreationDefaults.template(for: state.language)
                    initialYAMLText = yamlText
                }
            }
        }
    }

    private var remoteImportBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            CreationField(
                title: state.tr("订阅地址", "Subscription URL"),
                placeholder: "https://example.com/subscribe", text: $urlText
            )
            .focused($addressFocused)

            VStack(alignment: .leading, spacing: 6) {
                CreationField(
                    title: state.tr("订阅名称", "Name"),
                    placeholder: state.tr("选填", "Optional"), text: $name)
                Text(
                    state.tr(
                        "留空时自动从订阅响应提取名称。",
                        "Leave blank to extract the name automatically from the subscription response.")
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Divider().padding(.bottom, 4)
                Text(state.tr("认证与请求", "Authentication & Request"))
                    .font(.system(size: 12, weight: .medium))
                CreationField(
                    title: state.tr("授权头", "Authorization"),
                    placeholder: "Bearer …", text: $authorization, secure: true)
                CreationField(
                    title: state.tr("用户代理", "User-Agent"),
                    placeholder: state.tr("自动（可自定义）", "Automatic (customizable)"), text: $userAgent)
                CreationField(
                    title: state.tr("Age 身份密钥", "Age Identities"),
                    placeholder: "AGE-SECRET-KEY-…", text: $ageKey, secure: true)
                Text(
                    state.tr(
                        "仅在导入 Age 加密配置时填写。",
                        "Only required when importing Age-encrypted configurations.")
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Text(state.tr("优先使用代理更新", "Prefer Proxy for Updates")).font(.system(size: 12))
                    Spacer()
                    Toggle("", isOn: $updateViaProxy).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                .padding(.top, 2)
                .help(SourceCreationDefaults.preferProxyHelp(for: state.language))
            }
        }
    }

    private var yamlCreationBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            CreationField(
                title: state.tr("订阅名称", "Name"),
                placeholder: state.tr("必填", "Required"), text: $name)
            VStack(alignment: .leading, spacing: 8) {
                Text(state.tr("YAML 内容", "YAML Content")).font(.system(size: 12, weight: .medium))
                NativeYAMLEditor(text: $yamlText, onEscape: requestCancel)
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                Text(
                    state.tr(
                        "填写完整的 YAML 配置；创建前会校验内容。",
                        "Enter a complete YAML configuration; content is validated before creation.")
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func submit() async {
        guard !submitting else { return }
        submitting = true
        windowActions?.isSavingSheet = true
        errorText = nil
        defer {
            submitting = false
            windowActions?.isSavingSheet = false
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = ageKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try previewSettings?.validate()
            switch mode {
            case .remote:
                guard let url = GEOAddressRow.validatedHTTPURL(urlText) else {
                    errorText = state.tr("订阅地址格式无效。", "Invalid subscription URL.")
                    return
                }
                let trimmedAuth = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
                try await state.addRemoteSubscription(
                    name: trimmedName, url: url,
                    userAgent: userAgent.trimmingCharacters(in: .whitespacesAndNewlines),
                    authorization: trimmedAuth.isEmpty ? nil : trimmedAuth,
                    proxyRoute: updateViaProxy ? .currentCore : .direct,
                    ageIdentityKey: trimmedKey.isEmpty ? nil : trimmedKey)
            case .yaml:
                try await state.addLocalSubscription(name: trimmedName, yaml: yamlText)
            }
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Single-Line Right-Aligned Form Input Row

@MainActor
private struct FormTextRow: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var disabled: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            Group {
                if secure {
                    SecureField("", text: $text, prompt: Text(placeholder))
                } else {
                    TextField("", text: $text, prompt: Text(placeholder))
                }
            }
            .suppressSystemTextAssistants().labelsHidden().textFieldStyle(.plain)
            .multilineTextAlignment(.trailing).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .disabled(disabled)
        }
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }
}

// MARK: - Subscription Detail / Editor Sheet

@MainActor
struct SourceEditorSheet: View {
    let state: AppState
    let subscription: Subscription
    var previewSettings: AppSettings? = nil
    var hasWindowDraftChanges: Bool = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.featureWindowActions) private var windowActions

    @State private var name = ""
    @State private var urlText = ""
    @State private var authorization = ""
    @State private var userAgent = ""
    @State private var ageKey = ""
    @State private var updateViaProxy = false
    @State private var autoUpdateEnabled = false
    @State private var intervalText = ""
    @State private var timeoutText = ""
    @State private var inlineDraft = InlineOverrideDraftModel()
    @State private var boundOverrideIDs: [UUID] = []

    @State private var initialSnapshot: EditorSnapshot?
    @State private var initialLocalSourceMtime: Date?
    @State private var currentLocalSourceMtime: Date?
    @State private var showPreview = false
    @State private var confirmingDiscard = false
    @State private var saving = false
    @State private var errorText: String?

    private struct EditorSnapshot: Equatable {
        var name, urlText, authorization, userAgent, ageKey, intervalText, timeoutText: String
        var updateViaProxy, autoUpdateEnabled: Bool
        var boundOverrideIDs: [UUID]
    }

    private var isRemote: Bool { subscription.kind == .remote }

    private var currentSnapshot: EditorSnapshot {
        EditorSnapshot(
            name: name, urlText: urlText, authorization: authorization, userAgent: userAgent,
            ageKey: ageKey, intervalText: intervalText, timeoutText: timeoutText,
            updateViaProxy: updateViaProxy, autoUpdateEnabled: autoUpdateEnabled,
            boundOverrideIDs: boundOverrideIDs)
    }

    private var hasExternalSourceChanges: Bool {
        !isRemote && initialLocalSourceMtime != currentLocalSourceMtime
    }

    private var hasChanges: Bool {
        guard let initialSnapshot else { return false }
        return currentSnapshot != initialSnapshot || inlineDraft.isDirty || hasExternalSourceChanges
    }

    private var validationHint: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return state.tr("名称不能为空。", "Name cannot be empty.")
        }
        guard isRemote else { return nil }
        guard GEOAddressRow.validatedHTTPURL(urlText) != nil else {
            return state.tr("订阅地址需为有效的 http:// 或 https:// 链接。", "URL must start with http:// or https://.")
        }
        let trimmedInterval = intervalText.trimmingCharacters(in: .whitespaces)
        if autoUpdateEnabled && !trimmedInterval.isEmpty, (Int(trimmedInterval) ?? 0) <= 0 {
            return state.tr("更新间隔需为正整数（分钟）。", "Update interval must be a positive integer (minutes).")
        }
        let trimmedTimeout = timeoutText.trimmingCharacters(in: .whitespaces)
        if !trimmedTimeout.isEmpty, !(5...300).contains(Int(trimmedTimeout) ?? 0) {
            return state.tr("请求超时需在 5–300 秒之间。", "Request timeout must be between 5 and 300 seconds.")
        }
        return nil
    }

    private func requestCancel() {
        guard !saving else { return }
        if hasChanges { confirmingDiscard = true } else { dismiss() }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(subscription.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                if hasChanges {
                    Text(state.tr("未保存", "Unsaved")).foregroundStyle(.secondary).font(.system(size: 11))
                }
                Button {
                    showPreview = true
                } label: {
                    Label(state.tr("预览", "Preview"), systemImage: "eye")
                }
                .buttonStyle(WindowActionStyle(foreground: .primary))
                .help(state.tr("预览构建配置", "Preview compiled configuration"))
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 8)

            Form {
                if isRemote {
                    SourceRemoteInformationSection(subscription: subscription, language: state.language)
                }
                basicInfoSection
                if isRemote {
                    authenticationSection
                    scheduleSection
                }
                inlineOverrideSection
                overrideReferencesSection
                globalOverridesSection
            }
            .disabled(saving)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            SheetActionFooter {
                if saving {
                    ProgressView().controlSize(.small)
                    Text(state.tr("保存中…", "Saving…")).font(.system(size: 11)).foregroundStyle(.secondary)
                } else if let displayErr = errorText ?? (hasChanges ? validationHint : nil) {
                    Label(displayErr, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(.red).lineLimit(2).help(displayErr)
                }
                Spacer(minLength: 8)
                SheetCancelButton(title: state.tr("取消", "Cancel"), action: requestCancel)
                    .disabled(saving)
                Button(state.tr("保存", "Save")) { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || !hasChanges || validationHint != nil)
            }
            .padding(.top, 8)
        }
        .frame(
            width: NativeSheetGeometry.subscriptionDetail.width,
            height: NativeSheetGeometry.subscriptionDetail.height
        )
        .sheetUnsavedGuard(
            isBusy: saving, hasUnsaved: hasChanges,
            confirmingDiscard: $confirmingDiscard, language: state.language,
            onRequestCancel: requestCancel, onDiscard: { dismiss() }
        )
        .onChange(of: currentSnapshot) { _, _ in if errorText != nil { errorText = nil } }
        .sheet(isPresented: $showPreview) {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            SavedTextSheet(
                state: state, subscription: subscription,
                displayName: trimmedName.isEmpty ? subscription.name : trimmedName,
                previewContext: SubscriptionPreviewContext(
                    ageIdentityKey: isRemote ? ageKey : nil,
                    bindingEdits: .init(
                        original: initialSnapshot?.boundOverrideIDs ?? subscription.enabledOverrideIDs,
                        edited: boundOverrideIDs),
                    inlineOverrideYAML: inlineDraft.currentText, settings: previewSettings),
                hasUnsavedChanges: hasChanges || hasWindowDraftChanges)
        }
        .onChange(of: showPreview) { _, isShowing in if !isShowing { refreshLocalSourceMtime() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
            _ in
            refreshLocalSourceMtime()
        }
        .onAppear(perform: loadInitialState)
    }

    private var basicInfoSection: some View {
        Section {
            FormTextRow(
                title: state.tr("名称", "Name"),
                placeholder: state.tr("必填", "Required"), text: $name)
            if isRemote {
                FormTextRow(
                    title: state.tr("订阅地址", "Subscription URL"),
                    placeholder: "https://example.com/subscribe", text: $urlText)
            }
        } header: {
            HStack {
                Text(state.tr("基本信息", "Basic Info"))
                Spacer()
                Button {
                    if let err = ConfigPreviewReader.openSubscriptionFile(
                        id: subscription.id, state: state, showErrorToast: false),
                        !err.isEmpty
                    {
                        errorText = err
                    }
                } label: {
                    Label(state.tr("编辑源文件", "Edit Source"), systemImage: "square.and.pencil")
                }
                .buttonStyle(WindowActionStyle())
                .help(state.tr("使用系统默认程序打开源文件", "Open saved source file with default app"))
            }
        }
    }

    private var authenticationSection: some View {
        Section(state.tr("认证与请求", "Authentication & Request")) {
            FormTextRow(
                title: state.tr("Age 身份密钥", "Age Identities"),
                placeholder: state.tr("选填", "Optional"), text: $ageKey, secure: true)
            FormTextRow(
                title: state.tr("授权头", "Authorization"),
                placeholder: "Bearer …", text: $authorization, secure: true)
            FormTextRow(
                title: state.tr("用户代理", "User-Agent"),
                placeholder: state.tr("自动（可自定义）", "Automatic (customizable)"), text: $userAgent)
        }
    }

    private var scheduleSection: some View {
        Section {
            Toggle(state.tr("优先使用代理更新", "Prefer Proxy for Updates"), isOn: $updateViaProxy)
                .frame(height: SettingsFormMetrics.rowContentHeight)
                .help(SourceCreationDefaults.preferProxyHelp(for: state.language))
            Toggle(state.tr("自动更新", "Auto Update"), isOn: $autoUpdateEnabled)
                .frame(height: SettingsFormMetrics.rowContentHeight)
            FormTextRow(
                title: state.tr("更新间隔（分钟）", "Update Interval (min)"),
                placeholder: state.tr("自动（跟随服务商）", "Auto (provider default)"),
                text: $intervalText, disabled: !autoUpdateEnabled
            )
            .opacity(autoUpdateEnabled ? 1 : 0.45)
            FormTextRow(
                title: state.tr("请求超时（秒）", "Request Timeout (sec)"),
                placeholder: state.tr("自动", "Automatic"), text: $timeoutText)
        } header: {
            Text(state.tr("更新设置", "Update Schedule"))
        } footer: {
            Text(
                state.tr(
                    "留空时采用服务商建议的更新间隔；填写后按设定分钟数定时更新。",
                    "Leave interval blank to use the provider's recommended interval, or enter minutes for a custom schedule."
                )
            )
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var inlineOverrideSection: some View {
        Section {
            IsolatedInlineYAMLEditor(
                draft: inlineDraft,
                placeholder: state.tr("在此输入 YAML 覆写…", "Enter YAML override here…"),
                onEscape: requestCancel,
                onTextMutated: { if errorText != nil { errorText = nil } }
            )
            .frame(height: 120).padding(-6)
        } header: {
            Text(state.tr("行内覆写", "Inline Override"))
        } footer: {
            Text(
                state.tr(
                    "仅作用于当前订阅，使用 YAML 编写，留空则不追加覆写。",
                    "Applies only to this subscription using YAML. Leave blank to skip.")
            )
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var availableOverrideLibrary: [(id: UUID, name: String)] {
        state.overrides.map { ($0.id, $0.name) }
    }

    private var overrideReferencesSection: some View {
        let library = availableOverrideLibrary
        let names = Dictionary(uniqueKeysWithValues: library)
        return Section {
            OverrideCatalogRows(
                order: { boundOverrideIDs },
                emptyText: state.tr("暂无覆写", "No Overrides"),
                language: state.language,
                reorder: { boundOverrideIDs = $0 }
            ) { refID in
                Text(names[refID] ?? state.tr("不可用", "Unavailable")).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 4)
                WindowIconButton(
                    symbol: "minus.circle", title: state.tr("移除", "Remove"), size: 22, destructive: true
                ) { boundOverrideIDs.removeAll { $0 == refID } }
            }
        } header: {
            HStack {
                Text(state.tr("引用覆写", "Override References"))
                Spacer()
                OverrideReferenceMenu(
                    library: library, references: $boundOverrideIDs, language: state.language)
            }
        }
    }

    private var globalOverridesSection: some View {
        let names = Dictionary(uniqueKeysWithValues: availableOverrideLibrary)
        let globalIDs = state.resolvedGlobalOverrideIDs
        return Section {
            if globalIDs.isEmpty {
                Text(state.tr("暂无全局覆写", "No Global Overrides"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(
                        maxWidth: .infinity, minHeight: SettingsFormMetrics.rowContentHeight,
                        alignment: .leading)
            } else {
                ForEach(globalIDs, id: \.self) { refID in
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 16)
                        Text(names[refID] ?? state.tr("不可用", "Unavailable"))
                            .font(.system(size: 13)).foregroundStyle(.primary).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(state.tr("全局生效", "Global")).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                }
            }
        } header: {
            Text(state.tr("全局覆写", "Global Overrides"))
        } footer: {
            Text(
                state.tr(
                    "自动最先作用于所有订阅，同名项可被引用覆写与行内覆写覆盖。如需调整请前往「设置 → 覆写」。",
                    "Automatically applied first to all subscriptions; matching keys can be overridden by per-subscription overrides. Manage in Settings → Overrides."
                )
            )
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func probeSourceFileMtime() -> Date? {
        guard !isRemote else { return nil }
        let path = state.storage.subscriptionFileURL(id: subscription.id).path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    private func refreshLocalSourceMtime() {
        if !isRemote { currentLocalSourceMtime = probeSourceFileMtime() }
    }

    private func loadInitialState() {
        name = subscription.name
        urlText = subscription.url?.absoluteString ?? ""
        authorization = subscription.authorization ?? ""
        userAgent = subscription.userAgent
        ageKey = subscription.ageIdentityKey ?? ""
        updateViaProxy = subscription.proxyRoute == .currentCore
        autoUpdateEnabled = subscription.autoUpdateEnabled
        intervalText =
            subscription.autoUpdateIntervalMinutes > 0
            ? String(subscription.autoUpdateIntervalMinutes) : ""
        timeoutText = subscription.timeoutSeconds.map(String.init) ?? ""
        inlineDraft.load(subscription.inlineOverrideYAML)
        let validIDs = Set(availableOverrideLibrary.map(\.id))
        boundOverrideIDs = subscription.enabledOverrideIDs.filter { validIDs.contains($0) }
        let mtime = probeSourceFileMtime()
        initialLocalSourceMtime = mtime
        currentLocalSourceMtime = mtime
        initialSnapshot = currentSnapshot
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        windowActions?.isSavingSheet = true
        errorText = nil
        defer {
            saving = false
            windowActions?.isSavingSheet = false
        }

        var updated = state.subscriptions.first(where: { $0.id == subscription.id }) ?? subscription
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.kind == .remote {
            updated.url = GEOAddressRow.validatedHTTPURL(urlText)
            let trimmedAuth = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.authorization = trimmedAuth.isEmpty ? nil : trimmedAuth
            updated.userAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.proxyRoute = updateViaProxy ? .currentCore : .direct
            updated.autoUpdateEnabled = autoUpdateEnabled
            updated.autoUpdateIntervalMinutes = max(
                0, Int(intervalText.trimmingCharacters(in: .whitespaces)) ?? 0)
            let trimmedTimeout = timeoutText.trimmingCharacters(in: .whitespaces)
            updated.timeoutSeconds = trimmedTimeout.isEmpty ? nil : Int(trimmedTimeout)
            let trimmedKey = ageKey.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.ageIdentityKey = trimmedKey.isEmpty ? nil : trimmedKey
        } else {
            updated.ageIdentityKey = nil
        }
        updated.inlineOverrideYAML = inlineDraft.currentText
        updated.enabledOverrideIDs = boundOverrideIDs

        do {
            var reloadedYAML: String?
            if !isRemote && hasExternalSourceChanges {
                let storageRef = state.storage
                let subID = subscription.id
                reloadedYAML = try await Task.detached(priority: .userInitiated) {
                    try storageRef.readSubscriptionBody(id: subID)
                }.value
            }
            try await state.updateSubscription(
                updated, localYAML: reloadedYAML, originalBindingIDs: initialSnapshot?.boundOverrideIDs)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Isolated Inline YAML Editor

@Observable
@MainActor
final class InlineOverrideDraftModel {
    private(set) var isDirty = false
    private(set) var externalRevision = 0

    @ObservationIgnored private(set) var currentText: String = ""
    @ObservationIgnored private var initialText: String = ""

    func load(_ text: String) {
        initialText = text
        currentText = text
        if isDirty { isDirty = false }
        externalRevision &+= 1
    }

    func updateFromEditor(_ newValue: String) {
        currentText = newValue
        let nextDirty = (newValue != initialText)
        if isDirty != nextDirty { isDirty = nextDirty }
    }
}

@MainActor
private struct IsolatedInlineYAMLEditor: View {
    let draft: InlineOverrideDraftModel
    let placeholder: String
    let onEscape: () -> Void
    var onTextMutated: () -> Void = {}
    @State private var localText: String = ""

    var body: some View {
        let editorBinding = Binding<String>(
            get: { localText },
            set: { newValue in
                localText = newValue
                draft.updateFromEditor(newValue)
                onTextMutated()
            }
        )
        ZStack(alignment: .topLeading) {
            NativeYAMLEditor(text: editorBinding, drawsBackground: false, onEscape: onEscape)
            if localText.isEmpty {
                Text(placeholder)
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    .padding(.horizontal, 11).padding(.vertical, 8).allowsHitTesting(false)
            }
        }
        .onAppear { if localText != draft.currentText { localText = draft.currentText } }
        .onChange(of: draft.externalRevision) { _, _ in
            if localText != draft.currentText { localText = draft.currentText }
        }
    }
}

// MARK: - Remote Subscription Info Card

@MainActor
private struct SourceRemoteInformationSection: View {
    let subscription: Subscription
    let language: AppLanguage

    var body: some View {
        Section(L10n.tr(language, "订阅信息", "Subscription Info")) {
            if let usage = subscription.usage {
                usageView(usage)
            } else {
                Text(
                    L10n.tr(
                        language, "服务商未提供流量与到期信息",
                        "Traffic and expiry metadata not provided by server.")
                )
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            factRow(
                L10n.tr(language, "最近更新", "Last Updated"),
                value: subscription.updatedAt.formatted(date: .abbreviated, time: .shortened))
            if let expiry = subscription.usage?.expireAt {
                factRow(
                    L10n.tr(language, "到期时间", "Expires"),
                    value: expiry.formatted(date: .abbreviated, time: .shortened))
            }
            if let website = subscription.websiteURL,
                let host = website.host, !host.isEmpty,
                let scheme = website.scheme?.lowercased(), scheme == "http" || scheme == "https"
            {
                Button {
                    NSWorkspace.shared.open(website)
                } label: {
                    HStack {
                        Text(L10n.tr(language, "订阅官网", "Website"))
                        Spacer(minLength: 8)
                        Text(host).foregroundStyle(.secondary).lineLimit(1)
                        Image(systemName: "arrow.up.forward.square").foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                factRow(
                    L10n.tr(language, "订阅官网", "Website"),
                    value: L10n.tr(language, "服务商未提供", "Unavailable"))
            }
        }
    }

    private func factRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(minHeight: 22)
    }

    private func usageView(_ usage: SubscriptionUsage) -> some View {
        let used = SubscriptionDisplay.clampedUsedBytes(for: usage)
        let quota = usage.totalBytes > 0 ? usage.totalBytes : nil

        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.tr(language, "已用 \(L10n.formatBytes(used))", "Used \(L10n.formatBytes(used))"))
                    .font(.system(size: 14, weight: .medium))
                Text("/ " + (quota.map(L10n.formatBytes) ?? "—"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                if let quota {
                    Text(Double(used) / Double(quota), format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if let quota { ProgressView(value: min(1, Double(used) / Double(quota))) }
            HStack {
                metric(L10n.tr(language, "上传", "Upload"), value: L10n.formatBytes(max(0, usage.uploadBytes)))
                metric(
                    L10n.tr(language, "下载", "Download"), value: L10n.formatBytes(max(0, usage.downloadBytes)))
                metric(
                    L10n.tr(language, "剩余", "Remaining"),
                    value: quota.map { L10n.formatBytes(max(0, $0 - used)) } ?? "—")
            }
        }
        .padding(.vertical, 5)
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
    }
}
