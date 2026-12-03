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
        let syscalls = MockIPv4RoutingSystem()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let gw = TunIPv4.parse("198.18.0.1")!

        // Foreign /3 tunnel route conflicts -> .resourceOccupied
        let foreignBroad = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "128.0.0.0", length: 3)!, gateway: gw)
        syscalls.routeMessages = [ClashYuerHelperTests.routeTableMessage(route: foreignBroad, index: 3)]
        XCTAssertThrowsError(try applier.reconcileRoutes([.route(foreignBroad)], on: syscalls.iface)) { err in
            XCTAssertEqual((err as? HelperFault)?.code, .resourceOccupied)
        }

        // Narrow split-tunnel /10 route on utun7 (e.g. Tailscale CGNAT) coexists cleanly
        let narrowTailscale = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "100.64.0.0", length: 10)!, gateway: gw)
        syscalls.routeMessages = [ClashYuerHelperTests.routeTableMessage(route: narrowTailscale, index: 7)]
        let reconciled = try applier.reconcileRoutes([.route(narrowTailscale)], on: syscalls.iface)
        XCTAssertTrue(reconciled.isEmpty)

        // Recursive /0 -> /1 -> /2 physical conflict splitting on en0
        let defaultRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "0.0.0.0", length: 0)!, gateway: gw)
        let halfRoute = HelperTunIPv4Route(
            destination: TunIPv4Prefix(address: "0.0.0.0", length: 1)!, gateway: gw)
        syscalls.routeMessages = [
            ClashYuerHelperTests.routeTableMessage(route: defaultRoute, index: 5),
            ClashYuerHelperTests.routeTableMessage(route: halfRoute, index: 5),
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
        let tunNet = MockTunNetwork()
        let state = makeHelperState(network: tunNet, index: 25)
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
