import AppKit
import ClashYuerHelperProtocol
import Foundation
import Synchronization

struct SubscriptionPreviewContext: Equatable, Sendable {
    struct BindingEdits: Equatable, Sendable {
        let original: [UUID]
        let edited: [UUID]
    }

    var replacementYAML: String? = nil
    var replacementData: Data? = nil
    var ageIdentityKey: String? = nil
    var bindingEdits: BindingEdits? = nil
    var inlineOverrideYAML: String? = nil
    var overrideLibrary: [UUID: String]? = nil
    var globalOverrideIDs: [UUID]? = nil
    var settings: AppSettings? = nil
}

/// Stateless configuration compile preview and sandboxed provider file reader with a bounded,
/// `MemoryReclamation`-managed stopped-state provider path cache.
enum ConfigPreviewReader {
    static let maxCachedProviderPaths = 256

    private struct StoppedProviderCache {
        var registeredReclamation = false
        var key: String?
        var paths: [String: URL] = [:]
    }

    private static let cache = Mutex(StoppedProviderCache())

    @MainActor
    private static func ensureReclamationRegistered() {
        let shouldRegister = cache.withLock { c -> Bool in
            guard !c.registeredReclamation else { return false }
            c.registeredReclamation = true
            return true
        }
        guard shouldRegister else { return }
        MemoryReclamation.shared.register(id: "ConfigPreviewReader") { trigger in
            switch trigger {
            case .windowClosed, .coreStopped, .shutdown:
                Self.clearCachedProviderPaths()
            case .popoverClosed:
                break
            }
        }
    }

    static func clearCachedProviderPaths() {
        cache.withLock {
            $0.key = nil
            $0.paths.removeAll(keepingCapacity: false)
        }
    }

    static var cachedProviderPathsCountForTesting: Int {
        cache.withLock { $0.paths.count }
    }

    @MainActor
    static func seedCachedProviderPathsForTesting(key: String, paths: [String: URL]) {
        ensureReclamationRegistered()
        cache.withLock {
            $0.key = key
            $0.paths = paths
        }
    }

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

    private static func resolveSandboxedProviderURL(_ rawPath: String, runtimeDir: URL) -> URL? {
        guard let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath) else { return nil }
        return verifyExistingRegularFileInsideRuntime(
            runtimeDir.appendingPathComponent(safeRel), runtimeDir: runtimeDir)
    }

    private static func parseProviderFilePaths(
        runtimeConfigURL: URL, runtimeDir: URL
    ) -> [String: URL] {
        guard
            case .success(let configData) = SafeFileIO.readRegularFile(
                atPath: runtimeConfigURL.path, maxBytes: YAMLCodec.maxBytes),
            let rawConfig = String(data: configData, encoding: .utf8),
            let parsed = try? YAMLCodec.parseMapping(rawConfig)
        else { return [:] }
        var map: [String: URL] = [:]
        for sectionKey in ["proxy-providers", "rule-providers"] {
            guard case .mapping(let providersMap) = parsed[sectionKey] else { continue }
            for (name, val) in providersMap {
                guard map.count < maxCachedProviderPaths else { break }
                guard case .mapping(let entry) = val,
                    case .scalar(.string(let rawPath)) = entry["path"],
                    let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath)
                else { continue }
                map["\(sectionKey)|\(name)"] = runtimeDir.appendingPathComponent(safeRel)
            }
        }
        return map
    }

    private static func resolveProviderFileURL(
        for provider: ProviderInfo,
        storage: AppStorage,
        runningInfo: RunningCoreInfo?
    ) async -> URL? {
        let sectionKey = provider.kind == .proxy ? "proxy-providers" : "rule-providers"
        let lookupKey = "\(sectionKey)|\(provider.name)"
        let runtimeDir = storage.runtimeDir
        let runtimeConfigURL = storage.runtimeConfigURL

        if let runningInfo {
            guard let rawPath = runningInfo.providerPaths[lookupKey], !rawPath.isEmpty else { return nil }
            return await Task.detached(priority: .userInitiated) {
                Self.resolveSandboxedProviderURL(rawPath, runtimeDir: runtimeDir)
            }.value
        }

        await MainActor.run { ensureReclamationRegistered() }
        let attrs = try? FileManager.default.attributesOfItem(atPath: runtimeConfigURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "stopped-\(mtime)"
        let targetURL: URL?
        if let hit = cache.withLock({ $0.key == cacheKey ? .some($0.paths[lookupKey]) : nil }) {
            targetURL = hit
        } else {
            let parsed = await Task.detached(priority: .userInitiated) {
                Self.parseProviderFilePaths(runtimeConfigURL: runtimeConfigURL, runtimeDir: runtimeDir)
            }.value
            cache.withLock {
                $0.key = cacheKey
                $0.paths = parsed
            }
            targetURL = parsed[lookupKey]
        }
        guard let targetURL else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.verifyExistingRegularFileInsideRuntime(targetURL, runtimeDir: runtimeDir)
        }.value
    }

    static func hasProviderFile(
        for provider: ProviderInfo,
        storage: AppStorage,
        runningInfo: RunningCoreInfo?
    ) async -> Bool {
        await resolveProviderFileURL(for: provider, storage: storage, runningInfo: runningInfo) != nil
    }

    static func readProviderContent(
        for provider: ProviderInfo,
        storage: AppStorage,
        runningInfo: RunningCoreInfo?,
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
            if let ageKey = context?.ageIdentityKey {
                sub.ageIdentityKey = AppState.normalizedNonEmpty(ageKey)
            }
            effectiveSub = sub
        }
        let settingsSnap = context?.settings ?? state.settings
        let directPayload: Data? = context?.replacementData ?? context?.replacementYAML.map { Data($0.utf8) }
        let globalIDs = context?.globalOverrideIDs ?? state.resolvedGlobalOverrideIDs
        let preloadedLibrary = context?.overrideLibrary
        let knownOverrideIDs = preloadedLibrary.map { Set($0.keys) } ?? Set(state.overrides.map(\.id))
        let orderedIDs: [UUID] =
            effectiveSub.map {
                state.orderedEnabledOverrideIDs(for: $0, globalIDs: globalIDs, knownIDs: knownOverrideIDs)
            } ?? []
        let effectiveSubSnap = effectiveSub
        let ageIdentityKey = effectiveSub?.ageIdentityKey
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
            if let replacementPayload = directPayload {
                do {
                    fullRaw = try AgeDecryptor.decryptIfNeeded(
                        replacementPayload, identityKey: ageIdentityKey)
                    rawPreview = Self.truncateUTF8Preview(fullRaw, maxBytes: maxBytes, english: en)
                } catch {
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let errText =
                        en
                        ? "# Failed to read replacement configuration:\n# \(reason)\n"
                        : "# 读取替换配置失败：\n# \(reason)\n"
                    return (errText, errText)
                }
            } else {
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
                        ? "# Failed to compile configuration preview:\n# \(reason)\n"
                        : "# 配置编译预览失败：\n# \(reason)\n"
                    return (fallbackPreview, errText)
                }
            }

            do {
                try storageRef.requireReadableInlineOverride(for: id)
                var overridesSnap = try orderedIDs.map { oid in
                    if let draft = preloadedLibrary?[oid] { return draft }
                    return try storageRef.readRequiredOverrideBody(id: oid)
                }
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
        state: AppState,
        showErrorToast: Bool = true
    ) async -> String? {
        guard
            let url = await resolveProviderFileURL(
                for: provider, storage: state.storage, runningInfo: state.coreState.runningInfo)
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
