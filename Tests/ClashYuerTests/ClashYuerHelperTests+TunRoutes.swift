import ClashYuerHelperProtocol
import Darwin
import Foundation
import XCTest

@testable import ClashYuerHelperCore

extension ClashYuerHelperTests {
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

    func testStrictRouteRejectAndResidualUIDShutdownCleanup() throws {
        // 1. [P1-8]: `.ipv6Reject` sets `RTF_REJECT` and propagates `reject == true` across split subroutes
        let guardGW6 = TunIPv6Address("fdfe:dcba:9876::1")!
        let rejectRoute = try XCTUnwrap(
            HelperTunIPv6Route(
                destination: TunIPv6Address("2000::")!,
                prefixLength: 3,
                gateway: guardGW6,
                reject: true))
        XCTAssertNotEqual(rejectRoute.flags & RTF_REJECT, 0)
        guard let splitPair = rejectRoute.splitSubroutes(), splitPair.count == 2 else {
            return XCTFail("Expected 2000::/3 reject route to split into two /4 subroutes")
        }
        XCTAssertTrue(splitPair[0].reject && splitPair[1].reject)
        XCTAssertNotEqual(splitPair[0].flags & RTF_REJECT, 0)
        XCTAssertNotEqual(splitPair[1].flags & RTF_REJECT, 0)

        let planWithReject = HelperTunNetworkPlan(
            device: "utun15",
            mtu: 1500,
            addresses: [
                .ipv4(
                    local: TunIPv4.parse("198.18.0.1")!,
                    peer: TunIPv4.parse("198.18.0.2")!,
                    prefixLength: 30),
                .ipv6(local: guardGW6, peer: nil, prefixLength: 126),
            ],
            routes: [
                .ipv6Reject(
                    destination: TunIPv6Prefix(address: "2000::", length: 3)!,
                    gateway: guardGW6)
            ])
        XCTAssertTrue(planWithReject.requiresIPv6)
        let profile = try HelperTunNetworkProfile(plan: planWithReject)
        XCTAssertEqual(profile.routes.count, 1)

        // 2. [Finding 9.1]: `.cleanupShutdown` from a reconnected connection of the same UID cleans up
        //                   residual TUN session even when `tunSessionID` is omitted or prior conn disconnected
        let sc = MockSCNetwork()
        let opener = MockTunOpener()
        let tunNet = MockTunNetwork()
        let state = HelperState(
            scNetwork: sc,
            tunOpener: opener,
            tunNetwork: tunNet,
            observeInterface: { name in HelperTunInterfaceIdentity(name: name, index: 25) })
        let connA = UUID()
        let connB = UUID()
        XCTAssertTrue(state.clientConnected(connectionID: connA, clientUID: 501))
        let (openReply, _) = state.openTun(
            plan: validPlan(device: "utun25"), connectionID: connA, clientUID: 501)
        guard case .tunOpened(let tunInfo) = openReply else {
            return XCTFail("Expected .tunOpened")
        }
        _ = state.handle(.activateTun(sessionID: tunInfo.sessionID), connectionID: connA, clientUID: 501)
        XCTAssertFalse(tunNet.activeChanges.isEmpty)

        // Foreign UID (502) must NOT be able to tear down UID 501's active TUN session via cleanupShutdown
        let connForeign = UUID()
        XCTAssertTrue(state.clientConnected(connectionID: connForeign, clientUID: 502))
        _ = state.handle(
            .cleanupShutdown(corePID: nil, tunSessionID: nil, clearProxy: false, clearDNS: false),
            connectionID: connForeign,
            clientUID: 502)
        XCTAssertFalse(
            tunNet.activeChanges.isEmpty,
            "Foreign clientUID must not tear down another user's TUN session")
        state.clientDisconnected(connectionID: connForeign)

        // Reconnected client with the same UID (501) sends `.cleanupShutdown` with `tunSessionID: nil`
        XCTAssertTrue(state.clientConnected(connectionID: connB, clientUID: 501))
        let reply = state.handle(
            .cleanupShutdown(corePID: nil, tunSessionID: nil, clearProxy: false, clearDNS: false),
            connectionID: connB,
            clientUID: 501)
        if case .ok = reply {
            XCTAssertTrue(
                tunNet.activeChanges.isEmpty,
                "cleanupShutdown from same clientUID must tear down residual TUN session")
        } else {
            XCTFail("Expected .ok from cleanupShutdown, got \(reply)")
        }
        state.clientDisconnected(connectionID: connA)
        state.clientDisconnected(connectionID: connB)

        // 3. [P1-6]: PAC mode with empty `bypass: []` removes `ExceptionsList` from `SCPreferences`
        let pacFields = HelperProxyFields(
            pacEnabled: true,
            pacURL: URL(string: "http://127.0.0.1:18888/proxy.pac")!,
            bypass: [])
        let encodedPAC = SystemConfigurationNetworkAdapter.encodeProxy(
            pacFields,
            rawPACURLOverride: pacFields.pacURL?.absoluteString,
            autoDiscoveryOverride: false,
            preserving: ["ExceptionsList": ["10.0.0.0/8", "192.168.0.0/16", "*.local"]])
        XCTAssertNil(
            encodedPAC["ExceptionsList"],
            "PAC mode with empty bypass must clear ExceptionsList so all routing decisions reach PAC script")
    }
}
