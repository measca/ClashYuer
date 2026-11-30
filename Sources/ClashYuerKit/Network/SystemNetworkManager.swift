import ClashYuerHelperProtocol
import Foundation

/// Coordinates macOS system proxy (Manual or local PAC server), automatic DNS, TUN FD handoff,
/// and core crash-cleanup registration via `HelperClient`.
///
/// Crucially keeps a lightweight XPC lease open whenever System Proxy (Manual or in-process PAC),
/// Auto-DNS, TUN, or a registered TUN core is active so `ClashYuerHelper` immediately restores
/// `SCPreferences` if `ClashYuer.app` crashes or is force-killed (`[1.1]`).
public actor SystemNetworkManager {
    private let gate = AsyncSerialGate()
    private let helper: HelperClient
    private let pacServer: PACServer
    private let storage: AppStorage
    private let onHelperLog: (@Sendable (LogLevel, String) -> Void)?

    private var activeTunSessionID: UUID?
    private var registeredCorePID: Int32?
    private var proxyApplied = false
    private var appliedProxyMode: ProxyMode?
    private var dnsApplied = false
    private var lastLeaseEpoch: UInt64 = 0

    public init(
        helper: HelperClient = HelperClient(),
        pacServer: PACServer = PACServer(),
        storage: AppStorage,
        onHelperLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) {
        self.helper = helper
        self.pacServer = pacServer
        self.storage = storage
        self.onHelperLog = onHelperLog
    }

    public func applySystemProxy(settings: SystemProxySettings, listeners: ListenerSettings) async throws {
        try await gate.withLock {
            try await self._applySystemProxy(settings: settings, listeners: listeners)
        }
    }

    private func _applySystemProxy(settings: SystemProxySettings, listeners: ListenerSettings) async throws {
        guard settings.enabled else {
            await _clearSystemProxy(timeoutSeconds: 10, force: false)
            return
        }
        guard listeners.hasProxyListener else {
            await pacServer.stop()
            throw AppError.notConfigured(
                "Enable at least one HTTP, SOCKS, or Mixed port before enabling System Proxy.")
        }
        let fields: HelperProxyFields
        switch settings.mode {
        case .manual:
            let httpPort = listeners.effectiveHTTPPort ?? 0
            let socksPort = listeners.effectiveSOCKSPort ?? 0
            fields = HelperProxyFields(
                http: HelperProxyEndpoint(
                    enabled: httpPort > 0, host: httpPort > 0 ? "127.0.0.1" : "", port: httpPort),
                https: HelperProxyEndpoint(
                    enabled: httpPort > 0, host: httpPort > 0 ? "127.0.0.1" : "", port: httpPort),
                socks: HelperProxyEndpoint(
                    enabled: socksPort > 0, host: socksPort > 0 ? "127.0.0.1" : "", port: socksPort),
                pacEnabled: false,
                pacURL: nil,
                bypass: settings.bypass)

        case .pac:
            let template = storage.readPACScript()
            let pacURL = try await pacServer.start(template: template, listeners: listeners)
            fields = HelperProxyFields(
                pacEnabled: true,
                pacURL: pacURL,
                bypass: settings.bypass)
        }
        do {
            try await helper.setSystemProxy(fields)
            lastLeaseEpoch = await helper.activeConnectionEpoch()
            // Stop PACServer AFTER switching SCPreferences to manual so a failed Helper write never leaves
            // macOS pointing at a dead local PAC port (`[5.3]`).
            if settings.mode == .manual {
                await pacServer.stop()
            }
            proxyApplied = true
            appliedProxyMode = settings.mode
        } catch {
            if settings.mode == .pac && appliedProxyMode != .pac {
                await pacServer.stop()
            }
            onHelperLog?(.error, "Failed to apply system proxy: \(error.localizedDescription)")
            throw error
        }
    }

    public func clearSystemProxy(timeoutSeconds: Double = 10, force: Bool = false) async {
        await gate.withLockUncancellable {
            await self._clearSystemProxy(timeoutSeconds: timeoutSeconds, force: force)
        }
    }

    /// Disconnects XPC ONLY when zero network overrides, TUN sessions, or registered core processes remain active (`[1.1]`).
    private func disconnectHelperIfIdle() async {
        guard activeTunSessionID == nil && !proxyApplied && !dnsApplied && registeredCorePID == nil else {
            return
        }
        await helper.disconnect()
    }

    private func _clearSystemProxy(timeoutSeconds: Double, force: Bool, disconnectIfIdle: Bool = true) async {
        await pacServer.stop()
        guard force || proxyApplied else {
            appliedProxyMode = nil
            if disconnectIfIdle {
                await disconnectHelperIfIdle()
            }
            return
        }
        do {
            try await helper.clearSystemProxy(force: force, timeoutSeconds: timeoutSeconds)
            proxyApplied = false
            appliedProxyMode = nil
            if disconnectIfIdle {
                await disconnectHelperIfIdle()
            }
        } catch {
            onHelperLog?(.warning, "Failed to clear system proxy: \(error.localizedDescription)")
        }
    }

    public func reloadPAC(
        listeners: ListenerSettings,
        bypass: [String] = SystemProxySettings.defaultBypass,
        skipValidation: Bool = false,
        forceCacheBust: Bool = true
    ) async throws {
        try await gate.withLock {
            try await self._reloadPAC(
                listeners: listeners,
                bypass: bypass,
                skipValidation: skipValidation,
                forceCacheBust: forceCacheBust)
        }
    }

    private func _reloadPAC(
        listeners: ListenerSettings,
        bypass: [String],
        skipValidation: Bool,
        forceCacheBust: Bool
    ) async throws {
        let template = storage.readPACScript()
        let previousURL = await pacServer.currentURL
        if proxyApplied, appliedProxyMode == .pac, listeners.hasProxyListener {
            let pacURL: URL
            if previousURL == nil {
                pacURL = try await pacServer.start(template: template, listeners: listeners)
            } else if let updated = try await pacServer.update(
                template: template,
                listeners: listeners,
                skipValidation: skipValidation,
                forceCacheBust: forceCacheBust)
            {
                pacURL = updated
            } else {
                pacURL = try await pacServer.start(template: template, listeners: listeners)
            }
            if pacURL != previousURL || forceCacheBust {
                let fields = HelperProxyFields(
                    pacEnabled: true,
                    pacURL: pacURL,
                    bypass: bypass)
                try await helper.setSystemProxy(fields)
                lastLeaseEpoch = await helper.activeConnectionEpoch()
            }
        } else {
            _ = try await pacServer.update(
                template: template,
                listeners: listeners,
                skipValidation: skipValidation,
                forceCacheBust: forceCacheBust)
        }
    }

    public func applyAutoDNSIfNeeded(enabled: Bool, allowed: Bool, dnsServers: [String]) async {
        await gate.withLockUncancellable {
            await self._applyAutoDNSIfNeeded(enabled: enabled, allowed: allowed, dnsServers: dnsServers)
        }
    }

    private func _applyAutoDNSIfNeeded(enabled: Bool, allowed: Bool, dnsServers: [String]) async {
        let effective = dnsServers.isEmpty ? ["198.18.0.2"] : dnsServers
        if enabled && allowed {
            do {
                try await helper.setDNS(effective)
                lastLeaseEpoch = await helper.activeConnectionEpoch()
                dnsApplied = true
            } catch {
                onHelperLog?(.warning, "Failed to apply Auto-DNS: \(error.localizedDescription)")
            }
        } else if dnsApplied {
            do {
                try await helper.clearDNS(force: false)
                dnsApplied = false
                await disconnectHelperIfIdle()
            } catch {
                onHelperLog?(.warning, "Failed to clear Auto-DNS: \(error.localizedDescription)")
            }
        } else {
            await disconnectHelperIfIdle()
        }
    }

    public func registerTunCoreProcess(pid: Int32, binaryPath: String) async {
        await gate.withLockUncancellable {
            var lastError: Error?
            for attempt in 0..<3 {
                guard pid > 1, Darwin.kill(pid, 0) == 0 else { return }
                do {
                    try await self.helper.registerCoreProcess(pid: pid, binaryPath: binaryPath)
                    self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
                    self.registeredCorePID = pid
                    return
                } catch {
                    lastError = error
                    if attempt < 2 {
                        try? await Task.sleep(for: .milliseconds(attempt == 0 ? 100 : 250))
                    }
                }
            }
            if let lastError {
                self.onHelperLog?(
                    .warning, "Failed to register core process with Helper: \(lastError.localizedDescription)"
                )
            }
        }
    }

    public func unregisterTunCoreProcess(pid: Int32? = nil) async {
        await gate.withLockUncancellable {
            let target = pid ?? self.registeredCorePID
            guard let target else { return }
            if self.registeredCorePID == target {
                self.registeredCorePID = nil
            }
            try? await self.helper.unregisterCoreProcess(pid: target)
            await self.disconnectHelperIfIdle()
        }
    }

    public func openTun(plan: HelperTunNetworkPlan) async throws -> PreparedTunHandoff {
        try await gate.withLock {
            let (info, handle) = try await self.helper.openTun(plan: plan)
            self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
            self.activeTunSessionID = info.sessionID
            return PreparedTunHandoff(
                sessionID: info.sessionID, deviceName: info.deviceName, fileHandle: handle)
        }
    }

    public func activateTun(sessionID: UUID) async throws {
        try await gate.withLock {
            try await self.helper.activateTun(sessionID: sessionID)
            self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
        }
    }

    public func reapplyActiveTunRoutesIfNeeded() async {
        await gate.withLockUncancellable {
            guard let id = self.activeTunSessionID else { return }
            do {
                try await self.helper.activateTun(sessionID: id)
                self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
            } catch {
                self.onHelperLog?(
                    .warning, "Failed to refresh TUN routes on network change: \(error.localizedDescription)")
            }
        }
    }

    public func closeTun(timeoutSeconds: Double = 10) async {
        await gate.withLockUncancellable {
            await self._closeTun(matchingSessionID: nil, timeoutSeconds: timeoutSeconds)
        }
    }

    public func closeTunSession(_ sessionID: UUID, timeoutSeconds: Double = 10) async {
        await gate.withLockUncancellable {
            await self._closeTun(matchingSessionID: sessionID, timeoutSeconds: timeoutSeconds)
        }
    }

    private func _closeTun(
        matchingSessionID: UUID?, timeoutSeconds: Double, disconnectIfIdle: Bool = true
    ) async {
        let targetID = matchingSessionID ?? activeTunSessionID
        guard let id = targetID else {
            if disconnectIfIdle {
                await disconnectHelperIfIdle()
            }
            return
        }
        do {
            try await helper.closeTun(sessionID: id, timeoutSeconds: timeoutSeconds)
            if activeTunSessionID == id {
                activeTunSessionID = nil
            }
            if disconnectIfIdle {
                await disconnectHelperIfIdle()
            }
        } catch {
            onHelperLog?(.warning, "Failed to close TUN session: \(error.localizedDescription)")
        }
    }

    /// Reset cached local ownership flags when XPC session drops unexpectedly before full resync (`[1.3]`).
    /// Serialized on `gate` and guarded by `lastLeaseEpoch` so stale interruptions never wipe newer leases.
    public func handleHelperSessionInterrupted(epoch: UInt64? = nil) async {
        await gate.withLockUncancellable {
            if let epoch, epoch < self.lastLeaseEpoch {
                return
            }
            self.activeTunSessionID = nil
            self.registeredCorePID = nil
            self.proxyApplied = false
            self.appliedProxyMode = nil
            self.dnsApplied = false
        }
    }

    /// Restores leftover proxy/DNS/TUN after an unclean crash WITHOUT `force: true` so manual changes
    /// made by the user while ClashYuer was offline are never clobbered on next launch.
    public func restoreResidualOnLaunch(timeoutSeconds: Double = 8) async throws {
        try await gate.withLock {
            await self.pacServer.stop()
            try await self.helper.cleanupShutdown(
                corePID: nil,
                tunSessionID: nil,
                clearProxy: true,
                clearDNS: true,
                timeoutSeconds: timeoutSeconds)
            self.activeTunSessionID = nil
            self.registeredCorePID = nil
            self.proxyApplied = false
            self.appliedProxyMode = nil
            self.dnsApplied = false
            await self.helper.disconnect()
        }
    }

    public func restoreAll(timeoutSeconds: Double = 10) async throws {
        try await gate.withLock {
            await self.pacServer.stop()
            try await self.helper.restoreAll(timeoutSeconds: timeoutSeconds)
            self.activeTunSessionID = nil
            self.registeredCorePID = nil
            self.proxyApplied = false
            self.appliedProxyMode = nil
            self.dnsApplied = false
            await self.helper.disconnect()
        }
    }

    public func cleanupAll() async {
        await gate.withLockUncancellable {
            await self.pacServer.stop()
            let pid = self.registeredCorePID
            let tunID = self.activeTunSessionID
            let needProxyClear = self.proxyApplied
            let needDNSClear = self.dnsApplied

            self.registeredCorePID = nil
            self.activeTunSessionID = nil
            self.proxyApplied = false
            self.appliedProxyMode = nil
            self.dnsApplied = false

            if pid != nil || tunID != nil || needProxyClear || needDNSClear {
                do {
                    try await self.helper.cleanupShutdown(
                        corePID: pid,
                        tunSessionID: tunID,
                        clearProxy: needProxyClear,
                        clearDNS: needDNSClear,
                        timeoutSeconds: 5)
                } catch {
                    self.onHelperLog?(
                        .warning,
                        "Failed to clean up Helper session on shutdown: \(error.localizedDescription)")
                }
            }
            await self.helper.disconnect()
        }
    }

    public func helperStatus() async throws -> HelperStatus {
        try await gate.withLock {
            defer { Task { await self.disconnectHelperIfIdle() } }
            let status = try await self.helper.ping(timeoutSeconds: 5)
            await self.disconnectHelperIfIdle()
            return status
        }
    }
}
