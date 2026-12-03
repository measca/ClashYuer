import ClashYuerHelperProtocol
import Darwin
import Foundation
import Synchronization

/// Thread-safe privileged Helper state owner: system proxy/DNS configuration, active utun sessions,
/// kernel `p_uniqueid`-verified core process crash cleanup (`[1.7]`), multi-user ownership checks,
/// non-leaking disconnect recovery (`[4.7]`), and `launchd` pressured-exit activity transactions.
public final class HelperState: Sendable {
    private struct ActiveTun: Sendable {
        let sessionID: UUID
        let connectionID: UUID
        let clientUID: uid_t
        let interface: HelperTunInterfaceIdentity
        let profile: HelperTunNetworkProfile
        var appliedAddresses: [HelperTunNetworkChange] = []
        var appliedRoutes: [HelperTunNetworkChange] = []
        var isClosing = false
    }

    private struct RegisteredCoreProcess: @unchecked Sendable {
        let pid: pid_t
        let uniqueID: UInt64
        let resolvedBinaryPath: String
        let clientUID: uid_t
        let connectionID: UUID
        let exitSource: DispatchSourceProcess?
    }

    private struct State: @unchecked Sendable {
        var activeConnections: [UUID: uid_t] = [:]
        var activeTun: ActiveTun?
        var registeredCore: RegisteredCoreProcess?
        var proxyOwner: (connectionID: UUID, uid: uid_t)?
        var dnsOwner: (connectionID: UUID, uid: uid_t)?
        var pendingProxyDisconnectClear = false
        var pendingDNSDisconnectClear = false
        var disconnectRecoveryAttempt = 0
        var disconnectRecoveryTimer: DispatchSourceTimer?
        var activeActivity: NSObjectProtocol?
        var isShuttingDown = false
        var manualRecovery: (id: UUID, uid: uid_t)?
        var recoveredProxy = false
        var recoveredDNS = false

        func isIdle(scNetwork: any HelperSystemNetworkAdapting) -> Bool {
            activeConnections.isEmpty
                && activeTun == nil
                && registeredCore == nil
                && proxyOwner == nil
                && dnsOwner == nil
                && !pendingProxyDisconnectClear
                && !pendingDNSDisconnectClear
                && !scNetwork.hasProxyBackup
                && !scNetwork.hasDNSBackup
        }
    }

    private static let serialQueueKey = DispatchSpecificKey<UInt8>()
    private let serialQueue: DispatchQueue
    private nonisolated(unsafe) var state = State()
    private let scNetwork: any HelperSystemNetworkAdapting
    private let tunOpener: any HelperTunDeviceOpening
    private let tunNetwork: any HelperTunNetworkApplying
    private let observeInterface: @Sendable (String) throws -> HelperTunInterfaceIdentity?

    private func withSerialState<T>(_ body: (inout State) throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.serialQueueKey) != nil {
            return try body(&state)
        }
        return try serialQueue.sync {
            try body(&state)
        }
    }

    public var isIdle: Bool {
        withSerialState { $0.isIdle(scNetwork: scNetwork) }
    }

    var isExiting: Bool {
        withSerialState { $0.isShuttingDown }
    }

    public convenience init() {
        self.init(
            scNetwork: SystemConfigurationNetworkAdapter(),
            tunOpener: DarwinHelperTunDeviceOpening(),
            tunNetwork: DarwinHelperTunNetworkApplying(),
            observeInterface: { try HelperTunInterfaceIdentity.observe(name: $0) })
    }

    init(
        scNetwork: any HelperSystemNetworkAdapting,
        tunOpener: any HelperTunDeviceOpening,
        tunNetwork: any HelperTunNetworkApplying,
        observeInterface: @escaping @Sendable (String) throws -> HelperTunInterfaceIdentity? = {
            try HelperTunInterfaceIdentity.observe(name: $0)
        }
    ) {
        let queue = DispatchQueue(
            label: "com.clashyuer.helper.serial",
            qos: .userInitiated,
            autoreleaseFrequency: .workItem)
        queue.setSpecific(key: Self.serialQueueKey, value: 1)
        self.serialQueue = queue
        self.scNetwork = scNetwork
        self.tunOpener = tunOpener
        self.tunNetwork = tunNetwork
        self.observeInterface = observeInterface
    }

    deinit {
        state.disconnectRecoveryTimer?.cancel()
        state.registeredCore?.exitSource?.cancel()
        if let activity = state.activeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            state.activeActivity = nil
        }
    }

    @discardableResult
    public func clientConnected(connectionID: UUID, clientUID: uid_t = Darwin.getuid()) -> Bool {
        withSerialState { s in
            guard !s.isShuttingDown else { return false }
            s.activeConnections[connectionID] = clientUID
            updateTransactionLocked(&s)
            return true
        }
    }

    private func updateTransactionLocked(_ s: inout State) {
        if s.isIdle(scNetwork: scNetwork) {
            if let activity = s.activeActivity {
                ProcessInfo.processInfo.endActivity(activity)
                s.activeActivity = nil
            }
        } else if s.activeActivity == nil {
            s.activeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.suddenTerminationDisabled],
                reason: "com.clashyuer.helper.active")
        }
    }

    private func verifySameUIDOrUnowned(_ ownerUID: uid_t?, callerUID: uid_t, stage: String) throws {
        if let ownerUID, ownerUID != callerUID {
            throw HelperFault(
                code: .permissionDenied,
                stage: stage,
                message: "Active network session belongs to another desktop user.")
        }
    }

    public func handle(
        _ command: HelperCommand,
        connectionID: UUID,
        clientUID: uid_t = Darwin.getuid()
    ) -> HelperReply {
        var coreToTerminateSync: RegisteredCoreProcess?
        var supersededCoreAsync: RegisteredCoreProcess?
        let reply: HelperReply = withSerialState { s in
            guard !s.isShuttingDown else {
                return .failure(
                    HelperFault(code: .transport, stage: "xpc", message: "Helper is shutting down; retry."))
            }
            s.activeConnections[connectionID] = clientUID
            defer { updateTransactionLocked(&s) }

            do {
                switch command {
                case .ping:
                    let status = HelperStatus(
                        protocolVersion: HelperProductIdentity.protocolVersion,
                        hasActiveProxyOverride: scNetwork.hasProxyBackup,
                        hasActiveDNSOverride: scNetwork.hasDNSBackup,
                        activeTunDevice: s.activeTun?.interface.name)
                    return .status(status)

                case .setSystemProxy(let fields):
                    try verifySameUIDOrUnowned(
                        s.proxyOwner?.uid, callerUID: clientUID, stage: "proxy.set")
                    s.recoveredProxy = false
                    try scNetwork.setSystemProxy(fields)
                    s.proxyOwner = (connectionID, clientUID)
                    s.pendingProxyDisconnectClear = false
                    return .ok

                case .clearSystemProxy(let force):
                    try verifySameUIDOrUnowned(
                        s.proxyOwner?.uid, callerUID: clientUID, stage: "proxy.clear")
                    try clearNetworkPreferencesLocked(
                        &s, proxy: true, dns: false, force: force, sweepProxy: force)
                    return .ok

                case .setDNS(let servers):
                    try verifySameUIDOrUnowned(
                        s.dnsOwner?.uid, callerUID: clientUID, stage: "dns.set")
                    s.recoveredDNS = false
                    try scNetwork.setDNS(servers)
                    s.dnsOwner = (connectionID, clientUID)
                    s.pendingDNSDisconnectClear = false
                    return .ok

                case .clearDNS(let force):
                    try verifySameUIDOrUnowned(
                        s.dnsOwner?.uid, callerUID: clientUID, stage: "dns.clear")
                    try clearNetworkPreferencesLocked(
                        &s, proxy: false, dns: true, force: force, sweepDNS: force)
                    return .ok

                case .registerCoreProcess(let pid, let binaryPath):
                    try verifySameUIDOrUnowned(
                        s.registeredCore?.clientUID, callerUID: clientUID, stage: "core.register")
                    supersededCoreAsync = try registerCoreProcessLocked(
                        &s,
                        pid: pid,
                        binaryPath: binaryPath,
                        clientUID: clientUID,
                        connectionID: connectionID)
                    return .ok

                case .unregisterCoreProcess(let pid):
                    if let reg = s.registeredCore, reg.pid == pid,
                        reg.connectionID == connectionID || reg.clientUID == clientUID
                    {
                        reg.exitSource?.cancel()
                        s.registeredCore = nil
                    }
                    return .ok

                case .activateTun(let sessionID):
                    try activateTunLocked(&s, sessionID: sessionID, connectionID: connectionID)
                    return .ok

                case .closeTun(let sessionID):
                    try closeTunLocked(&s, sessionID: sessionID, connectionID: connectionID)
                    return .ok

                case .cleanupShutdown(let corePID, let tunSessionID, let clearProxy, let clearDNS):
                    if let corePID, let reg = s.registeredCore, reg.pid == corePID,
                        reg.connectionID == connectionID || reg.clientUID == clientUID
                    {
                        reg.exitSource?.cancel()
                        s.registeredCore = nil
                    }
                    let tunCleanup = Result {
                        if let tun = s.activeTun, tunSessionID == nil || tun.sessionID == tunSessionID,
                            tun.connectionID == connectionID || tun.clientUID == clientUID
                        {
                            try closeActiveTunLocked(&s, sessionID: tun.sessionID)
                        }
                    }
                    let canClearProxy = clearProxy && (s.proxyOwner == nil || s.proxyOwner?.uid == clientUID)
                    let canClearDNS = clearDNS && (s.dnsOwner == nil || s.dnsOwner?.uid == clientUID)
                    try clearNetworkPreferencesLocked(&s, proxy: canClearProxy, dns: canClearDNS)
                    try tunCleanup.get()
                    return .ok

                case .recoverNetwork(let id, let proxyOnly, let sweepProxy, let sweepDNS):
                    try verifySameUIDOrUnowned(
                        s.activeTun?.clientUID, callerUID: clientUID, stage: "restore")
                    try verifySameUIDOrUnowned(
                        s.proxyOwner?.uid, callerUID: clientUID, stage: "restore")
                    try verifySameUIDOrUnowned(
                        s.dnsOwner?.uid, callerUID: clientUID, stage: "restore")
                    try verifySameUIDOrUnowned(
                        s.registeredCore?.clientUID, callerUID: clientUID, stage: "restore")
                    if s.manualRecovery?.id != id || s.manualRecovery?.uid != clientUID {
                        s.manualRecovery = (id, clientUID)
                        s.recoveredProxy = false
                        s.recoveredDNS = false
                    }
                    try clearNetworkPreferencesLocked(
                        &s, proxy: !s.recoveredProxy, dns: !proxyOnly && !s.recoveredDNS,
                        force: true, sweepProxy: sweepProxy, sweepDNS: sweepDNS, manualRecovery: true)
                    if !proxyOnly {
                        coreToTerminateSync = s.registeredCore
                        try closeTunAndUnregisterCoreLocked(&s)
                    }
                    return .ok
                }
            } catch let error as CommittedNetworkSettingsError {
                // Commit reached disk. Keep the originating lease even if live application or its
                // acknowledgement failed, so disconnect recovery can restore this caller's changes.
                switch command {
                case .setSystemProxy:
                    s.proxyOwner = (connectionID, clientUID)
                    s.pendingProxyDisconnectClear = false
                case .setDNS:
                    s.dnsOwner = (connectionID, clientUID)
                    s.pendingDNSDisconnectClear = false
                default: break
                }
                return .failure(error.fault)
            } catch let fault as HelperFault {
                return .failure(fault)
            } catch {
                return .failure(HelperFault(code: .io, stage: "helper", message: error.localizedDescription))
            }
        }
        if let supersededCoreAsync {
            Self.terminateRegisteredCoreAsync(supersededCoreAsync)
        }
        if let coreToTerminateSync {
            Self.terminateRegisteredCoreSync(coreToTerminateSync)
        }
        return reply
    }

    public func openTun(
        plan: HelperTunNetworkPlan,
        connectionID: UUID,
        clientUID: uid_t = Darwin.getuid()
    ) -> (HelperReply, FileHandle?) {
        withSerialState { s in
            guard !s.isShuttingDown else {
                return (
                    .failure(
                        HelperFault(
                            code: .transport, stage: "xpc", message: "Helper is shutting down; retry.")),
                    nil
                )
            }
            s.activeConnections[connectionID] = clientUID
            defer { updateTransactionLocked(&s) }

            do {
                try verifySameUIDOrUnowned(
                    s.activeTun?.clientUID, callerUID: clientUID, stage: "tun.open")
                let profile = try HelperTunNetworkProfile(plan: plan)
                if let existing = s.activeTun {
                    if existing.connectionID != connectionID,
                        s.activeConnections[existing.connectionID] != nil
                    {
                        throw HelperFault(
                            code: .resourceOccupied,
                            stage: "tun.open",
                            message: "Another active client connection currently owns the TUN session.")
                    }
                    try closeActiveTunLocked(&s, sessionID: existing.sessionID)
                }

                let sessionID = UUID()
                let opened: HelperOpenedTunDevice
                do {
                    opened = try tunOpener.open(device: plan.device)
                } catch let fault as HelperFault where fault.code == .resourceOccupied && plan.device != nil {
                    opened = try tunOpener.open(device: nil)
                }

                guard let interface = try observeInterface(opened.name) else {
                    try? opened.handle.close()
                    throw HelperFault(
                        code: .io, stage: "tun.open", message: "Opened utun interface disappeared.")
                }

                var tun = ActiveTun(
                    sessionID: sessionID, connectionID: connectionID, clientUID: clientUID,
                    interface: interface, profile: profile)
                do {
                    try tunNetwork.setMTU(plan.mtu, on: interface)
                    try tunNetwork.addBatch(profile.addresses, on: interface, owned: &tun.appliedAddresses)
                } catch {
                    try? opened.handle.close()
                    if !tun.appliedAddresses.isEmpty {
                        tun.isClosing = true
                        s.activeTun = tun
                        scheduleDisconnectRecoveryLocked(&s)
                    }
                    throw error
                }
                s.activeTun = tun
                return (
                    .tunOpened(HelperTunSessionInfo(sessionID: sessionID, deviceName: interface.name)),
                    opened.handle
                )
            } catch let fault as HelperFault {
                return (.failure(fault), nil)
            } catch {
                return (
                    .failure(HelperFault(code: .io, stage: "tun.open", message: error.localizedDescription)),
                    nil
                )
            }
        }
    }

    private func activateTunLocked(_ s: inout State, sessionID: UUID, connectionID: UUID) throws {
        guard var tun = s.activeTun, tun.sessionID == sessionID else {
            throw HelperFault(code: .notFound, stage: "tun.activate", message: "TUN session not found.")
        }
        guard tun.connectionID == connectionID else {
            throw HelperFault(
                code: .permissionDenied, stage: "tun.activate",
                message: "TUN session belongs to another connection.")
        }
        guard !tun.isClosing else {
            throw tunNetworkFault(.recoveryBlocked, "TUN session cleanup is pending")
        }
        defer { s.activeTun = tun }
        try tunNetwork.reconcileRoutes(tun.profile.routes, on: tun.interface, owned: &tun.appliedRoutes)
    }

    private func closeTunLocked(_ s: inout State, sessionID: UUID, connectionID: UUID) throws {
        guard let tun = s.activeTun, tun.sessionID == sessionID else { return }
        guard tun.connectionID == connectionID else {
            throw HelperFault(
                code: .permissionDenied, stage: "tun.close",
                message: "TUN session belongs to another connection.")
        }
        try closeActiveTunLocked(&s, sessionID: sessionID)
    }

    private func closeActiveTunLocked(_ s: inout State, sessionID: UUID) throws {
        guard var tun = s.activeTun, tun.sessionID == sessionID else { return }
        do {
            try tunNetwork.removeBatchIfUnchanged(&tun.appliedRoutes, on: tun.interface)
            try tunNetwork.removeBatchIfUnchanged(&tun.appliedAddresses, on: tun.interface)
            s.activeTun = nil
        } catch {
            tun.isClosing = true
            s.activeTun = tun
            if !s.isShuttingDown { scheduleDisconnectRecoveryLocked(&s) }
            throw error
        }
    }

    private func closeTunAndUnregisterCoreLocked(_ s: inout State) throws {
        s.registeredCore?.exitSource?.cancel()
        s.registeredCore = nil
        if let tun = s.activeTun { try closeActiveTunLocked(&s, sessionID: tun.sessionID) }
    }

    private func clearNetworkPreferencesLocked(
        _ s: inout State, proxy: Bool, dns: Bool, force: Bool = false, sweepProxy: Bool = false,
        sweepDNS: Bool = false, manualRecovery: Bool = false
    ) throws {
        var firstError: Error?
        if proxy {
            do {
                try scNetwork.clearSystemProxy(force: force, sweep: sweepProxy)
                if manualRecovery { s.recoveredProxy = true }
                s.proxyOwner = nil
                s.pendingProxyDisconnectClear = false
            } catch {
                s.pendingProxyDisconnectClear =
                    s.proxyOwner.map { s.activeConnections[$0.connectionID] == nil }
                    ?? scNetwork.hasProxyBackup
                firstError = error
            }
        }
        if dns {
            do {
                try scNetwork.clearDNS(force: force, sweep: sweepDNS)
                if manualRecovery { s.recoveredDNS = true }
                s.dnsOwner = nil
                s.pendingDNSDisconnectClear = false
            } catch {
                s.pendingDNSDisconnectClear =
                    s.dnsOwner.map { s.activeConnections[$0.connectionID] == nil } ?? scNetwork.hasDNSBackup
                if firstError == nil { firstError = error }
            }
        }
        if !s.isShuttingDown
            && (s.pendingProxyDisconnectClear || s.pendingDNSDisconnectClear
                || s.activeTun?.isClosing == true)
        {
            scheduleDisconnectRecoveryLocked(&s)
        } else {
            s.disconnectRecoveryTimer?.cancel()
            s.disconnectRecoveryTimer = nil
            s.disconnectRecoveryAttempt = 0
        }
        if let firstError { throw firstError }
    }

    public func shutdownAndRestoreAll() {
        let (coreToKill, activityToRelease): (RegisteredCoreProcess?, NSObjectProtocol?) = withSerialState {
            s in
            s.isShuttingDown = true
            // Pass `force: false` on SIGTERM (reboot / service update) so manual or external VPN
            // proxy/DNS changes are never clobbered; hold `activeActivity` until cleanup finishes.
            let core = s.registeredCore
            try? closeTunAndUnregisterCoreLocked(&s)
            try? clearNetworkPreferencesLocked(&s, proxy: true, dns: true)
            let activity = s.activeActivity
            s.activeActivity = nil
            return (core, activity)
        }
        if let coreToKill {
            Self.terminateRegisteredCoreSync(coreToKill)
        }
        withSerialState { s in
            if let tun = s.activeTun { try? closeActiveTunLocked(&s, sessionID: tun.sessionID) }
        }
        if let activityToRelease {
            ProcessInfo.processInfo.endActivity(activityToRelease)
        }
    }

    public func clientDisconnected(connectionID: UUID) {
        let orphanCore: RegisteredCoreProcess? = withSerialState { s in
            guard !s.isShuttingDown else { return nil }
            s.activeConnections.removeValue(forKey: connectionID)
            if let tun = s.activeTun, tun.connectionID == connectionID {
                try? closeActiveTunLocked(&s, sessionID: tun.sessionID)
            }
            var core: RegisteredCoreProcess?
            if let reg = s.registeredCore, reg.connectionID == connectionID {
                reg.exitSource?.cancel()
                core = reg
                s.registeredCore = nil
            }
            let clearProxy = s.proxyOwner?.connectionID == connectionID
            let clearDNS = s.dnsOwner?.connectionID == connectionID
            try? clearNetworkPreferencesLocked(&s, proxy: clearProxy, dns: clearDNS)
            updateTransactionLocked(&s)
            return core
        }
        if let orphanCore {
            Self.terminateRegisteredCoreAsync(orphanCore)
        }
    }

    private func scheduleDisconnectRecoveryLocked(_ s: inout State) {
        guard s.disconnectRecoveryTimer == nil else { return }
        let delayMs: Int
        if s.disconnectRecoveryAttempt < 8 {
            delayMs = min(2000, 200 << min(4, s.disconnectRecoveryAttempt))
        } else {
            delayMs = 15_000
        }
        let timer = DispatchSource.makeTimerSource(queue: serialQueue)
        timer.schedule(deadline: .now() + .milliseconds(delayMs), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.attemptDisconnectRecovery()
        }
        s.disconnectRecoveryTimer = timer
        timer.resume()
    }

    private func attemptDisconnectRecovery() {
        withSerialState { s in
            s.disconnectRecoveryTimer?.cancel()
            s.disconnectRecoveryTimer = nil
            guard !s.isShuttingDown else {
                s.pendingProxyDisconnectClear = false
                s.pendingDNSDisconnectClear = false
                s.disconnectRecoveryAttempt = 0
                updateTransactionLocked(&s)
                return
            }
            s.disconnectRecoveryAttempt += 1
            if let tun = s.activeTun, tun.isClosing {
                try? closeActiveTunLocked(&s, sessionID: tun.sessionID)
            }
            if let owner = s.proxyOwner, s.activeConnections[owner.connectionID] != nil {
                s.pendingProxyDisconnectClear = false
            }
            if let owner = s.dnsOwner, s.activeConnections[owner.connectionID] != nil {
                s.pendingDNSDisconnectClear = false
            }
            let clearProxy = s.pendingProxyDisconnectClear
            let clearDNS = s.pendingDNSDisconnectClear
            try? clearNetworkPreferencesLocked(&s, proxy: clearProxy, dns: clearDNS)
            updateTransactionLocked(&s)
        }
    }

    // MARK: - Kernel `p_uniqueid`-Verified Orphan Core Cleanup (`[1.7]`, `[5.6]`)

    private func registerCoreProcessLocked(
        _ s: inout State,
        pid: Int32,
        binaryPath: String,
        clientUID: uid_t,
        connectionID: UUID
    ) throws -> RegisteredCoreProcess? {
        guard pid > 1, pid != Darwin.getpid(), !binaryPath.isEmpty, !binaryPath.contains("\0") else {
            throw HelperFault(
                code: .invalidInput, stage: "core.register", message: "Invalid core PID or path.")
        }
        guard
            let verified = Self.inspectVerifiedProcess(
                pid: pid, expectedPath: nil, expectedUID: clientUID),
            verified.actualPath.contains("/cores/")
        else {
            throw HelperFault(
                code: .permissionDenied, stage: "core.register",
                message: "Core PID does not match caller UID or executable path.")
        }
        let callerResolved = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath().path
        guard verified.actualPath == callerResolved else {
            throw HelperFault(
                code: .permissionDenied, stage: "core.register",
                message: "Core PID does not match caller UID or executable path.")
        }

        var superseded: RegisteredCoreProcess?
        if let existing = s.registeredCore {
            existing.exitSource?.cancel()
            if existing.pid != pid {
                superseded = existing
            }
            s.registeredCore = nil
        }

        let procSource = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: serialQueue)
        let expectedUniqueID = verified.uniqueStamp
        procSource.setEventHandler { [weak self] in
            guard let self else { return }
            self.withSerialState { st in
                if let reg = st.registeredCore, reg.pid == pid, reg.uniqueID == expectedUniqueID {
                    reg.exitSource?.cancel()
                    st.registeredCore = nil
                    self.updateTransactionLocked(&st)
                }
            }
        }
        procSource.resume()

        s.registeredCore = RegisteredCoreProcess(
            pid: pid,
            uniqueID: verified.uniqueStamp,
            resolvedBinaryPath: verified.actualPath,
            clientUID: clientUID,
            connectionID: connectionID,
            exitSource: procSource)
        return superseded
    }

    private static func inspectVerifiedProcess(
        pid: pid_t,
        expectedPath: String?,
        expectedUID: uid_t,
        expectedUniqueID: UInt64? = nil
    ) -> (uniqueStamp: UInt64, actualPath: String)? {
        guard pid > 1, pid != Darwin.getpid() else { return nil }

        var bsdInfo = proc_bsdinfo()
        let infoSize = proc_pidinfo(
            pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard infoSize == Int32(MemoryLayout<proc_bsdinfo>.size),
            bsdInfo.pbi_uid == expectedUID,
            bsdInfo.pbi_ruid == expectedUID,
            bsdInfo.pbi_svuid == expectedUID,
            (bsdInfo.pbi_flags & UInt32(PROC_FLAG_PSUGID)) == 0
        else { return nil }

        var rusage = rusage_info_v0()
        let rusageOK: Bool = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V0, rebound) == 0
            }
        }
        let uniqueStamp: UInt64
        if rusageOK, rusage.ri_proc_start_abstime != 0 {
            uniqueStamp = rusage.ri_proc_start_abstime
        } else {
            uniqueStamp = (bsdInfo.pbi_start_tvsec &* 1_000_000) &+ bsdInfo.pbi_start_tvusec
        }
        guard uniqueStamp != 0 else { return nil }
        if let expectedUniqueID, uniqueStamp != expectedUniqueID {
            return nil
        }

        let pathCapacity = Int(MAXPATHLEN) * 4
        let rawPath: String? = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: pathCapacity) { buf in
            let len = proc_pidpath(pid, buf.baseAddress, UInt32(pathCapacity))
            guard len > 0, len <= pathCapacity else { return nil }
            return String(decoding: buf.prefix(Int(len)), as: UTF8.self)
        }
        guard let rawPath else { return nil }
        let actualPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
        if let expectedPath, actualPath != expectedPath {
            return nil
        }
        return (uniqueStamp, actualPath)
    }

    private static func terminateRegisteredCoreSync(_ core: RegisteredCoreProcess) {
        guard
            inspectVerifiedProcess(
                pid: core.pid,
                expectedPath: core.resolvedBinaryPath,
                expectedUID: core.clientUID,
                expectedUniqueID: core.uniqueID) != nil
        else { return }

        let exitedSemaphore = DispatchSemaphore(value: 0)
        let procSource = DispatchSource.makeProcessSource(
            identifier: core.pid,
            eventMask: .exit,
            queue: .global(qos: .utility))
        procSource.setEventHandler {
            exitedSemaphore.signal()
        }
        procSource.resume()
        defer { procSource.cancel() }

        _ = Darwin.kill(core.pid, SIGTERM)
        if Darwin.kill(core.pid, 0) != 0 && errno == ESRCH {
            return
        }
        if exitedSemaphore.wait(timeout: .now() + .milliseconds(450)) == .success {
            return
        }
        if inspectVerifiedProcess(
            pid: core.pid,
            expectedPath: core.resolvedBinaryPath,
            expectedUID: core.clientUID,
            expectedUniqueID: core.uniqueID) != nil
        {
            _ = Darwin.kill(core.pid, SIGKILL)
        }
    }

    private static func terminateRegisteredCoreAsync(_ core: RegisteredCoreProcess) {
        DispatchQueue.global(qos: .utility).async {
            terminateRegisteredCoreSync(core)
        }
    }
}

/// Executes XPC commands synchronously on `NSXPCConnection`'s native serial queue so per-connection
/// ordering and `invalidationHandler` teardown are strictly FIFO with zero extra `Task` allocations.
final class HelperConnectionHandler: NSObject, HelperXPCInterface, Sendable {
    let connectionID = UUID()
    private let state: HelperState
    private let clientUID: uid_t

    init(state: HelperState, clientUID: uid_t) {
        self.state = state
        self.clientUID = clientUID
    }

    func disconnect() {
        state.clientDisconnected(connectionID: connectionID)
    }

    func send(_ request: Data, reply: @escaping (Data) -> Void) {
        guard request.count <= HelperXPC.maximumFrameBytes,
            let command = try? HelperXPC.decode(HelperCommand.self, from: request)
        else {
            let err = HelperReply.failure(
                HelperFault(code: .invalidInput, stage: "xpc", message: "Malformed command."))
            reply((try? HelperXPC.encode(err)) ?? Data())
            return
        }
        let response = state.handle(command, connectionID: connectionID, clientUID: clientUID)
        reply((try? HelperXPC.encode(response)) ?? Data())
    }

    func openTun(_ planData: Data, reply: @escaping (Data, FileHandle?) -> Void) {
        guard planData.count <= HelperXPC.maximumFrameBytes,
            let plan = try? HelperXPC.decode(HelperTunNetworkPlan.self, from: planData)
        else {
            let err = HelperReply.failure(
                HelperFault(code: .invalidInput, stage: "xpc", message: "Malformed TUN plan."))
            reply((try? HelperXPC.encode(err)) ?? Data(), nil)
            return
        }
        let (response, handle) = state.openTun(
            plan: plan, connectionID: connectionID, clientUID: clientUID)
        reply((try? HelperXPC.encode(response)) ?? Data(), handle)
    }
}

public final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    private struct SendableXPCBox: @unchecked Sendable {
        let connection: NSXPCConnection
    }

    private let authenticator = HelperCallerAuthenticator()
    private let state: HelperState
    private let liveConnections = Mutex<[UUID: SendableXPCBox]>([:])

    public override init() {
        self.state = HelperState()
        super.init()
    }

    public func shutdownAndRestoreAllSync() {
        // Invalidate accepted peer XPC connections BEFORE terminating registered `mihomo` so the app
        // observes XPC interruption while `coreState.runningInfo` is still active (`[P1-10]`).
        let openPeers = liveConnections.withLock { map -> [SendableXPCBox] in
            let all = Array(map.values)
            map.removeAll()
            return all
        }
        for box in openPeers {
            box.connection.invalidationHandler = nil
            box.connection.invalidate()
        }
        state.shutdownAndRestoreAll()
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection)
        -> Bool
    {
        guard !state.isExiting else { return false }
        do {
            try authenticator.verify(newConnection)
        } catch {
            return false
        }
        let clientUID = newConnection.effectiveUserIdentifier
        let handler = HelperConnectionHandler(state: state, clientUID: clientUID)
        // Register the accepted connection BEFORE `resume()` so an expiring idleTimer cannot
        // `Darwin._exit(0)` between accept and the first incoming XPC message (`[1.8]`).
        guard state.clientConnected(connectionID: handler.connectionID, clientUID: clientUID) else {
            return false
        }
        let connID = handler.connectionID
        let box = SendableXPCBox(connection: newConnection)
        liveConnections.withLock { $0[connID] = box }
        newConnection.exportedInterface = HelperXPC.makeInterface()
        newConnection.exportedObject = handler
        newConnection.invalidationHandler = { [weak self] in
            _ = self?.liveConnections.withLock { $0.removeValue(forKey: connID) }
            handler.disconnect()
        }
        newConnection.resume()
        return true
    }
}
