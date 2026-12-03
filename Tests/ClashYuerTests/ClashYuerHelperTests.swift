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
        var proxySweeps = 0
        var dnsSweeps = 0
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

        func clearSystemProxy(force: Bool, sweep: Bool) throws {
            if sweep { proxySweeps += 1 }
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

        func clearDNS(force: Bool, sweep: Bool) throws {
            if sweep { dnsSweeps += 1 }
            dnsClearCount += 1
            try checkClearFailure()
            dnsServers = nil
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
        let manager = SystemNetworkManager(helper: client, storage: makeTempStorage())
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        try await client.setDNS(["198.18.0.2"])
        let clears = sc.proxyClearCount
        try await manager.clearSystemProxyBeforeStoppingCore(forNetworkRecovery: true)
        // Disconnect clears DNS before the second phase; its restored ULA must survive.
        await client.disconnect()
        try await manager.restoreAll()
        XCTAssertEqual(sc.proxyClearCount, clears + 1)
        XCTAssertEqual(sc.proxySweeps + sc.dnsSweeps, 0)
        try await manager.restoreAll()
        XCTAssertEqual(sc.proxySweeps, 1)
        XCTAssertEqual(sc.dnsSweeps, 1)
        await client.disconnect()
    }

    @MainActor
    private func runningApp(_ service: AnonymousHelper, tun: Bool, proxy: Bool) async throws -> AppState {
        let app = AppState(storage: makeTempStorage(), helper: service.client)
        try await app.installMockCoreOnFreePorts()
        app.helperState.testingReadyOverride = true
        app.settings.tunEnabled = tun
        app.settings.systemProxy.enabled = proxy
        try await app.addLocalSubscription(name: "A", yaml: "rules: ['MATCH,DIRECT']")
        return app
    }

    @MainActor
    func testHelperUninstallCancellationRestoresRunningBindingsAndSuccessCommitsPreferences() async throws {
        for tun in [false, true] {
            let sc = MockSCNetwork()
            let routes = MockIPv4RoutingSystem()
            let service = AnonymousHelper(makeHelperState(sc: sc, network: routes))
            defer { withExtendedLifetime(service) {} }
            let app = try await runningApp(service, tun: tun, proxy: true)
            let initial = try XCTUnwrap(app.coreState.runningInfo)
            let port = try XCTUnwrap(initial.listeners.effectiveHTTPPort)
            for cancelled in [true, false] {
                let failure = await SystemServices.uninstallHelper(in: app) { _ in
                    XCTAssertFalse(sc.hasProxyBackup || sc.hasDNSBackup || routes.activeCount > 0)
                    XCTAssertEqual(app.coreState.isRunning, !tun)
                    return (cancelled ? .enabled : .notInstalled, cancelled, nil)
                }
                XCTAssertNil(failure)
                for settings in [app.settings, app.storage.loadStateWithNotice().data.settings] {
                    XCTAssertEqual(settings.systemProxy.enabled, cancelled)
                    XCTAssertEqual(settings.tunEnabled, cancelled && tun)
                }
                XCTAssertEqual(sc.hasProxyBackup, cancelled)
                if cancelled { XCTAssertEqual(sc.lastProxyFields?.http.port, port) }
                XCTAssertEqual(sc.hasDNSBackup && routes.activeCount > 0, cancelled && tun)
                if tun {
                    XCTAssertEqual(app.coreState.runningInfo?.tunEnabled == true, cancelled)
                } else {
                    XCTAssertEqual(app.coreState.runningInfo?.pid, initial.pid)
                }
            }
            await app.shutdown()
        }
    }

    @MainActor
    func testAutoDNSRollbackAndRecoverySaveRetry() async throws {
        let sc = MockSCNetwork()
        let service = AnonymousHelper(makeHelperState(sc: sc))
        defer { withExtendedLifetime(service) {} }
        let app = try await runningApp(service, tun: true, proxy: false)
        let storage = app.storage
        let old = try XCTUnwrap(sc.dnsServers)
        defer { _ = chflags(storage.stateFileURL.path, 0) }
        for failSave in [false, true] {
            sc.failClearAttemptsRemaining = failSave ? 0 : 1
            XCTAssertEqual(chflags(storage.stateFileURL.path, failSave ? UInt32(UF_IMMUTABLE) : 0), 0)
            expectEqual(await app.saveSettingsAndSyncCore(applying: { $0.tun.autoDNS = false }) != nil, true)
            XCTAssertTrue(app.settings.tun.autoDNS)
            XCTAssertEqual(sc.dnsServers, old)
        }
        XCTAssertEqual(chflags(storage.stateFileURL.path, 0), 0)
        let first = app.selectedSubscriptionID
        try await app.addLocalSubscription(
            name: "B", yaml: "dns: {fake-ip-range: 198.19.0.1/16}\nrules: ['MATCH,DIRECT']")
        sc.applyError = CommittedNetworkSettingsError(
            fault: .init(code: .io, stage: "test", message: "Apply"))
        let switchError = await app.selectSubscription(try XCTUnwrap(app.subscriptions.last?.id))
        XCTAssertTrue(switchError?.contains("Apply") == true)
        XCTAssertEqual(app.coreState.runningInfo?.subscriptionID, first)
        XCTAssertEqual(sc.dnsServers, old)
        app.settings.systemProxy.enabled = true
        try storage.saveState(app.persistableData)
        XCTAssertEqual(chflags(storage.stateFileURL.path, UInt32(UF_IMMUTABLE)), 0)
        let failure = await app.restoreSystemNetwork()
        XCTAssertTrue(failure?.contains(app.tr("系统网络已恢复", "System network restored")) == true)
        XCTAssertFalse(app.settings.systemProxy.enabled || app.coreState.isRunning || sc.hasDNSBackup)
        let sweeps = sc.proxySweeps + sc.dnsSweeps
        expectEqual(await app.restoreSystemNetwork() != nil, true)
        XCTAssertTrue(storage.loadStateWithNotice().data.settings.systemProxy.enabled)
        XCTAssertEqual(chflags(storage.stateFileURL.path, 0), 0)
        expectEqual(await app.saveSettingsAndSyncCore(applying: { $0.tunEnabled = false }), nil)
        expectEqual(await app.startCore(), nil)
        XCTAssertEqual(chflags(storage.stateFileURL.path, UInt32(UF_IMMUTABLE)), 0)
        sc.failClearAttemptsRemaining = 1
        let failedEnable = await app.saveSettingsAndSyncCore(applying: { $0.systemProxy.enabled = true })
        XCTAssertNotNil(failedEnable)
        XCTAssertFalse(app.settings.systemProxy.enabled)
        XCTAssertTrue(sc.hasProxyBackup)
        XCTAssertEqual(chflags(storage.stateFileURL.path, 0), 0)
        expectEqual(await app.restoreSystemNetwork(), nil)
        XCTAssertFalse(storage.loadStateWithNotice().data.settings.systemProxy.enabled || sc.hasProxyBackup)
        XCTAssertEqual(sc.proxySweeps + sc.dnsSweeps, sweeps)
        await app.shutdown()
    }

    private func status(_ state: HelperState, for connection: UUID) -> HelperStatus? {
        guard case .status(let report) = state.handle(.ping, connectionID: connection) else { return nil }
        return report
    }

    @MainActor
    func testFailedOrphanPreferenceRestoreRetriesAndPreservesNewOwner() async throws {
        let startup = HelperCommand.cleanupShutdown(
            corePID: nil, tunSessionID: nil, clearProxy: true, clearDNS: true)
        let manual = HelperCommand.recoverNetwork(
            id: UUID(), proxyOnly: false, sweepProxy: false, sweepDNS: false)
        for (restarted, command) in [(false, nil), (false, manual), (true, startup)] {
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
            }
            if let command {
                let recovery = UUID()
                sc.failClearAttemptsRemaining = 2
                guard case .failure = state.handle(command, connectionID: recovery) else {
                    return XCTFail("Expected both restores to fail")
                }
                state.clientDisconnected(connectionID: recovery)
            }
            if restarted { _ = state.handle(.setSystemProxy(.init()), connectionID: nextOwner) }
            try await assertEventually(
                status(state, for: nextOwner)?.hasActiveDNSOverride == false, intervalMS: 20)
            XCTAssertEqual(status(state, for: nextOwner)?.hasActiveProxyOverride, restarted)
            state.clientDisconnected(connectionID: nextOwner)
            XCTAssertTrue(state.isIdle)
        }
    }

    func testHelperStateTunPreValidationFallbackAndOwnershipCheck() {
        let opener = MockTunOpener()
        opener.occupiedDevices = ["utun10"]
        let tunNet = MockIPv4RoutingSystem()
        let state = makeHelperState(opener: opener, network: tunNet, index: 15)
        let (connA, connB) = (UUID(), UUID())

        let (openReply, handle) = state.openTun(plan: validPlan(device: "utun10"), connectionID: connA)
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

    func testFailedProxyClearKeepsPACAvailableUntilRetry() async throws {
        let sc = MockSCNetwork()
        let server = PACServer()
        let manager = SystemNetworkManager(
            proxyPreferences: sc, pacServer: server, storage: makeTempStorage())
        func interruptAndRejectClear(attempts: Int) async throws {
            await manager.handleHelperSessionInterrupted()
            sc.failClearAttemptsRemaining = attempts
            do {
                try await manager.clearSystemProxyBeforeStoppingCore()
                XCTFail("An interrupted proxy lease must confirm restoration")
            } catch let fault as HelperFault { XCTAssertEqual(fault.code, .resourceOccupied) }
        }
        try await manager.applySystemProxy(settings: .init(mode: .pac, enabled: true), listeners: .init())
        let activeURL = await server.currentURL
        let url = try XCTUnwrap(activeURL)
        sc.failSet = true
        do {
            try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
            XCTFail("A mixed-ownership service must block the switch")
        } catch let fault as HelperFault { XCTAssertEqual(fault.code, .resourceOccupied) }
        sc.failSet = false
        try await interruptAndRejectClear(attempts: 3)
        expectEqual(await manager.cleanupAll() != nil, true)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        expectEqual(await manager.cleanupAll(), nil)
        expectEqual(await server.currentURL, nil)
        XCTAssertEqual(sc.proxyClearCount, 4)
        try await manager.applySystemProxy(settings: .init(enabled: true), listeners: .init())
        try await interruptAndRejectClear(attempts: 1)
        XCTAssertTrue(sc.hasProxyBackup)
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

        let rawOriginal: [String: Any] = [
            "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://corp.local/my proxy.pac",
            "HTTPEnable": 0, "HTTPProxy": "stale.local", "HTTPPort": 8080,
            "ProxyAutoDiscoveryEnable": 1, "ExceptionsList": ["*.corp.local"],
        ]
        let decoded = Adapter.decodeProxyState(rawOriginal)
        XCTAssertNil(Adapter.clearingResidualLoopbackProxies(in: rawOriginal))
        var mixed = rawOriginal
        mixed.merge(["SOCKSEnable": 1, "SOCKSProxy": "::1", "SOCKSPort": 7890]) { _, new in new }
        let original = Adapter.SavedProxyState(fields: .init())
        let last = Adapter.decodeProxyState([
            "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://127.0.0.1:4567/proxy.pac?v=1",
        ])
        for (path, owned) in [("proxy.pac?v=2", true), ("other.pac?v=1", false)] {
            let live = Adapter.decodeProxyState([
                "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://127.0.0.1:4567/" + path,
                "ExceptionsList": ["*.corp"],
            ])
            let restored = Adapter.restoredProxy(
                current: live, original: original, applied: last, force: false)
            XCTAssertEqual(restored.fields.pacEnabled, !owned)
            XCTAssertEqual(restored.rawPACURLString, owned ? nil : live.rawPACURLString)
            XCTAssertEqual(restored.fields.bypass, ["*.corp"])
        }
        let cleaned = try XCTUnwrap(Adapter.clearingResidualLoopbackProxies(in: mixed))
        XCTAssertEqual(
            cleaned as NSDictionary, rawOriginal.merging(["SOCKSEnable": 0]) { _, new in new } as NSDictionary
        )
        XCTAssertEqual(decoded.rawPACURLString, "http://corp.local/my proxy.pac")
        XCTAssertEqual(decoded.autoDiscoveryEnabled, true)

        for preserveDisabled in [false, true] {
            let encoded = Adapter.encodeProxy(
                decoded.fields, rawPACURLOverride: decoded.rawPACURLString,
                autoDiscoveryOverride: decoded.autoDiscoveryEnabled, preserving: [:],
                preserveDisabledEndpoints: preserveDisabled)
            XCTAssertEqual(encoded["ProxyAutoConfigURLString"] as? String, "http://corp.local/my proxy.pac")
            XCTAssertEqual(encoded["ProxyAutoDiscoveryEnable"] as? Int, 1)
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

        let original = Adapter.SavedProxyState(fields: .init())
        let endpoint = HelperProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7890)
        let previous = Adapter.SavedProxyState(
            fields: .init(http: endpoint, https: endpoint, socks: endpoint, bypass: ["localhost"]))
        var candidate = previous
        candidate.fields.https.port = 8000
        var current = previous
        current.fields.http = .init(enabled: true, host: "corp.example", port: 8888)
        func needsUpdate(_ target: HelperProxyFields) -> Bool {
            Adapter.skippedProxyNeedsUpdate(current, target: target, last: previous, previous: nil)
        }
        var bypass = previous.fields
        bypass.bypass.append("*.internal")
        XCTAssertTrue(needsUpdate(bypass))
        current.fields.bypass.append("*.corp.internal")
        XCTAssertFalse(needsUpdate(bypass))
        XCTAssertTrue(needsUpdate(candidate.fields))
        XCTAssertFalse(needsUpdate(previous.fields))
        var expected = original
        expected.fields.http = current.fields.http
        expected.fields.bypass = current.fields.bypass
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
                previous: disk.previousProxiesByService?["wifi"], force: false)
            XCTAssertEqual(restored, live == current ? expected : original)
        }
        XCTAssertEqual(
            Adapter.restoredProxy(current: current, original: original, applied: candidate, force: true),
            original)
        XCTAssertEqual(
            Adapter.restoredProxy(current: current, original: original, applied: nil, force: false), original)
        for (live, expected) in [
            (["fd12::53"], false), (["new", "fd12::53"], false), (["old"], true), (["new"], true),
        ] {
            XCTAssertEqual(
                Adapter.shouldRestoreDNS(current: live, original: [], applied: ["new"], previous: ["old"]),
                expected)
            XCTAssertFalse(Adapter.shouldRestoreDNS(current: live, original: [], applied: nil))
        }

        // Idle and TUN ownership across simultaneous connections.
        let helperState = makeHelperState()
        let (cid, foreignCID) = (UUID(), UUID())
        helperState.clientConnected(connectionID: cid)
        helperState.clientConnected(connectionID: foreignCID)
        XCTAssertFalse(helperState.isIdle)
        _ = helperState.handle(.setDNS(["198.18.0.2"]), connectionID: cid)
        let (tunReply, _) = helperState.openTun(plan: validPlan(device: "utun11"), connectionID: cid)
        guard case .tunOpened = tunReply else { return XCTFail("Expected .tunOpened") }
        let (foreignTunReply, _) = helperState.openTun(
            plan: validPlan(device: "utun12"), connectionID: foreignCID)
        guard case .failure(let fault) = foreignTunReply else { return XCTFail("Foreign TUN clobbered") }
        XCTAssertEqual(fault.code, .resourceOccupied)

        helperState.clientDisconnected(connectionID: foreignCID)
        helperState.clientDisconnected(connectionID: cid)
        XCTAssertTrue(helperState.isIdle)
    }

    func testProxyEndpointAndDNSValidation() throws {
        let badHost = HelperProxyFields(http: .init(enabled: true, host: "192.168.1.50", port: 7890))
        let badPAC = HelperProxyFields(
            pacEnabled: true, pacURL: URL(string: "http://evil.example:8080/proxy.pac"))
        for invalid in [badHost, badPAC] { XCTAssertThrowsError(try Adapter.validateProxyFields(invalid)) }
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
