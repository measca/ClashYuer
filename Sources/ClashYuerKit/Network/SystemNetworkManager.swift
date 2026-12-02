import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Network
import Synchronization

/// Coordinates macOS system proxy (Manual or local PAC server), automatic DNS, TUN FD handoff,
/// and core crash-cleanup registration via `HelperClient`.
///
/// Crucially keeps a lightweight XPC lease open whenever System Proxy (Manual or in-process PAC),
/// Auto-DNS, TUN, or a registered TUN core is active so `ClashYuerHelper` immediately restores
/// `SCPreferences` if `ClashYuer.app` crashes or is force-killed (`[1.1]`).
actor SystemNetworkManager {
    nonisolated let reachability = NetworkReachabilityMonitor()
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

    init(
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

    func applySystemProxy(settings: SystemProxySettings, listeners: ListenerSettings) async throws {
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
                bypass: [])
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

    func clearSystemProxy(timeoutSeconds: Double = 10, force: Bool = false) async {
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

    func reloadPAC(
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

    func savePACScript(
        _ template: String,
        listeners: ListenerSettings,
        applyLive: Bool
    ) async throws {
        let rendered = PACServer.render(template: template, listeners: listeners)
        try Task.checkCancellation()
        try PACServer.validate(script: rendered)
        let previousTemplate = storage.readPACScript()
        try await storage.writePACScriptAsync(template)
        if applyLive {
            do {
                try await reloadPAC(
                    listeners: listeners, bypass: [], skipValidation: true, forceCacheBust: false)
            } catch {
                try? await storage.writePACScriptAsync(previousTemplate)
                _ = try? await reloadPAC(
                    listeners: listeners, bypass: [], skipValidation: true, forceCacheBust: false)
                throw error
            }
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
                    bypass: [])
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

    func applyAutoDNSIfNeeded(enabled: Bool, allowed: Bool, dnsServers: [String]) async {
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

    func registerTunCoreProcess(pid: Int32, binaryPath: String) async {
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

    func unregisterTunCoreProcess(pid: Int32? = nil) async {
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

    func openTun(plan: HelperTunNetworkPlan) async throws -> PreparedTunHandoff {
        try await gate.withLock {
            let (info, handle) = try await self.helper.openTun(plan: plan)
            self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
            self.activeTunSessionID = info.sessionID
            return PreparedTunHandoff(
                sessionID: info.sessionID, deviceName: info.deviceName, fileHandle: handle)
        }
    }

    func activateTun(sessionID: UUID) async throws {
        try await gate.withLock {
            try await self.helper.activateTun(sessionID: sessionID)
            self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
        }
    }

    func reapplyActiveTunRoutesIfNeeded() async {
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

    func closeTun(timeoutSeconds: Double = 10) async {
        await gate.withLockUncancellable {
            await self._closeTun(matchingSessionID: nil, timeoutSeconds: timeoutSeconds)
        }
    }

    func closeTunSession(_ sessionID: UUID, timeoutSeconds: Double = 10) async {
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
    func handleHelperSessionInterrupted(epoch: UInt64? = nil) async {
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
    func restoreResidualOnLaunch(timeoutSeconds: Double = 8) async throws {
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

    func restoreAll(timeoutSeconds: Double = 10) async throws {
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

    func cleanupAll() async {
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

    func helperStatus() async throws -> HelperStatus {
        try await gate.withLock {
            do {
                let status = try await self.helper.ping(timeoutSeconds: 5)
                await self.disconnectHelperIfIdle()
                return status
            } catch {
                await self.disconnectHelperIfIdle()
                throw error
            }
        }
    }

    func restoreResidualIfNeededOnLaunch(hadOrphanPID: Bool) async {
        let baselinePath = "/Library/Application Support/ClashYuerHelper/baseline.json"
        guard Darwin.access(baselinePath, F_OK) == 0 || hadOrphanPID,
            let status = try? await helperStatus(),
            status.hasActiveProxyOverride || status.hasActiveDNSOverride || status.activeTunDevice != nil
        else { return }
        do {
            try await restoreResidualOnLaunch()
            onHelperLog?(
                .warning, "Restored leftover system proxy/DNS/TUN state from an unclean shutdown.")
        } catch {
            onHelperLog?(
                .error, "Failed to restore leftover Helper network state: \(error.localizedDescription)")
        }
    }

    func probeHelperProtocolMismatch() async -> Bool {
        do {
            _ = try await helperStatus()
            return false
        } catch let err as AppError where err.isHelperProtocolMismatch {
            return true
        } catch {
            return false
        }
    }

    func reapplyActiveBindings(for info: RunningCoreInfo, settings: AppSettings) async {
        if info.tunEnabled { await reapplyActiveTunRoutesIfNeeded() }
        if settings.systemProxy.enabled && info.listeners.hasProxyListener {
            try? await applySystemProxy(settings: settings.systemProxy, listeners: info.listeners)
        }
        if settings.tun.autoDNS && info.autoDNSAllowed {
            await applyAutoDNSIfNeeded(enabled: true, allowed: true, dnsServers: info.tunDNSServers)
        }
    }
}

// MARK: - Physical Network Path & System Wake Reachability Monitor

/// Monitors physical interface/gateway changes (`NWPathMonitor` with 1.5s debounce) and macOS sleep/wake
/// events (`NSWorkspace.didWakeNotification`) using `Mutex`-protected `Sendable` handles so teardown in
/// `deinit` requires zero `nonisolated(unsafe)` fields.
@MainActor
final class NetworkReachabilityMonitor {
    private struct Handles {
        var pathMonitor: NWPathMonitor?
        var pathDebounceTask: Task<Void, Never>?
        var wakeTask: Task<Void, Never>?
    }

    private let handles = Mutex(Handles())
    private var lastNetworkPathFingerprint: String?
    var lastObservedTunIPv6Available: Bool?

    nonisolated init() {}

    deinit {
        let current = handles.withLock { h -> Handles in
            let snap = h
            h = Handles()
            return snap
        }
        current.pathMonitor?.cancel()
        current.pathDebounceTask?.cancel()
        current.wakeTask?.cancel()
    }

    func startWakeMonitoring(onWake: @escaping @MainActor () async -> Void) {
        let task = Task { @MainActor in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.didWakeNotification)
            {
                guard !Task.isCancelled else { break }
                await onWake()
            }
        }
        let previous = handles.withLock { h -> Task<Void, Never>? in
            let old = h.wakeTask
            h.wakeTask = task
            return old
        }
        previous?.cancel()
    }

    func startPathMonitoringIfNeeded(
        isCoreRunning: @escaping @MainActor () -> Bool,
        onDebouncedChange: @escaping @MainActor () async -> Void
    ) {
        guard handles.withLock({ $0.pathMonitor == nil }) else { return }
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
                    self?.cancelDebounceTask()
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
                guard let self, self.handles.withLock({ $0.pathMonitor != nil }), isCoreRunning() else {
                    return
                }
                if isInitial && self.lastNetworkPathFingerprint == nil {
                    self.lastNetworkPathFingerprint = fingerprint
                    return
                }
                guard self.lastNetworkPathFingerprint != fingerprint || recoveringFromUnsatisfied else {
                    return
                }
                self.lastNetworkPathFingerprint = fingerprint
                let debounce = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, self != nil, isCoreRunning() else { return }
                    await onDebouncedChange()
                }
                let prevDebounce = self.handles.withLock { h -> Task<Void, Never>? in
                    let old = h.pathDebounceTask
                    h.pathDebounceTask = debounce
                    return old
                }
                prevDebounce?.cancel()
            }
        }
        handles.withLock { $0.pathMonitor = monitor }
        monitor.start(queue: DispatchQueue(label: "com.clashyuer.netpath", qos: .utility))
    }

    func stopPathMonitoring() {
        let removed = handles.withLock { h -> (NWPathMonitor?, Task<Void, Never>?) in
            let pair = (h.pathMonitor, h.pathDebounceTask)
            h.pathMonitor = nil
            h.pathDebounceTask = nil
            return pair
        }
        removed.0?.cancel()
        removed.1?.cancel()
        lastNetworkPathFingerprint = nil
    }

    func stopAll() {
        let removed = handles.withLock { h -> Handles in
            let snap = h
            h = Handles()
            return snap
        }
        removed.pathMonitor?.cancel()
        removed.pathDebounceTask?.cancel()
        removed.wakeTask?.cancel()
        lastNetworkPathFingerprint = nil
        lastObservedTunIPv6Available = nil
    }

    private func cancelDebounceTask() {
        let old = handles.withLock { h -> Task<Void, Never>? in
            let t = h.pathDebounceTask
            h.pathDebounceTask = nil
            return t
        }
        old?.cancel()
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
}
