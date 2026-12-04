import ClashYuerHelperProtocol
import Darwin
import Foundation
import XCTest

@testable import ClashYuerHelperCore
@testable import ClashYuerKit

final class ClashYuerHelperTests: XCTestCase {
    private typealias Adapter = SystemConfigurationNetworkAdapter

    private func adapter(at url: URL) -> Adapter {
        Adapter(baselineURL: url, requireRootOwnership: false)
    }

    // MARK: - Test Doubles

    final class MockSCNetwork: HelperSystemNetworkAdapting, SystemProxyPreferences, @unchecked Sendable {
        var hasProxyBackup = false
        var hasDNSBackup: Bool { dnsServers != nil }
        var dnsServers: [String]?
        var proxyClearCount = 0
        var proxySetCount = 0
        var dnsClearCount = 0
        var cleanupTunSessionID: UUID?
        var failClearAttemptsRemaining = 0
        var onNextClear: (() -> Void)?
        var failSet = false
        var applyError: CommittedNetworkSettingsError?
        var lastProxyFields: HelperProxyFields?

        func setSystemProxy(_ fields: HelperProxyFields) throws {
            if failSet { throw HelperFault(code: .resourceOccupied, stage: "test", message: "Busy") }
            hasProxyBackup = true
            proxySetCount += 1
            lastProxyFields = fields
            if let applyError { throw applyError }
        }

        func clearSystemProxy() throws {
            proxyClearCount += 1
            onNextClear?()
            onNextClear = nil
            try checkClearFailure()
            hasProxyBackup = false
        }

        func setDNS(_ servers: [String]) throws {
            dnsServers = servers
            defer { applyError = nil }
            if let applyError { throw applyError }
        }

        func clearDNS() throws {
            dnsClearCount += 1
            try checkClearFailure()
            dnsServers = nil
        }

        func clearSystemProxy(timeoutSeconds: Double) throws {
            try clearSystemProxy()
        }

        func cleanupShutdown(
            corePID: Int32?, tunSessionID: UUID?, clearProxy: Bool, clearDNS: Bool, timeoutSeconds: Double
        ) throws {
            cleanupTunSessionID = tunSessionID
            if clearProxy { try clearSystemProxy() }
            if clearDNS { try self.clearDNS() }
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
            return HelperOpenedTunDevice(name: device ?? "utun99", handle: Pipe().fileHandleForReading)
        }
    }

    final class MockIPv4RoutingSystem: HelperTunNetworkSystemCalls, @unchecked Sendable {
        var iface = HelperTunInterfaceIdentity(name: "utun42", index: 42)
        var currentMTU: Int32 = 1500
        var addrs: [HelperTunIPv4InterfaceAddress] = []
        var routeMessages: [[UInt8]] = []
        var ipv6RouteMessage: [UInt8] = []
        var deleted: [HelperTunNetworkChange] = []
        var activeCount: Int { addrs.count + routeMessages.count }
        var dumpCount = 0
        var failRouteDump = false
        var addedRoutes: [String] = []
        var rejectedDelete: HelperTunNetworkChange?
        var beforeAdd: ((HelperTunNetworkChange) throws -> Void)?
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
            if failRouteDump { throw tunNetworkFault(.io, "Route table unavailable") }
            return routeMessages.flatMap { $0 }
        }
        func dumpIPv6RouteTable() throws -> [UInt8] { ipv6RouteMessage }
        func add(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
            try beforeAdd?(change)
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
            if rejectedDelete == change { throw tunNetworkFault(.io, "Delete failed") }
            deleted.append(change)
            switch change {
            case .address(let a):
                addrs.removeAll { $0 == a }
            case .route(let r):
                let target = ClashYuerHelperTests.routeTableMessage(route: r, index: UInt16(interface.index))
                routeMessages.removeAll { $0 == target }
            case .ipv6:
                break
            }
        }
    }

    static func routeTableMessage(route: HelperTunIPv4Route, index: UInt16) -> [UInt8] {
        HelperTunRouteMessages.request(route, index: index, type: RTM_GET2)
    }

    func makeHelperState(
        sc: MockSCNetwork = MockSCNetwork(), opener: MockTunOpener = MockTunOpener(),
        network: MockIPv4RoutingSystem = MockIPv4RoutingSystem(), index: UInt32 = 9
    ) -> HelperState {
        HelperState(
            scNetwork: sc, tunOpener: opener, tunNetwork: DarwinHelperTunNetworkApplying(calls: network),
            observeInterface: { name in
                network.iface = .init(name: name, index: index)
                return network.iface
            })
    }

    func validPlan(device: String? = "utun10") -> HelperTunNetworkPlan {
        let local = TunIPv4.parse("198.18.0.1")!
        let prefix = TunIPv4Prefix(address: "0.0.0.0", length: 1)!
        return HelperTunNetworkPlan(
            device: device, mtu: 9000,
            addresses: [.ipv4(local: local, peer: local, prefixLength: 30)],
            routes: [.ipv4(destination: prefix, gateway: local)])
    }

    func testHelperStateOwnershipIsolationAcrossReconnectingClients() {
        let sc = MockSCNetwork()
        let state = makeHelperState(sc: sc)
        let (connA, connB) = (UUID(), UUID())
        for (connection, port) in [(connA, 7890), (connB, 7891)] {
            let fields = HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: port))
            _ = state.handle(.setSystemProxy(fields), connectionID: connection)
            _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: connection)
        }
        for (connection, clears) in [(connA, 0), (connB, 1)] {
            state.clientDisconnected(connectionID: connection)
            XCTAssertEqual(sc.proxyClearCount, clears)
            XCTAssertEqual(sc.dnsClearCount, clears)
        }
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
        let url = makeTempStorage().rootURL.appendingPathComponent("baseline.json")
        let writer = adapter(at: url)
        var baseline: Adapter.Baseline? = writer.loadBaseline()
        var committed = false
        var disk: Set<Adapter.PreferenceKind> = []
        var effective: Set<Adapter.PreferenceKind> = []
        XCTAssertThrowsError(
            try writer.commitAndApply(
                .proxy, changed: true, baseline: &baseline, committed: &committed,
                commit: { false }, apply: { effective.insert(.proxy).inserted })
        ) { XCTAssertTrue($0 is HelperFault) }
        XCTAssertFalse(committed)
        XCTAssertNil(adapter(at: url).loadBaseline().pendingApply)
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
        let reader = adapter(at: url)
        baseline = reader.loadBaseline()
        XCTAssertEqual(disk, [.dns, .proxy])
        XCTAssertTrue(effective.isEmpty)
        XCTAssertEqual(baseline?.pendingApply, disk)
        for kind in [Adapter.PreferenceKind.proxy, .dns] {
            for _ in 0..<2 {
                try reader.commitAndApply(
                    kind, changed: false, baseline: &baseline, committed: &committed,
                    commit: { false }, apply: { effective.insert(kind).inserted })
            }
            XCTAssertEqual(adapter(at: url).loadBaseline().pendingApply, kind == .proxy ? [.dns] : nil)
        }
        XCTAssertEqual(effective, disk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    final class AnonymousHelper: NSObject, NSXPCListenerDelegate {
        let state: HelperState
        let listener = NSXPCListener.anonymous()
        init(_ state: HelperState) {
            self.state = state
            super.init()
            listener.delegate = self
            listener.resume()
        }
        var client: HelperClient {
            let endpoint = listener.endpoint
            return HelperClient(makeConnection: { NSXPCConnection(listenerEndpoint: endpoint) })
        }
        deinit { listener.invalidate() }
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
        let routes = MockIPv4RoutingSystem()
        let service = AnonymousHelper(makeHelperState(sc: sc, network: routes))
        defer { withExtendedLifetime(service) {} }
        let client = service.client
        let (tun, handle) = try await client.openTun(plan: validPlan())
        defer { try? handle.close() }
        try await client.activateTun(sessionID: tun.sessionID)
        try await client.setDNS(["198.18.0.2"])
        let (child, binaryPath, exited) = try startTestCore(in: makeTempStorage())
        try await client.registerCoreProcess(pid: child.processIdentifier, binaryPath: binaryPath)
        let epoch = await client.activeConnectionEpoch()
        let release = DispatchSemaphore(value: 0)
        sc.onNextClear = { _ = release.wait(timeout: .now() + 3) }
        for ping in [false, true] {
            do {
                if ping {
                    _ = try await client.ping(timeoutSeconds: 0.05)
                } else {
                    try await client.clearSystemProxy(timeoutSeconds: 0.05)
                }
                XCTFail("Expected reply deadline")
            } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        }
        release.signal()
        let fields = HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7891))
        try await client.setSystemProxy(fields)
        let status = try await client.ping()
        expectEqual(await client.activeConnectionEpoch(), epoch)
        XCTAssertEqual(status.activeTunDevice, tun.deviceName)
        XCTAssertGreaterThan(routes.activeCount, 0)
        XCTAssertTrue(status.hasActiveDNSOverride)
        XCTAssertEqual(Darwin.kill(child.processIdentifier, 0), 0)
        XCTAssertTrue(status.hasActiveProxyOverride)
        XCTAssertEqual(sc.lastProxyFields, fields)
        await client.disconnect()
        await fulfillment(of: [exited], timeout: 3)
        XCTAssertFalse(child.isRunning)
        let cleared = try await client.ping()
        XCTAssertNil(cleared.activeTunDevice)
        XCTAssertEqual(routes.activeCount, 0)
        XCTAssertFalse(cleared.hasActiveDNSOverride || cleared.hasActiveProxyOverride)
        let manager = SystemNetworkManager(helper: client)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        try await client.setDNS(["198.18.0.2"])
        let clears = sc.proxyClearCount
        try await manager.clearSystemProxyBeforeStoppingCore()
        await client.disconnect()
        expectEqual(await manager.cleanupAll(), nil)
        expectEqual(await manager.cleanupAll(), nil)
        var statusAfterDisconnect = try await client.ping()
        for _ in 0..<100 {
            if !statusAfterDisconnect.hasActiveDNSOverride && !statusAfterDisconnect.hasActiveProxyOverride {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
            statusAfterDisconnect = try await client.ping()
        }
        XCTAssertEqual(sc.proxyClearCount, clears + 1)
        XCTAssertFalse(
            statusAfterDisconnect.hasActiveDNSOverride || statusAfterDisconnect.hasActiveProxyOverride)
        await client.disconnect()
    }

    @MainActor
    func testHelperUninstallCancellationKeepsExistingManualCoreAndDoesNotRestartTun() async throws {
        for tun in [false, true] {
            let sc = MockSCNetwork()
            let routes = MockIPv4RoutingSystem()
            let service = AnonymousHelper(makeHelperState(sc: sc, network: routes))
            defer { withExtendedLifetime(service) {} }
            let helper = service.client
            let app = AppState(storage: makeTempStorage(), helper: helper)
            try await app.installMockCoreOnFreePorts(useNativeLauncher: tun)
            app.helperState.testingReadyOverride = true
            app.settings.tunEnabled = tun
            app.settings.systemProxy.enabled = true
            try await app.addLocalSubscription(name: "A", yaml: "rules: ['MATCH,DIRECT']")
            try await assertEventually(
                app.coreState.isRunning && app.coreOps.activationTask == nil, attempts: 500)
            if tun {
                let epoch = await helper.activeConnectionEpoch()
                let interruption = try await app.coreOps.settingsGate.withLock {
                    let task = Task { await app.handleInterruptedHelperLease(epoch: epoch) }
                    try await assertEventually(app.coreOps.settingsGate.hasWaitersForTesting)
                    let sequence = app.coreOps.lastStateSequence
                    let patched = try await app.applyHotPatch(.mode(.global), expectedSequence: sequence)
                    XCTAssertGreaterThan(patched, sequence)
                    return task
                }
                await interruption.value
                guard case .failed = app.coreState else { return XCTFail("Expected TUN to stop") }
                expectEqual(await app.startCore(), nil)
                let replacement = try XCTUnwrap(app.coreState.runningInfo)
                await app.handleInterruptedHelperLease(epoch: epoch)
                XCTAssertEqual(app.coreState.runningInfo?.pid, replacement.pid)
                XCTAssertGreaterThan(routes.activeCount, 0)
            }
            let initial = try XCTUnwrap(app.coreState.runningInfo, app.lastError ?? "Core did not start")
            let port = try XCTUnwrap(initial.listeners.effectiveHTTPPort)
            for cancelled in [true, false] {
                let failure = await SystemServices.uninstallHelper(in: app) { _ in
                    XCTAssertFalse(sc.hasProxyBackup || sc.hasDNSBackup || routes.activeCount > 0)
                    XCTAssertEqual(Darwin.kill(initial.pid, 0) == 0, !tun)
                    return (cancelled ? .enabled : .notInstalled, cancelled, nil)
                }
                XCTAssertNil(failure)
                for settings in [app.settings, app.storage.loadStateWithNotice().data.settings] {
                    XCTAssertEqual(settings.systemProxy.enabled, cancelled)
                    XCTAssertEqual(settings.tunEnabled, cancelled && tun)
                }
                XCTAssertEqual(sc.hasProxyBackup, cancelled && !tun)
                if cancelled && !tun { XCTAssertEqual(sc.lastProxyFields?.http.port, port) }
                XCTAssertFalse(sc.hasDNSBackup)
                XCTAssertEqual(routes.activeCount, 0)
                XCTAssertEqual(app.coreState.runningInfo?.pid, tun ? nil : initial.pid)
            }
            await app.shutdown()
        }
    }

    func testAutoDNSUsesValidatedServersAndCleansAnUnconfirmedWrite() async throws {
        let sc = MockSCNetwork()
        let service = AnonymousHelper(makeHelperState(sc: sc))
        defer { withExtendedLifetime(service) {} }
        let manager = SystemNetworkManager(helper: service.client)
        try await manager.applyAutoDNSIfNeeded(enabled: true, allowed: true, dnsServers: [])
        XCTAssertNil(sc.dnsServers)
        try await manager.applyAutoDNSIfNeeded(
            enabled: true, allowed: true, dnsServers: ["198.18.0.2"])
        XCTAssertEqual(sc.dnsServers, ["198.18.0.2"])
        sc.applyError = CommittedNetworkSettingsError(
            fault: .init(code: .io, stage: "test", message: "Apply"))
        do {
            try await manager.applyAutoDNSIfNeeded(
                enabled: true, allowed: true, dnsServers: ["198.19.0.2"])
            XCTFail("Expected DNS apply error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Apply"))
        }
        XCTAssertEqual(sc.dnsServers, ["198.19.0.2"])
        expectEqual(await manager.cleanupAll(), nil)
        XCTAssertNil(sc.dnsServers)
    }

    private func status(_ state: HelperState, for connection: UUID) -> HelperStatus? {
        guard case .status(let report) = state.handle(.ping, connectionID: connection) else { return nil }
        return report
    }

    @MainActor
    func testFailedOrphanPreferenceRestoreRetriesAndPreservesNewOwner() async throws {
        let startup = HelperCommand.cleanupShutdown(
            corePID: nil, tunSessionID: nil, clearProxy: true, clearDNS: true)
        for restarted in [false, true] {
            let sc = MockSCNetwork()
            let state = makeHelperState(sc: sc)
            let nextOwner = UUID()
            sc.hasProxyBackup = restarted
            sc.dnsServers = restarted ? ["198.18.0.2"] : nil
            if !restarted {
                let owners = [UUID(), UUID()]
                _ = state.handle(.setSystemProxy(.init()), connectionID: owners[0])
                _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: owners[1])
                sc.failClearAttemptsRemaining = 2
                for owner in owners { state.clientDisconnected(connectionID: owner) }
            } else {
                let recovery = UUID()
                sc.failClearAttemptsRemaining = 2
                guard case .failure = state.handle(startup, connectionID: recovery) else {
                    return XCTFail("Expected both restores to fail")
                }
                state.clientDisconnected(connectionID: recovery)
                _ = state.handle(.setSystemProxy(.init()), connectionID: nextOwner)
            }
            try await assertEventually(
                status(state, for: nextOwner)?.hasActiveDNSOverride == false, intervalMS: 20)
            XCTAssertEqual(status(state, for: nextOwner)?.hasActiveProxyOverride, restarted)
            state.clientDisconnected(connectionID: nextOwner)
            XCTAssertTrue(state.isIdle)
        }
    }

    func testHelperStateTunDeviceSelectionAndOwnershipCheck() {
        let opener = MockTunOpener()
        opener.occupiedDevices = ["utun10"]
        let tunNet = MockIPv4RoutingSystem()
        let state = makeHelperState(opener: opener, network: tunNet, index: 15)
        let (connA, connB) = (UUID(), UUID())

        let (occupiedReply, occupiedHandle) = state.openTun(
            plan: validPlan(device: "utun10"), connectionID: connA)
        XCTAssertNil(occupiedHandle)
        guard case .failure(let occupied) = occupiedReply else { return XCTFail("Expected device conflict") }
        XCTAssertEqual(occupied.code, .resourceOccupied)
        XCTAssertNil(status(state, for: connA)?.activeTunDevice)

        let (openReply, handle) = state.openTun(plan: validPlan(device: nil), connectionID: connA)
        XCTAssertNotNil(handle)
        guard case .tunOpened(let sessionInfo) = openReply else { return XCTFail("\(openReply)") }
        XCTAssertEqual(sessionInfo.deviceName, "utun99")
        XCTAssertEqual(opener.requestedDevices, ["utun10", nil])

        let invalidPlan = HelperTunNetworkPlan(device: "eth0", mtu: 100, addresses: [], routes: [])
        let (invalidReply, invalidHandle) = state.openTun(plan: invalidPlan, connectionID: connA)
        XCTAssertNil(invalidHandle)
        guard case .failure(let fault) = invalidReply else { return XCTFail("Expected invalid plan failure") }
        XCTAssertEqual(fault.code, .invalidInput)
        XCTAssertEqual(status(state, for: connA)?.activeTunDevice, "utun99")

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

        for _ in 0..<2 {
            guard case .ok = state.handle(.activateTun(sessionID: sessionInfo.sessionID), connectionID: connA)
            else { return XCTFail("Expected owner to activate TUN") }
            XCTAssertEqual(tunNet.activeCount, 2, "Repeat activateTun must be idempotent")
        }
        guard case .ok = state.handle(.closeTun(sessionID: sessionInfo.sessionID), connectionID: connA)
        else { return XCTFail("Expected owner to close TUN") }
        XCTAssertEqual(tunNet.activeCount, 0)
    }

    func testNetworkBindingRefreshCoalescesOnlyMatchingRequests() async throws {
        let sc = MockSCNetwork()
        let manager = SystemNetworkManager(proxyPreferences: sc)
        let info = RunningCoreInfo(
            pid: 9999, engineID: "mihomo", installationID: UUID(), subscriptionID: UUID(),
            compiledSHA256: "abc", hotPatchBaseSHA256: "abc", version: "1",
            endpoint: .init(host: "127.0.0.1", port: 9090, secret: ""),
            listeners: .init(), tunEnabled: false, tunDeviceName: nil,
            autoDNSAllowed: false, tunDNSServers: [],
            observedConfig: .init(
                mode: .rule, tunEnabled: false, allowLAN: false, ipv6: false,
                logLevel: .info, mixedPort: 7890, httpPort: 0, socksPort: 0))
        var settings = AppSettings()
        settings.systemProxy.enabled = true
        for _ in 0..<2 { await manager.reapplyActiveBindings(for: info, settings: settings) }
        XCTAssertEqual(sc.proxySetCount, 1)

        settings.systemProxy.bypass.append("*.example")
        await manager.reapplyActiveBindings(for: info, settings: settings, isCurrent: { false })
        XCTAssertEqual(sc.proxySetCount, 1)
        await manager.reapplyActiveBindings(for: info, settings: settings)
        XCTAssertEqual(sc.proxySetCount, 2)
        XCTAssertTrue(sc.lastProxyFields?.bypass.contains("*.example") == true)

        await manager.handleHelperSessionInterrupted()
        await manager.reapplyActiveBindings(for: info, settings: settings)
        XCTAssertEqual(sc.proxySetCount, 3)
        expectEqual(await manager.cleanupAll(), nil)
    }

    func testUnconfirmedProxyCleanupKeepsLeaseUntilRetry() async throws {
        let sc = MockSCNetwork()
        let manager = SystemNetworkManager(proxyPreferences: sc)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        await manager.handleHelperSessionInterrupted()
        sc.failClearAttemptsRemaining = 3
        do {
            try await manager.clearSystemProxyBeforeStoppingCore()
            XCTFail("An interrupted proxy lease must confirm restoration")
        } catch let fault as HelperFault { XCTAssertEqual(fault.code, .resourceOccupied) }
        expectEqual(await manager.cleanupAll() != nil, true)
        XCTAssertTrue(sc.hasProxyBackup)
        expectEqual(await manager.cleanupAll(), nil)
        XCTAssertFalse(sc.hasProxyBackup)
        XCTAssertEqual(sc.proxyClearCount, 4)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        let firstAttempt = expectation(description: "Stopped-core cleanup began")
        sc.onNextClear = { firstAttempt.fulfill() }
        sc.failClearAttemptsRemaining = 1
        let cleanup = Task { await manager.cleanupAll() }
        await fulfillment(of: [firstAttempt], timeout: 2)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        expectEqual(await cleanup.value, nil)
        XCTAssertTrue(
            sc.hasProxyBackup, "The cleanup retry must finish before granting the replacement lease")
    }

    func testInterruptedTunOnlyLeaseRequestsCleanup() async throws {
        let sc = MockSCNetwork()
        let routes = MockIPv4RoutingSystem()
        let service = AnonymousHelper(makeHelperState(sc: sc, network: routes))
        defer { withExtendedLifetime(service) {} }
        let client = service.client
        let manager = SystemNetworkManager(helper: client, proxyPreferences: sc)
        let tun = try await manager.openTun(plan: validPlan())
        defer { try? tun.fileHandle.close() }
        try await manager.activateTun(sessionID: tun.sessionID)
        let epoch = await client.activeConnectionEpoch()
        expectEqual(await manager.handleHelperSessionInterrupted(epoch: epoch), true)
        expectEqual(await manager.cleanupAll(), nil)
        XCTAssertEqual(sc.cleanupTunSessionID, tun.sessionID)
        XCTAssertEqual(sc.proxyClearCount + sc.dnsClearCount, 0)
    }

    func testHelperShutdownTerminatesRegisteredCoreOnRestoreError() async throws {
        let (child, binaryPath, exited) = try startTestCore(in: makeTempStorage())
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
        for (types, name, included) in [
            (["IEEE80211"], "en0", true), (["Ethernet"], "en5", true), (["PPP", "Ethernet"], "ppp0", false),
            (["IPSec"], "ipsec0", false), (["Bluetooth"], "en9", false), (["Bridge"], "bridge0", false),
            (["Ethernet"], "utun4", false),
        ] {
            XCTAssertEqual(Adapter.shouldIncludeInterface(types: types, bsdName: name), included, name)
        }

        for flag in ["ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            XCTAssertThrowsError(try Adapter.validateManualProxyAvailability([flag: 1])) {
                XCTAssertEqual(($0 as? HelperFault)?.code, .resourceOccupied)
            }
        }
        let rawOriginal: [String: Any] = [
            "ProxyAutoConfigEnable": 0, "ProxyAutoConfigURLString": "http://corp.local/my proxy.pac",
            "HTTPEnable": 0, "HTTPProxy": "stale.local", "HTTPPort": 8080,
            "ProxyAutoDiscoveryEnable": 0, "ExceptionsList": ["*.corp.local"],
        ]
        XCTAssertNoThrow(try Adapter.validateManualProxyAvailability(rawOriginal))
        let decoded = Adapter.decodeProxyState(rawOriginal)
        for preserveDisabled in [false, true] {
            let encoded = Adapter.encodeProxy(
                decoded, preserving: rawOriginal, preserveDisabledEndpoints: preserveDisabled)
            XCTAssertEqual(encoded["ProxyAutoConfigURLString"] as? String, "http://corp.local/my proxy.pac")
            XCTAssertEqual(encoded["ProxyAutoConfigEnable"] as? Int, 0)
            XCTAssertEqual(encoded["ProxyAutoDiscoveryEnable"] as? Int, 0)
            XCTAssertEqual(encoded["HTTPProxy"] as? String, preserveDisabled ? "stale.local" : nil)
            XCTAssertEqual(encoded["HTTPPort"] as? Int, preserveDisabled ? 8080 : nil)
        }

        let dir = makeTempStorage().rootURL
        let baselineURL = dir.appendingPathComponent("baseline.json")
        let saved = Adapter.Baseline(proxiesByService: nil, dnsByService: ["svc-1": ["8.8.8.8"]])
        try adapter(at: baselineURL).saveBaseline(saved)
        let attrs = try FileManager.default.attributesOfItem(atPath: baselineURL.path)
        XCTAssertEqual(try XCTUnwrap(attrs[.posixPermissions] as? NSNumber).intValue & 0o777, 0o600)
        XCTAssertEqual(adapter(at: baselineURL).loadBaseline(), saved)

        // Replace with symlink -> must refuse to read or overwrite
        let victim = dir.appendingPathComponent("victim.txt")
        try Data("do-not-touch".utf8).write(to: victim)
        try FileManager.default.removeItem(at: baselineURL)
        try FileManager.default.createSymbolicLink(at: baselineURL, withDestinationURL: victim)
        let symlinkAdapter = adapter(at: baselineURL)
        XCTAssertNil(symlinkAdapter.loadBaseline().dnsByService)
        XCTAssertThrowsError(try symlinkAdapter.saveBaseline(saved))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "do-not-touch")
    }

    func testAuthenticatorHardeningCopyNameBoundsAndProductIdentitySync() throws {
        let req = HelperCallerAuthenticator.developerIDRequirement(team: "ABCDE12345")
        XCTAssertTrue(req.contains("anchor apple generic"))
        XCTAssertTrue(req.contains("identifier \"\(HelperProductIdentity.clientIdentifier)\""))
        XCTAssertTrue(req.contains("certificate leaf[subject.OU] = \"ABCDE12345\""))
        XCTAssertTrue(req.contains("certificate leaf[field.1.2.840.113635.100.6.1.13] exists"))
        XCTAssertFalse(
            req.contains("1.2.840.113635.100.6.1.2"),
            "Production Developer ID Helper must NOT trust Apple Development client leaf certificates")

        let misconfigured = HelperCallerAuthenticator(
            mode: .misconfigured("bad sig"), requireRootOwnership: false)
        XCTAssertThrowsError(try misconfigured.resolveRequirement())

        let dir = makeTempStorage().rootURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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

        var buf: (CChar, CChar, CChar, CChar, CChar, CChar) = (1, 1, 1, 1, 1, 1)
        copyName("utun1234567890", into: &buf)
        let bytes = withUnsafeBytes(of: buf) { Array($0) }
        XCTAssertEqual(bytes.last, 0, "copyName must guarantee trailing NUL termination")
        XCTAssertEqual(String(bytes: bytes.prefix(5), encoding: .utf8), "utun1")

        let testsDir = URL(filePath: #filePath).deletingLastPathComponent()
        let identityData = try Data(contentsOf: testsDir.appending(path: "../../ProductIdentity.json"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: identityData) as? [String: Any])
        XCTAssertEqual(json["helperProtocol"] as? Int, HelperProductIdentity.protocolVersion)
    }

    func testV3Batch3BatchRouteSnapshotsOwnershipAwareClearAndIdleExit() async throws {
        let syscalls = MockIPv4RoutingSystem()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let unaffected = HelperTunNetworkChange.route(route("172.20.0.0", 16))
        let batchRoutes: [HelperTunNetworkChange] =
            (1...19).map { .route(route("10.\($0).0.0", 16)) } + [unaffected]
        var owned: [HelperTunNetworkChange] = []
        let external = Array(batchRoutes.prefix(2))
        try syscalls.add(external[0], on: syscalls.iface)
        syscalls.beforeAdd = { [unowned syscalls] change in
            guard change == external[1], case .route(let route) = change else { return }
            syscalls.routeMessages.append(
                Self.routeTableMessage(route: route, index: UInt16(syscalls.iface.index)))
            throw tunNetworkFault(.resourceOccupied, "Concurrent matching route")
        }
        try applier.reconcileRoutes(batchRoutes, on: syscalls.iface, owned: &owned)
        XCTAssertEqual(Set(owned), Set(batchRoutes.dropFirst(2)))
        syscalls.beforeAdd = nil
        syscalls.routeMessages.removeLast(3)
        let beforeHealing = syscalls.dumpCount
        try applier.reconcileRoutes(batchRoutes, on: syscalls.iface, owned: &owned)
        XCTAssertEqual(syscalls.dumpCount, beforeHealing + 1)
        XCTAssertEqual(Set(owned), Set(batchRoutes.dropFirst(2)))
        XCTAssertEqual(syscalls.routeMessages.count, 20)
        let vpn = Self.routeTableMessage(route: route("8.0.0.0", 6), index: 3)
        syscalls.routeMessages.append(vpn)
        syscalls.rejectedDelete = batchRoutes[10]
        XCTAssertThrowsError(try applier.reconcileRoutes(batchRoutes, on: syscalls.iface, owned: &owned))
        syscalls.failRouteDump = true
        XCTAssertThrowsError(try applier.removeBatchIfUnchanged(&owned, on: syscalls.iface))
        syscalls.failRouteDump = false
        XCTAssertEqual(Set(owned), Set(batchRoutes[2...10] + [unaffected]))
        syscalls.rejectedDelete = nil
        XCTAssertThrowsError(try applier.reconcileRoutes(batchRoutes, on: syscalls.iface, owned: &owned)) {
            XCTAssertEqual(($0 as? HelperFault)?.code, .resourceOccupied)
        }
        XCTAssertEqual(owned, [unaffected])
        XCTAssertEqual(try applier.observe(unaffected, on: syscalls.iface), .matches)
        let beforeClose = syscalls.dumpCount
        try applier.removeBatchIfUnchanged(&owned, on: syscalls.iface)
        XCTAssertEqual(syscalls.dumpCount, beforeClose + 1)
        XCTAssertEqual(syscalls.routeMessages.count, 3)
        XCTAssertTrue(syscalls.routeMessages.contains(vpn))
        for route in external { XCTAssertEqual(try applier.observe(route, on: syscalls.iface), .matches) }

        let original = HelperProxyFields()
        let endpoint = HelperProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7890)
        let previous = HelperProxyFields(
            http: endpoint, https: endpoint, socks: endpoint, bypass: ["localhost"])
        var candidate = previous
        candidate.https.port = 8000
        var current = previous
        current.http = .init(enabled: true, host: "corp.example", port: 8888)
        func needsUpdate(_ target: HelperProxyFields) -> Bool {
            Adapter.skippedProxyNeedsUpdate(current, target: target, last: previous, previous: nil)
        }
        var bypass = previous
        bypass.bypass.append("*.internal")
        XCTAssertTrue(needsUpdate(bypass))
        current.bypass.append("*.corp.internal")
        XCTAssertFalse(needsUpdate(bypass))
        XCTAssertTrue(needsUpdate(candidate))
        XCTAssertFalse(needsUpdate(previous))
        var expected = original
        expected.http = current.http
        expected.bypass = current.bypass
        let url = makeTempStorage().rootURL.appendingPathComponent("baseline.json")
        let journal = Adapter.Baseline(
            proxiesByService: ["wifi": original], appliedProxiesByService: ["wifi": candidate],
            previousProxiesByService: ["wifi": previous], pendingApply: [.proxy])
        let writer = adapter(at: url)
        var cached: Adapter.Baseline? = writer.loadBaseline()
        var committed = false
        var disk = Adapter.Baseline()
        XCTAssertThrowsError(
            try writer.commitAndApply(
                .proxy, changed: true, baseline: &cached, committed: &committed, journal: journal,
                commit: {
                    disk = self.adapter(at: url).loadBaseline()
                    return false
                }, apply: { false }))
        XCTAssertEqual(disk, journal)
        for live in [current, candidate] {
            let restored = Adapter.restoredProxy(
                current: live, original: original, applied: disk.appliedProxiesByService?["wifi"],
                previous: disk.previousProxiesByService?["wifi"])
            XCTAssertEqual(restored, live == current ? expected : original)
        }
        XCTAssertEqual(
            Adapter.restoredProxy(current: current, original: original, applied: nil), current)
        for (live, expected) in [
            (["fd12::53"], false), (["new", "fd12::53"], false), (["old"], true), (["new"], true),
        ] {
            XCTAssertEqual(
                Adapter.shouldRestoreDNS(current: live, original: [], applied: ["new"], previous: ["old"]),
                expected)
            XCTAssertFalse(Adapter.shouldRestoreDNS(current: live, original: [], applied: nil))
        }
    }

    func testHelperRejectsUnversionedOrWrongVersionProxyCommands() throws {
        let fields = HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7890))
        let command = HelperCommand.setSystemProxy(fields)
        XCTAssertThrowsError(
            try HelperXPC.decodeRequest(HelperCommand.self, from: HelperXPC.encode(command)))
        let request = try HelperXPC.encodeRequest(command)
        var otherVersion = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        otherVersion["version"] = HelperProductIdentity.protocolVersion - 1
        XCTAssertThrowsError(
            try HelperXPC.decodeRequest(
                HelperCommand.self, from: JSONSerialization.data(withJSONObject: otherVersion)))
        guard
            case .setSystemProxy(let received) = try HelperXPC.decodeRequest(
                HelperCommand.self, from: request)
        else { return XCTFail("Expected a versioned proxy command") }
        XCTAssertEqual(received, fields)
    }

    func testProxyEndpointAndDNSValidation() throws {
        let badHost = HelperProxyFields(http: .init(enabled: true, host: "192.168.1.50", port: 7890))
        XCTAssertThrowsError(try Adapter.validateProxyFields(badHost))
        let local = HelperProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7890)
        XCTAssertNoThrow(try Adapter.validateProxyFields(.init(http: local, socks: local)))
        let invalid = [
            "-malicious-flag", "dns.google", "0.0.0.0", "224.0.0.1", "8.8.8.8", "2606:4700:4700::1111",
            "ff02::1",
        ]
        for servers in [[]] + invalid.map({ [$0] }) {
            XCTAssertThrowsError(try Adapter.validateDNSServers(servers))
        }
        XCTAssertNoThrow(
            try Adapter.validateDNSServers(["198.18.0.2", "127.0.0.1", "fdfe:dcba:9876::2", "::1"]))
    }

    func testCleanupShutdown() throws {
        let sc = MockSCNetwork()
        let tunNet = MockIPv4RoutingSystem()
        let state = makeHelperState(sc: sc, network: tunNet, index: 19)
        let conn = UUID()
        state.clientConnected(connectionID: conn)
        _ = state.handle(
            .setSystemProxy(HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7890))),
            connectionID: conn)
        _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: conn)
        let (openReply, _) = state.openTun(plan: validPlan(device: "utun19"), connectionID: conn)
        guard case .tunOpened(let tunInfo) = openReply else { return XCTFail("Expected .tunOpened") }
        _ = state.handle(.activateTun(sessionID: tunInfo.sessionID), connectionID: conn)

        let cleanup = HelperCommand.cleanupShutdown(
            corePID: nil, tunSessionID: tunInfo.sessionID, clearProxy: true, clearDNS: true)
        sc.failClearAttemptsRemaining = 1
        for first in [true, false] {
            switch (first, state.handle(cleanup, connectionID: conn)) {
            case (true, .failure), (false, .ok): break
            default: return XCTFail("Expected a failure followed by a successful retry")
            }
            XCTAssertEqual(sc.hasProxyBackup, first)
            XCTAssertFalse(sc.hasDNSBackup)
            XCTAssertEqual(tunNet.activeCount, 0)
        }
        state.clientDisconnected(connectionID: conn)
    }
}
