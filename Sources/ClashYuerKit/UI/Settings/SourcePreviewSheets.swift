import AppKit
import CryptoKit
import SwiftUI

// MARK: - Saved Configuration Preview & Provider Info Sheets (`[3.3]`, `[6.2]`)

@MainActor
struct SavedTextSheet: View {
    let state: AppState
    let subscription: Subscription
    var displayName: String? = nil
    var previewContext: SubscriptionPreviewContext? = nil
    var hasUnsavedChanges: Bool = false
    @State private var tab = 0
    @State private var compiledText = ""
    @State private var rawText = ""
    @State private var loading = true
    @State private var copyFeedback = TransientFeedback()
    @Environment(\.dismiss) private var dismiss

    private var en: Bool { state.language == .english }

    private var resolvedName: String {
        let candidate = (displayName ?? subscription.name).trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? subscription.name : candidate
    }

    private var subtitleText: String {
        if hasUnsavedChanges {
            return en
                ? "Live build preview (includes unsaved edits) · \(resolvedName)"
                : "实时构建预览（含未保存修改） · \(resolvedName)"
        }
        return en ? "Configuration build preview · \(resolvedName)" : "配置构建预览 · \(resolvedName)"
    }

    /// Lightweight 64-byte SHA-256 fingerprint for `.task(id:)`, avoiding storing up to 22 MB
    /// `SubscriptionPreviewContext` buffers inside SwiftUI's AttributeGraph (`[3.3]`) and avoiding
    /// synchronous disk `stat` calls during view body evaluation.
    private var previewFingerprint: String {
        var hasher = SHA256()
        func feed(_ str: String) {
            var copy = str
            copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
            withUnsafeBytes(of: UInt8(0)) { hasher.update(bufferPointer: $0) }
        }
        feed(subscription.id.uuidString)
        let liveSub = state.subscriptions.first(where: { $0.id == subscription.id }) ?? subscription
        feed("\(liveSub.updatedAt.timeIntervalSince1970)")
        feed(liveSub.inlineOverrideYAML)
        feed(liveSub.enabledOverrideIDs.map(\.uuidString).joined(separator: ","))
        feed(state.language.rawValue)
        for ov in state.overrides {
            feed("\(ov.id.uuidString):\(ov.updatedAt.timeIntervalSince1970)")
        }
        for gid in state.resolvedGlobalOverrideIDs {
            feed(gid.uuidString)
        }
        if previewContext?.settings == nil {
            feed("liveSettings:\(String(describing: state.settings))")
        }
        if let ctx = previewContext {
            if let repData = ctx.replacementData {
                feed("repData:\(repData.count)")
                hasher.update(data: repData.prefix(4096))
                if repData.count > 4096 {
                    hasher.update(data: repData.suffix(4096))
                }
            }
            if let repYAML = ctx.replacementYAML {
                feed("repYAML:\(repYAML)")
            }
            if let age = ctx.ageIdentityKey {
                feed("age:\(age)")
            }
            if let edits = ctx.bindingEdits {
                feed("originalIDs:\(edits.original.map(\.uuidString).joined(separator: ","))")
                feed("editedIDs:\(edits.edited.map(\.uuidString).joined(separator: ","))")
            }
            if let inline = ctx.inlineOverrideYAML {
                feed("inline:\(inline)")
            }
            if let lib = ctx.overrideLibrary {
                for key in lib.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    feed("lib:\(key.uuidString):\(lib[key] ?? "")")
                }
            }
            if let globals = ctx.globalOverrideIDs {
                feed("globals:\(globals.map(\.uuidString).joined(separator: ","))")
            }
            if let s = ctx.settings {
                feed("settings:\(String(describing: s))")
            }
        }
        let digest = hasher.finalize()
        return HexEncoding.lowercaseHex(digest, count: 32)
    }

    var body: some View {
        let shownText = tab == 0 ? compiledText : rawText
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(en ? "Preview" : "预览")
                        .font(.system(size: 16, weight: .semibold))
                    Text(subtitleText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(copyFeedback.isActive ? (en ? "Copied" : "已复制") : (en ? "Copy" : "复制")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shownText, forType: .string)
                    copyFeedback.trigger()
                }
                .disabled(loading)
                Button(en ? "Done" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            Picker("", selection: $tab) {
                Text(en ? "Compiled Config" : "编译结果").tag(0)
                Text(en ? "Original YAML" : "原始订阅").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Group {
                if loading {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(en ? "Loading configuration preview…" : "正在生成配置预览…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
                } else {
                    NativeYAMLEditor(text: .constant(shownText), syntax: .yaml, readOnly: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.09))
                    .allowsHitTesting(false)
            }
        }
        .padding(24)
        .frame(
            width: NativeSheetGeometry.catalogDetail.width, height: NativeSheetGeometry.catalogDetail.height
        )
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: previewFingerprint) {
            loading = true
            let preview = await ConfigPreviewReader.readSubscriptionPreview(
                id: subscription.id, state: state, context: previewContext)
            guard !Task.isCancelled else { return }
            rawText = preview.rawText
            compiledText = preview.compiledText
            loading = false
        }
        .onChange(of: tab) { _, _ in
            copyFeedback.cancel()
        }
        .onDisappear {
            copyFeedback.cancel()
        }
    }
}

// MARK: - Provider Information Sheet

@MainActor
struct ProviderInformationSheet: View {
    let state: AppState
    let provider: ProviderInfo
    let onRefreshed: () async -> Void
    @State private var currentProvider: ProviderInfo?
    @State private var tab = 0
    @State private var hasFileContent = false
    @State private var contentText: String?
    @State private var contentIsMonospaced = true
    @State private var loadingContent = false
    @State private var refreshing = false
    @State private var refreshError: String?
    @State private var refreshNonce = 0
    @State private var copyFeedback = TransientFeedback()
    @Environment(\.dismiss) private var dismiss

    private var en: Bool { state.language == .english }
    private var activeProvider: ProviderInfo { currentProvider ?? provider }

    private var infoRows: [(label: String, value: String)] {
        let p = activeProvider
        var rows: [(String, String)] = [
            (en ? "Name" : "名称", p.name),
            (
                en ? "Category" : "类别",
                p.kind == .proxy ? (en ? "Proxy Providers" : "代理集合") : (en ? "Rule Providers" : "规则集合")
            ),
            (en ? "Source Type" : "来源类型", p.vehicleType),
        ]
        if let format = p.format, !format.isEmpty {
            rows.append((en ? "Format" : "格式", format))
        }
        rows.append((en ? "Entries" : "条目数", "\(p.count)"))
        if let updated = p.updatedAt {
            rows.append(
                (en ? "Last Updated" : "最近更新", updated.formatted(date: .abbreviated, time: .shortened)))
        }
        return rows
    }

    private var infoText: String {
        infoRows.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
    }

    private var shownText: String {
        tab == 0 ? infoText : (contentText ?? (en ? "Unable to read provider content." : "无法读取集合内容。"))
    }

    private var contentSyntax: SyntaxLanguage {
        guard let contentText else { return .plain }
        return SyntaxLanguage.forProvider(
            kind: activeProvider.kind,
            format: activeProvider.format,
            isMonospaced: contentIsMonospaced,
            sampleText: contentText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(activeProvider.name)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text(en ? "Source & Info" : "来源与信息")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if activeProvider.vehicleType.lowercased() == "http" {
                    Button {
                        Task { await refreshProvider() }
                    } label: {
                        if refreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text(en ? "Refresh" : "刷新")
                        }
                    }
                    .disabled(refreshing)
                }
                Button(copyFeedback.isActive ? (en ? "Copied" : "已复制") : (en ? "Copy" : "复制")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shownText, forType: .string)
                    copyFeedback.trigger()
                }
                .disabled(tab == 1 && loadingContent)
                Button(en ? "Done" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if hasFileContent {
                Picker("", selection: $tab) {
                    Text(en ? "Information" : "信息").tag(0)
                    Text(en ? "Content" : "内容").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Group {
                if tab == 1 && loadingContent {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(en ? "Loading provider content…" : "正在读取集合内容…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
                } else {
                    NativeYAMLEditor(
                        text: .constant(shownText),
                        syntax: tab == 0 ? .yaml : contentSyntax,
                        readOnly: true
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.09))
                    .allowsHitTesting(false)
            }

            if let refreshError {
                Label(refreshError, systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(refreshError)
            }
        }
        .padding(24)
        .frame(
            width: NativeSheetGeometry.catalogDetail.width, height: NativeSheetGeometry.catalogDetail.height
        )
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear { currentProvider = provider }
        .onDisappear {
            copyFeedback.cancel()
        }
        .onChange(of: tab) { _, _ in
            copyFeedback.cancel()
        }
        .task(
            id:
                "\(activeProvider.id)-\(activeProvider.updatedAt?.timeIntervalSince1970 ?? 0)-\(refreshNonce)"
        ) {
            copyFeedback.cancel()
            hasFileContent = await ConfigPreviewReader.hasProviderFile(
                for: activeProvider, storage: state.storage, runningInfo: state.coreState.runningInfo)
            if !hasFileContent && tab != 0 {
                tab = 0
                return
            }
            if tab == 1 && contentText == nil {
                await loadProviderContentIfNeeded()
            }
        }
        .task(id: tab) {
            if tab == 1 && contentText == nil && hasFileContent {
                await loadProviderContentIfNeeded()
            }
        }
    }

    private func loadProviderContentIfNeeded() async {
        guard !loadingContent else { return }
        loadingContent = true
        defer { loadingContent = false }
        if let loaded = await ConfigPreviewReader.readProviderContent(
            for: activeProvider,
            storage: state.storage,
            runningInfo: state.coreState.runningInfo,
            language: state.language)
        {
            contentText = loaded.text
            contentIsMonospaced = loaded.isMonospaced
        } else {
            contentText = nil
            contentIsMonospaced = false
        }
    }

    private func refreshProvider() async {
        refreshing = true
        refreshError = nil
        defer { refreshing = false }
        guard let session = await state.coreManager.session() else { return }
        do {
            if activeProvider.kind == .proxy {
                try await session.refreshProxyProvider(name: activeProvider.name)
            } else {
                try await session.refreshRuleProvider(name: activeProvider.name)
            }
            if let fresh = try? await session.providers(),
                let updated = fresh.first(where: { $0.id == activeProvider.id })
            {
                currentProvider = updated
            }
            await onRefreshed()
            contentText = nil
            refreshNonce &+= 1
        } catch {
            refreshError = error.localizedDescription
        }
    }
}
