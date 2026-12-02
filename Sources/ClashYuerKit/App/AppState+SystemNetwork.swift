import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Network
import Synchronization

extension AppState {
    // MARK: - Privileged Helper, System Proxy, PAC, TUN & Network Path Monitoring

    func refreshHelperStatus() {
        Task { @MainActor [weak self] in
            let snap = await SystemServices.helperStatusSnapshotAsync()
            guard let self, !self.isShuttingDown else { return }
            self.helperAuthStatus = snap.status
            self.hasLegacyLocalHelperDaemon = snap.hasLegacyLocal
            self.hasInstalledLocalHelper = snap.hasInstalledLocal
        }
    }

    func authorizeHelperInteractive(anchorWindow: NSWindow? = nil) async {
        guard !isHelperAuthBusy else { return }
        let wasRunningCore = coreState.isRunning || coreOps.isLocked
        let wasTunPreferred = tunEnabledPreference
        let ready = await ensureHelperReady(
            featureZh: "特权助手",
            featureEn: "Privileged Helper",
            interactive: true,
            forceReauthorizeIfEnabled: true,
            anchorWindow: anchorWindow)
        guard ready, !isShuttingDown, !coreOps.stopRequested else { return }
        if wasRunningCore && wasTunPreferred {
            _ = await performCoreStartOrSync(skipIfUnchanged: false, showErrorToast: false)
        } else if let info = coreState.runningInfo {
            await syncNetworkBindings(for: info)
        }
    }

    @discardableResult
    func uninstallHelperInteractive() async -> String? {
        guard !isHelperAuthBusy else { return nil }
        isHelperAuthBusy = true
        defer { isHelperAuthBusy = false }

        await coreOps.waitUntilIdle()
        if coreState.runningInfo?.tunEnabled == true { await stopCore() }
        await networkManager.cleanupAll()
        try? await networkManager.restoreResidualOnLaunch(timeoutSeconds: 5)
        systemProxySettings.enabled = false
        tunEnabledPreference = false
        lastSyncedCoreSettings = settings
        saveData()

        let result = await SystemServices.uninstallHelperInteractive(english: language == .english)
        helperAuthStatus = result.status
        hasLegacyLocalHelperDaemon = SystemServices.hasLegacyLocalHelperDaemonForSignedBuild()
        hasInstalledLocalHelper = SystemServices.hasInstalledLocalHelperFiles()

        if result.cancelled { return nil }
        if let err = result.error {
            appendLog(.error, "Helper uninstall failed: \(err)", source: "helper")
            return reportError(AppError.helper(err), showToast: false)
        }
        appendLog(.info, "Privileged Helper uninstalled.", source: "helper")
        showToast(tr("特权助手已卸载", "Privileged Helper uninstalled."))
        return nil
    }

    @discardableResult
    func ensureHelperReady(
        featureZh: String,
        featureEn: String,
        interactive: Bool = true,
        forceReauthorizeIfEnabled: Bool = false,
        anchorWindow: NSWindow? = nil
    ) async -> Bool {
        if let override = helperReadyOverrideForTesting { return override }
        let snap = await SystemServices.helperStatusSnapshotAsync()
        helperAuthStatus = snap.status
        hasLegacyLocalHelperDaemon = snap.hasLegacyLocal
        hasInstalledLocalHelper = snap.hasInstalledLocal
        let en = language == .english
        let featureName = en ? featureEn : featureZh

        var needsProtocolUpgradeReinstall = forceReauthorizeIfEnabled && helperAuthStatus == .enabled
        if !needsProtocolUpgradeReinstall && helperAuthStatus == .enabled && !hasLegacyLocalHelperDaemon {
            do {
                _ = try await networkManager.helperStatus()
            } catch let err as AppError where err.isHelperProtocolMismatch {
                if interactive {
                    needsProtocolUpgradeReinstall = true
                } else {
                    appendLog(
                        .warning,
                        "Privileged Helper protocol mismatch detected during non-interactive check; re-authorization required.",
                        source: "helper")
                    return false
                }
            } catch {}
        }

        if interactive,
            helperAuthStatus == .notInstalled || hasLegacyLocalHelperDaemon || needsProtocolUpgradeReinstall
        {
            guard !isHelperAuthBusy else { return false }
            isHelperAuthBusy = true
            defer { isHelperAuthBusy = false }
            let (updated, cancelled) = await SystemServices.authorizeHelperInteractive(
                english: en, forceReinstall: needsProtocolUpgradeReinstall)
            helperAuthStatus = updated
            hasLegacyLocalHelperDaemon = SystemServices.hasLegacyLocalHelperDaemonForSignedBuild()
            hasInstalledLocalHelper = SystemServices.hasInstalledLocalHelperFiles()
            if cancelled {
                appendLog(.info, "Privileged Helper authorization cancelled by user.", source: "helper")
                return false
            }
            if updated == .enabled {
                lastError = nil
                lastHelperPrompt = nil
                appendLog(.info, "Privileged Helper authorized.", source: "helper")
                showToast(tr("特权助手授权成功", "Privileged Helper authorized."))
                return true
            }
            if case .error(let detail) = updated {
                appendLog(.error, "Privileged Helper authorization failed: \(detail)", source: "helper")
            }
        }

        switch helperAuthStatus {
        case .enabled:
            lastHelperPrompt = nil
            return true
        case .notInstalled:
            lastError = tr("后台特权服务尚未安装。", "Privileged Helper is not installed.")
            if interactive {
                presentHelperPrompt(
                    .error(
                        title: tr("特权服务未完成授权", "Authorization Incomplete"),
                        message: tr(
                            "未能完成后台特权服务安装，无法启用\(featureName)。",
                            "Could not install the Privileged Helper to enable \(featureName).")),
                    anchorWindow: anchorWindow)
            }
            return false
        case .needsApproval:
            lastError = tr(
                "请在「系统设置 → 通用 → 登录项与扩展」中允许 ClashYuer 后再启用\(featureName)。",
                "Allow ClashYuer in System Settings → Login Items & Extensions to enable \(featureName).")
            if interactive {
                presentHelperPrompt(.needsApproval(featureName: featureName), anchorWindow: anchorWindow)
            }
            return false
        case .notConfigured:
            lastError = tr("当前运行环境缺少内置特权助手组件。", "Privileged Helper binary is unavailable in this build.")
            if interactive {
                presentHelperPrompt(.unsignedBuild(featureName: featureName), anchorWindow: anchorWindow)
            }
            return false
        case .error(let detail):
            lastError = detail
            if interactive {
                presentHelperPrompt(
                    .error(title: tr("特权服务授权失败", "Helper Authorization Failed"), message: detail),
                    anchorWindow: anchorWindow)
            }
            return false
        }
    }

    func dismissActiveHelperPrompt() {
        activeHelperPrompt = nil
    }

    func presentHelperPrompt(_ prompt: HelperPrompt, anchorWindow: NSWindow? = nil) {
        lastHelperPrompt = prompt
        if statusToastStyle == .error { dismissToast() }
        guard !Self.isRunningUnderXCTest || helperPromptPresenter != nil else { return }
        guard activeHelperPrompt == nil else { return }

        let alertStyle: NSAlert.Style
        let title: String
        let message: String
        let primaryTitle: String
        let secondaryTitle: String?
        let onPrimary: @MainActor () -> Void

        switch prompt {
        case .needsApproval(let featureName):
            alertStyle = .informational
            title = tr("需要允许后台特权服务", "Background Service Approval Required")
            message = tr(
                "请在「系统设置 → 通用 → 登录项与扩展」中允许 ClashYuer，完成后即可启用\(featureName)。",
                "Allow ClashYuer in System Settings → General → Login Items & Extensions to enable \(featureName)."
            )
            primaryTitle = tr("打开系统设置", "Open System Settings")
            secondaryTitle = tr("取消", "Cancel")
            onPrimary = { SystemServices.openLoginItemsSettings() }
        case .unsignedBuild(let featureName):
            alertStyle = .informational
            title = tr("无法启用\(featureName)", "Cannot Enable \(featureName)")
            message = tr(
                "当前运行包缺少内置特权助手组件（ClashYuerHelper）。请运行完整打包后的 ClashYuer.app 以启用\(featureName)。",
                "The bundled Privileged Helper binary is missing from this application bundle. Please run the packaged ClashYuer.app to enable \(featureName)."
            )
            primaryTitle = tr("好", "OK")
            secondaryTitle = nil
            onPrimary = {}
        case .error(let errTitle, let errMessage):
            alertStyle = .warning
            title = errTitle
            message = errMessage
            primaryTitle = tr("好", "OK")
            secondaryTitle = nil
            onPrimary = {}
        }

        let presentation = HelperPromptPresentation(
            alertStyle: alertStyle,
            title: title,
            message: message,
            primaryTitle: primaryTitle,
            secondaryTitle: secondaryTitle,
            anchorWindow: anchorWindow,
            onPrimary: onPrimary)
        if let helperPromptPresenter {
            helperPromptPresenter(presentation)
        } else {
            activeHelperPrompt = presentation
        }
    }

    @discardableResult
    func restoreSystemNetwork(showErrorToast: Bool = true, showSuccessToast: Bool = true) async -> String? {
        guard !isNetworkRecoveryBusy else { return nil }
        guard !coreOps.isLocked else {
            return reportError(
                AppError.coreProcessFailed(
                    tr("内核正在切换状态，请稍后再试。", "Core is currently changing state. Please try again in a moment.")),
                showToast: showErrorToast)
        }
        isNetworkRecoveryBusy = true
        defer { isNetworkRecoveryBusy = false }

        if coreState.runningInfo?.tunEnabled == true { await stopCore() }
        lastError = nil
        do {
            try await networkManager.restoreAll()
            systemProxySettings.enabled = false
            lastSyncedCoreSettings.systemProxy.enabled = false
            saveData()
            appendLog(.info, "System network settings restored.", source: "helper")
            if showSuccessToast { showToast(tr("系统网络已恢复", "System network restored.")) }
            return nil
        } catch {
            return reportError(error, showToast: showErrorToast)
        }
    }

    func syncNetworkBindings(for info: RunningCoreInfo) async {
        if systemProxySettings.enabled {
            if !info.listeners.hasProxyListener {
                systemProxySettings.enabled = false
                saveData()
                await networkManager.clearSystemProxy()
                appendLog(
                    .info, "System proxy disabled because no HTTP, SOCKS, or Mixed listener is enabled.")
            } else {
                do {
                    try await networkManager.applySystemProxy(
                        settings: systemProxySettings, listeners: info.listeners)
                } catch {
                    systemProxySettings.enabled = false
                    saveData()
                    await networkManager.clearSystemProxy()
                    appendLog(
                        .warning, "System proxy disabled after apply failure: \(error.localizedDescription)")
                    showToast(
                        tr(
                            "系统代理已自动关闭：\(error.localizedDescription)",
                            "System proxy disabled: \(error.localizedDescription)"),
                        style: .error)
                }
            }
        } else {
            await networkManager.clearSystemProxy()
        }
        await networkManager.applyAutoDNSIfNeeded(
            enabled: tunSettings.autoDNS,
            allowed: info.autoDNSAllowed,
            dnsServers: info.tunDNSServers)
    }

    func setSystemProxyEnabled(_ enabled: Bool) async {
        guard !systemProxyOperationInFlight else { return }
        systemProxyOperationInFlight = true
        defer { systemProxyOperationInFlight = false }

        if enabled {
            let listeners = coreState.runningInfo?.listeners ?? proxySettings.listeners
            guard listeners.hasProxyListener else {
                showToast(
                    tr(
                        "请先在通用设置中启用混合、HTTP 或 SOCKS 入站端口。",
                        "Enable at least one Mixed, HTTP, or SOCKS port in General Settings first."),
                    style: .warning)
                return
            }
            guard await ensureHelperReady(featureZh: "系统代理", featureEn: "System Proxy", interactive: true)
            else {
                return
            }
        }

        let previous = systemProxySettings.enabled
        systemProxySettings.enabled = enabled
        saveData()
        guard let info = coreState.runningInfo else {
            lastSyncedCoreSettings.systemProxy.enabled = enabled
            if enabled {
                showToast(
                    t("ui.savedPendingCore", fallback: "Saved. Will apply when core starts."), style: .info)
            } else {
                await networkManager.clearSystemProxy()
            }
            return
        }
        do {
            try await networkManager.applySystemProxy(
                settings: systemProxySettings, listeners: info.listeners)
            lastSyncedCoreSettings.systemProxy.enabled = enabled
        } catch {
            systemProxySettings.enabled = previous
            lastSyncedCoreSettings.systemProxy.enabled = previous
            saveData()
            reportError(error, showToast: false)
            let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            presentHelperPrompt(.error(title: tr("无法启用系统代理", "System Proxy Failed"), message: raw))
        }
    }

    func savePACScript(_ template: String) async throws {
        let listeners = coreState.runningInfo?.listeners ?? proxySettings.listeners
        let rendered = PACServer.render(template: template, listeners: listeners)
        try Task.checkCancellation()
        try PACServer.validate(script: rendered)
        let previousTemplate = storage.readPACScript()
        try await storage.writePACScriptAsync(template)
        if coreState.isRunning && systemProxySettings.enabled && systemProxySettings.mode == .pac
            && listeners.hasProxyListener
        {
            do {
                try await networkManager.reloadPAC(
                    listeners: listeners, bypass: [], skipValidation: true, forceCacheBust: false)
            } catch {
                try? await storage.writePACScriptAsync(previousTemplate)
                _ = try? await networkManager.reloadPAC(
                    listeners: listeners, bypass: [], skipValidation: true, forceCacheBust: false)
                throw error
            }
        }
        appendLog(.info, "PAC script validated and saved.")
    }

    func setTunEnabled(_ enabled: Bool) async {
        guard !coreOps.isTunToggleInFlight else { return }
        coreOps.isTunToggleInFlight = true
        defer { coreOps.isTunToggleInFlight = false }

        if enabled {
            guard await ensureHelperReady(featureZh: "TUN", featureEn: "TUN", interactive: true) else {
                return
            }
        }
        if coreOps.isLocked { await coreOps.waitUntilIdle(timeout: .seconds(6)) }
        guard !isShuttingDown, !coreOps.stopRequested else { return }

        let previous = tunEnabledPreference
        let willPresentTunAlertOnFailure = enabled && !previous
        tunEnabledPreference = enabled
        saveData()
        if coreState.isRunning || coreOps.isLocked {
            let syncErr = await syncRunningCoreIfNeeded(showErrorToast: !willPresentTunAlertOnFailure)
            if let info = coreState.runningInfo, info.tunEnabled != enabled {
                tunEnabledPreference = previous
                saveData()
                if willPresentTunAlertOnFailure,
                    let syncErr, !syncErr.isEmpty, syncErr != CoreOperationCoordinator.abortedSyncError
                {
                    presentTunEnableFailedPrompt(errText: syncErr, restoredNormalProxy: true)
                }
            } else if !isShuttingDown, !Task.isCancelled, case .failed(let failMsg) = coreState {
                let errText: String? = syncErr ?? (failMsg.isEmpty ? lastError : failMsg)
                if willPresentTunAlertOnFailure {
                    tunEnabledPreference = previous
                    saveData()
                    let restoreErr = await performCoreStartOrSync(
                        skipIfUnchanged: false, showErrorToast: false)
                    presentTunEnableFailedPrompt(
                        errText: errText,
                        restoredNormalProxy: restoreErr == nil && coreState.isRunning)
                }
            }
        } else {
            lastSyncedCoreSettings.tunEnabled = tunEnabledPreference
            if enabled {
                showToast(
                    t("ui.savedPendingCore", fallback: "Saved. Will apply when core starts."), style: .info)
            }
        }
    }

    private func presentTunEnableFailedPrompt(errText: String?, restoredNormalProxy: Bool) {
        let isConflict =
            errText.map {
                $0.localizedCaseInsensitiveContains("already present")
                    || $0.localizedCaseInsensitiveContains("resourceOccupied")
                    || $0.localizedCaseInsensitiveContains("tunnel interface")
            } ?? false
        let friendlyMsg: String
        if isConflict {
            friendlyMsg =
                restoredNormalProxy
                ? tr(
                    "检测到其他代理或 VPN 的 TUN 虚拟网卡正在运行，请先关闭后再启用。已自动恢复常规代理运行。",
                    "Another proxy or VPN TUN interface is already active. Please disable it first. Restored normal proxy mode."
                )
                : tr(
                    "检测到其他代理或 VPN 的 TUN 虚拟网卡正在运行，请先关闭后再启用。",
                    "Another proxy or VPN TUN interface is already active. Please disable it first.")
        } else {
            let base = errText ?? tr("未知错误", "Unknown error")
            friendlyMsg =
                restoredNormalProxy
                ? tr("\(base)，已自动恢复常规代理运行。", "\(base). Restored normal proxy mode.")
                : base
        }
        presentHelperPrompt(.error(title: tr("无法启用 TUN", "Failed to Enable TUN"), message: friendlyMsg))
    }

    func installWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.rescheduleSubscriptionTimerIfActive()
                guard self.coreState.isRunning else { return }
                self.updateTelemetryStreams(forceRestart: true)
                if self.isPopoverVisible { await self.refreshProxyGroups() }
                guard let latestInfo = self.coreState.runningInfo else { return }
                await self.reapplyActiveNetworkBindings(for: latestInfo)
            }
        }
    }

    private nonisolated static func activePhysicalAddressesDigest() -> String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return "" }
        defer { freeifaddrs(head) }
        var items: [String] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let entry = p.pointee
            cur = entry.ifa_next
            let flags = Int32(entry.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                (flags & IFF_LOOPBACK) == 0,
                (flags & IFF_POINTOPOINT) == 0,
                let namePtr = entry.ifa_name,
                let addr = entry.ifa_addr
            else { continue }
            let name = String(cString: namePtr)
            if VirtualInterfaceFilter.isExcludedBSDName(name) { continue }
            let family = Int32(addr.pointee.sa_family)
            let saLen = Int(addr.pointee.sa_len)
            if family == AF_INET, saLen >= MemoryLayout<sockaddr_in>.size {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(INET_ADDRSTRLEN)) { buf in
                    guard let base = buf.baseAddress,
                        inet_ntop(AF_INET, &sin, base, socklen_t(INET_ADDRSTRLEN)) != nil
                    else { return }
                    items.append("\(name):v4:\(String(cString: base))")
                }
            } else if family == AF_INET6, saLen >= MemoryLayout<sockaddr_in6>.size {
                let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let raw = withUnsafeBytes(of: sin6) { UInt128(bigEndian: $0.loadUnaligned(as: UInt128.self)) }
                let v6 = TunIPv6Address(raw)
                if v6.isGlobalUnicast { items.append("\(name):v6:\(v6.text)") }
            }
        }
        items.sort()
        return items.joined(separator: ",")
    }

    func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil, !isShuttingDown else { return }
        let monitor = NWPathMonitor()
        struct PathGateState {
            var isFirstSatisfiedCallback = true
            var sawUnsatisfiedTransition = false
        }
        let pathGate = Mutex(PathGateState())
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else {
                pathGate.withLock {
                    $0.isFirstSatisfiedCallback = false
                    $0.sawUnsatisfiedTransition = true
                }
                Task { @MainActor [weak self] in
                    self?.pathDebounceTask?.cancel()
                    self?.pathDebounceTask = nil
                }
                return
            }
            let (isInitial, recoveringFromUnsatisfied) = pathGate.withLock { s -> (Bool, Bool) in
                let pair = (s.isFirstSatisfiedCallback, s.sawUnsatisfiedTransition)
                s.isFirstSatisfiedCallback = false
                s.sawUnsatisfiedTransition = false
                return pair
            }
            let interfaces = path.availableInterfaces
                .filter { !VirtualInterfaceFilter.isExcludedBSDName($0.name) }
                .map { "\($0.name):\($0.type)" }
                .sorted()
                .joined(separator: ",")
            let gateways = path.gateways.map { "\($0)" }.sorted().joined(separator: ",")
            let fingerprint =
                "\(path.status)|v4=\(path.supportsIPv4)|v6=\(path.supportsIPv6)|if=\(interfaces)|gw=\(gateways)|ip=\(Self.activePhysicalAddressesDigest())"
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown, self.coreState.isRunning else { return }
                if isInitial && self.lastNetworkPathFingerprint == nil {
                    self.lastNetworkPathFingerprint = fingerprint
                    return
                }
                guard self.lastNetworkPathFingerprint != fingerprint || recoveringFromUnsatisfied else {
                    return
                }
                self.lastNetworkPathFingerprint = fingerprint
                self.pathDebounceTask?.cancel()
                self.pathDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, let self, !self.isShuttingDown,
                        let info = self.coreState.runningInfo
                    else { return }
                    if info.tunEnabled {
                        let ipv6Now = await Task.detached(priority: .utility) {
                            MihomoTunIPv6.available()
                        }.value
                        guard !Task.isCancelled, !self.isShuttingDown else { return }
                        if let prev = self.lastObservedTunIPv6Available, prev != ipv6Now {
                            self.lastObservedTunIPv6Available = ipv6Now
                            _ = await self.syncRunningCoreIfNeeded(showErrorToast: false)
                            return
                        }
                        self.lastObservedTunIPv6Available = ipv6Now
                    }
                    await self.reapplyActiveNetworkBindings(for: info)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.clashyuer.netpath", qos: .utility))
        pathMonitor = monitor
    }

    func stopNetworkPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        lastNetworkPathFingerprint = nil
    }

    func reapplyActiveNetworkBindings(for info: RunningCoreInfo) async {
        if info.tunEnabled { await networkManager.reapplyActiveTunRoutesIfNeeded() }
        if systemProxySettings.enabled && info.listeners.hasProxyListener {
            do {
                try await networkManager.applySystemProxy(
                    settings: systemProxySettings, listeners: info.listeners)
            } catch {
                appendLog(
                    .warning,
                    "Failed to re-apply system proxy on network change: \(error.localizedDescription)",
                    source: "helper")
            }
        }
        if tunSettings.autoDNS && info.autoDNSAllowed {
            await networkManager.applyAutoDNSIfNeeded(
                enabled: true, allowed: true, dnsServers: info.tunDNSServers)
        }
    }
}
