import ClashYuerHelperProtocol
import CryptoKit
import Darwin
import Foundation
import Security
import ServiceManagement
import Synchronization

enum HelperAuthorizationStatus: Equatable, Sendable {
    case notConfigured
    case notInstalled
    case needsApproval
    case enabled
    case error(String)
}

enum SystemServices {
    private static let developerIDLeafOID = "field.1.2.840.113635.100.6.1.13"
    private static let appleDevelopmentLeafOID = "field.1.2.840.113635.100.6.1.2"
    private static let localHelperBinaryPath =
        "/Library/PrivilegedHelperTools/\(HelperProductIdentity.serviceIdentifier)"
    private static let localLaunchDaemonPlistPath =
        "/Library/LaunchDaemons/\(HelperProductIdentity.serviceIdentifier).plist"
    private static let localHelperSupportDir = "/Library/Application Support/ClashYuerHelper"
    private static let localClientCDHashPath =
        "/Library/Application Support/ClashYuerHelper/local-client-cdhash"
    private static let localHelperSHA256Path =
        "/Library/Application Support/ClashYuerHelper/local-helper-sha256"

    private struct InstalledHelperFileCache: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t
        let sha256: String
        let cdHash: String?
    }

    private struct SelfCodeSignatureInfo: Sendable {
        let signedHelperRequirement: String?
        let appCDHash: String?
    }

    private static let installedHelperCache = Mutex<InstalledHelperFileCache?>(nil)

    // MARK: - Launch at Login (`SMAppService.mainApp`)

    @MainActor
    static func isLoginItemEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    @MainActor
    static func setLoginItemEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            if service.status == .notRegistered || service.status == .notFound {
                try service.register()
            }
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } else {
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
        }
    }

    // MARK: - Privileged Helper Signing & Local Identity (Single Strict Validation Pass `[5.3]`)

    private static let cachedSelfSignature: SelfCodeSignatureInfo = inspectSelfCodeSignature()

    private static func inspectSelfCodeSignature() -> SelfCodeSignatureInfo {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let values = info as? [String: Any],
            values[kSecCodeInfoIdentifier as String] as? String == HelperProductIdentity.clientIdentifier
        else {
            return SelfCodeSignatureInfo(signedHelperRequirement: nil, appCDHash: nil)
        }

        let flags = (values[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let hasRuntime = (flags & SecCodeSignatureFlags.runtime.rawValue) != 0
        let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let hasGetTaskAllow = (entitlements?["com.apple.security.get-task-allow"] as? Bool) == true

        let cdHash: String?
        if hasRuntime, !hasGetTaskAllow,
            let uniqueData = values[kSecCodeInfoUnique as String] as? Data,
            !uniqueData.isEmpty
        {
            cdHash = HexEncoding.lowercaseHex(uniqueData, count: uniqueData.count)
        } else {
            cdHash = nil
        }

        let noDebugClause = "!(entitlement[\"com.apple.security.get-task-allow\"] exists)"
        var signedReq: String?
        if hasRuntime, !hasGetTaskAllow,
            let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
            team.count == 10
        {
            if hasLeafOID(developerIDLeafOID, in: staticCode) {
                signedReq =
                    "anchor apple generic and identifier \"\(HelperProductIdentity.serviceIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[\(developerIDLeafOID)] exists and \(noDebugClause)"
            } else if hasLeafOID(appleDevelopmentLeafOID, in: staticCode) {
                signedReq =
                    "anchor apple generic and identifier \"\(HelperProductIdentity.serviceIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[\(appleDevelopmentLeafOID)] exists and \(noDebugClause)"
            }
        }
        return SelfCodeSignatureInfo(signedHelperRequirement: signedReq, appCDHash: cdHash)
    }

    /// Returns the Track 1 team-anchored code-signing requirement for the privileged Helper XPC peer (cached per process).
    static func helperServerSigningRequirement() -> String? {
        cachedSelfSignature.signedHelperRequirement
    }

    private static func hasLeafOID(_ oid: String, in staticCode: SecStaticCode) -> Bool {
        var req: SecRequirement?
        let expr = "anchor apple generic and certificate leaf[\(oid)] exists" as CFString
        guard SecRequirementCreateWithString(expr, [], &req) == errSecSuccess, let req else {
            return false
        }
        return SecStaticCodeCheckValidity(staticCode, [], req) == errSecSuccess
    }

    /// Returns the Track 2 local-install code-signing requirement pinning the exact verified CDHash
    /// of the root-owned Helper binary at `/Library/PrivilegedHelperTools/com.clashyuer.helper`.
    static func helperLocalServerSigningRequirement() -> String? {
        guard isLocalHelperInstalledAndMatching(),
            let helperCDHash = inspectInstalledHelperBinary()?.cdHash
        else { return nil }
        return
            "identifier \"\(HelperProductIdentity.serviceIdentifier)\" and cdhash H\"\(helperCDHash)\" and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
    }

    private static let cachedBundledHelperSHA256: String? = {
        guard let url = bundledHelperBinaryURL() else { return nil }
        return sha256Hex(ofFileAt: url)
    }()

    /// Returns the kernel-verified CDHash hex string of the running `com.clashyuer` app binary.
    static func currentAppCDHash() -> String? {
        cachedSelfSignature.appCDHash
    }

    static func bundledHelperBinaryURL() -> URL? {
        let candidate = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/HelperTools/ClashYuerHelper")
        guard FileManager.default.isExecutableFile(atPath: candidate.path) else { return nil }
        return candidate
    }

    static func canInstallLocalHelper() -> Bool {
        bundledHelperBinaryURL() != nil && currentAppCDHash() != nil
    }

    static func hasInstalledLocalHelperFiles() -> Bool {
        var st = stat()
        return lstat(localLaunchDaemonPlistPath, &st) == 0 || lstat(localHelperBinaryPath, &st) == 0
    }

    static func hasLegacyLocalHelperDaemonForSignedBuild() -> Bool {
        helperServerSigningRequirement() != nil && hasInstalledLocalHelperFiles()
    }

    private static func inspectInstalledHelperBinary() -> InstalledHelperFileCache? {
        var st = stat()
        guard lstat(localHelperBinaryPath, &st) == 0,
            (st.st_mode & S_IFMT) == S_IFREG,
            st.st_uid == 0,
            (st.st_mode & (S_IWGRP | S_IWOTH)) == 0,
            FileManager.default.isExecutableFile(atPath: localHelperBinaryPath)
        else {
            installedHelperCache.withLock { $0 = nil }
            return nil
        }

        if let cached = installedHelperCache.withLock({ $0 }),
            cached.dev == st.st_dev,
            cached.ino == st.st_ino,
            cached.mtimeSec == st.st_mtimespec.tv_sec,
            cached.mtimeNsec == st.st_mtimespec.tv_nsec,
            cached.size == st.st_size
        {
            return cached
        }

        let helperURL = URL(fileURLWithPath: localHelperBinaryPath)
        guard let sha = sha256Hex(ofFileAt: helperURL) else { return nil }
        let cdHash = staticCodeCDHash(
            at: helperURL, expectedIdentifier: HelperProductIdentity.serviceIdentifier)
        let entry = InstalledHelperFileCache(
            dev: st.st_dev,
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size,
            sha256: sha,
            cdHash: cdHash)
        installedHelperCache.withLock { $0 = entry }
        return entry
    }

    /// True when a local admin-installed `com.clashyuer.helper` LaunchDaemon is present,
    /// root-owned, and authorized for this exact app build's CDHash and bundled helper SHA-256.
    static func isLocalHelperInstalledAndMatching() -> Bool {
        guard let expectedCDHash = currentAppCDHash(),
            let expectedHelperSHA = cachedBundledHelperSHA256
                ?? bundledHelperBinaryURL().flatMap({ sha256Hex(ofFileAt: $0) }),
            isRootOwnedRegularFile(localLaunchDaemonPlistPath),
            let installedCDHash = readRootOwnedTrimmedFile(localClientCDHashPath),
            let installedHelperSHA = readRootOwnedTrimmedFile(localHelperSHA256Path),
            let inspected = inspectInstalledHelperBinary()
        else {
            return false
        }
        return installedCDHash.caseInsensitiveCompare(expectedCDHash) == .orderedSame
            && installedHelperSHA.caseInsensitiveCompare(expectedHelperSHA) == .orderedSame
            && inspected.sha256.caseInsensitiveCompare(expectedHelperSHA) == .orderedSame
    }

    // MARK: - Helper Registration (Dual-Track: SMAppService + Local Admin Prompt)

    static func helperStatusSnapshotAsync() async -> (
        status: HelperAuthorizationStatus,
        hasLegacyLocal: Bool,
        hasInstalledLocal: Bool
    ) {
        await Task.detached(priority: .utility) {
            let signedReq = helperServerSigningRequirement()
            let hasInstalledLocal = hasInstalledLocalHelperFiles()
            let hasLegacyLocal = signedReq != nil && hasInstalledLocal
            let status: HelperAuthorizationStatus
            if signedReq != nil {
                let plist = HelperProductIdentity.serviceIdentifier + ".plist"
                switch SMAppService.daemon(plistName: plist).status {
                case .enabled: status = .enabled
                case .requiresApproval: status = .needsApproval
                case .notRegistered, .notFound: status = .notInstalled
                @unknown default: status = .error("Unknown helper registration status.")
                }
            } else if isLocalHelperInstalledAndMatching() {
                status = .enabled
            } else {
                status = canInstallLocalHelper() ? .notInstalled : .notConfigured
            }
            return (status, hasLegacyLocal, hasInstalledLocal)
        }.value
    }

    @MainActor
    static func helperDaemonStatus() -> HelperAuthorizationStatus {
        if helperServerSigningRequirement() != nil {
            let plist = HelperProductIdentity.serviceIdentifier + ".plist"
            switch SMAppService.daemon(plistName: plist).status {
            case .enabled: return .enabled
            case .requiresApproval: return .needsApproval
            case .notRegistered, .notFound: return .notInstalled
            @unknown default: return .error("Unknown helper registration status.")
            }
        }
        if isLocalHelperInstalledAndMatching() {
            return .enabled
        }
        return canInstallLocalHelper() ? .notInstalled : .notConfigured
    }

    @MainActor
    static func registerHelperDaemon(forceReinstall: Bool = false) async -> HelperAuthorizationStatus {
        guard helperServerSigningRequirement() != nil else {
            return helperDaemonStatus()
        }
        let plist = HelperProductIdentity.serviceIdentifier + ".plist"
        let service = SMAppService.daemon(plistName: plist)
        do {
            if forceReinstall && (service.status == .enabled || service.status == .requiresApproval) {
                try await service.unregister()
            }
            if service.status == .notRegistered || service.status == .notFound {
                try service.register()
            }
            return helperDaemonStatus()
        } catch {
            return .error(error.localizedDescription)
        }
    }

    @MainActor
    static func authorizeHelperInteractive(
        english en: Bool,
        forceReinstall: Bool = false
    ) async -> (status: HelperAuthorizationStatus, cancelled: Bool) {
        if helperServerSigningRequirement() != nil {
            if hasInstalledLocalHelperFiles() {
                let cleanup = await uninstallLocalHelperWithAdminPrompt(english: en, isMigrationCleanup: true)
                if cleanup.cancelled {
                    return (helperDaemonStatus(), true)
                }
                if let err = cleanup.error {
                    return (.error(err), false)
                }
            }
            return (await registerHelperDaemon(forceReinstall: forceReinstall), false)
        }
        if !forceReinstall && isLocalHelperInstalledAndMatching() {
            return (.enabled, false)
        }
        let prep = await Task.detached(priority: .userInitiated) { () -> (URL, String, String)? in
            guard let helperURL = bundledHelperBinaryURL(),
                let appCDHash = currentAppCDHash(),
                let helperSHA = cachedBundledHelperSHA256 ?? sha256Hex(ofFileAt: helperURL),
                staticCodeCDHash(at: helperURL, expectedIdentifier: HelperProductIdentity.serviceIdentifier)
                    != nil
            else {
                return nil
            }
            return (helperURL, appCDHash, helperSHA)
        }.value
        guard let (helperURL, appCDHash, helperSHA) = prep else {
            return (.notConfigured, false)
        }
        return await installLocalHelperWithAdminPrompt(
            helperSourcePath: helperURL.path,
            appCDHash: appCDHash,
            helperSHA256: helperSHA,
            english: en)
    }

    typealias UninstallResult = (status: HelperAuthorizationStatus, cancelled: Bool, error: String?)

    @MainActor
    static func uninstallHelper(
        in state: AppState, remove: @MainActor (Bool) async -> UninstallResult = uninstallHelperInteractive
    ) async -> String? {
        guard !state.helperState.isBusy else { return nil }
        state.helperState.isBusy = true
        defer { state.helperState.isBusy = false }
        return await state.coreOps.settingsGate.withLockUncancellable {
            await state.coreOps.waitUntilIdle()
            guard !state.coreOps.isLocked, !state.isShuttingDown, !Task.isCancelled else {
                return CoreOperationCoordinator.abortedSyncError
            }
            let previous = state.coreState.runningInfo
            state.coreOps.pushStopRequest()
            let resumeGeneration = state.coreOps.stopGeneration &+ (previous?.tunEnabled == true ? 1 : 0)
            @MainActor func removeAfterCleanup() async throws -> Bool {
                defer { state.coreOps.popStopRequest() }
                if previous?.tunEnabled == true, let failure = await state.stopCore() {
                    throw AppError.helper(failure)
                }
                if let failure = await state.networkManager.cleanupAll() { throw AppError.helper(failure) }
                if SystemNetworkManager.hasResidualBaseline {
                    try await state.networkManager.restoreResidualOnLaunch(timeoutSeconds: 5)
                }
                guard !state.isShuttingDown, !Task.isCancelled else { return false }
                let result = await remove(state.language == .english)
                state.helperState.applyUpdatedStatus(result.status)
                if let error = result.error { throw AppError.helper(error) }
                return !result.cancelled
            }
            var failures: [String] = []
            do {
                if try await removeAfterCleanup() {
                    state.settings.systemProxy.enabled = false
                    state.settings.tunEnabled = false
                    state.coreOps.lastSyncedSettings.systemProxy.enabled = false
                    state.coreOps.lastSyncedSettings.tunEnabled = false
                    do { try await state.storage.saveStateConfirmed(state.persistableData) } catch {
                        state.saveData()
                        return state.reportError(error, showToast: false)
                    }
                    state.appendLog(.info, "Privileged Helper uninstalled.", source: "helper")
                    state.showToast(state.tr("特权助手已卸载", "Privileged Helper uninstalled."))
                    return nil
                }
            } catch { failures.append(error.localizedDescription) }
            if let previous, state.coreOps.stopGeneration == resumeGeneration,
                !state.isShuttingDown, !state.coreOps.stopRequested, !Task.isCancelled,
                state.selectedInstallationID == previous.installationID,
                state.selectedSubscriptionID == previous.subscriptionID
            {
                if let running = state.coreState.runningInfo {
                    do { try await state.syncNetworkBindings(for: running) } catch {
                        failures.append(error.localizedDescription)
                    }
                } else if previous.tunEnabled {
                    let ready = await state.ensureHelperReady(
                        featureZh: "TUN", featureEn: "TUN", interactive: false)
                    if !ready {
                        failures.append(
                            state.tr(
                                "特权助手不可用，未能恢复 TUN。", "The helper is unavailable. TUN could not be restored."))
                    } else if state.coreOps.stopGeneration == resumeGeneration, !state.coreOps.isLocked,
                        state.selectedInstallationID == previous.installationID,
                        state.selectedSubscriptionID == previous.subscriptionID, !state.coreState.isRunning,
                        let error = await state.startCore(showErrorToast: false)
                    {
                        failures.append(error)
                    }
                }
            }
            guard !failures.isEmpty else { return nil }
            return state.reportError(AppError.helper(failures.joined(separator: "\n")), showToast: false)
        }
    }

    @MainActor
    private static func uninstallHelperInteractive(english en: Bool) async -> UninstallResult {
        if hasInstalledLocalHelperFiles() {
            let local = await uninstallLocalHelperWithAdminPrompt(english: en, isMigrationCleanup: false)
            if local.cancelled || local.error != nil {
                return (helperDaemonStatus(), local.cancelled, local.error)
            }
        }
        if helperServerSigningRequirement() != nil {
            let service = SMAppService.daemon(plistName: HelperProductIdentity.serviceIdentifier + ".plist")
            if service.status == .enabled || service.status == .requiresApproval {
                do { try await service.unregister() } catch {
                    return (helperDaemonStatus(), false, error.localizedDescription)
                }
            }
        }
        installedHelperCache.withLock { $0 = nil }
        return (helperDaemonStatus(), false, nil)
    }

    @MainActor
    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - Local Admin Installer & Uninstaller

    private static func installLocalHelperWithAdminPrompt(
        helperSourcePath: String,
        appCDHash: String,
        helperSHA256: String,
        english en: Bool
    ) async -> (status: HelperAuthorizationStatus, cancelled: Bool) {
        let prompt =
            en
            ? "ClashYuer needs administrator privileges to install its Privileged Helper for System Proxy and TUN."
            : "ClashYuer 需要管理员权限以安装并启用后台特权服务（用于系统代理与 TUN 虚拟网卡）。"

        let plistContent = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>\(HelperProductIdentity.serviceIdentifier)</string>
                <key>MachServices</key>
                <dict>
                    <key>\(HelperProductIdentity.serviceIdentifier)</key>
                    <true/>
                </dict>
                <key>ProgramArguments</key>
                <array>
                    <string>\(localHelperBinaryPath)</string>
                </array>
                <key>EnablePressuredExit</key>
                <true/>
                <key>RunAtLoad</key>
                <false/>
            </dict>
            </plist>
            """

        let scriptBody = """
            set -eu
            umask 022
            for p in /Library/PrivilegedHelperTools /Library/LaunchDaemons '\(localHelperSupportDir)' '\(localHelperBinaryPath)' '\(localLaunchDaemonPlistPath)' '\(localClientCDHashPath)' '\(localHelperSHA256Path)' '\(localHelperSupportDir)/baseline.json'; do
              if [ -L "$p" ]; then
                echo "Refusing symlink at privileged path: $p" >&2
                exit 1
              fi
            done
            /bin/mkdir -p /Library/PrivilegedHelperTools /Library/LaunchDaemons '\(localHelperSupportDir)'
            /usr/sbin/chown root:wheel '\(localHelperSupportDir)'
            /bin/chmod 755 '\(localHelperSupportDir)'
            STAGING_TMP="$(/usr/bin/mktemp '\(localHelperSupportDir)/.helper-staging.XXXXXX')"
            /bin/cp -f '\(shellSingleQuoteEscape(helperSourcePath))' "$STAGING_TMP"
            /usr/sbin/chown root:wheel "$STAGING_TMP"
            /bin/chmod 755 "$STAGING_TMP"
            ACTUAL_SHA="$(/usr/bin/shasum -a 256 "$STAGING_TMP" | /usr/bin/awk '{print $1}')"
            if [ "$ACTUAL_SHA" != '\(helperSHA256)' ]; then
              /bin/rm -f "$STAGING_TMP"
              echo 'Helper binary SHA-256 mismatch during root verification.' >&2
              exit 1
            fi
            /bin/mv -f "$STAGING_TMP" '\(localHelperBinaryPath)'
            PLIST_TMP="$(/usr/bin/mktemp '\(localHelperSupportDir)/.plist.XXXXXX')"
            /bin/cat > "$PLIST_TMP" <<'PLISTEOF'
            \(plistContent)
            PLISTEOF
            /usr/sbin/chown root:wheel "$PLIST_TMP"
            /bin/chmod 644 "$PLIST_TMP"
            /bin/mv -f "$PLIST_TMP" '\(localLaunchDaemonPlistPath)'
            CDHASH_TMP="$(/usr/bin/mktemp '\(localHelperSupportDir)/.cdhash.XXXXXX')"
            /usr/bin/printf '%s\\n' '\(appCDHash)' > "$CDHASH_TMP"
            /usr/sbin/chown root:wheel "$CDHASH_TMP"
            /bin/chmod 644 "$CDHASH_TMP"
            /bin/mv -f "$CDHASH_TMP" '\(localClientCDHashPath)'
            SHA_TMP="$(/usr/bin/mktemp '\(localHelperSupportDir)/.sha.XXXXXX')"
            /usr/bin/printf '%s\\n' '\(helperSHA256)' > "$SHA_TMP"
            /usr/sbin/chown root:wheel "$SHA_TMP"
            /bin/chmod 644 "$SHA_TMP"
            /bin/mv -f "$SHA_TMP" '\(localHelperSHA256Path)'
            /bin/launchctl bootout system/\(HelperProductIdentity.serviceIdentifier) >/dev/null 2>&1 || true
            /bin/launchctl enable system/\(HelperProductIdentity.serviceIdentifier) >/dev/null 2>&1 || true
            BOOTSTRAPPED=0
            for attempt in 1 2 3 4 5; do
              if /bin/launchctl bootstrap system '\(localLaunchDaemonPlistPath)'; then
                BOOTSTRAPPED=1
                break
              fi
              /bin/sleep 0.3
            done
            if [ "$BOOTSTRAPPED" -ne 1 ]; then
              echo 'launchctl bootstrap failed after retries.' >&2
              exit 1
            fi
            """

        let result = await runAdminShellScript(scriptBody, prompt: prompt)
        installedHelperCache.withLock { $0 = nil }
        if result.exitCode == 0 {
            let refreshed = await helperStatusSnapshotAsync().status
            if refreshed == .enabled {
                return (.enabled, false)
            }
            return (.error(en ? "Helper installed but did not validate." : "特权服务安装后校验未通过。"), false)
        }

        if isAdminPromptCancelled(result.stderr) {
            let current = await helperStatusSnapshotAsync().status
            return (current, true)
        }
        let msg =
            result.stderr.isEmpty
            ? (en ? "Administrator authorization failed." : "管理员授权失败。")
            : result.stderr
        return (.error(msg), false)
    }

    private static func uninstallLocalHelperWithAdminPrompt(
        english en: Bool,
        isMigrationCleanup: Bool
    ) async -> (cancelled: Bool, error: String?) {
        let prompt: String
        if isMigrationCleanup {
            prompt =
                en
                ? "ClashYuer needs administrator privileges to remove the legacy local Privileged Helper before enabling the signed system service."
                : "ClashYuer 需要管理员权限清理旧版开发签名特权助手，以便切换到正式系统服务。"
        } else {
            prompt =
                en
                ? "ClashYuer needs administrator privileges to uninstall its Privileged Helper."
                : "ClashYuer 需要管理员权限以卸载后台特权助手。"
        }

        let scriptBody = """
            set -eu
            for p in '\(localHelperBinaryPath)' '\(localLaunchDaemonPlistPath)' '\(localHelperSupportDir)'; do
              if [ -L "$p" ]; then
                echo "Refusing symlink at privileged path: $p" >&2
                exit 1
              fi
            done
            /bin/launchctl bootout system/\(HelperProductIdentity.serviceIdentifier) >/dev/null 2>&1 || true
            /bin/rm -f '\(localLaunchDaemonPlistPath)' '\(localHelperBinaryPath)' '\(localClientCDHashPath)' '\(localHelperSHA256Path)'
            if [ ! -f '\(localHelperSupportDir)/baseline.json' ]; then
              /bin/rm -rf '\(localHelperSupportDir)'
            fi
            """

        let result = await runAdminShellScript(scriptBody, prompt: prompt)
        installedHelperCache.withLock { $0 = nil }
        if result.exitCode == 0 {
            return (false, nil)
        }
        if isAdminPromptCancelled(result.stderr) {
            return (true, nil)
        }
        let msg =
            result.stderr.isEmpty
            ? (en ? "Failed to uninstall Privileged Helper." : "卸载特权助手失败。")
            : result.stderr
        return (false, msg)
    }

    private static func isAdminPromptCancelled(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("-128") || lowered.contains("user canceled") || lowered.contains("用户已取消")
    }

    private static func runAdminShellScript(_ scriptBody: String, prompt: String) async -> (
        exitCode: Int32, stderr: String
    ) {
        let encodedScript = Data(scriptBody.utf8).base64EncodedString()
        let appleScript =
            "do shell script \"/bin/echo '\(encodedScript)' | /usr/bin/base64 -D | /bin/sh\" with prompt \"\(appleScriptEscape(prompt))\" with administrator privileges\n"

        do {
            let output = try await SubprocessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/osascript"),
                arguments: ["-"],
                stdinData: Data(appleScript.utf8),
                timeoutSeconds: 180)
            let errStr = String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            return (output.exitCode, errStr)
        } catch is CancellationError {
            return (-128, "user canceled")
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    private static func staticCodeCDHash(at url: URL, expectedIdentifier: String) -> String? {
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
            SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSStrictValidate), nil)
                == errSecSuccess,
            SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let values = info as? [String: Any],
            values[kSecCodeInfoIdentifier as String] as? String == expectedIdentifier,
            let flags = values[kSecCodeInfoFlags as String] as? UInt32,
            (flags & SecCodeSignatureFlags.runtime.rawValue) != 0,
            let uniqueData = values[kSecCodeInfoUnique as String] as? Data,
            !uniqueData.isEmpty
        else { return nil }
        return HexEncoding.lowercaseHex(uniqueData, count: uniqueData.count)
    }

    private static func isRootOwnedRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == 0 && (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }

    private static func readRootOwnedTrimmedFile(_ path: String) -> String? {
        SafeFileIO.readTrimmedUTF8(
            atPath: path,
            maxBytes: 4096,
            requireRootOwnership: true,
            forbidGroupOtherWrite: true)
    }

    private static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return HexEncoding.lowercaseHex(SHA256.hash(data: data), count: 32)
    }

    private static func shellSingleQuoteEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "'\\''")
    }

    private static func appleScriptEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
