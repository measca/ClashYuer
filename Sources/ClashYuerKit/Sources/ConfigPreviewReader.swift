import AppKit
import ClashYuerHelperProtocol
import Foundation

struct SubscriptionPreviewContext: Equatable, Sendable {
    struct BindingEdits: Equatable, Sendable {
        let original: [UUID]
        let edited: [UUID]
    }

    var bindingEdits: BindingEdits? = nil
    var inlineOverrideYAML: String? = nil
    var settings: AppSettings? = nil
}

/// Builds configuration previews and reads provider files for an active core session.
enum ConfigPreviewReader {
    private static func verifyExistingRegularFileInsideRuntime(
        _ candidateURL: URL, runtimeDir: URL
    ) -> URL? {
        let runtimeRoot = runtimeDir.resolvingSymlinksInPath().path
        let prefix = runtimeRoot.hasSuffix("/") ? runtimeRoot : runtimeRoot + "/"
        let resolved = candidateURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(prefix) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue
        else { return nil }
        return resolved
    }

    static func resolveSandboxedProviderURL(_ rawPath: String, runtimeDir: URL) -> URL? {
        guard let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath) else { return nil }
        return verifyExistingRegularFileInsideRuntime(
            runtimeDir.appendingPathComponent(safeRel), runtimeDir: runtimeDir)
    }

    private static func resolveProviderFileURL(
        for provider: ProviderInfo,
        storage: AppStorage,
        runningInfo: RunningCoreInfo
    ) async -> URL? {
        let sectionKey = provider.kind == .proxy ? "proxy-providers" : "rule-providers"
        guard let rawPath = runningInfo.providerPaths["\(sectionKey)|\(provider.name)"], !rawPath.isEmpty
        else { return nil }
        let runtimeDir = storage.runtimeDir
        return await Task.detached(priority: .userInitiated) {
            Self.resolveSandboxedProviderURL(rawPath, runtimeDir: runtimeDir)
        }.value
    }

    static func hasProviderFile(
        for provider: ProviderInfo,
        storage: AppStorage,
        runningInfo: RunningCoreInfo
    ) async -> Bool {
        await resolveProviderFileURL(for: provider, storage: storage, runningInfo: runningInfo) != nil
    }

    static func readProviderContent(
        for provider: ProviderInfo,
        storage: AppStorage,
        runningInfo: RunningCoreInfo,
        language: AppLanguage,
        maxBytes: Int = 512 * 1024
    ) async -> (text: String, isMonospaced: Bool)? {
        let format = provider.format
        let en = language == .english
        guard
            let resolvedURL = await resolveProviderFileURL(
                for: provider, storage: storage, runningInfo: runningInfo)
        else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.loadBoundedProviderContent(url: resolvedURL, format: format, maxBytes: maxBytes, english: en)
        }.value
    }

    @MainActor
    static func readSubscriptionPreview(
        id: UUID,
        state: AppState,
        context: SubscriptionPreviewContext? = nil,
        maxBytes: Int = 512 * 1024
    ) async -> (rawText: String, compiledText: String) {
        let en = state.language == .english
        let fileURL = state.storage.subscriptionFileURL(id: id)
        var effectiveSub = state.subscriptions.first { $0.id == id }
        if let live = effectiveSub {
            var sub = live
            if let edits = context?.bindingEdits {
                sub.enabledOverrideIDs = edits.edited
                sub = sub.rebasingBindings(from: edits.original, onto: live, in: state.overrides)
            }
            if let inlineYAML = context?.inlineOverrideYAML { sub.inlineOverrideYAML = inlineYAML }
            effectiveSub = sub
        }
        let settingsSnap = context?.settings ?? state.settings
        let orderedIDs = effectiveSub.map { state.orderedEnabledOverrideIDs(for: $0) } ?? []
        let effectiveSubSnap = effectiveSub
        let driverRef = state.coreManager.driver
        let storageRef = state.storage

        return await Task.detached(priority: .userInitiated) {
            guard let sub = effectiveSubSnap else {
                let rawFallback =
                    Self.loadBoundedProviderContent(
                        url: fileURL, format: "yaml", maxBytes: maxBytes, english: en)?.text ?? ""
                return (rawFallback, en ? "# Subscription not found.\n" : "# 未找到该订阅。\n")
            }

            let fullRaw: String
            let rawPreview: String
            do {
                fullRaw = try storageRef.readSubscriptionBody(id: id)
                rawPreview = Self.truncateUTF8Preview(fullRaw, maxBytes: maxBytes, english: en)
            } catch {
                let fallbackPreview =
                    Self.loadBoundedProviderContent(
                        url: fileURL, format: "yaml", maxBytes: maxBytes, english: en)?.text ?? ""
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let errText =
                    en
                    ? "# Failed to read subscription configuration:\n# \(reason)\n"
                    : "# 读取订阅配置失败：\n# \(reason)\n"
                return (fallbackPreview, errText)
            }

            do {
                try storageRef.requireReadableInlineOverride(for: id)
                var overridesSnap = try orderedIDs.map { try storageRef.readRequiredOverrideBody(id: $0) }
                if !sub.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    overridesSnap.append(sub.inlineOverrideYAML)
                }
                let (compiledSlice, wasTruncated) = try driverRef.compilePreview(
                    CoreCompileInput(
                        subscriptionYAML: fullRaw, overrideYAMLs: overridesSnap, settings: settingsSnap),
                    maxPreviewBytes: maxBytes)
                if wasTruncated {
                    let shownSize = L10n.formatBytes(Int64(maxBytes))
                    let footer =
                        en
                        ? "\n\n# --- Truncated: showing first \(shownSize) ---"
                        : "\n\n# --- 已截断：仅显示前 \(shownSize) ---"
                    return (rawPreview, UTF8Truncator.truncate(compiledSlice, maxBytes: maxBytes) + footer)
                }
                return (rawPreview, compiledSlice)
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let errText =
                    en
                    ? "# Failed to compile configuration preview:\n# \(reason)\n"
                    : "# 配置编译预览失败：\n# \(reason)\n"
                return (rawPreview, errText)
            }
        }.value
    }

    static func truncateUTF8Preview(_ text: String, maxBytes: Int, english: Bool) -> String {
        let totalBytes = text.utf8.count
        guard totalBytes > maxBytes else { return text }
        let decoded = UTF8Truncator.truncate(text, maxBytes: maxBytes)
        let shownSize = L10n.formatBytes(Int64(maxBytes))
        let fullSize = L10n.formatBytes(Int64(totalBytes))
        let footer =
            english
            ? "\n\n# --- Truncated: showing first \(shownSize) of \(fullSize) ---"
            : "\n\n# --- 已截断：仅显示前 \(shownSize)（共 \(fullSize)）---"
        return decoded + footer
    }

    static func loadBoundedProviderContent(
        url: URL,
        format: String?,
        maxBytes: Int,
        english: Bool = true
    ) -> (text: String, isMonospaced: Bool)? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let totalBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if format?.lowercased() == "mrs" || url.pathExtension.lowercased() == "mrs" {
            return ("MRS · \(L10n.formatBytes(totalBytes))", false)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var slice = (try? handle.read(upToCount: maxBytes)) ?? Data()
        let size = L10n.formatBytes(totalBytes)
        if slice.contains(0) {
            return (english ? "Binary · \(size)" : "二进制文件 · \(size)", false)
        }
        var decoded = String(data: slice, encoding: .utf8)
        if decoded == nil && totalBytes > Int64(maxBytes) {
            for _ in 0..<3 where !slice.isEmpty {
                slice.removeLast()
                if let valid = String(data: slice, encoding: .utf8) {
                    decoded = valid
                    break
                }
            }
        }
        if let text = decoded {
            if totalBytes > Int64(maxBytes) {
                let shownSize = L10n.formatBytes(Int64(maxBytes))
                let footer =
                    english
                    ? "\n\n# --- Truncated: showing first \(shownSize) of \(size) ---"
                    : "\n\n# --- 已截断：仅显示前 \(shownSize)（共 \(size)）---"
                return (text + footer, true)
            }
            return (text, true)
        }
        return (english ? "Binary · \(size)" : "二进制文件 · \(size)", false)
    }

    @MainActor
    @discardableResult
    static func openSubscriptionFile(id: UUID, state: AppState, showErrorToast: Bool = true) -> String? {
        let url = state.storage.subscriptionFileURL(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return state.reportError(
                AppError.notFound(state.tr("未找到订阅源文件。", "Subscription source file not found.")),
                showToast: showErrorToast)
        }
        NSWorkspace.shared.open(url)
        return nil
    }

    @MainActor
    @discardableResult
    static func openProviderFile(
        _ provider: ProviderInfo,
        for identity: CoreRunState.RoutingIdentity,
        state: AppState,
        showErrorToast: Bool = true
    ) async -> String? {
        guard state.coreState.routingIdentity == identity, let running = state.coreState.runningInfo,
            let url = await resolveProviderFileURL(
                for: provider, storage: state.storage, runningInfo: running),
            state.coreState.routingIdentity == identity
        else {
            return state.reportError(
                AppError.notFound(state.tr("未找到该集合的本地资源文件。", "Provider resource file not found.")),
                showToast: showErrorToast)
        }
        let blockedExtensions: Set<String> = [
            "app", "command", "tool", "pkg", "dmg", "sh", "action", "workflow",
        ]
        if blockedExtensions.contains(url.pathExtension.lowercased()) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
        return nil
    }
}
