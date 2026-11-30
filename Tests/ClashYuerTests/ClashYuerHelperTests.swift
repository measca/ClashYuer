import ClashYuerHelperProtocol
import Darwin
import Foundation
import XCTest

@testable import ClashYuerHelperCore

final class ClashYuerHelperTests: XCTestCase {
    // MARK: - Test Doubles

    private final class MockSCNetwork: HelperSystemNetworkAdapting, @unchecked Sendable {
        var hasProxyBackup = false
        var hasDNSBackup = false
        var proxySetCount = 0
        var proxyClearCount = 0
        var dnsSetCount = 0
        var dnsClearCount = 0
        var failClearAttemptsRemaining = 0

        func setSystemProxy(_ fields: HelperProxyFields) throws {
            proxySetCount += 1
            hasProxyBackup = true
        }

        func clearSystemProxy(force: Bool) throws {
            proxyClearCount += 1
            if failClearAttemptsRemaining > 0 {
                failClearAttemptsRemaining -= 1
                throw HelperFault(code: .resourceOccupied, stage: "test", message: "Busy")
            }
            hasProxyBackup = false
        }

        func setDNS(_ servers: [String]) throws {
            dnsSetCount += 1
            hasDNSBackup = true
        }

        func clearDNS(force: Bool) throws {
            dnsClearCount += 1
            if failClearAttemptsRemaining > 0 {
                failClearAttemptsRemaining -= 1
                throw HelperFault(code: .resourceOccupied, stage: "test", message: "Busy")
            }
            hasDNSBackup = false
        }
    }

    private final class MockTunOpener: HelperTunDeviceOpening, @unchecked Sendable {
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

    private final class MockTunNetwork: HelperTunNetworkApplying, @unchecked Sendable {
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

    private func validPlan(device: String? = "utun10") -> HelperTunNetworkPlan {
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
        let opener = MockTunOpener()
        let tunNet = MockTunNetwork()
        let state = HelperState(
            scNetwork: sc,
            tunOpener: opener,
            tunNetwork: tunNet,
            observeInterface: { name in HelperTunInterfaceIdentity(name: name, index: 12) })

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
    }

    // MARK: - TUN Validation, Fallback, Idempotent Route Healing, and Connection Ownership

    func testHelperStateTunPreValidationFallbackAndOwnershipCheck() {
        let sc = MockSCNetwork()
        let opener = MockTunOpener()
        opener.occupiedDevices = ["utun10"]
        let tunNet = MockTunNetwork()
        let state = HelperState(
            scNetwork: sc,
            tunOpener: opener,
            tunNetwork: tunNet,
            observeInterface: { name in HelperTunInterfaceIdentity(name: name, index: 15) })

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
        if case .failure(let fault) = invalidReply {
            XCTAssertEqual(fault.code, .invalidInput)
        } else {
            XCTFail("Expected invalidInput fault")
        }
        if case .status(let status) = state.handle(.ping, connectionID: connA) {
            XCTAssertEqual(
                status.activeTunDevice, "utun99", "Healthy active TUN must survive rejected candidate plan")
        } else {
            XCTFail("Expected ping status")
        }

        // 3. Another connection B cannot activate or close connection A's TUN session
        if case .failure(let fault) = state.handle(
            .activateTun(sessionID: sessionInfo.sessionID), connectionID: connB)
        {
            XCTAssertEqual(fault.code, .permissionDenied)
        } else {
            XCTFail("Expected permissionDenied on foreign activateTun")
        }
        if case .failure(let fault) = state.handle(
            .closeTun(sessionID: sessionInfo.sessionID), connectionID: connB)
        {
            XCTAssertEqual(fault.code, .permissionDenied)
        } else {
            XCTFail("Expected permissionDenied on foreign closeTun")
        }

        // 4. Owner connection A can activate repeatedly (sleep/wake route healing) and close cleanly
        if case .ok = state.handle(.activateTun(sessionID: sessionInfo.sessionID), connectionID: connA) {
            XCTAssertEqual(tunNet.activeChanges.count, 2)
        } else {
            XCTFail("Expected activateTun to succeed for owner")
        }
        if case .ok = state.handle(.activateTun(sessionID: sessionInfo.sessionID), connectionID: connA) {
            XCTAssertEqual(tunNet.activeChanges.count, 2, "Repeat activateTun must be idempotent")
        } else {
            XCTFail("Expected second activateTun (route healing) to succeed")
        }
        if case .ok = state.handle(.closeTun(sessionID: sessionInfo.sessionID), connectionID: connA) {
            XCTAssertTrue(tunNet.activeChanges.isEmpty)
        } else {
            XCTFail("Expected closeTun to succeed for owner")
        }
    }

    // MARK: - SystemConfiguration Filtering, Proxy Encoding & Secure Baseline (SEC-5)

    func testSCInterfaceFilterProxyPreservationAndSecureBaseline() throws {
        // 1. Interface filtering excludes VPN/PPP/IPSec/Bluetooth/Bridge/utun, keeps Wi-Fi & Ethernet
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: ["IEEE80211"], bsdName: "en0"))
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: ["Ethernet"], bsdName: "en5"))
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(
                types: ["PPP", "Ethernet"], bsdName: "ppp0"))
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: ["IPSec"], bsdName: "ipsec0"))
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: ["Bluetooth"], bsdName: "en9"))
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: ["Bridge"], bsdName: "bridge0"))
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldIncludeInterface(types: ["Ethernet"], bsdName: "utun4"))

        // 2. Proxy decode/encode clears disabled hosts on apply, but preserves user's saved disabled hosts on restore (`[5.2]`)
        let rawOriginal: [String: Any] = [
            "ProxyAutoConfigEnable": 1,
            "ProxyAutoConfigURLString": "http://corp.local/my proxy.pac",
            "ProxyAutoDiscoveryEnable": 1,
            "HTTPEnable": 0,
            "HTTPProxy": "stale.local",
            "HTTPPort": 8080,
        ]
        let decoded = SystemConfigurationNetworkAdapter.decodeProxyState(rawOriginal)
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
        final class CountingIPv4Syscalls: HelperTunNetworkSystemCalls, @unchecked Sendable {
            let iface = HelperTunInterfaceIdentity(name: "utun42", index: 42)
            var currentMTU: Int32 = 1500
            var addrs: [HelperTunIPv4InterfaceAddress] = []
            var routeMessages: [[UInt8]] = []
            var dumpCount = 0

            func interface(named name: String) throws -> HelperTunInterfaceIdentity? {
                name == iface.name ? iface : nil
            }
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
                    routeMessages.append(Self.makeRTMGet2Message(route: r, index: UInt16(interface.index)))
                case .ipv6:
                    break
                }
            }
            func delete(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
                switch change {
                case .address(let a):
                    addrs.removeAll { $0 == a }
                case .route(let r):
                    let target = Self.makeRTMGet2Message(route: r, index: UInt16(interface.index))
                    routeMessages.removeAll { $0 == target }
                case .ipv6:
                    break
                }
            }

            static func makeRTMGet2Message(route: HelperTunIPv4Route, index: UInt16) -> [UInt8] {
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
        }

        let syscalls = CountingIPv4Syscalls()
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
            fields: HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7890)))
        let userManualProxy = SystemConfigurationNetworkAdapter.SavedProxyState(
            fields: HelperProxyFields(http: .init(enabled: true, host: "10.0.0.2", port: 8888)))

        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                current: appliedProxy, original: origProxy, applied: appliedProxy, force: false))
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                current: userManualProxy, original: origProxy, applied: appliedProxy, force: false),
            "Normal clearSystemProxy must NOT clobber user's manual proxy change")
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                current: userManualProxy, original: origProxy, applied: appliedProxy, force: true),
            "Explicit restoreAll (force: true) must restore original baseline")

        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldRestoreDNS(
                current: ["1.1.1.1"], original: [], applied: ["198.18.0.2"], force: false))
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldRestoreDNS(
                current: ["198.18.0.2"], original: [], applied: ["198.18.0.2"], force: false))
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldRestoreDNS(
                current: ["1.1.1.1"], original: [], applied: ["198.18.0.2"], force: true))

        // 3. MEM-3 & [2.4]: HelperState tracks idle/transaction state and prevents active cross-connection TUN clobbering
        let sc = MockSCNetwork()
        let helperState = HelperState(
            scNetwork: sc,
            tunOpener: MockTunOpener(),
            tunNetwork: MockTunNetwork(),
            observeInterface: { name in HelperTunInterfaceIdentity(name: name, index: 9) })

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

    func testAuditNetworkValidationAndProxyRestoreRegressions() throws {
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
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers(["-malicious-flag"]))
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers(["dns.google"]))
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers(["0.0.0.0"]))
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers(["224.0.0.1"]))
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers(["8.8.8.8"]))
        XCTAssertThrowsError(
            try SystemConfigurationNetworkAdapter.validateDNSServers(["2606:4700:4700::1111"]))
        XCTAssertThrowsError(try SystemConfigurationNetworkAdapter.validateDNSServers(["ff02::1"]))
        XCTAssertNoThrow(
            try SystemConfigurationNetworkAdapter.validateDNSServers([
                "198.18.0.2", "127.0.0.1", "fdfe:dcba:9876::2", "::1",
            ]))

        // 3. shouldRestoreProxy ignores bypass (ExceptionsList) drift so quit still cleans up 127.0.0.1:7890
        let original = SystemConfigurationNetworkAdapter.SavedProxyState(fields: HelperProxyFields())
        var appliedFields = HelperProxyFields()
        appliedFields.http = .init(enabled: true, host: "127.0.0.1", port: 7890)
        appliedFields.bypass = ["localhost", "127.0.0.1"]
        let applied = SystemConfigurationNetworkAdapter.SavedProxyState(fields: appliedFields)

        var bypassDriftedFields = appliedFields
        bypassDriftedFields.bypass.append("*.corp.internal")
        let bypassDrifted = SystemConfigurationNetworkAdapter.SavedProxyState(fields: bypassDriftedFields)
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                current: bypassDrifted, original: original, applied: applied, force: false),
            "External bypass list drift must NOT prevent restoring loopback proxy on quit")

        var userCustomFields = HelperProxyFields()
        userCustomFields.http = .init(enabled: true, host: "127.0.0.1", port: 8888)
        let userCustom = SystemConfigurationNetworkAdapter.SavedProxyState(fields: userCustomFields)
        XCTAssertFalse(
            SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                current: userCustom, original: original, applied: applied, force: false),
            "Non-forced clear must respect user's manual proxy port change")
        XCTAssertTrue(
            SystemConfigurationNetworkAdapter.shouldRestoreProxy(
                current: userCustom, original: original, applied: applied, force: true),
            "Forced restoreAll must still restore original baseline")
    }

    func testForeignTunnelRouteConflictCleanupShutdownAndMultiClientDisconnectRecovery() async throws {
        // 1. [1.6]: Foreign VPN tunnel route (`utun3`) throws `.resourceOccupied`, whereas physical LAN (`en0`) skips cleanly
        final class TunnelConflictSyscalls: HelperTunNetworkSystemCalls, @unchecked Sendable {
            let iface = HelperTunInterfaceIdentity(name: "utun42", index: 42)
            var currentMTU: Int32 = 1500
            var addrs: [HelperTunIPv4InterfaceAddress] = []
            var routeMessages: [[UInt8]] = []
            var namesByIndex: [UInt16: String] = [3: "utun3", 5: "en0", 42: "utun42"]

            func interface(named name: String) throws -> HelperTunInterfaceIdentity? {
                name == iface.name ? iface : nil
            }
            func interfaceName(forIndex index: UInt16) -> String? { namesByIndex[index] }
            func mtu(on name: String) throws -> Int32 { currentMTU }
            func setMTU(_ mtu: Int32, on name: String) throws { currentMTU = mtu }
            func addresses(on name: String) throws -> [HelperTunIPv4InterfaceAddress] { addrs }
            func ipv6Addresses(
                matching local: HelperTunIPv6Value, on interface: HelperTunInterfaceIdentity
            ) throws -> [HelperTunIPv6AddressEntry] { [] }
            func dumpRouteTable() throws -> [UInt8] { routeMessages.flatMap { $0 } }
            func dumpIPv6RouteTable() throws -> [UInt8] { [] }
            func add(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
                if case .route(let r) = change {
                    routeMessages.append(Self.makeRTMGet2(route: r, index: UInt16(interface.index)))
                }
            }
            func delete(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {}

            static func makeRTMGet2(route: HelperTunIPv4Route, index: UInt16) -> [UInt8] {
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
        }

        let syscalls = TunnelConflictSyscalls()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let gw = TunIPv4.parse("198.18.0.1")!
        let physicalRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "192.168.1.0", length: 24)!, gateway: gw)
        syscalls.routeMessages = [TunnelConflictSyscalls.makeRTMGet2(route: physicalRoute, index: 5)]
        // Physical LAN route (`en0`) must be skipped without throwing
        let skipped = try applier.reconcileRoutes([.route(physicalRoute)], on: syscalls.iface)
        XCTAssertTrue(skipped.isEmpty)

        // Foreign VPN tunnel route (`utun3`) must throw `.resourceOccupied` instead of silently causing split-brain routing
        let splitRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "0.0.0.0", length: 1)!, gateway: gw)
        syscalls.routeMessages = [TunnelConflictSyscalls.makeRTMGet2(route: splitRoute, index: 3)]
        XCTAssertThrowsError(try applier.reconcileRoutes([.route(splitRoute)], on: syscalls.iface)) { err in
            XCTAssertEqual((err as? HelperFault)?.code, .resourceOccupied)
        }
        XCTAssertThrowsError(try applier.addBatch([.route(splitRoute)], on: syscalls.iface)) { err in
            XCTAssertEqual((err as? HelperFault)?.code, .resourceOccupied)
        }

        // 2. [5.7]: Single-round-trip `.cleanupShutdown` tears down TUN, Proxy, and DNS atomically
        let sc = MockSCNetwork()
        let opener = MockTunOpener()
        let tunNet = MockTunNetwork()
        let state = HelperState(
            scNetwork: sc,
            tunOpener: opener,
            tunNetwork: tunNet,
            observeInterface: { name in HelperTunInterfaceIdentity(name: name, index: 19) })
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

        let shutdownReply = state.handle(
            .cleanupShutdown(
                corePID: nil, tunSessionID: tunInfo.sessionID, clearProxy: true, clearDNS: true),
            connectionID: conn)
        if case .ok = shutdownReply {
            XCTAssertFalse(sc.hasProxyBackup)
            XCTAssertFalse(sc.hasDNSBackup)
            XCTAssertTrue(tunNet.activeChanges.isEmpty)
        } else {
            XCTFail("Expected .ok from cleanupShutdown, got \(shutdownReply)")
        }
        state.clientDisconnected(connectionID: conn)

        // 3. [4.7]: Multi-connection disconnect recovery clears both connA's proxy and connB's DNS
        let connA = UUID()
        let connB = UUID()
        state.clientConnected(connectionID: connA)
        state.clientConnected(connectionID: connB)
        _ = state.handle(
            .setSystemProxy(HelperProxyFields(http: .init(enabled: true, host: "127.0.0.1", port: 7890))),
            connectionID: connA)
        _ = state.handle(.setDNS(["198.18.0.2"]), connectionID: connB)
        sc.failClearAttemptsRemaining = 2
        state.clientDisconnected(connectionID: connA)
        state.clientDisconnected(connectionID: connB)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(sc.hasProxyBackup)
        XCTAssertFalse(sc.hasDNSBackup)
        XCTAssertTrue(state.isIdle)
    }

    func testTunPrimitiveValidationAndSplitTunnelRouteCoexistence() throws {
        // 1. Out-of-range prefix lengths never trap and clamp safely
        XCTAssertEqual(TunIPv4.netmask(0), 0)
        XCTAssertEqual(TunIPv4.netmask(64), UInt32.max)
        XCTAssertEqual(TunIPv4.netmask(255), UInt32.max)
        XCTAssertEqual(TunIPv6Address.netmask(0), TunIPv6Address(high: 0, low: 0))
        XCTAssertEqual(TunIPv6Address.netmask(200), TunIPv6Address(high: .max, low: .max))
        XCTAssertEqual(TunIPv6Address.netmask(255), TunIPv6Address(high: .max, low: .max))

        // 2. Codable decoding rejects out-of-range prefix lengths and unmasked host bits
        for badV4JSON in [
            #"{"address":"198.18.0.0","length":64}"#,
            #"{"address":"198.18.0.0","length":-1}"#,
            #"{"address":"192.168.1.5","length":24}"#,
        ] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(TunIPv4Prefix.self, from: Data(badV4JSON.utf8)),
                "Expected invalid TunIPv4Prefix JSON to fail decoding: \(badV4JSON)")
        }
        for badV6JSON in [
            #"{"address":"2000::","length":200}"#,
            #"{"address":"2000::","length":-1}"#,
            #"{"address":"2000::1","length":3}"#,
        ] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(TunIPv6Prefix.self, from: Data(badV6JSON.utf8)),
                "Expected invalid TunIPv6Prefix JSON to fail decoding: \(badV6JSON)")
        }

        // 3. Broad foreign VPN tunnel (/3) throws .resourceOccupied, narrow split tunnel (/10) coexists,
        //    and physical route conflict recursively splits /0 -> /1 -> /2.
        final class SplitRouteSyscalls: HelperTunNetworkSystemCalls, @unchecked Sendable {
            let iface = HelperTunInterfaceIdentity(name: "utun42", index: 42)
            var routeMessages: [[UInt8]] = []
            var addedRoutes: [String] = []
            var namesByIndex: [UInt16: String] = [3: "utun3", 5: "en0", 7: "utun7", 42: "utun42"]

            func interface(named name: String) throws -> HelperTunInterfaceIdentity? {
                name == iface.name ? iface : nil
            }
            func interfaceName(forIndex index: UInt16) -> String? { namesByIndex[index] }
            func mtu(on name: String) throws -> Int32 { 1500 }
            func setMTU(_ mtu: Int32, on name: String) throws {}
            func addresses(on name: String) throws -> [HelperTunIPv4InterfaceAddress] { [] }
            func ipv6Addresses(
                matching local: HelperTunIPv6Value, on interface: HelperTunInterfaceIdentity
            ) throws -> [HelperTunIPv6AddressEntry] { [] }
            func dumpRouteTable() throws -> [UInt8] { routeMessages.flatMap { $0 } }
            func dumpIPv6RouteTable() throws -> [UInt8] { [] }
            func add(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
                if case .route(let r) = change {
                    addedRoutes.append("\(r.destination.address)/\(r.destination.length)")
                    routeMessages.append(Self.makeRTM(route: r, index: UInt16(interface.index)))
                }
            }
            func delete(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {}

            static func makeRTM(route: HelperTunIPv4Route, index: UInt16) -> [UInt8] {
                func sock4(_ ip: UInt32) -> [UInt8] {
                    var s = sockaddr_in()
                    s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    s.sin_family = sa_family_t(AF_INET)
                    s.sin_addr.s_addr = ip.bigEndian
                    return withUnsafeBytes(of: s) { Array($0) }
                }
                var body = sock4(route.destination.rawAddress) + sock4(route.gateway)
                var mask = RTA_DST | RTA_GATEWAY
                if route.destination.length < 32 {
                    body += sock4(route.destination.netmask)
                    mask |= RTA_NETMASK
                }
                var hdr = rt_msghdr2()
                hdr.rtm_msglen = UInt16(MemoryLayout<rt_msghdr2>.size + body.count)
                hdr.rtm_version = UInt8(RTM_VERSION)
                hdr.rtm_type = UInt8(RTM_GET2)
                hdr.rtm_index = index
                hdr.rtm_flags = route.flags
                hdr.rtm_addrs = mask
                return withUnsafeBytes(of: hdr) { Array($0) } + body
            }
        }

        let syscalls = SplitRouteSyscalls()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let gw = TunIPv4.parse("198.18.0.1")!

        // Foreign /3 tunnel route conflicts -> .resourceOccupied
        let foreignBroad = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "128.0.0.0", length: 3)!, gateway: gw)
        syscalls.routeMessages = [SplitRouteSyscalls.makeRTM(route: foreignBroad, index: 3)]
        XCTAssertThrowsError(try applier.reconcileRoutes([.route(foreignBroad)], on: syscalls.iface)) { err in
            XCTAssertEqual((err as? HelperFault)?.code, .resourceOccupied)
        }

        // Narrow split-tunnel /10 route on utun7 (e.g. Tailscale CGNAT) coexists cleanly
        let narrowTailscale = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "100.64.0.0", length: 10)!, gateway: gw)
        syscalls.routeMessages = [SplitRouteSyscalls.makeRTM(route: narrowTailscale, index: 7)]
        let reconciled = try applier.reconcileRoutes([.route(narrowTailscale)], on: syscalls.iface)
        XCTAssertTrue(reconciled.isEmpty)

        // Recursive /0 -> /1 -> /2 physical conflict splitting on en0
        let defaultRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "0.0.0.0", length: 0)!, gateway: gw)
        let halfRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "0.0.0.0", length: 1)!, gateway: gw)
        syscalls.routeMessages = [
            SplitRouteSyscalls.makeRTM(route: defaultRoute, index: 5),
            SplitRouteSyscalls.makeRTM(route: halfRoute, index: 5),
        ]
        syscalls.addedRoutes.removeAll()
        try applier.addBatch([.route(defaultRoute)], on: syscalls.iface)
        XCTAssertEqual(syscalls.addedRoutes.count, 3)
        XCTAssertEqual(Set(syscalls.addedRoutes), ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/1"])
    }
}
