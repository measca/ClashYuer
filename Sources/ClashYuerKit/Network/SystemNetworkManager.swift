import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Network
import Synchronization

protocol SystemProxyPreferences: Sendable {
    func setSystemProxy(_ fields: HelperProxyFields) async throws
    func clearSystemProxy(timeoutSeconds: Double) async throws
    func cleanupShutdown(
        corePID: Int32?, tunSessionID: UUID?, clearProxy: Bool, clearDNS: Bool, timeoutSeconds: Double)
        async throws
}

extension HelperClient: SystemProxyPreferences {}

/// Coordinates macOS system proxy, automatic DNS, TUN file descriptors,
/// and core crash-cleanup registration via `HelperClient`.
///
/// Keeps an XPC lease open whenever System Proxy,
/// Auto-DNS, TUN, or a registered TUN core is active so `ClashYuerHelper` immediately restores
/// `SCPreferences` if `ClashYuer.app` crashes or is force-killed (`[1.1]`).
actor SystemNetworkManager {
    private struct BindingRefresh: Equatable {
        let pid: Int32
        let subscriptionID: UUID
        let tunSessionID: UUID?
        let listeners: ListenerSettings
        let proxy: SystemProxySettings
        let dnsServers: [String]?
        let pathRevision: UInt64
        var leaseEpoch: UInt64
    }

    nonisolated let reachability = NetworkReachabilityMonitor()
    private let gate = AsyncSerialGate()
    private let helper: HelperClient
    private let proxyPreferences: any SystemProxyPreferences
    private let onHelperLog: (@Sendable (LogLevel, String) -> Void)?

    private var activeTunSessionID: UUID?
    private var registeredCorePID: Int32?
    private var mayHaveProxyOverride = false
    private var mayHaveDNSOverride = false
    private var lastLeaseEpoch: UInt64 = 0
    private var cleanupUnconfirmed = false
    private var lastBindingRefresh: (request: BindingRefresh, completedAt: ContinuousClock.Instant)?

    init(
        helper: HelperClient = HelperClient(),
        proxyPreferences: (any SystemProxyPreferences)? = nil,
        onHelperLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) {
        self.helper = helper
        self.proxyPreferences = proxyPreferences ?? helper
        self.onHelperLog = onHelperLog
    }

    func applySystemProxy(settings: SystemProxySettings, listeners: ListenerSettings) async throws {
        try await gate.withLock {
            self.lastBindingRefresh = nil
            try await self.updateSystemProxy(settings: settings, listeners: listeners)
        }
    }

    private func updateSystemProxy(settings: SystemProxySettings, listeners: ListenerSettings) async throws {
        guard settings.enabled else {
            try await clearAppliedSystemProxy()
            return
        }
        guard listeners.hasProxyListener else {
            throw AppError.notConfigured(
                "Enable at least one HTTP, SOCKS, or Mixed port before enabling System Proxy.")
        }
        let http =
            listeners.effectiveHTTPPort.map {
                HelperProxyEndpoint(enabled: true, host: "127.0.0.1", port: $0)
            } ?? .init()
        let socks =
            listeners.effectiveSOCKSPort.map {
                HelperProxyEndpoint(enabled: true, host: "127.0.0.1", port: $0)
            } ?? .init()
        let fields = HelperProxyFields(http: http, https: http, socks: socks, bypass: settings.bypass)
        // A missing acknowledgement can follow a committed change.
        mayHaveProxyOverride = true
        try await proxyPreferences.setSystemProxy(fields)
        lastLeaseEpoch = await helper.activeConnectionEpoch()
    }

    func clearSystemProxyBeforeStoppingCore() async throws {
        try await gate.withLock {
            self.lastBindingRefresh = nil
            try await self.clearAppliedSystemProxy()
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

    private func clearAppliedSystemProxy() async throws {
        if mayHaveProxyOverride {
            try await proxyPreferences.clearSystemProxy(timeoutSeconds: 10)
        }
        mayHaveProxyOverride = false
        await disconnectHelperIfIdle()
    }

    func applyAutoDNSIfNeeded(enabled: Bool, allowed: Bool, dnsServers: [String]) async throws {
        try await gate.withLock {
            self.lastBindingRefresh = nil
            try await self.updateDNS(enabled && allowed && !dnsServers.isEmpty ? dnsServers : nil)
        }
    }

    private func updateDNS(_ dnsServers: [String]?) async throws {
        if let dnsServers {
            mayHaveDNSOverride = true
            try await helper.setDNS(dnsServers)
            lastLeaseEpoch = await helper.activeConnectionEpoch()
        } else {
            if mayHaveDNSOverride { try await helper.clearDNS() }
            mayHaveDNSOverride = false
            await disconnectHelperIfIdle()
        }
    }

    func registerTunCoreProcess(pid: Int32, binaryPath: String) async throws {
        try await gate.withLock {
            self.registeredCorePID = pid
            try await self.helper.registerCoreProcess(pid: pid, binaryPath: binaryPath)
            self.lastLeaseEpoch = await self.helper.activeConnectionEpoch()
        }
    }

    func unregisterTunCoreProcess(pid: Int32? = nil) async {
        await gate.withLockUncancellable {
            guard let target = pid ?? self.registeredCorePID else { return }
            do {
                try await self.helper.unregisterCoreProcess(pid: target)
                if self.registeredCorePID == target { self.registeredCorePID = nil }
                await self.disconnectHelperIfIdle()
            } catch {
                self.onHelperLog?(.warning, "Failed to unregister the core: \(error.localizedDescription)")
            }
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
                try await self.refreshTunRoutes(sessionID: id)
            } catch {
                self.onHelperLog?(
                    .warning, "Failed to refresh TUN routes on network change: \(error.localizedDescription)")
            }
        }
    }

    private func refreshTunRoutes(sessionID: UUID) async throws {
        try await helper.activateTun(sessionID: sessionID)
        lastLeaseEpoch = await helper.activeConnectionEpoch()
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
            self.lastBindingRefresh = nil
            if !self.cleanupUnconfirmed {
                self.activeTunSessionID = nil
                self.registeredCorePID = nil
            }
            return true
        }
    }

    func restoreAll() async throws {
        if let failure = await cleanupAll(includingPersistedState: Self.hasResidualBaseline) {
            throw AppError.helper(failure)
        }
    }

    @discardableResult
    func cleanupAll(
        finalShutdown: Bool = false, includingPersistedState: Bool = false
    ) async -> String? {
        await gate.withLockUncancellable {
            // An interrupted core start can already be cancelled. Finish its cleanup while holding the gate.
            await Task {
                await self.cleanupStoppedCore(
                    finalShutdown: finalShutdown, includingPersistedState: includingPersistedState)
            }.value
        }
    }

    private func cleanupStoppedCore(finalShutdown: Bool, includingPersistedState: Bool) async -> String? {
        lastBindingRefresh = nil
        let clearProxy = mayHaveProxyOverride || includingPersistedState
        let clearDNS = mayHaveDNSOverride || includingPersistedState
        var failure: String?
        if registeredCorePID != nil || activeTunSessionID != nil || clearProxy || clearDNS {
            for attempt in 0..<(finalShutdown ? 1 : 2) {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                do {
                    try await proxyPreferences.cleanupShutdown(
                        corePID: registeredCorePID, tunSessionID: activeTunSessionID,
                        clearProxy: clearProxy, clearDNS: clearDNS, timeoutSeconds: 5)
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
        activeTunSessionID = nil
        registeredCorePID = nil
        mayHaveProxyOverride = false
        mayHaveDNSOverride = false
        cleanupUnconfirmed = false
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
        Darwin.access(HelperProductIdentity.networkBaselinePath, F_OK) == 0
    }

    func restoreResidualIfNeededOnLaunch(hadOrphanPID: Bool) async {
        guard Self.hasResidualBaseline || hadOrphanPID else { return }
        do {
            if !Self.hasResidualBaseline {
                let status = try await helperStatus()
                guard status.activeTunDevice != nil else { return }
            }
            if let failure = await cleanupAll(includingPersistedState: true) {
                throw AppError.helper(failure)
            }
            onHelperLog?(
                .warning, "Restored leftover system proxy/DNS/TUN state from an unclean shutdown.")
        } catch {
            onHelperLog?(
                .error, "Failed to restore leftover Helper network state: \(error.localizedDescription)")
        }
    }

    func reapplyActiveBindings(
        for info: RunningCoreInfo, settings: AppSettings,
        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async {
        await gate.withLockUncancellable {
            guard !Task.isCancelled else { return }
            let dnsServers =
                settings.tun.autoDNS && info.autoDNSAllowed && !info.tunDNSServers.isEmpty
                ? info.tunDNSServers : nil
            var request = BindingRefresh(
                pid: info.pid, subscriptionID: info.subscriptionID,
                tunSessionID: info.tunEnabled ? self.activeTunSessionID : nil,
                listeners: info.listeners, proxy: settings.systemProxy, dnsServers: dnsServers,
                pathRevision: await self.reachability.pathRevision,
                leaseEpoch: await self.helper.activeConnectionEpoch())
            guard await isCurrent() else { return }
            if let last = self.lastBindingRefresh, last.request == request,
                last.completedAt.duration(to: .now) < .seconds(2)
            {
                return
            }

            self.lastBindingRefresh = nil
            var succeeded = true
            if let sessionID = request.tunSessionID {
                do { try await self.refreshTunRoutes(sessionID: sessionID) } catch {
                    succeeded = false
                    self.onHelperLog?(.warning, "Failed to refresh TUN routes: \(error.localizedDescription)")
                }
            }
            if request.proxy.enabled {
                guard await isCurrent() else { return }
                do {
                    try await self.updateSystemProxy(settings: request.proxy, listeners: request.listeners)
                } catch {
                    succeeded = false
                    self.onHelperLog?(
                        .warning, "Failed to reapply system proxy: \(error.localizedDescription)")
                }
            }
            guard await isCurrent() else { return }
            do { try await self.updateDNS(request.dnsServers) } catch {
                succeeded = false
                self.onHelperLog?(.warning, "Failed to reapply Auto-DNS: \(error.localizedDescription)")
            }
            if succeeded {
                request.leaseEpoch = await self.helper.activeConnectionEpoch()
                self.lastBindingRefresh = (request, .now)
            }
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
    private(set) var pathRevision: UInt64 = 0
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
        let monitorID = ObjectIdentifier(monitor)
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
                    guard let self, self.isCurrentPathMonitor(monitorID) else { return }
                    self.cancelDebounceTask()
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
                guard let self, self.isCurrentPathMonitor(monitorID), isCoreRunning() else {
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
                self.pathRevision &+= 1
                let debounce = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, let self, self.isCurrentPathMonitor(monitorID),
                        isCoreRunning()
                    else { return }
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

    private func isCurrentPathMonitor(_ id: ObjectIdentifier) -> Bool {
        handles.withLock { $0.pathMonitor.map(ObjectIdentifier.init) == id }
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
