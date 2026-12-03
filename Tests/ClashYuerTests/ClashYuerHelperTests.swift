import ClashYuerHelperProtocol
import Darwin
import Foundation
import XCTest

@testable import ClashYuerHelperCore
@testable import ClashYuerKit

final class ClashYuerHelperTests: XCTestCase {
    // MARK: - Test Doubles

    final class MockSCNetwork: HelperSystemNetworkAdapting, SystemProxyPreferences, @unchecked Sendable {
        var hasProxyBackup = false
        var hasDNSBackup = false
        var proxyClearCount = 0
        var dnsClearCount = 0
        var failClearAttemptsRemaining = 0
        var onNextClear: (() -> Void)?
        var failSet = false
        var applyError: CommittedNetworkSettingsError?
        var lastProxyFields: HelperProxyFields?

        func setSystemProxy(_ fields: HelperProxyFields) throws {
            if failSet { throw HelperFault(code: .resourceOccupied, stage: "test", message: "Busy") }
            hasProxyBackup = true
            lastProxyFields = fields
            if let applyError { throw applyError }
        }

        func clearSystemProxy(force: Bool) throws {
            proxyClearCount += 1
            onNextClear?()
            onNextClear = nil
            try checkClearFailure()
            hasProxyBackup = false
        }

        func setDNS(_ servers: [String]) throws {
            hasDNSBackup = true
            if let applyError { throw applyError }
        }

        func clearDNS(force: Bool) throws {
            dnsClearCount += 1
            try checkClearFailure()
            hasDNSBackup = false
        }

        func clearSystemProxy(force: Bool, timeoutSeconds: Double) throws {
            try clearSystemProxy(force: force)
        }

        func cleanupShutdown(
            corePID: Int32?, tunSessionID: UUID?, clearProxy: Bool, clearDNS: Bool, timeoutSeconds: Double
        ) throws {
            if clearProxy { try clearSystemProxy(force: false) }
            if clearDNS { try self.clearDNS(force: false) }
        }

        private func checkClearFailure() throws {
            if failClearAttemptsRemaining > 0 {
                failClearAttemptsRemaining -= 1
                throw HelperFault(code: .resourceOccupied, stage: "test", message: "Busy")
            }
        }
    }

    final class MockTunOpener: HelperTunDeviceOpening, @unchecked Sendable {
        var requestedDevices: [String?] = []
        var occupiedDevices: Set<String> = []

        func open(device: String?) throws -> HelperOpenedTunDevice {
            requestedDevices.append(device)
            if let device, occupiedDevices.contains(device) {
                throw HelperFault(code: .resourceOccupied, stage: "tun.device", message: "Busy")
            }
            let pipe = Pipe()
            let assigned = device ?? "utun99"
            return HelperOpenedTunDevice(name: assigned, handle: pipe.fileHandleForReading)
        }
    }

    final class MockTunNetwork: HelperTunNetworkApplying, @unchecked Sendable {
        var appliedMTU: UInt16?
        var activeChanges: [HelperTunNetworkChange] = []

        func setMTU(_ mtu: UInt16, on interface: HelperTunInterfaceIdentity) throws {
            appliedMTU = mtu
        }

        func observe(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws
            -> HelperTunNetworkObservation
        {
            activeChanges.contains(change) ? .matches : .absent
        }

        func addBatch(_ changes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity) throws {
            for change in changes {
                if activeChanges.contains(change) {
                    throw HelperFault(code: .resourceOccupied, stage: "tun.network", message: "Duplicate")
                }
                activeChanges.append(change)
            }
        }

        @discardableResult
        func reconcileRoutes(_ routes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity)
            throws -> [HelperTunNetworkChange]
        {
            for route in routes where !activeChanges.contains(route) {
                activeChanges.append(route)
            }
            return routes
        }

        func removeBatchIfUnchanged(
            _ changes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity
        ) {
            for change in changes {
                if let idx = activeChanges.firstIndex(of: change) {
                    activeChanges.remove(at: idx)
                }
            }
        }
    }

    final class MockIPv4RoutingSystem: HelperTunNetworkSystemCalls, @unchecked Sendable {
        let iface = HelperTunInterfaceIdentity(name: "utun42", index: 42)
        var currentMTU: Int32 = 1500
        var addrs: [HelperTunIPv4InterfaceAddress] = []
        var routeMessages: [[UInt8]] = []
        var dumpCount = 0
        var addedRoutes: [String] = []
        let interfaceNames: [UInt16: String] = [3: "utun3", 5: "en0", 7: "utun7", 42: "utun42"]

        func interface(named name: String) throws -> HelperTunInterfaceIdentity? {
            name == iface.name ? iface : nil
        }
        func interfaceName(forIndex index: UInt16) -> String? { interfaceNames[index] }
        func mtu(on name: String) throws -> Int32 { currentMTU }
        func setMTU(_ mtu: Int32, on name: String) throws { currentMTU = mtu }
        func addresses(on name: String) throws -> [HelperTunIPv4InterfaceAddress] { addrs }
        func ipv6Addresses(
            matching local: HelperTunIPv6Value, on interface: HelperTunInterfaceIdentity
        ) throws -> [HelperTunIPv6AddressEntry] { [] }
        func dumpRouteTable() throws -> [UInt8] {
            dumpCount += 1
            return routeMessages.flatMap { $0 }
        }
        func dumpIPv6RouteTable() throws -> [UInt8] { [] }
        func add(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
            switch change {
            case .address(let a):
                addrs.append(a)
            case .route(let r):
                addedRoutes.append("\(r.destination.address)/\(r.destination.length)")
                routeMessages.append(
                    ClashYuerHelperTests.routeTableMessage(route: r, index: UInt16(interface.index)))
            case .ipv6:
                break
            }
        }
        func delete(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
            switch change {
            case .address(let a):
                addrs.removeAll { $0 == a }
            case .route(let r):
                let target = ClashYuerHelperTests.routeTableMessage(
                    route: r, index: UInt16(interface.index))
                routeMessages.removeAll { $0 == target }
            case .ipv6:
                break
            }
        }

    }

    static func routeTableMessage(route: HelperTunIPv4Route, index: UInt16) -> [UInt8] {
        func sock4(_ ip: UInt32) -> [UInt8] {
            var s = sockaddr_in()
            s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            s.sin_family = sa_family_t(AF_INET)
            s.sin_addr.s_addr = ip.bigEndian
            return withUnsafeBytes(of: s) { Array($0) }
        }
        var body = sock4(route.destination.rawAddress) + sock4(route.gateway)
        var addrsMask = RTA_DST | RTA_GATEWAY
        if route.destination.length < 32 {
            body += sock4(route.destination.netmask)
            addrsMask |= RTA_NETMASK
        }
        var hdr = rt_msghdr2()
        hdr.rtm_msglen = UInt16(MemoryLayout<rt_msghdr2>.size + body.count)
        hdr.rtm_version = UInt8(RTM_VERSION)
        hdr.rtm_type = UInt8(RTM_GET2)
        hdr.rtm_index = index
        hdr.rtm_flags = route.flags
        hdr.rtm_addrs = addrsMask
        return withUnsafeBytes(of: hdr) { Array($0) } + body
    }

    func makeHelperState(
        sc: MockSCNetwork = MockSCNetwork(), opener: MockTunOpener = MockTunOpener(),
        network: MockTunNetwork = MockTunNetwork(), index: UInt32 = 9
    ) -> HelperState {
        HelperState(
            scNetwork: sc, tunOpener: opener, tunNetwork: network,
            observeInterface: { .init(name: $0, index: index) })
    }

    func validPlan(device: String? = "utun10") -> HelperTunNetworkPlan {
        let local = TunIPv4.parse("198.18.0.1")!
        let prefix = TunIPv4Prefix(address: "0.0.0.0", length: 1)!
        return HelperTunNetworkPlan(
            device: device,
            mtu: 9000,
            addresses: [.ipv4(local: local, peer: local, prefixLength: 30)],
            routes: [.ipv4(destination: prefix, gateway: local)])
    }

    // MARK: - BUG-5: Ownership Isolation & Atomic Disconnect

    func testHelperStateOwnershipIsolationAcrossReconnectingClients() {
        let sc = MockSCNetwork()
        let state = makeHelperState(sc: sc)
        let connA = UUID()
        let connB = UUID()

        _ = state.handle(
            .setSystemProxy(HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7890))),
            connectionID: connA)
        _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: connA)
        _ = state.handle(
            .setSystemProxy(HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7891))),
            connectionID: connB)
        _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: connB)

        state.clientDisconnected(connectionID: connA)
        XCTAssertEqual(sc.proxyClearCount, 0, "Stale client A disconnecting must not clear client B's proxy")
        XCTAssertEqual(sc.dnsClearCount, 0, "Stale client A disconnecting must not clear client B's DNS")

        state.clientDisconnected(connectionID: connB)
        XCTAssertEqual(sc.proxyClearCount, 1)
        XCTAssertEqual(sc.dnsClearCount, 1)

        sc.applyError = CommittedNetworkSettingsError(
            fault: .init(code: .io, stage: "test", message: "Apply"))
        for command in [HelperCommand.setSystemProxy(.init()), .setDNS(["127.0.0.1"])] {
            guard case .failure(let fault) = state.handle(command, connectionID: connA) else {
                return XCTFail("Expected an Apply failure")
            }
            XCTAssertEqual(fault.code, .io)
        }
        state.clientDisconnected(connectionID: connB)
        XCTAssertTrue(sc.hasProxyBackup && sc.hasDNSBackup)
        state.clientDisconnected(connectionID: connA)
        XCTAssertFalse(sc.hasProxyBackup || sc.hasDNSBackup)
    }

    func testCommittedPreferencesRetryApplyAcrossHelperRestart() throws {
        typealias Adapter = SystemConfigurationNetworkAdapter
        let url = makeTempStorage().rootURL.appendingPathComponent("baseline.json")
        func open() -> Adapter { Adapter(baselineURL: url, requireRootOwnership: false) }
        let writer = open()
        var baseline: Adapter.Baseline? = writer.loadBaseline()
        var committed = false
        XCTAssertThrowsError(
            try writer.commitAndApply(
                .proxy, changed: true, baseline: &baseline, committed: &committed, commit: { false },
                apply: {
                    XCTFail("Apply before a successful commit")
                    return false
                })
        ) { XCTAssertTrue($0 is HelperFault) }
        XCTAssertFalse(committed)
        XCTAssertNil(open().loadBaseline().pendingApply)
        var disk: Set<Adapter.PreferenceKind> = []
        var effective: Set<Adapter.PreferenceKind> = []
        for kind in [Adapter.PreferenceKind.proxy, .dns] {
            committed = false
            XCTAssertThrowsError(
                try writer.commitAndApply(
                    kind, changed: true, baseline: &baseline, committed: &committed,
                    commit: { disk.insert(kind).inserted },
                    apply: { false })
            ) { XCTAssertTrue($0 is CommittedNetworkSettingsError) }
            XCTAssertTrue(committed)
        }
        let reader = open()
        baseline = reader.loadBaseline()
        XCTAssertEqual(disk, [.dns, .proxy])
        XCTAssertTrue(effective.isEmpty)
        XCTAssertEqual(baseline?.pendingApply, disk)
        for kind in [Adapter.PreferenceKind.proxy, .dns] {
            var applies = 0
            for _ in 0..<2 {
                try reader.commitAndApply(
                    kind, changed: false, baseline: &baseline, committed: &committed,
                    commit: {
                        XCTFail("Repeated commit")
                        return false
                    },
                    apply: {
                        applies += 1
                        effective.insert(kind)
                        return true
                    })
            }
            XCTAssertEqual(applies, 1)
            XCTAssertEqual(open().loadBaseline().pendingApply, kind == .proxy ? [.dns] : nil)
        }
        XCTAssertEqual(effective, disk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    final class AnonymousHelper: NSObject, NSXPCListenerDelegate, Sendable {
        let state: HelperState
        init(_ state: HelperState) { self.state = state }
        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
            -> Bool
        {
            let handler = HelperConnectionHandler(state: state, clientUID: getuid())
            connection.exportedInterface = HelperXPC.makeInterface()
            connection.exportedObject = handler
            connection.invalidationHandler = { handler.disconnect() }
            connection.resume()
            return true
        }
    }

    func testLateProxyClearAndPingPreserveLeasesUntilDisconnect() async throws {
        let sc = MockSCNetwork()
        let routes = MockTunNetwork()
        let service = AnonymousHelper(makeHelperState(sc: sc, network: routes))
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(service) {}
        }
        let endpoint = listener.endpoint
        let client = HelperClient(makeConnection: { NSXPCConnection(listenerEndpoint: endpoint) })
        let (tun, handle) = try await client.openTun(plan: validPlan())
        defer { try? handle.close() }
        try await client.activateTun(sessionID: tun.sessionID)
        try await client.setDNS(["198.18.0.2"])
        let (child, binaryPath, exited) = try startTestCore()
        try await client.registerCoreProcess(pid: child.processIdentifier, binaryPath: binaryPath)
        let epoch = await client.activeConnectionEpoch()
        let release = DispatchSemaphore(value: 0)
        sc.onNextClear = { _ = release.wait(timeout: .now() + 3) }
        do {
            try await client.clearSystemProxy(timeoutSeconds: 0.05)
            XCTFail("Expected reply deadline")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        do {
            _ = try await client.ping(timeoutSeconds: 0.05)
            XCTFail("The status reply is queued behind the outstanding clear")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        release.signal()
        let fields = HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7891))
        try await client.setSystemProxy(fields)
        let status = try await client.ping()
        let currentEpoch = await client.activeConnectionEpoch()
        XCTAssertEqual(currentEpoch, epoch)
        XCTAssertEqual(status.activeTunDevice, tun.deviceName)
        XCTAssertFalse(routes.activeChanges.isEmpty)
        XCTAssertTrue(status.hasActiveDNSOverride)
        XCTAssertEqual(Darwin.kill(child.processIdentifier, 0), 0)
        XCTAssertTrue(status.hasActiveProxyOverride)
        XCTAssertEqual(sc.lastProxyFields, fields)
        await client.disconnect()
        await fulfillment(of: [exited], timeout: 3)
        XCTAssertFalse(child.isRunning)
        let cleared = try await client.ping()
        XCTAssertNil(cleared.activeTunDevice)
        XCTAssertTrue(routes.activeChanges.isEmpty)
        XCTAssertFalse(cleared.hasActiveDNSOverride || cleared.hasActiveProxyOverride)
        await client.disconnect()
    }

    func testFailedOrphanPreferenceRestoreRetriesAndPreservesNewOwner() async throws {
        let startup = HelperCommand.cleanupShutdown(
            corePID: nil, tunSessionID: nil, clearProxy: true, clearDNS: true)
        for (restarted, command) in [(false, nil), (false, HelperCommand.restoreAll), (true, startup)] {
            let sc = MockSCNetwork()
            let state = makeHelperState(sc: sc)
            let owner = UUID()
            let recovery = UUID()
            let nextOwner = UUID()
            if restarted {
                sc.hasProxyBackup = true
                sc.hasDNSBackup = true
            } else {
                let dnsOwner = UUID()
                _ = state.handle(.setSystemProxy(.init()), connectionID: owner)
                _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: dnsOwner)
                sc.failClearAttemptsRemaining = 2
                state.clientDisconnected(connectionID: owner)
                state.clientDisconnected(connectionID: dnsOwner)
            }
            if let command {
                sc.failClearAttemptsRemaining = 2
                guard case .failure = state.handle(command, connectionID: recovery) else {
                    return XCTFail("Expected both restores to fail")
                }
                state.clientDisconnected(connectionID: recovery)
            }
            if restarted {
                _ = state.handle(.setSystemProxy(.init()), connectionID: nextOwner)
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while case .status(let status) = state.handle(.ping, connectionID: nextOwner),
                status.hasActiveDNSOverride && ContinuousClock.now < deadline
            {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard case .status(let status) = state.handle(.ping, connectionID: nextOwner) else {
                return XCTFail("Expected a network status report")
            }
            XCTAssertFalse(status.hasActiveDNSOverride)
            XCTAssertEqual(status.hasActiveProxyOverride, restarted)
            state.clientDisconnected(connectionID: nextOwner)
            XCTAssertTrue(state.isIdle)
        }
    }

    // MARK: - TUN Validation, Fallback, Idempotent Route Healing, and Connection Ownership

    func testHelperStateTunPreValidationFallbackAndOwnershipCheck() {
        let opener = MockTunOpener()
        opener.occupiedDevices = ["utun10"]
        let tunNet = MockTunNetwork()
        let state = makeHelperState(opener: opener, network: tunNet, index: 15)
        let connA = UUID()
        let connB = UUID()

        // 1. Busy requested utun10 falls back cleanly to kernel-assigned utun99
        let (openReply, handle) = state.openTun(plan: validPlan(device: "utun10"), connectionID: connA)
        XCTAssertNotNil(handle)
        guard case .tunOpened(let sessionInfo) = openReply else {
            return XCTFail("Expected .tunOpened, got \(openReply)")
        }
        XCTAssertEqual(sessionInfo.deviceName, "utun99")
        XCTAssertEqual(opener.requestedDevices, ["utun10", nil])

        // 2. Submitting an invalid TUN plan does NOT tear down the healthy active TUN
        let invalidPlan = HelperTunNetworkPlan(device: "eth0", mtu: 100, addresses: [], routes: [])
        let (invalidReply, invalidHandle) = state.openTun(plan: invalidPlan, connectionID: connA)
        XCTAssertNil(invalidHandle)
        guard case .failure(let fault) = invalidReply else { return XCTFail("Expected invalid plan failure") }
        XCTAssertEqual(fault.code, .invalidInput)
        guard case .status(let status) = state.handle(.ping, connectionID: connA) else {
            return XCTFail("Expected ping status")
        }
        XCTAssertEqual(status.activeTunDevice, "utun99")

        // A foreign connection cannot change the owner's TUN session.
        for command in [
            HelperCommand.activateTun(sessionID: sessionInfo.sessionID),
            .closeTun(sessionID: sessionInfo.sessionID),
        ] {
            guard case .failure(let fault) = state.handle(command, connectionID: connB) else {
                return XCTFail("Foreign operation succeeded")
            }
            XCTAssertEqual(fault.code, .permissionDenied)
        }

        // 4. Owner connection A can activate repeatedly (sleep/wake route healing) and close cleanly
        for _ in 0..<2 {
            guard case .ok = state.handle(.activateTun(sessionID: sessionInfo.sessionID), connectionID: connA)
            else { return XCTFail("Expected owner to activate TUN") }
            XCTAssertEqual(tunNet.activeChanges.count, 2, "Repeat activateTun must be idempotent")
        }
        if case .ok = state.handle(.closeTun(sessionID: sessionInfo.sessionID), connectionID: connA) {
            XCTAssertTrue(tunNet.activeChanges.isEmpty)
        } else {
            XCTFail("Expected closeTun to succeed for owner")
        }
    }

    // MARK: - SystemConfiguration Filtering, Proxy Encoding & Secure Baseline (SEC-5)

    func testFailedProxyClearKeepsPACAvailableUntilRetry() async throws {
        let sc = MockSCNetwork()
        let server = PACServer()
        let manager = SystemNetworkManager(
            proxyPreferences: sc, pacServer: server, storage: makeTempStorage())
        try await manager.applySystemProxy(settings: .init(mode: .pac, enabled: true), listeners: .init())
        let activeURL = await server.currentURL
        let url = try XCTUnwrap(activeURL)
        await manager.handleHelperSessionInterrupted()
        sc.failClearAttemptsRemaining = 3
        do {
            try await manager.clearSystemProxyBeforeStoppingCore()
            XCTFail("Clearing a busy system proxy must fail")
        } catch let fault as HelperFault { XCTAssertEqual(fault.code, .resourceOccupied) }
        let cleanupFailure = await manager.cleanupAll()
        XCTAssertNotNil(cleanupFailure)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let retryError = await manager.cleanupAll()
        XCTAssertNil(retryError)
        let stoppedURL = await server.currentURL
        XCTAssertNil(stoppedURL)
        XCTAssertEqual(sc.proxyClearCount, 4)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        await manager.handleHelperSessionInterrupted()
        sc.failClearAttemptsRemaining = 1
        do {
            try await manager.clearSystemProxyBeforeStoppingCore()
            XCTFail("An interrupted manual lease still requires confirmed restoration")
        } catch let fault as HelperFault { XCTAssertEqual(fault.code, .resourceOccupied) }
        XCTAssertTrue(sc.hasProxyBackup)
        let firstAttempt = expectation(description: "Stopped-core cleanup began")
        sc.onNextClear = { firstAttempt.fulfill() }
        sc.failClearAttemptsRemaining = 1
        let cleanup = Task { await manager.cleanupAll() }
        await fulfillment(of: [firstAttempt], timeout: 2)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        let cleanupError = await cleanup.value
        XCTAssertNil(cleanupError)
        XCTAssertTrue(
            sc.hasProxyBackup, "The cleanup retry must finish before granting the replacement lease")
    }

    private func startTestCore() throws -> (Process, String, XCTestExpectation) {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let binary = storage.coreBinaryURL(engineID: "mihomo", id: UUID())
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
        let child = Process()
        child.executableURL = binary
        child.arguments = ["60"]
        let exited = expectation(description: "Registered child exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        addTeardownBlock { if child.isRunning { child.terminate() } }
        return (child, binary.path, exited)
    }

    func testHelperShutdownTerminatesRegisteredCoreOnRestoreError() async throws {
        let (child, binaryPath, exited) = try startTestCore()
        let sc = MockSCNetwork()
        let state = makeHelperState(sc: sc)
        let reply = state.handle(
            .registerCoreProcess(pid: child.processIdentifier, binaryPath: binaryPath), connectionID: UUID())
        guard case .ok = reply else { return XCTFail("Registration failed: \(reply)") }
        sc.failClearAttemptsRemaining = 1
        state.shutdownAndRestoreAll()
        await fulfillment(of: [exited], timeout: 2)
    }

    func testSCInterfaceFilterProxyPreservationAndSecureBaseline() throws {
        // 1. Interface filtering excludes VPN/PPP/IPSec/Bluetooth/Bridge/utun, keeps Wi-Fi & Ethernet
        for (types, name, included) in [
            (["IEEE80211"], "en0", true), (["Ethernet"], "en5", true), (["PPP", "Ethernet"], "ppp0", false),
            (["IPSec"], "ipsec0", false), (["Bluetooth"], "en9", false), (["Bridge"], "bridge0", false),
            (["Ethernet"], "utun4", false),
        ] {
            XCTAssertEqual(
                SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: types, bsdName: name),
                included, name)
        }

        // 2. Proxy decode/encode clears disabled hosts on apply, but preserves user's saved disabled hosts on restore (`[5.2]`)
        let rawOriginal: [String: Any] = [
            "ProxyAutoConfigEnable": 1,
            "ProxyAutoConfigURLString": "http://corp.local/my proxy.pac",
            "ProxyAutoDiscoveryEnable": 1,
            "HTTPEnable": 0,
            "HTTPProxy": "stale.local",
            "HTTPPort": 8080,
            "ExceptionsList": ["*.corp.local"],
        ]
        let decoded = SystemConfigurationNetworkAdapter.decodeProxyState(rawOriginal)
        XCTAssertNil(SystemConfigurationNetworkAdapter.clearingResidualLoopbackProxies(in: rawOriginal))
        var mixed = rawOriginal
        mixed.merge(["SOCKSEnable": 1, "SOCKSProxy": "::1", "SOCKSPort": 7890]) { _, new in new }
        let cleaned = try XCTUnwrap(
            SystemConfigurationNetworkAdapter.clearingResidualLoopbackProxies(in: mixed))
        XCTAssertEqual(
            cleaned as NSDictionary, rawOriginal.merging(["SOCKSEnable": 0]) { _, new in new } as NSDictionary
        )
        XCTAssertEqual(decoded.rawPACURLString, "http://corp.local/my proxy.pac")
        XCTAssertEqual(decoded.autoDiscoveryEnabled, true)

        let applied = SystemConfigurationNetworkAdapter.encodeProxy(
            decoded.fields,
            rawPACURLOverride: decoded.rawPACURLString,
            autoDiscoveryOverride: decoded.autoDiscoveryEnabled,
            preserving: [:])
        XCTAssertEqual(applied["ProxyAutoConfigURLString"] as? String, "http://corp.local/my proxy.pac")
        XCTAssertEqual(applied["ProxyAutoDiscoveryEnable"] as? Int, 1)
        XCTAssertNil(applied["HTTPProxy"], "Disabled endpoint must clear stale host during active apply")
        XCTAssertNil(applied["HTTPPort"], "Disabled endpoint must clear stale port during active apply")

        let restoredBaseline = SystemConfigurationNetworkAdapter.encodeProxy(
            decoded.fields,
            rawPACURLOverride: decoded.rawPACURLString,
            autoDiscoveryOverride: decoded.autoDiscoveryEnabled,
            preserving: [:],
            preserveDisabledEndpoints: true)
        XCTAssertEqual(
            restoredBaseline["HTTPProxy"] as? String, "stale.local",
            "Restoring original baseline must preserve user's saved disabled corporate proxy host")
        XCTAssertEqual(restoredBaseline["HTTPPort"] as? Int, 8080)

        // 3. Baseline file enforces 0600 permissions, rejects symlinks, and never caches empty over corrupt file
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cy-helper-baseline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let baselineURL = dir.appendingPathComponent("baseline.json")
        let adapter = SystemConfigurationNetworkAdapter(baselineURL: baselineURL, requireRootOwnership: false)
        let saved = SystemConfigurationNetworkAdapter.Baseline(
            proxiesByService: nil, dnsByService: ["svc-1": ["8.8.8.8"]])
        try adapter.saveBaseline(saved)

        let attrs = try FileManager.default.attributesOfItem(atPath: baselineURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        let reloadedAdapter = SystemConfigurationNetworkAdapter(
            baselineURL: baselineURL, requireRootOwnership: false)
        XCTAssertEqual(reloadedAdapter.loadBaseline(), saved)

        // Replace with symlink -> must refuse to read or overwrite
        let victim = dir.appendingPathComponent("victim.txt")
        try Data("do-not-touch".utf8).write(to: victim)
        try FileManager.default.removeItem(at: baselineURL)
        try FileManager.default.createSymbolicLink(at: baselineURL, withDestinationURL: victim)
        let symlinkAdapter = SystemConfigurationNetworkAdapter(
            baselineURL: baselineURL, requireRootOwnership: false)
        XCTAssertNil(symlinkAdapter.loadBaseline().dnsByService)
        XCTAssertThrowsError(try symlinkAdapter.saveBaseline(saved))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "do-not-touch")
    }

    // MARK: - SEC-4 & SEC-6: Authenticator Hardening, copyName Bounds & Protocol Parity

    func testAuthenticatorHardeningCopyNameBoundsAndProductIdentitySync() throws {
        // 1. Developer ID requirement strictly requires Developer ID OID and excludes Apple Development OID (`[2.3]`)
        let req = HelperCallerAuthenticator.developerIDRequirement(team: "ABCDE12345")
        XCTAssertTrue(req.contains("anchor apple generic"))
        XCTAssertTrue(req.contains("identifier \"\(HelperProductIdentity.clientIdentifier)\""))
        XCTAssertTrue(req.contains("certificate leaf[subject.OU] = \"ABCDE12345\""))
        XCTAssertTrue(req.contains("certificate leaf[field.1.2.840.113635.100.6.1.13] exists"))
        XCTAssertFalse(
            req.contains("1.2.840.113635.100.6.1.2"),
            "Production Developer ID Helper must NOT trust Apple Development client leaf certificates")

        // 2. Misconfigured Track 1 authenticator fails closed
        let misconfigured = HelperCallerAuthenticator(
            mode: .misconfigured("bad sig"), requireRootOwnership: false)
        XCTAssertThrowsError(try misconfigured.resolveRequirement())

        // 3. Local authenticator loads valid 40-char CDHash and rejects symlinks / wrong lengths
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cy-helper-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hashFile = dir.appendingPathComponent("local-client-cdhash")
        let validHex = String(repeating: "a", count: 40)
        try Data((validHex + "\n").utf8).write(to: hashFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hashFile.path)
        let localAuth = HelperCallerAuthenticator(
            mode: .localAuthorized, cdHashPath: hashFile.path, requireRootOwnership: false)
        let resolvedLocalReq = try localAuth.resolveRequirement()
        XCTAssertEqual(
            resolvedLocalReq,
            "identifier \"com.clashyuer\" and cdhash H\"\(validHex)\" and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
        )
        var parsedSecReq: SecRequirement?
        XCTAssertEqual(
            SecRequirementCreateWithString(resolvedLocalReq as CFString, [], &parsedSecReq), errSecSuccess)
        XCTAssertEqual(SecRequirementCreateWithString(req as CFString, [], &parsedSecReq), errSecSuccess)

        let symHash = dir.appendingPathComponent("sym-cdhash")
        try FileManager.default.createSymbolicLink(at: symHash, withDestinationURL: hashFile)
        XCTAssertNil(
            HelperCallerAuthenticator.loadTrustedCDHash(path: symHash.path, requireRootOwnership: false))

        // 4. copyName truncates safely and always preserves trailing NUL byte
        var buf: (CChar, CChar, CChar, CChar, CChar, CChar) = (1, 1, 1, 1, 1, 1)
        copyName("utun1234567890", into: &buf)
        let bytes = withUnsafeBytes(of: buf) { Array($0) }
        XCTAssertEqual(bytes.last, 0, "copyName must guarantee trailing NUL termination")
        XCTAssertEqual(String(bytes: bytes.prefix(5), encoding: .utf8), "utun1")

        // 5. SEC-6: ProductIdentity.json helperProtocol must match HelperProductIdentity.protocolVersion
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let identityData = try Data(contentsOf: repoRoot.appendingPathComponent("ProductIdentity.json"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: identityData) as? [String: Any])
        XCTAssertEqual(json["helperProtocol"] as? Int, HelperProductIdentity.protocolVersion)
    }

    // MARK: - Batch Route Snapshots, Idempotent Route Healing, Ownership-Aware Clear & Idle Auto-Exit

    func testV3Batch3BatchRouteSnapshotsOwnershipAwareClearAndIdleExit() async throws {
        // 1. OPT-1 & [2.1]: Adding, healing, & removing 20 IPv4 split routes uses indexed snapshots and succeeds idempotently
        let syscalls = MockIPv4RoutingSystem()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let gw = TunIPv4.parse("198.18.0.1")!
        let batchRoutes: [HelperTunNetworkChange] = (1...20).map { i in
            let prefix = TunIPv4Prefix(address: "10.\(i).0.0", length: 16)!
            return .route(.init(destination: prefix, gateway: gw))
        }
        try applier.addBatch(batchRoutes, on: syscalls.iface)
        XCTAssertEqual(
            syscalls.dumpCount, 1,
            "Batch of 20 IPv4 routes must only dump routing table once (single pre-snapshot)")
        XCTAssertEqual(syscalls.routeMessages.count, 20)

        // Simulate sleep/wake dropping 3 routes while 17 remain `.matches` on utun42 (`[2.1]`)
        syscalls.routeMessages.removeLast(3)
        let healed = try applier.reconcileRoutes(batchRoutes, on: syscalls.iface)
        XCTAssertEqual(healed.count, 20)
        XCTAssertEqual(
            syscalls.routeMessages.count, 20,
            "reconcileRoutes must restore dropped routes without failing on surviving .matches")

        let preTeardownDumps = syscalls.dumpCount
        applier.removeBatchIfUnchanged(batchRoutes.reversed(), on: syscalls.iface)
        XCTAssertEqual(
            syscalls.dumpCount, preTeardownDumps + 1,
            "Teardown of 20 IPv4 routes must only dump routing table once")
        XCTAssertTrue(syscalls.routeMessages.isEmpty)

        // 2. BUG-10: Ownership-aware clearSystemProxy / clearDNS preserves manual user edits unless force == true
        let origProxy = SystemConfigurationNetworkAdapter.SavedProxyState(fields: HelperProxyFields())
        let appliedProxy = SystemConfigurationNetworkAdapter.SavedProxyState(
            fields: .init(
                http: .init(enabled: true, host: "127.0.0.1", port: 7890), bypass: ["localhost", "127.0.0.1"])
        )
        let userManualProxy = SystemConfigurationNetworkAdapter.SavedProxyState(
            fields: .init(http: .init(enabled: true, host: "10.0.0.2", port: 8888)))
        var bypassDrift = appliedProxy
        bypassDrift.fields.bypass.append("*.corp.internal")
        var changedPort = appliedProxy
        changedPort.fields.http.port = 8888
        for (current, force, expected) in [
            (appliedProxy, false, true), (bypassDrift, false, true),
            (userManualProxy, false, false), (userManualProxy, true, true),
            (changedPort, false, false), (changedPort, true, true),
        ] {
            XCTAssertEqual(
                SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                    current: current, original: origProxy, applied: appliedProxy, force: force), expected)
        }
        for (current, force, expected) in [
            ("1.1.1.1", false, false), ("198.18.0.2", false, true), ("1.1.1.1", true, true),
        ] {
            XCTAssertEqual(
                SystemConfigurationNetworkAdapter.shouldRestoreDNS(
                    current: [current], original: [], applied: ["198.18.0.2"], force: force), expected)
        }

        // Idle and TUN ownership across simultaneous connections.
        let helperState = makeHelperState()
        let cid = UUID()
        let foreignCID = UUID()
        helperState.clientConnected(connectionID: cid)
        helperState.clientConnected(connectionID: foreignCID)
        XCTAssertFalse(helperState.isIdle)
        _ = helperState.handle(.setDNS(["198.18.0.2"]), connectionID: cid)
        let (tunReply, _) = helperState.openTun(plan: validPlan(device: "utun11"), connectionID: cid)
        guard case .tunOpened = tunReply else {
            return XCTFail("Expected .tunOpened for primary connection")
        }
        let (foreignTunReply, _) = helperState.openTun(
            plan: validPlan(device: "utun12"), connectionID: foreignCID)
        if case .failure(let fault) = foreignTunReply {
            XCTAssertEqual(
                fault.code, .resourceOccupied, "Active foreign connection must not clobber existing TUN")
        } else {
            XCTFail("Expected resourceOccupied when foreign active connection tries to clobber TUN")
        }

        helperState.clientDisconnected(connectionID: foreignCID)
        helperState.clientDisconnected(connectionID: cid)
        XCTAssertTrue(helperState.isIdle)
    }

    func testProxyEndpointAndDNSValidation() throws {
        // 1. SystemConfigurationNetworkAdapter rejects non-loopback proxy endpoints & non-loopback PAC URLs
        var badProxy = HelperProxyFields()
        badProxy.http = .init(enabled: true, host: "192.168.1.50", port: 7890)
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateProxyFields(badProxy))

        var badPAC = HelperProxyFields()
        badPAC.pacEnabled = true
        badPAC.pacURL = URL(string: "http://evil.example:8080/proxy.pac")
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateProxyFields(badPAC))

        var goodProxy = HelperProxyFields()
        goodProxy.http = .init(enabled: true, host: "127.0.0.1", port: 7890)
        goodProxy.socks = .init(enabled: true, host: "127.0.0.1", port: 7890)
        XCTAssertNoThrow(try SystemConfigurationNetworkAdapter.validateProxyFields(goodProxy))

        // 2. DNS validation rejects malformed, public, zero, and multicast DNS while allowing loopback/FakeIP/RFC1918/ULA (`[2.3]`)
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers([]))
        for invalid in [
            "-malicious-flag", "dns.google", "0.0.0.0", "224.0.0.1", "8.8.8.8", "2606:4700:4700::1111",
            "ff02::1",
        ] {
            XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers([invalid]), invalid)
        }
        XCTAssertNoThrow(
            try SystemConfigurationNetworkAdapter.validateDNSServers([
                "198.18.0.2", "127.0.0.1", "fdfe:dcba:9876::2", "::1",
            ]))

    }

    func testForeignTunnelRouteConflictAndCleanupShutdown() throws {
        // 1. [1.6]: Foreign VPN tunnel route (`utun3`) throws `.resourceOccupied`, whereas physical LAN (`en0`) skips cleanly
        let syscalls = MockIPv4RoutingSystem()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let gw = TunIPv4.parse("198.18.0.1")!
        let physicalRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "192.168.1.0", length: 24)!, gateway: gw)
        syscalls.routeMessages = [ClashYuerHelperTests.routeTableMessage(route: physicalRoute, index: 5)]
        // Physical LAN route (`en0`) must be skipped without throwing
        let skipped = try applier.reconcileRoutes([.route(physicalRoute)], on: syscalls.iface)
        XCTAssertTrue(skipped.isEmpty)

        // Foreign VPN tunnel route (`utun3`) must throw `.resourceOccupied` instead of silently causing split-brain routing
        let splitRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "0.0.0.0", length: 1)!, gateway: gw)
        syscalls.routeMessages = [ClashYuerHelperTests.routeTableMessage(route: splitRoute, index: 3)]
        XCTAssertThrowsError(try applier.reconcileRoutes([.route(splitRoute)], on: syscalls.iface)) { err in
            XCTAssertEqual((err as? HelperFault)?.code, .resourceOccupied)
        }
        XCTAssertThrowsError(try applier.addBatch([.route(splitRoute)], on: syscalls.iface)) { err in
            XCTAssertEqual((err as? HelperFault)?.code, .resourceOccupied)
        }

        // 2. [5.7]: Single-round-trip `.cleanupShutdown` tears down TUN, Proxy, and DNS atomically
        let sc = MockSCNetwork()
        let tunNet = MockTunNetwork()
        let state = makeHelperState(sc: sc, network: tunNet, index: 19)
        let conn = UUID()
        state.clientConnected(connectionID: conn)
        _ = state.handle(
            .setSystemProxy(HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7890))),
            connectionID: conn)
        _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: conn)
        let (openReply, _) = state.openTun(plan: validPlan(device: "utun19"), connectionID: conn)
        guard case .tunOpened(let tunInfo) = openReply else {
            return XCTFail("Expected .tunOpened")
        }
        _ = state.handle(.activateTun(sessionID: tunInfo.sessionID), connectionID: conn)

        let cleanup = HelperCommand.cleanupShutdown(
            corePID: nil, tunSessionID: tunInfo.sessionID, clearProxy: true, clearDNS: true)
        sc.failClearAttemptsRemaining = 1
        guard case .failure = state.handle(cleanup, connectionID: conn) else {
            return XCTFail("Expected proxy restore failure")
        }
        XCTAssertTrue(sc.hasProxyBackup)
        XCTAssertFalse(sc.hasDNSBackup)
        XCTAssertTrue(tunNet.activeChanges.isEmpty)
        guard case .ok = state.handle(cleanup, connectionID: conn) else {
            return XCTFail("Expected cleanup retry to succeed")
        }
        XCTAssertFalse(sc.hasProxyBackup)
        state.clientDisconnected(connectionID: conn)

    }

}
