import AppKit
import ClashYuerHelperProtocol
import Foundation

extension AppState {
    // MARK: - Provider & Bounded Preview Readers

    nonisolated private static func verifyExistingRegularFileInsideRuntime(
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

    nonisolated private static func resolveSandboxedProviderURL(_ rawPath: String, runtimeDir: URL) -> URL? {
        guard let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath) else { return nil }
        return verifyExistingRegularFileInsideRuntime(
            runtimeDir.appendingPathComponent(safeRel), runtimeDir: runtimeDir)
    }

    private func resolveProviderFileURLAsync(for provider: ProviderInfo) async -> URL? {
        let sectionKey = provider.kind == .proxy ? "proxy-providers" : "rule-providers"
        let lookupKey = "\(sectionKey)|\(provider.name)"
        let runtimeDir = storage.runtimeDir
        let runtimeConfigURL = storage.runtimeConfigURL

        if let running = coreState.runningInfo {
            guard let rawPath = running.providerPaths[lookupKey], !rawPath.isEmpty else { return nil }
            return await Task.detached(priority: .userInitiated) {
                Self.resolveSandboxedProviderURL(rawPath, runtimeDir: runtimeDir)
            }.value
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: runtimeConfigURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "stopped-\(mtime)"
        let targetURL: URL?
        if cachedProviderPathsKey == cacheKey {
            targetURL = cachedProviderPaths[lookupKey]
        } else {
            let parsed = await Task.detached(priority: .userInitiated) {
                Self.parseProviderFilePaths(runtimeConfigURL: runtimeConfigURL, runtimeDir: runtimeDir)
            }.value
            cachedProviderPathsKey = cacheKey
            cachedProviderPaths = parsed
            targetURL = parsed[lookupKey]
        }
        guard let targetURL else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.verifyExistingRegularFileInsideRuntime(targetURL, runtimeDir: runtimeDir)
        }.value
    }

    func hasProviderFileAsync(for provider: ProviderInfo) async -> Bool {
        await resolveProviderFileURLAsync(for: provider) != nil
    }

    nonisolated private static func parseProviderFilePaths(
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
                guard case .mapping(let entry) = val,
                    case .scalar(.string(let rawPath)) = entry["path"],
                    let safeRel = MihomoDriver.sanitizedRelativeProviderPath(rawPath)
                else { continue }
                map["\(sectionKey)|\(name)"] = runtimeDir.appendingPathComponent(safeRel)
            }
        }
        return map
    }

    func readProviderContentAsync(
        for provider: ProviderInfo, maxBytes: Int = 512 * 1024
    ) async -> (text: String, isMonospaced: Bool)? {
        let format = provider.format
        let en = language == .english
        guard let resolvedURL = await resolveProviderFileURLAsync(for: provider) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.loadBoundedProviderContent(url: resolvedURL, format: format, maxBytes: maxBytes, english: en)
        }.value
    }

    func readSubscriptionPreviewAsync(
        id: UUID,
        context: SubscriptionPreviewContext? = nil,
        maxBytes: Int = 512 * 1024
    ) async -> (rawText: String, compiledText: String) {
        let en = language == .english
        let fileURL = storage.subscriptionFileURL(id: id)
        var effectiveSub = subscriptions.first { $0.id == id }
        if var sub = effectiveSub {
            if let enabledIDs = context?.enabledOverrideIDs { sub.enabledOverrideIDs = enabledIDs }
            if let inlineYAML = context?.inlineOverrideYAML { sub.inlineOverrideYAML = inlineYAML }
            if let ageKey = context?.ageIdentityKey {
                sub.ageIdentityKey = Self.normalizedNonEmpty(ageKey)
            }
            effectiveSub = sub
        }
        let settingsSnap = context?.settings ?? settings
        let directPayload: Data? = context?.replacementData ?? context?.replacementYAML.map { Data($0.utf8) }
        let globalIDs = context?.globalOverrideIDs ?? resolvedGlobalOverrideIDs
        let preloadedLibrary = context?.overrideLibrary
        let knownOverrideIDs = preloadedLibrary.map { Set($0.keys) } ?? Set(overrides.map(\.id))
        let orderedIDs: [UUID] =
            effectiveSub.map {
                orderedEnabledOverrideIDs(for: $0, globalIDs: globalIDs, knownIDs: knownOverrideIDs)
            } ?? []
        let effectiveSubSnap = effectiveSub
        let ageIdentityKey = effectiveSub?.ageIdentityKey
        let driverRef = driver
        let storageRef = storage

        return await Task.detached(priority: .userInitiated) {
            guard let sub = effectiveSubSnap else {
                let rawFallback =
                    Self.loadBoundedProviderContent(
                        url: fileURL, format: "yaml", maxBytes: maxBytes, english: en)?.text ?? ""
                return (rawFallback, en ? "# Subscription not found.\n" : "# 未找到该订阅。\n")
            }

            var overridesSnap: [String] = orderedIDs.map { oid in
                preloadedLibrary?[oid] ?? storageRef.readOverrideBody(id: oid)
            }
            if !sub.inlineOverrideYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                overridesSnap.append(sub.inlineOverrideYAML)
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

    nonisolated static func truncateUTF8Preview(_ text: String, maxBytes: Int, english: Bool) -> String {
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

    nonisolated static func loadBoundedProviderContent(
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

    @discardableResult
    func openSubscriptionFile(id: UUID, showErrorToast: Bool = true) -> String? {
        let url = storage.subscriptionFileURL(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return reportError(
                AppError.notFound(tr("未找到订阅源文件。", "Subscription source file not found.")),
                showToast: showErrorToast)
        }
        NSWorkspace.shared.open(url)
        return nil
    }

    @discardableResult
    func openProviderFileAsync(_ provider: ProviderInfo, showErrorToast: Bool = true) async -> String? {
        guard let url = await resolveProviderFileURLAsync(for: provider) else {
            return reportError(
                AppError.notFound(tr("未找到该集合的本地资源文件。", "Provider resource file not found.")),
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
