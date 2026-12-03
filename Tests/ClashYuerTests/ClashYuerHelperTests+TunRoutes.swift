import ClashYuerHelperProtocol
import Darwin
import Foundation
import XCTest

@testable import ClashYuerHelperCore

extension ClashYuerHelperTests {
    func route(_ address: String, _ length: UInt8, gateway: String = "198.18.0.1")
        -> HelperTunIPv4Route
    {
        .init(destination: TunIPv4Prefix(address: address, length: length)!, gateway: TunIPv4.parse(gateway)!)
    }

    private func withRouteFlags(_ bytes: [UInt8], _ flags: Int32) -> [UInt8] {
        var message = bytes
        message[MemoryLayout<rt_msghdr2>.offset(of: \.rtm_type)!] = UInt8(RTM_GET2)
        let offset = MemoryLayout<rt_msghdr2>.offset(of: \.rtm_flags)!
        message.withUnsafeMutableBytes { $0.storeBytes(of: flags, toByteOffset: offset, as: Int32.self) }
        return message
    }

    func testTunPrimitiveValidationAndSplitTunnelRouteCoexistence() throws {
        XCTAssertEqual(TunIPv4.netmask(0), 0)
        XCTAssertEqual(TunIPv4.netmask(64), UInt32.max)
        XCTAssertEqual(TunIPv4.netmask(255), UInt32.max)
        XCTAssertEqual(TunIPv6Address.netmask(0), TunIPv6Address(high: 0, low: 0))
        XCTAssertEqual(TunIPv6Address.netmask(200), TunIPv6Address(high: .max, low: .max))
        XCTAssertEqual(TunIPv6Address.netmask(255), TunIPv6Address(high: .max, low: .max))

        func checkPrefix<T: Codable & Equatable>(_ prefix: T, invalidLengths: [Int]) throws {
            let encoded = try JSONEncoder().encode(prefix)
            XCTAssertEqual(try JSONDecoder().decode(T.self, from: encoded), prefix)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            for length in invalidLengths {
                fields["length"] = length
                let bytes = try JSONSerialization.data(withJSONObject: fields)
                XCTAssertThrowsError(try JSONDecoder().decode(T.self, from: bytes)) {
                    guard case DecodingError.dataCorrupted = $0 else { return XCTFail("\($0)") }
                }
            }
        }
        try checkPrefix(TunIPv4Prefix(address: "192.168.1.0", length: 24)!, invalidLengths: [64, -1, 16])
        try checkPrefix(TunIPv6Prefix(address: "2001:db8::", length: 32)!, invalidLengths: [200, -1, 3])

        let syscalls = MockIPv4RoutingSystem()
        let applier = DarwinHelperTunNetworkApplying(calls: syscalls)
        let foreignBroad = route("128.0.0.0", 3)
        let halfRoute = route("0.0.0.0", 1)
        let defaultRoute = route("0.0.0.0", 0)
        var owned: [HelperTunNetworkChange] = []
        for (requested, foreign) in [
            (halfRoute, halfRoute), (defaultRoute, foreignBroad), (foreignBroad, defaultRoute),
            (route("10.1.0.0", 16), route("8.0.0.0", 6)),
        ] {
            let batch = [HelperTunNetworkChange.route(requested)]
            syscalls.routeMessages = [Self.routeTableMessage(route: foreign, index: 3)]
            XCTAssertThrowsError(try applier.reconcileRoutes(batch, on: syscalls.iface, owned: &owned)) {
                XCTAssertEqual(($0 as? HelperFault)?.code, .resourceOccupied)
            }
            XCTAssertThrowsError(try applier.addBatch(batch, on: syscalls.iface, owned: &owned)) {
                XCTAssertEqual(($0 as? HelperFault)?.code, .resourceOccupied)
            }
        }
        for (network, requested, index) in [
            (route("100.64.0.0", 10), route("100.64.0.0", 10), UInt16(7)),
            (route("100.64.0.0", 10), route("100.96.0.0", 11), 7),
            (route("192.168.1.0", 24), route("192.168.1.0", 24), 5),
        ] {
            syscalls.routeMessages = [Self.routeTableMessage(route: network, index: index)]
            try applier.reconcileRoutes([.route(requested)], on: syscalls.iface, owned: &owned)
            XCTAssertTrue(owned.isEmpty)
        }
        syscalls.routeMessages = [
            Self.routeTableMessage(route: defaultRoute, index: 5),
            Self.routeTableMessage(route: halfRoute, index: 5),
        ]
        try applier.addBatch([.route(defaultRoute)], on: syscalls.iface, owned: &owned)
        XCTAssertEqual(syscalls.addedRoutes.count, 3)
        XCTAssertEqual(Set(syscalls.addedRoutes), ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/1"])

        let replaced = withRouteFlags(
            Self.routeTableMessage(route: defaultRoute, index: 42), RTF_UP | RTF_BLACKHOLE)
        for (index, replaceOwned) in [(UInt16(3), false), (42, false), (42, true)] {
            owned = []
            let matching = index == syscalls.iface.index
            syscalls.rejectedDelete = matching && !replaceOwned ? .route(defaultRoute) : nil
            let concurrent = Self.routeTableMessage(route: foreignBroad, index: index)
            syscalls.routeMessages = []
            syscalls.addedRoutes = []
            syscalls.deleted = []
            syscalls.beforeAdd = { [unowned syscalls] change in
                if change == .route(foreignBroad) {
                    syscalls.routeMessages.append(concurrent)
                    throw tunNetworkFault(.resourceOccupied, "Route already exists")
                }
                if change == .route(halfRoute) {
                    if replaceOwned { syscalls.routeMessages[1] = replaced }
                    throw tunNetworkFault(.io, "Write failed")
                }
            }
            let batch: [HelperTunNetworkChange] = [
                .route(foreignBroad), .route(defaultRoute), .route(halfRoute),
            ]
            XCTAssertThrowsError(try applier.addBatch(batch, on: syscalls.iface, owned: &owned)) {
                XCTAssertEqual(
                    ($0 as? HelperFault)?.code,
                    matching ? (replaceOwned ? .io : .recoveryBlocked) : .resourceOccupied)
            }
            XCTAssertEqual(syscalls.addedRoutes, matching ? ["0.0.0.0/0"] : [])
            XCTAssertEqual(owned, syscalls.rejectedDelete.map { [$0] } ?? [])
            syscalls.rejectedDelete = nil
            try applier.removeBatchIfUnchanged(&owned, on: syscalls.iface)
            XCTAssertEqual(syscalls.routeMessages, replaceOwned ? [concurrent, replaced] : [concurrent])
            XCTAssertEqual(syscalls.deleted, matching && !replaceOwned ? [.route(defaultRoute)] : [])
        }
    }

    func testChangedRouteOwnershipAndKernelPeer() throws {
        let calls = MockIPv4RoutingSystem()
        let applier = DarwinHelperTunNetworkApplying(calls: calls)
        func check(_ change: HelperTunNetworkChange, _ bytes: [UInt8], install: ([UInt8]) -> Void) throws {
            for flags in [RTF_UP | RTF_HOST, RTF_UP | RTF_HOST | RTF_STATIC] {
                install(withRouteFlags(bytes, flags))
                for var owned in [[], [change]] {
                    let reconcile = { try applier.reconcileRoutes([change], on: calls.iface, owned: &owned) }
                    if flags & RTF_STATIC == 0 {
                        try reconcile()
                    } else {
                        XCTAssertThrowsError(try reconcile()) {
                            XCTAssertEqual(($0 as? HelperFault)?.code, .resourceOccupied)
                        }
                    }
                    XCTAssertTrue(owned.isEmpty)
                    owned = [change]
                    try applier.removeBatchIfUnchanged(&owned, on: calls.iface)
                    XCTAssertTrue(calls.deleted.isEmpty)
                }
            }
        }
        func v6(_ gateway: String) -> HelperTunIPv6Route {
            .init(
                destination: TunIPv6Address("fd00::2")!, prefixLength: 128, gateway: TunIPv6Address(gateway)!)!
        }
        let index = UInt16(calls.iface.index)
        let v4Bytes = HelperTunRouteMessages.request(
            route("198.18.0.2", 32, gateway: "198.18.0.3"), index: index, type: RTM_ADD)
        try check(.route(route("198.18.0.2", 32)), v4Bytes) { calls.routeMessages = [$0] }
        let v6Bytes = HelperTunRouteMessages.ipv6Request(v6("fd00::3"), index: index, type: RTM_ADD)
        try check(.ipv6(.route(v6("fd00::1"))), v6Bytes) { calls.ipv6RouteMessage = $0 }
    }

    func testStrictRouteRejectAndResidualUIDShutdownCleanup() throws {
        let guardGW6 = TunIPv6Address("fdfe:dcba:9876::1")!
        let global = try XCTUnwrap(TunIPv6Prefix(address: "2000::", length: 3))
        func route6(_ net: String, _ length: UInt8, reject: Bool = false) -> HelperTunIPv6Route {
            .init(destination: TunIPv6Address(net)!, prefixLength: length, gateway: guardGW6, reject: reject)!
        }
        let rejectRoute = route6(global.address, global.length, reject: true)
        let children = try XCTUnwrap(rejectRoute.splitSubroutes())
        XCTAssertEqual(children.count, 2)
        XCTAssertTrue(([rejectRoute] + children).allSatisfy { $0.reject && $0.flags & RTF_REJECT != 0 })
        let planWithReject = HelperTunNetworkPlan(
            device: "utun15", mtu: 1500,
            addresses: validPlan().addresses + [.ipv6(local: guardGW6, peer: nil, prefixLength: 126)],
            routes: [.ipv6Reject(destination: global, gateway: guardGW6)])
        let profile = try HelperTunNetworkProfile(plan: planWithReject)
        let tunNet = MockIPv4RoutingSystem()
        let child = try XCTUnwrap(children.first)
        let bytes = HelperTunRouteMessages.ipv6Request(child, index: 3, type: RTM_ADD)
        tunNet.ipv6RouteMessage = withRouteFlags(bytes, child.flags)
        var owned: [HelperTunNetworkChange] = []
        let applier = DarwinHelperTunNetworkApplying(calls: tunNet)
        XCTAssertThrowsError(try applier.reconcileRoutes(profile.routes, on: tunNet.iface, owned: &owned))
        tunNet.ipv6RouteMessage = withRouteFlags(bytes, child.flags | RTF_IFSCOPE)
        try applier.reconcileRoutes(profile.routes, on: tunNet.iface, owned: &owned)
        let split = route6("2001:db8::", 48)
        let nested = route6("2001:db8:0:1::", 64)
        let subnet = route6("fd00::", 64)
        let requested = [HelperTunNetworkChange.ipv6(.route(subnet))]
        owned = requested
        tunNet.ipv6RouteMessage =
            HelperTunRouteMessages.ipv6Request(subnet, index: 42, type: RTM_GET2)
            + HelperTunRouteMessages.ipv6Request(route6("fc00::", 7), index: 3, type: RTM_GET2)
        XCTAssertThrowsError(try applier.reconcileRoutes(requested, on: tunNet.iface, owned: &owned))
        XCTAssertTrue(owned.isEmpty)
        XCTAssertEqual(tunNet.deleted, requested)
        tunNet.ipv6RouteMessage = HelperTunRouteMessages.ipv6Request(split, index: 3, type: RTM_GET2)
        for requested in [nested, rejectRoute] {
            owned = []
            try applier.addBatch([.ipv6(.route(requested))], on: tunNet.iface, owned: &owned)
            XCTAssertEqual(owned, requested == nested ? [] : [.ipv6(.route(requested))])
        }
        let state = makeHelperState(network: tunNet, index: 25)
        let connA = UUID()
        XCTAssertTrue(state.clientConnected(connectionID: connA, clientUID: 501))
        let (openReply, _) = state.openTun(
            plan: validPlan(device: "utun25"), connectionID: connA, clientUID: 501)
        guard case .tunOpened(let tunInfo) = openReply else { return XCTFail("Expected .tunOpened") }
        _ = state.handle(.activateTun(sessionID: tunInfo.sessionID), connectionID: connA, clientUID: 501)
        XCTAssertGreaterThan(tunNet.activeCount, 0)

        let cleanup = HelperCommand.cleanupShutdown(
            corePID: nil, tunSessionID: nil, clearProxy: false, clearDNS: false)
        tunNet.rejectedDelete = .route(route("0.0.0.0", 1))
        guard
            case .failure = state.handle(
                .closeTun(sessionID: tunInfo.sessionID), connectionID: connA, clientUID: 501)
        else { return XCTFail("Unconfirmed removal must retain the session") }
        for uid: uid_t in [502, 501] {
            if uid == 501 { tunNet.rejectedDelete = nil }
            let peer = UUID()
            XCTAssertTrue(state.clientConnected(connectionID: peer, clientUID: uid))
            guard case .ok = state.handle(cleanup, connectionID: peer, clientUID: uid) else {
                return XCTFail("Cleanup failed")
            }
            XCTAssertEqual(tunNet.activeCount == 0, uid == 501)
            state.clientDisconnected(connectionID: peer)
        }
        state.clientDisconnected(connectionID: connA)

        let pacFields = HelperProxyFields(
            pacEnabled: true, pacURL: URL(string: "http://127.0.0.1:18888/proxy.pac"))
        let encodedPAC = SystemConfigurationNetworkAdapter.encodeProxy(
            pacFields, rawPACURLOverride: pacFields.pacURL?.absoluteString, autoDiscoveryOverride: false,
            preserving: ["ExceptionsList": ["10.0.0.0/8", "192.168.0.0/16", "*.local"]])
        XCTAssertNil(encodedPAC["ExceptionsList"])
    }
}
