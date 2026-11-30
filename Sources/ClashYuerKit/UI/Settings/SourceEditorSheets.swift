import AppKit
import Observation
import SwiftUI

// MARK: - Subscription Creation & Detail Editor Sheets (`[1.2]`, `[3.7]`, `[6.2]`)

private enum SourceCreationDefaults {
    static let yamlTemplate =
        "# 在此添加节点或代理资源\nproxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n"
    static let englishYAMLTemplate =
        "# Add proxies or proxy providers here\nproxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n"
}

@MainActor
private struct CreationField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12))
                .frame(width: 90, alignment: .leading)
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

    @State private var name = ""
    @State private var urlText = ""
    @State private var authorization = ""
    @State private var userAgent = ""
    @State private var ageKey = ""
    @State private var yamlText = ""
    @State private var initialYAMLText = ""
    @State private var initialName = ""
    @State private var confirmingDiscard = false
    @State private var submitting = false
    @State private var errorText: String?

    @FocusState private var addressFocused: Bool

    private var en: Bool { state.language == .english }

    private var hasUnsavedInput: Bool {
        switch mode {
        case .remote:
            return !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !authorization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !ageKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .yaml:
            return (!initialYAMLText.isEmpty && yamlText != initialYAMLText)
                || (!initialName.isEmpty && name != initialName)
        }
    }

    private func requestCancel() {
        guard !submitting else { return }
        if hasUnsavedInput {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    private var presentation:
        (title: String, subtitle: String, action: String, progress: String, width: CGFloat)
    {
        switch mode {
        case .remote:
            (
                en ? "Remote Import" : "远程导入",
                en ? "Import a subscription from an HTTP or HTTPS URL." : "从 HTTP 或 HTTPS 地址导入订阅。",
                en ? "Import" : "导入",
                en ? "Downloading…" : "正在下载…",
                NativeSheetGeometry.importWidth
            )
        case .yaml:
            (
                en ? "Create YAML" : "创建 YAML",
                en ? "Create a local configuration managed by ClashYuer." : "创建一份由 ClashYuer 保存的本地配置。",
                en ? "Create" : "创建",
                en ? "Validating…" : "正在校验…",
                NativeSheetGeometry.newYAMLWidth
            )
        }
    }

    private var canSubmit: Bool {
        switch mode {
        case .remote:
            guard let url = URLComponents(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
                let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                let host = url.host, !host.isEmpty
            else { return false }
            return true
        case .yaml:
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !yamlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(presentation.title)
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .frame(height: 24)
                    Text(presentation.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Group {
                    switch mode {
                    case .remote:
                        remoteImportBody
                    case .yaml:
                        yamlCreationBody
                    }
                }
                .disabled(submitting)
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)

            SheetActionFooter {
                if submitting {
                    ProgressView().controlSize(.small)
                    Text(presentation.progress)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if let errorText {
                    Label(errorText, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .help(errorText)
                }
                Spacer(minLength: 8)
                SheetCancelButton(title: en ? "Cancel" : "取消") { requestCancel() }
                    .disabled(submitting)
                Button(presentation.action) {
                    Task { await submit() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(submitting || !canSubmit)
            }
        }
        .frame(width: presentation.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .textBackgroundColor))
        .background(SheetUnsavedChangesTracker(hasUnsavedChanges: submitting || hasUnsavedInput))
        .interactiveDismissDisabled(submitting || hasUnsavedInput)
        .onExitCommand { requestCancel() }
        .confirmationDialog(
            en ? "Discard unsaved changes?" : "放弃未保存的输入内容？",
            isPresented: $confirmingDiscard
        ) {
            Button(en ? "Discard" : "放弃", role: .destructive) { dismiss() }
            Button(en ? "Keep Editing" : "继续编辑", role: .cancel) {}
        }
        .onChange(of: urlText) { _, _ in errorText = nil }
        .onChange(of: name) { _, _ in errorText = nil }
        .onChange(of: authorization) { _, _ in errorText = nil }
        .onChange(of: userAgent) { _, _ in errorText = nil }
        .onChange(of: ageKey) { _, _ in errorText = nil }
        .onChange(of: yamlText) { _, _ in errorText = nil }
        .onAppear {
            switch mode {
            case .remote:
                DispatchQueue.main.async {
                    addressFocused = true
                }
            case .yaml:
                if name.isEmpty {
                    name = en ? "New Profile" : "新建配置"
                    initialName = name
                }
                if yamlText.isEmpty {
                    yamlText =
                        en ? SourceCreationDefaults.englishYAMLTemplate : SourceCreationDefaults.yamlTemplate
                    initialYAMLText = yamlText
                }
            }
        }
    }

    private var remoteImportBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            CreationField(
                title: en ? "Subscription URL" : "订阅地址",
                placeholder: "https://example.com/subscribe",
                text: $urlText
            )
            .focused($addressFocused)

            VStack(alignment: .leading, spacing: 6) {
                CreationField(
                    title: en ? "Name" : "订阅名称",
                    placeholder: en ? "Optional" : "选填",
                    text: $name)
                Text(
                    en
                        ? "Leave blank to extract the name automatically from the subscription response."
                        : "留空时自动从订阅响应提取名称。"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Divider().padding(.bottom, 4)
                Text(en ? "Authentication & Request" : "认证与请求")
                    .font(.system(size: 12, weight: .medium))
                CreationField(
                    title: en ? "Authorization" : "授权头",
                    placeholder: "Bearer …",
                    text: $authorization,
                    secure: true)
                CreationField(
                    title: en ? "User-Agent" : "用户代理",
                    placeholder: en ? "Automatic (customizable)" : "自动（可自定义）",
                    text: $userAgent)
                CreationField(
                    title: en ? "Age Identities" : "Age 身份密钥",
                    placeholder: "AGE-SECRET-KEY-…",
                    text: $ageKey,
                    secure: true)
                Text(en ? "Only required when importing Age-encrypted configurations." : "仅在导入 Age 加密配置时填写。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var yamlCreationBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            CreationField(
                title: en ? "Name" : "订阅名称",
                placeholder: en ? "Required" : "必填",
                text: $name)
            VStack(alignment: .leading, spacing: 8) {
                Text(en ? "YAML Content" : "YAML 内容")
                    .font(.system(size: 12, weight: .medium))
                NativeYAMLEditor(text: $yamlText, onEscape: { requestCancel() })
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                Text(
                    en
                        ? "Enter a complete YAML configuration; content is validated before creation."
                        : "填写完整的 YAML 配置；创建前会校验内容。"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
    }

    private func submit() async {
        submitting = true
        errorText = nil
        defer { submitting = false }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = ageKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let previewSettings {
                try previewSettings.validate()
            }
            switch mode {
            case .remote:
                guard
                    let url = URLComponents(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines))?
                        .url
                else {
                    errorText = en ? "Invalid subscription URL." : "订阅地址格式无效。"
                    return
                }
                let trimmedAuth = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
                try await state.addRemoteSubscription(
                    name: trimmedName,
                    url: url,
                    userAgent: userAgent.trimmingCharacters(in: .whitespacesAndNewlines),
                    authorization: trimmedAuth.isEmpty ? nil : trimmedAuth,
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
            Text(title)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            Group {
                if secure {
                    SecureField("", text: $text, prompt: Text(placeholder))
                } else {
                    TextField("", text: $text, prompt: Text(placeholder))
                }
            }
            .suppressSystemTextAssistants()
            .labelsHidden()
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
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
    @State private var showPreview = false
    @State private var confirmingDiscard = false
    @State private var saving = false
    @State private var errorText: String?

    private struct EditorSnapshot: Equatable {
        var name: String
        var urlText: String
        var authorization: String
        var userAgent: String
        var ageKey: String
        var updateViaProxy: Bool
        var autoUpdateEnabled: Bool
        var intervalText: String
        var timeoutText: String
        var boundOverrideIDs: [UUID]
    }

    private var en: Bool { state.language == .english }
    private var isRemote: Bool { subscription.kind == .remote }

    private var currentSnapshot: EditorSnapshot {
        EditorSnapshot(
            name: name,
            urlText: urlText,
            authorization: authorization,
            userAgent: userAgent,
            ageKey: ageKey,
            updateViaProxy: updateViaProxy,
            autoUpdateEnabled: autoUpdateEnabled,
            intervalText: intervalText,
            timeoutText: timeoutText,
            boundOverrideIDs: boundOverrideIDs)
    }

    private var hasChanges: Bool {
        guard let initialSnapshot else { return false }
        return currentSnapshot != initialSnapshot || inlineDraft.isDirty
    }

    private var validationHint: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return en ? "Name cannot be empty." : "名称不能为空。"
        }
        if isRemote {
            guard let url = URLComponents(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
                let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                let host = url.host, !host.isEmpty
            else {
                return en ? "URL must start with http:// or https://." : "订阅地址需为有效的 http:// 或 https:// 链接。"
            }
            let trimmedInterval = intervalText.trimmingCharacters(in: .whitespaces)
            if autoUpdateEnabled && !trimmedInterval.isEmpty {
                guard let mins = Int(trimmedInterval), mins > 0 else {
                    return en ? "Update interval must be a positive integer (minutes)." : "更新间隔需为正整数（分钟）。"
                }
            }
            let trimmedTimeout = timeoutText.trimmingCharacters(in: .whitespaces)
            if !trimmedTimeout.isEmpty {
                guard let secs = Int(trimmedTimeout), (5...300).contains(secs) else {
                    return en ? "Request timeout must be between 5 and 300 seconds." : "请求超时需在 5–300 秒之间。"
                }
            }
        }
        return nil
    }

    private var canSave: Bool { validationHint == nil }

    private func requestCancel() {
        guard !saving else { return }
        if hasChanges {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(subscription.name)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if hasChanges {
                    Text(en ? "Unsaved" : "未保存")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 11))
                }
                Button {
                    showPreview = true
                } label: {
                    Label(en ? "Preview" : "预览", systemImage: "eye")
                }
                .buttonStyle(WindowActionStyle(foreground: .primary))
                .help(en ? "Preview compiled configuration" : "预览构建配置")
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 8)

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
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            SheetActionFooter {
                if saving {
                    ProgressView().controlSize(.small)
                    Text(en ? "Saving…" : "保存中…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if let displayErr = errorText ?? (hasChanges ? validationHint : nil) {
                    Label(displayErr, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .help(displayErr)
                }
                Spacer(minLength: 8)
                SheetCancelButton(title: en ? "Cancel" : "取消") {
                    requestCancel()
                }
                .disabled(saving)
                Button(en ? "Save" : "保存") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || !hasChanges || !canSave)
            }
            .padding(.top, 8)
        }
        .frame(
            width: NativeSheetGeometry.subscriptionDetail.width,
            height: NativeSheetGeometry.subscriptionDetail.height
        )
        .background(Color(nsColor: .textBackgroundColor))
        .background(SheetUnsavedChangesTracker(hasUnsavedChanges: saving || hasChanges))
        .interactiveDismissDisabled(saving || hasChanges)
        .onExitCommand { requestCancel() }
        .onChange(of: currentSnapshot) { _, _ in
            if errorText != nil { errorText = nil }
        }
        .confirmationDialog(
            en ? "Discard unsaved changes?" : "放弃未保存的修改？",
            isPresented: $confirmingDiscard
        ) {
            Button(en ? "Discard" : "放弃修改", role: .destructive) { dismiss() }
            Button(en ? "Keep Editing" : "继续编辑", role: .cancel) {}
        }
        .sheet(isPresented: $showPreview) {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            SavedTextSheet(
                state: state,
                subscription: subscription,
                displayName: trimmedName.isEmpty ? subscription.name : trimmedName,
                previewContext: editorPreviewContext,
                hasUnsavedChanges: hasChanges || hasWindowDraftChanges)
        }
        .onAppear { loadInitialState() }
    }

    private var basicInfoSection: some View {
        Section {
            FormTextRow(
                title: en ? "Name" : "名称",
                placeholder: en ? "Required" : "必填",
                text: $name)
            if isRemote {
                FormTextRow(
                    title: en ? "Subscription URL" : "订阅地址",
                    placeholder: "https://example.com/subscribe",
                    text: $urlText)
            }
        } header: {
            HStack {
                Text(en ? "Basic Info" : "基本信息")
                Spacer()
                Button {
                    if let err = state.openSubscriptionFile(id: subscription.id, showErrorToast: false),
                        !err.isEmpty
                    {
                        errorText = err
                    }
                } label: {
                    Label(en ? "Edit Source" : "编辑源文件", systemImage: "square.and.pencil")
                }
                .buttonStyle(WindowActionStyle())
                .help(en ? "Open saved source file with default app" : "使用系统默认程序打开源文件")
            }
        }
    }

    private var authenticationSection: some View {
        Section {
            FormTextRow(
                title: en ? "Age Identities" : "Age 身份密钥",
                placeholder: en ? "Optional" : "选填",
                text: $ageKey,
                secure: true)
            FormTextRow(
                title: en ? "Authorization" : "授权头",
                placeholder: "Bearer …",
                text: $authorization,
                secure: true)
            FormTextRow(
                title: en ? "User-Agent" : "用户代理",
                placeholder: en ? "Automatic (customizable)" : "自动（可自定义）",
                text: $userAgent)
        } header: {
            Text(en ? "Authentication & Request" : "认证与请求")
        }
    }

    private var scheduleSection: some View {
        Section {
            Toggle(en ? "Prefer Proxy for Updates" : "优先使用代理更新", isOn: $updateViaProxy)
                .frame(height: SettingsFormMetrics.rowContentHeight)
                .help(
                    en
                        ? "Uses the local proxy port when available; otherwise falls back to a normal request (automatically routed via TUN when active)."
                        : "有可用代理端口时优先通过代理拉取；未启用代理端口时自动回退为普通请求（开启 TUN 时自动经由 TUN）。")
            Toggle(en ? "Auto Update" : "自动更新", isOn: $autoUpdateEnabled)
                .frame(height: SettingsFormMetrics.rowContentHeight)
            FormTextRow(
                title: en ? "Update Interval (min)" : "更新间隔（分钟）",
                placeholder: en ? "Auto (provider default)" : "自动（跟随服务商）",
                text: $intervalText,
                disabled: !autoUpdateEnabled
            )
            .opacity(autoUpdateEnabled ? 1 : 0.45)
            FormTextRow(
                title: en ? "Request Timeout (sec)" : "请求超时（秒）",
                placeholder: en ? "Automatic" : "自动",
                text: $timeoutText)
        } header: {
            Text(en ? "Update Schedule" : "更新设置")
        } footer: {
            Text(
                en
                    ? "Leave interval blank to use the provider's recommended interval, or enter minutes for a custom schedule."
                    : "留空时采用服务商建议的更新间隔；填写后按设定分钟数定时更新。"
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    private var inlineOverrideSection: some View {
        Section {
            IsolatedInlineYAMLEditor(
                draft: inlineDraft,
                placeholder: en ? "Enter YAML override here…" : "在此输入 YAML 覆写…",
                onEscape: requestCancel,
                onTextMutated: {
                    if errorText != nil { errorText = nil }
                }
            )
            .frame(height: 120)
            .padding(.horizontal, -6)
            .padding(.vertical, -6)
        } header: {
            Text(en ? "Inline Override" : "行内覆写")
        } footer: {
            Text(
                en
                    ? "Applies only to this subscription using YAML. Leave blank to skip."
                    : "仅作用于当前订阅，使用 YAML 编写，留空则不追加覆写。"
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    private var availableOverrideLibrary: [(id: UUID, name: String)] {
        state.overrides.map { ($0.id, $0.name) }
    }

    private var editorPreviewContext: SubscriptionPreviewContext {
        SubscriptionPreviewContext(
            ageIdentityKey: isRemote ? ageKey : nil,
            enabledOverrideIDs: boundOverrideIDs,
            inlineOverrideYAML: inlineDraft.currentText,
            settings: previewSettings)
    }

    private var overrideReferencesSection: some View {
        let library = availableOverrideLibrary
        let names = Dictionary(uniqueKeysWithValues: library)
        return Section {
            OverrideCatalogRows(
                order: { boundOverrideIDs },
                emptyText: en ? "No Overrides" : "暂无覆写",
                language: state.language,
                reorder: { boundOverrideIDs = $0 }
            ) { refID in
                let itemName = names[refID] ?? (en ? "Unavailable" : "不可用")
                Text(itemName).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 4)
                WindowIconButton(
                    symbol: "minus.circle", title: en ? "Remove" : "移除", size: 22, destructive: true
                ) {
                    boundOverrideIDs.removeAll { $0 == refID }
                }
            }
        } header: {
            HStack {
                Text(en ? "Override References" : "引用覆写")
                Spacer()
                OverrideReferenceMenu(
                    library: library,
                    references: $boundOverrideIDs,
                    language: state.language)
            }
        }
    }

    private var globalOverridesSection: some View {
        let names = Dictionary(uniqueKeysWithValues: availableOverrideLibrary)
        let globalIDs = state.resolvedGlobalOverrideIDs
        return Section {
            if globalIDs.isEmpty {
                Text(en ? "No Global Overrides" : "暂无全局覆写")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(
                        maxWidth: .infinity,
                        minHeight: SettingsFormMetrics.rowContentHeight,
                        alignment: .leading)
            } else {
                ForEach(globalIDs, id: \.self) { refID in
                    let itemName = names[refID] ?? (en ? "Unavailable" : "不可用")
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(itemName)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(en ? "Global" : "全局生效")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                }
            }
        } header: {
            Text(en ? "Global Overrides" : "全局覆写")
        } footer: {
            Text(
                en
                    ? "Automatically applied to all subscriptions before per-subscription overrides. Manage in Settings → Overrides."
                    : "自动作用于所有订阅，优先于引用覆写生效。如需调整请前往「设置 → 覆写」。"
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    private func loadInitialState() {
        name = subscription.name
        urlText = subscription.url?.absoluteString ?? ""
        authorization = subscription.authorization ?? ""
        userAgent = subscription.userAgent
        ageKey = subscription.ageIdentityKey ?? ""
        updateViaProxy = subscription.proxyRoute == .currentCore
        autoUpdateEnabled = subscription.autoUpdateEnabled
        if subscription.autoUpdateIntervalMinutes > 0 {
            intervalText = String(subscription.autoUpdateIntervalMinutes)
        } else {
            intervalText = ""
        }
        timeoutText = subscription.timeoutSeconds.map(String.init) ?? ""
        inlineDraft.load(subscription.inlineOverrideYAML)
        let validIDs = Set(availableOverrideLibrary.map(\.id))
        boundOverrideIDs = subscription.enabledOverrideIDs.filter { validIDs.contains($0) }
        initialSnapshot = currentSnapshot
    }

    private func save() async {
        saving = true
        errorText = nil
        defer { saving = false }

        var updated = state.subscriptions.first(where: { $0.id == subscription.id }) ?? subscription
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.kind == .remote {
            updated.url = URLComponents(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines))?.url
            let trimmedAuth = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.authorization = trimmedAuth.isEmpty ? nil : trimmedAuth
            updated.userAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.proxyRoute = updateViaProxy ? .currentCore : .direct
            updated.autoUpdateEnabled = autoUpdateEnabled
            let trimmedInterval = intervalText.trimmingCharacters(in: .whitespaces)
            if let mins = Int(trimmedInterval), mins > 0 {
                updated.autoUpdateIntervalMinutes = mins
            } else {
                updated.autoUpdateIntervalMinutes = 0
            }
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
            try await state.updateSubscription(updated)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Isolated Inline YAML Editor (Zero-Lag Keystroke Isolation `[4.4]`)

@Observable
@MainActor
internal final class InlineOverrideDraftModel {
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
        if isDirty != nextDirty {
            isDirty = nextDirty
        }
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
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            if localText != draft.currentText {
                localText = draft.currentText
            }
        }
        .onChange(of: draft.externalRevision) { _, _ in
            if localText != draft.currentText {
                localText = draft.currentText
            }
        }
    }
}

// MARK: - Remote Subscription Info Card

@MainActor
private struct SourceRemoteInformationSection: View {
    let subscription: Subscription
    let language: AppLanguage

    private var en: Bool { language == .english }

    var body: some View {
        Section {
            if let usage = subscription.usage {
                usageView(usage)
            } else {
                Text(en ? "Traffic and expiry metadata not provided by server." : "服务商未提供流量与到期信息")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            factRow(
                en ? "Last Updated" : "最近更新",
                value: subscription.updatedAt.formatted(date: .abbreviated, time: .shortened))
            if let expiry = subscription.usage?.expireAt {
                factRow(
                    en ? "Expires" : "到期时间",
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
                        Text(en ? "Website" : "订阅官网")
                        Spacer(minLength: 8)
                        Text(host)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "arrow.up.forward.square")
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                factRow(en ? "Website" : "订阅官网", value: en ? "Unavailable" : "服务商未提供")
            }
        } header: {
            Text(en ? "Subscription Info" : "订阅信息")
        }
    }

    private func factRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(minHeight: 22)
    }

    private func usageView(_ usage: SubscriptionUsage) -> some View {
        let upload = max(0, usage.uploadBytes)
        let download = max(0, usage.downloadBytes)
        let (sum, overflow) = upload.addingReportingOverflow(download)
        let used = overflow ? Int64.max : sum
        let quota = usage.totalBytes > 0 ? usage.totalBytes : nil

        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(en ? "Used \(L10n.formatBytes(used))" : "已用 \(L10n.formatBytes(used))")
                    .font(.system(size: 14, weight: .medium))
                Text("/ " + (quota.map(L10n.formatBytes) ?? "—"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                if let quota {
                    Text(Double(used) / Double(quota), format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            if let quota {
                ProgressView(value: min(1, Double(used) / Double(quota)))
            }
            HStack {
                metric(en ? "Upload" : "上传", value: L10n.formatBytes(upload))
                metric(en ? "Download" : "下载", value: L10n.formatBytes(download))
                metric(
                    en ? "Remaining" : "剩余", value: quota.map { L10n.formatBytes(max(0, $0 - used)) } ?? "—")
            }
        }
        .padding(.vertical, 5)
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
