import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Network
import Synchronization

protocol SystemProxyPreferences: Sendable {
    func setSystemProxy(_ fields: HelperProxyFields) async throws
    func clearSystemProxy(force: Bool, timeoutSeconds: Double) async throws
    func cleanupShutdown(
        corePID: Int32?, tunSessionID: UUID?, clearProxy: Bool, clearDNS: Bool, timeoutSeconds: Double)
        async throws
}

extension HelperClient: SystemProxyPreferences {}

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
    private let proxyPreferences: any SystemProxyPreferences
    private let pacServer: PACServer
    private let storage: AppStorage
    private let onHelperLog: (@Sendable (LogLevel, String) -> Void)?

    private var activeTunSessionID: UUID?
    private var registeredCorePID: Int32?
    private var mayHaveProxyOverride = false
    private var appliedProxyMode: ProxyMode?
    private var mayHaveDNSOverride = false
    private var confirmedDNS: [String]?
    private var lastLeaseEpoch: UInt64 = 0
    private var cleanupUnconfirmed = false
    private var manualRecovery: (id: UUID, sweepProxy: Bool, sweepDNS: Bool)?

    init(
        helper: HelperClient = HelperClient(),
        proxyPreferences: (any SystemProxyPreferences)? = nil,
        pacServer: PACServer = PACServer(),
        storage: AppStorage,
        onHelperLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) {
        self.helper = helper
        self.proxyPreferences = proxyPreferences ?? helper
        self.pacServer = pacServer
        self.storage = storage
        self.onHelperLog = onHelperLog
    }

    func applySystemProxy(
        settings: SystemProxySettings, listeners: ListenerSettings, restoringAfterFailedWrite: Bool = false
    ) async throws {
        try await gate.withLock {
            if settings.enabled {
                try await self._applySystemProxy(settings: settings, listeners: listeners)
            } else {
                try await self.clearAppliedSystemProxy(checkHelper: restoringAfterFailedWrite)
            }
        }
    }

    private func _applySystemProxy(settings: SystemProxySettings, listeners: ListenerSettings) async throws {
        guard listeners.hasProxyListener else {
            throw AppError.notConfigured(
                "Enable at least one HTTP, SOCKS, or Mixed port before enabling System Proxy.")
        }
        manualRecovery?.sweepProxy = false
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
            let template = try storage.readPACScript()
            let pacURL = try await pacServer.start(template: template, listeners: listeners)
            fields = HelperProxyFields(
                pacEnabled: true,
                pacURL: pacURL,
                bypass: [])
        }
        do {
            try await proxyPreferences.setSystemProxy(fields)
            lastLeaseEpoch = await helper.activeConnectionEpoch()
            // Stop PACServer AFTER switching SCPreferences to manual so a failed Helper write never leaves
            // macOS pointing at a dead local PAC port (`[5.3]`).
            if settings.mode == .manual {
                await pacServer.stop()
            }
            mayHaveProxyOverride = true
            appliedProxyMode = settings.mode
        } catch {
            // A failed acknowledgement can follow a committed write. Keep the PAC URL usable
            // until a confirmed clear or replacement establishes what macOS is using.
            mayHaveProxyOverride = true
            onHelperLog?(.error, "Failed to apply system proxy: \(error.localizedDescription)")
            throw error
        }
    }

    func clearSystemProxyBeforeStoppingCore(forNetworkRecovery: Bool = false) async throws {
        try await gate.withLock {
            if forNetworkRecovery {
                try await self.recoverNetwork(proxyOnly: true, timeoutSeconds: 10)
                await self.pacServer.stop()
                self.mayHaveProxyOverride = false
                self.appliedProxyMode = nil
            } else {
                try await self.clearAppliedSystemProxy()
            }
        }
    }

    /// Disconnects XPC ONLY when zero network overrides, TUN sessions, or registered core processes remain active (`[1.1]`).
    private func disconnectHelperIfIdle() async {
        guard
            activeTunSessionID == nil && !mayHaveProxyOverride && !mayHaveDNSOverride
                && registeredCorePID == nil
        else {
            return
        }
        await helper.disconnect()
        lastLeaseEpoch = 0
    }

    private func clearAppliedSystemProxy(checkHelper: Bool = false, force: Bool = false) async throws {
        let isServingPAC = await pacServer.currentURL != nil
        if checkHelper || mayHaveProxyOverride || isServingPAC {
            try await proxyPreferences.clearSystemProxy(force: force, timeoutSeconds: 10)
        }
        await pacServer.stop()
        mayHaveProxyOverride = false
        appliedProxyMode = nil
        await disconnectHelperIfIdle()
    }

    func reloadPAC(
        listeners: ListenerSettings,
        skipValidation: Bool = false,
        forceCacheBust: Bool = true
    ) async throws {
        try await gate.withLock {
            try await self._reloadPAC(
                listeners: listeners,
                skipValidation: skipValidation,
                forceCacheBust: forceCacheBust)
        }
    }

    func savePACScript(
        _ template: String,
        listeners: ListenerSettings,
        applyLive: Bool
    ) async throws {
        try Task.checkCancellation()
        try PACServer.validateSize(template)
        let rendered = PACServer.render(template: template, listeners: listeners)
        try await PACServer.validateForUse(script: rendered)
        let previousTemplate = try storage.readPACScript()
        try await storage.writePACScriptAsync(template)
        if applyLive {
            do {
                try await reloadPAC(
                    listeners: listeners, skipValidation: true, forceCacheBust: false)
            } catch {
                try? await storage.writePACScriptAsync(previousTemplate)
                _ = try? await reloadPAC(
                    listeners: listeners, skipValidation: true, forceCacheBust: false)
                throw error
            }
        }
    }

    private func _reloadPAC(
        listeners: ListenerSettings,
        skipValidation: Bool,
        forceCacheBust: Bool
    ) async throws {
        let template = try storage.readPACScript()
        let previousURL = await pacServer.currentURL
        if mayHaveProxyOverride, appliedProxyMode == .pac, listeners.hasProxyListener {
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
                try await proxyPreferences.setSystemProxy(fields)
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

    func applyAutoDNSIfNeeded(enabled: Bool, allowed: Bool, dnsServers: [String]) async throws {
        let target = enabled && allowed ? (dnsServers.isEmpty ? ["198.18.0.2"] : dnsServers) : nil
        try await gate.withLock {
            let previous = self.confirmedDNS
            do {
                try await self.writeDNS(target)
            } catch {
                let failure = error
                // A missing acknowledgement can follow a committed change. Restore the last confirmed binding.
                do { try await Task { try await self.writeDNS(previous) }.value } catch {
                    throw AppError.helper(
                        "\(failure.localizedDescription)\nFailed to restore Auto-DNS: \(error.localizedDescription)"
                    )
                }
                throw failure
            }
        }
    }

    private func writeDNS(_ servers: [String]?) async throws {
        if let servers {
            manualRecovery?.sweepDNS = false
            mayHaveDNSOverride = true
            try await helper.setDNS(servers)
            lastLeaseEpoch = await helper.activeConnectionEpoch()
        } else {
            if mayHaveDNSOverride { try await helper.clearDNS(force: false) }
            mayHaveDNSOverride = false
            await disconnectHelperIfIdle()
        }
        confirmedDNS = servers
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

    private func _closeTun(matchingSessionID: UUID?, timeoutSeconds: Double) async {
        guard let id = matchingSessionID ?? activeTunSessionID else {
            await disconnectHelperIfIdle()
            return
        }
        do {
            try await helper.closeTun(sessionID: id, timeoutSeconds: timeoutSeconds)
            if activeTunSessionID == id {
                activeTunSessionID = nil
            }
            await disconnectHelperIfIdle()
        } catch {
            onHelperLog?(.warning, "Failed to close TUN session: \(error.localizedDescription)")
        }
    }

    /// An XPC interruption invalidates its live TUN handles. Only a successful clear confirms
    /// that the persistent proxy and DNS settings no longer need restoration.
    @discardableResult
    func handleHelperSessionInterrupted(epoch: UInt64? = nil) async -> Bool {
        await gate.withLockUncancellable {
            if let epoch, epoch != self.lastLeaseEpoch {
                return false
            }
            self.lastLeaseEpoch = 0
            if !self.cleanupUnconfirmed {
                self.activeTunSessionID = nil
                self.registeredCorePID = nil
            }
            return true
        }
    }

    /// Restores leftover proxy/DNS/TUN after an unclean crash WITHOUT `force: true` so manual changes
    /// made by the user while ClashYuer was offline are never clobbered on next launch.
    func restoreResidualOnLaunch(timeoutSeconds: Double = 8) async throws {
        try await gate.withLock {
            try await self.helper.cleanupShutdown(
                corePID: nil,
                tunSessionID: nil,
                clearProxy: true,
                clearDNS: true,
                timeoutSeconds: timeoutSeconds)
            await self.finishNetworkCleanup()
        }
    }

    func restoreAll(timeoutSeconds: Double = 10, retryingPreferenceSave: Bool = false) async throws {
        if retryingPreferenceSave {
            // Clear any leases reacquired since recovery, including writes with uncertain replies.
            if let failure = await cleanupAll() { throw AppError.helper(failure) }
            return
        }
        try await gate.withLock {
            try await self.recoverNetwork(proxyOnly: false, timeoutSeconds: timeoutSeconds)
            await self.finishNetworkCleanup()
        }
    }

    private func recoverNetwork(proxyOnly: Bool, timeoutSeconds: Double) async throws {
        if manualRecovery == nil {
            // Snapshot both kinds before stopping the core. A disconnect can restore a
            // baseline before our next request, even if its acknowledgement was lost.
            let status = try await helper.ping(timeoutSeconds: timeoutSeconds)
            let epoch = await helper.activeConnectionEpoch()
            let leaseWasLost = lastLeaseEpoch != epoch
            manualRecovery = (
                UUID(), !status.hasActiveProxyOverride && !(leaseWasLost && mayHaveProxyOverride),
                !status.hasActiveDNSOverride && !(leaseWasLost && mayHaveDNSOverride)
            )
        }
        guard let recovery = manualRecovery else { throw AppError.cancelled }
        try await helper.recoverNetwork(
            id: recovery.id, proxyOnly: proxyOnly,
            sweepProxy: recovery.sweepProxy, sweepDNS: recovery.sweepDNS, timeoutSeconds: timeoutSeconds)
    }

    @discardableResult
    func cleanupAll(finalShutdown: Bool = false) async -> String? {
        await gate.withLockUncancellable {
            // An interrupted core start can already be cancelled. Finish its cleanup while holding the gate.
            await Task { await self.cleanupStoppedCore(finalShutdown: finalShutdown) }.value
        }
    }

    private func cleanupStoppedCore(finalShutdown: Bool) async -> String? {
        let servingPAC = await pacServer.currentURL != nil
        let clearProxy = mayHaveProxyOverride || servingPAC
        var failure: String?
        if registeredCorePID != nil || activeTunSessionID != nil || clearProxy || mayHaveDNSOverride {
            for attempt in 0..<(finalShutdown ? 1 : 2) {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                do {
                    try await proxyPreferences.cleanupShutdown(
                        corePID: registeredCorePID, tunSessionID: activeTunSessionID,
                        clearProxy: clearProxy, clearDNS: mayHaveDNSOverride, timeoutSeconds: 5)
                    failure = nil
                    break
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
        if let failure {
            onHelperLog?(.warning, "Failed to restore Helper network settings: \(failure)")
            cleanupUnconfirmed = true
            if !finalShutdown { return failure }
        }
        await finishNetworkCleanup()
        return failure
    }

    private func finishNetworkCleanup() async {
        // On final exit a failed clear is retried by the Helper when the XPC owner disconnects.
        await helper.disconnect()
        await pacServer.stop()
        activeTunSessionID = nil
        registeredCorePID = nil
        mayHaveProxyOverride = false
        appliedProxyMode = nil
        mayHaveDNSOverride = false
        confirmedDNS = nil
        cleanupUnconfirmed = false
        manualRecovery = nil
        lastLeaseEpoch = 0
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

    static var hasResidualBaseline: Bool {
        Darwin.access("/Library/Application Support/ClashYuerHelper/baseline.json", F_OK) == 0
    }

    func restoreResidualIfNeededOnLaunch(hadOrphanPID: Bool) async {
        guard Self.hasResidualBaseline || hadOrphanPID,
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
        do {
            try await applyAutoDNSIfNeeded(
                enabled: settings.tun.autoDNS, allowed: info.autoDNSAllowed, dnsServers: info.tunDNSServers)
        } catch { onHelperLog?(.warning, "Failed to reapply Auto-DNS: \(error.localizedDescription)") }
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
    func updateTunIPv6(_ info: RunningCoreInfo, probed: Bool?) async {
        if info.tunEnabled, probed == nil {
            lastObservedTunIPv6Available = await Task.detached(priority: .utility) {
                MihomoTunIPv6.available()
            }.value
        } else {
            lastObservedTunIPv6Available = info.tunEnabled ? probed : nil
        }
    }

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
