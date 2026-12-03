import ClashYuerHelperProtocol
import Darwin
import Foundation

typealias HelperTunIPv4Prefix = TunIPv4Prefix
typealias HelperTunIPv6Value = TunIPv6Address

private extension TunIPv4Prefix {
    var splitTunnelParent: Self? {
        guard length > 0 else { return nil }
        return Self(rawAddress: rawAddress & TunIPv4.netmask(length - 1), length: length - 1)
    }
}

struct HelperTunIPv4InterfaceAddress: Hashable, Sendable {
    let local: UInt32
    let peer: UInt32
    let netmask: UInt32
}

struct HelperTunIPv4Route: Hashable, Sendable {
    let destination: TunIPv4Prefix
    let gateway: UInt32

    var flags: Int32 {
        RTF_UP | RTF_STATIC | (destination.length == 32 ? RTF_HOST : 0)
    }

    func splitSubroutes() -> [HelperTunIPv4Route]? {
        guard destination.length < 32 else { return nil }
        let childLen = destination.length + 1
        let highBit = UInt32(1) << (32 - Int(childLen))
        guard let low = TunIPv4Prefix(rawAddress: destination.rawAddress, length: childLen),
            let high = TunIPv4Prefix(rawAddress: destination.rawAddress | highBit, length: childLen)
        else { return nil }
        return [
            HelperTunIPv4Route(destination: low, gateway: gateway),
            HelperTunIPv4Route(destination: high, gateway: gateway),
        ]
    }
}

struct HelperTunIPv6InterfaceAddress: Hashable, Sendable {
    let local: HelperTunIPv6Value
    let prefixLength: UInt8
    let peer: HelperTunIPv6Value?

    init?(local: HelperTunIPv6Value, prefixLength: UInt8, peer: HelperTunIPv6Value? = nil) {
        guard (1...128).contains(prefixLength),
            local.isInterfaceUnicast,
            !local.isScoped || local.embeddedScope == 0
        else { return nil }
        if let peer {
            guard peer.isInterfaceUnicast,
                !peer.isScoped || peer.embeddedScope == 0,
                peer.isScoped == local.isScoped,
                peer != local
            else { return nil }
        }
        self.local = local
        self.prefixLength = prefixLength
        self.peer = peer
    }
}

struct HelperTunIPv6RouteKey: Hashable, Sendable {
    let network: HelperTunIPv6Value
    let prefixLength: UInt8

    fileprivate var splitTunnelParent: Self? {
        guard prefixLength > 0 else { return nil }
        return Self(network: network.masked(to: prefixLength - 1), prefixLength: prefixLength - 1)
    }

    func overlaps(_ other: HelperTunIPv6RouteKey) -> Bool {
        let common = min(prefixLength, other.prefixLength)
        if common == 0 { return true }
        return network.masked(to: common) == other.network.masked(to: common)
    }
}

struct HelperTunIPv6Route: Hashable, Sendable {
    let network: HelperTunIPv6Value
    let prefixLength: UInt8
    let nextHop: HelperTunIPv6Value
    let reject: Bool

    var destination: String { network.text }
    var key: HelperTunIPv6RouteKey { .init(network: network, prefixLength: prefixLength) }

    init?(
        destination: HelperTunIPv6Value,
        prefixLength: UInt8,
        gateway: HelperTunIPv6Value,
        reject: Bool = false
    ) {
        guard prefixLength <= 128,
            !destination.isMappedIPv4,
            !destination.isScoped || destination.embeddedScope == 0,
            destination.masked(to: prefixLength) == destination,
            gateway.isInterfaceUnicast,
            !gateway.isScoped || gateway.embeddedScope == 0,
            prefixLength != 128 || gateway != destination
        else { return nil }
        self.network = destination
        self.prefixLength = prefixLength
        self.nextHop = gateway
        self.reject = reject
    }

    var flags: Int32 {
        RTF_UP | RTF_STATIC
            | (reject ? RTF_REJECT : 0)
            | (prefixLength == 128 ? RTF_HOST : 0)
            | (network.isScoped ? RTF_IFSCOPE : 0)
    }

    func splitSubroutes() -> [HelperTunIPv6Route]? {
        guard prefixLength < 128 else { return nil }
        let childLen = prefixLength + 1
        let bit = UInt128(1) << (128 - Int(childLen))
        let lowAddr = network
        let highAddr = HelperTunIPv6Value(network.value | bit)
        guard
            let low = HelperTunIPv6Route(
                destination: lowAddr, prefixLength: childLen, gateway: nextHop, reject: reject),
            let high = HelperTunIPv6Route(
                destination: highAddr, prefixLength: childLen, gateway: nextHop, reject: reject)
        else { return nil }
        return [low, high]
    }
}

enum HelperTunIPv6Change: Hashable, Sendable {
    case address(HelperTunIPv6InterfaceAddress)
    case route(HelperTunIPv6Route)
}

enum HelperTunNetworkChange: Hashable, Sendable {
    case address(HelperTunIPv4InterfaceAddress)
    case route(HelperTunIPv4Route)
    case ipv6(HelperTunIPv6Change)
}

struct HelperTunNetworkProfile: Sendable {
    let addresses: [HelperTunNetworkChange]
    let routes: [HelperTunNetworkChange]

    init(plan: HelperTunNetworkPlan) throws {
        if let device = plan.device, HelperTunInterfaceIdentity.controlUnit(for: device) == nil {
            throw tunNetworkFault(.invalidInput, "TUN device must be a canonical Darwin utun name")
        }
        let count = plan.addresses.count + plan.routes.count
        guard !plan.addresses.isEmpty, count <= HelperTunNetworkPlan.maximumOperations,
            plan.mtu >= (plan.requiresIPv6 ? 1280 : 576)
        else {
            throw tunNetworkFault(.invalidInput, "Invalid TUN MTU or operation count")
        }

        var locals4 = Set<UInt32>()
        var locals6 = Set<TunIPv6Address>()
        let addresses = try plan.addresses.map { operand -> HelperTunNetworkChange in
            switch operand {
            case .ipv4(let local, let peer, let length):
                guard TunIPv4.isUnicast(local), TunIPv4.isUnicast(peer), (1...32).contains(length),
                    locals4.insert(local).inserted
                else {
                    throw tunNetworkFault(.invalidInput, "Invalid or duplicate IPv4 TUN interface address")
                }
                return .address(.init(local: local, peer: peer, netmask: TunIPv4.netmask(length)))
            case .ipv6(let local, let peer, let length):
                guard
                    let address = HelperTunIPv6InterfaceAddress(
                        local: local, prefixLength: length, peer: peer),
                    locals6.insert(address.local).inserted
                else {
                    throw tunNetworkFault(.invalidInput, "Invalid or duplicate IPv6 TUN interface address")
                }
                return .ipv6(.address(address))
            }
        }
        var destinations4 = Set<TunIPv4Prefix>()
        var destinations6 = Set<TunIPv6Prefix>()
        let routes = try plan.routes.map { operand -> HelperTunNetworkChange in
            switch operand {
            case .ipv4(let prefix, let gateway):
                guard prefix.length <= 32,
                    prefix.rawAddress & prefix.netmask == prefix.rawAddress,
                    locals4.contains(gateway),
                    destinations4.insert(prefix).inserted
                else { throw tunNetworkFault(.invalidInput, "Invalid, unbound or duplicate IPv4 TUN route") }
                return .route(.init(destination: prefix, gateway: gateway))
            case .ipv6(let prefix, let gateway):
                guard
                    let route = HelperTunIPv6Route(
                        destination: prefix.rawAddress, prefixLength: prefix.length, gateway: gateway),
                    locals6.contains(route.nextHop),
                    destinations6.insert(prefix).inserted
                else { throw tunNetworkFault(.invalidInput, "Invalid, unbound or duplicate IPv6 TUN route") }
                return .ipv6(.route(route))
            case .ipv6Reject(let prefix, let gateway):
                guard
                    let route = HelperTunIPv6Route(
                        destination: prefix.rawAddress, prefixLength: prefix.length, gateway: gateway,
                        reject: true),
                    locals6.contains(route.nextHop),
                    destinations6.insert(prefix).inserted
                else { throw tunNetworkFault(.invalidInput, "Invalid, unbound or duplicate IPv6 TUN route") }
                return .ipv6(.route(route))
            }
        }
        self.addresses = addresses
        self.routes = routes
    }
}

enum HelperTunNetworkObservation: Equatable, Sendable {
    case absent, matches, compatibleDirectRoute, changed
}

protocol HelperTunNetworkApplying: Sendable {
    func setMTU(_ mtu: UInt16, on interface: HelperTunInterfaceIdentity) throws
    func observe(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws
        -> HelperTunNetworkObservation
    func addBatch(
        _ changes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity,
        owned: inout [HelperTunNetworkChange]) throws
    func reconcileRoutes(
        _ routes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity,
        owned: inout [HelperTunNetworkChange]) throws
    func removeBatchIfUnchanged(
        _ changes: inout [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity) throws
}

/// Consolidated Darwin IPv4 + IPv6 TUN route & address manager (`[5.3]`, `[6.2]`) with `AF_LINK` direct routes (`[1.6]`),
/// overlapping foreign tunnel VPN conflict detection (`[2.4]`), and automatic broad prefix splitting.
struct DarwinHelperTunNetworkApplying: HelperTunNetworkApplying {
    private static let tunnelInterfacePrefixes = ["utun", "tun", "tap", "ppp", "ipsec", "gif", "stf"]

    private let calls: any HelperTunNetworkSystemCalls

    init(calls: any HelperTunNetworkSystemCalls = DarwinHelperTunNetworkSystemCalls()) {
        self.calls = calls
    }

    static func isTunnelBSDName(_ name: String?) -> Bool {
        guard let lowered = name?.lowercased(), !lowered.isEmpty else { return false }
        return tunnelInterfacePrefixes.contains { lowered.hasPrefix($0) }
    }

    static func ipv4Overlaps(_ lhs: TunIPv4Prefix, _ rhs: TunIPv4Prefix) -> Bool {
        let common = min(lhs.length, rhs.length)
        if common == 0 { return true }
        let mask = UInt32.max << (32 - Int(common))
        return (lhs.rawAddress & mask) == (rhs.rawAddress & mask)
    }

    func setMTU(_ mtu: UInt16, on interface: HelperTunInterfaceIdentity) throws {
        try validate(interface)
        guard mtu >= 576 else { throw tunNetworkFault(.invalidInput, "IPv4 TUN MTU is too small") }
        try requireCurrent(interface)
        try calls.setMTU(Int32(mtu), on: interface.name)
    }

    func observe(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws
        -> HelperTunNetworkObservation
    {
        try observe(
            change,
            on: interface,
            ipv4Addrs: nil,
            ipv4RouteIndex: nil,
            ipv6RouteIndex: nil,
            interfaceVerified: false)
    }

    private func observe(
        _ change: HelperTunNetworkChange,
        on interface: HelperTunInterfaceIdentity,
        ipv4Addrs: [HelperTunIPv4InterfaceAddress]?,
        ipv4RouteIndex: [TunIPv4Prefix: [HelperTunRouteEntry]]?,
        ipv6RouteIndex: [HelperTunIPv6RouteKey: [HelperTunIPv6RouteEntry]]?,
        interfaceVerified: Bool
    ) throws -> HelperTunNetworkObservation {
        try validate(interface)
        try validate(change)
        switch change {
        case .address(let expected):
            if !interfaceVerified {
                guard let current = try calls.interface(named: interface.name) else { return .absent }
                guard current == interface else { return .changed }
            }
            let allAddrs = try ipv4Addrs ?? calls.addresses(on: interface.name)
            let entries = allAddrs.filter { $0.local == expected.local }
            guard !entries.isEmpty else { return .absent }
            return entries == [expected] ? .matches : .changed

        case .route(let expected):
            let entries: [HelperTunRouteEntry] =
                if let ipv4RouteIndex {
                    ipv4RouteIndex[expected.destination] ?? []
                } else {
                    try calls.routes(matching: expected.destination)
                }
            guard let entry = entries.first else { return .absent }
            let requiredFlags = expected.flags & ~RTF_STATIC
            let forbiddenFlags =
                RTF_GATEWAY | RTF_REJECT | RTF_BLACKHOLE | RTF_DYNAMIC | RTF_MODIFIED
                | (expected.destination.length < 32 ? RTF_HOST : 0)
            guard entries.count == 1,
                entry.interfaceIndex == UInt16(interface.index),
                entry.gateway == nil || entry.gateway == expected.gateway,
                (entry.flags & requiredFlags) == requiredFlags,
                (entry.flags & forbiddenFlags) == 0
            else { return .changed }
            if !interfaceVerified {
                guard try calls.interface(named: interface.name) == interface else { return .changed }
            }
            return entry.flags & RTF_STATIC != 0 ? .matches : .compatibleDirectRoute

        case .ipv6(.address(let address)):
            if !interfaceVerified {
                guard let current = try calls.interface(named: interface.name) else { return .absent }
                guard current == interface else { return .changed }
            }
            let entries = try calls.ipv6Addresses(matching: address.local, on: interface)
            guard let entry = entries.first else { return .absent }
            guard entries.count == 1, entry.prefixLength == address.prefixLength, entry.peer == address.peer
            else { return .changed }
            return .matches

        case .ipv6(.route(let route)):
            let entries: [HelperTunIPv6RouteEntry]
            if let ipv6RouteIndex {
                entries =
                    (ipv6RouteIndex[route.key] ?? []).filter {
                        !route.network.isScoped || $0.scope == interface.index
                    }
            } else {
                let snapshot = try calls.dumpIPv6RouteTable()
                entries = try HelperTunRouteMessages.ipv6Entries(
                    in: snapshot[...], matching: route, interfaceIndex: UInt16(interface.index))
            }
            guard let entry = entries.first else { return .absent }
            let requiredFlags = route.reject ? route.flags : route.flags & ~RTF_STATIC
            let forbiddenFlags =
                RTF_GATEWAY | RTF_BLACKHOLE | RTF_DYNAMIC | RTF_MODIFIED | (route.reject ? 0 : RTF_REJECT)
                | (route.network.isScoped ? 0 : RTF_IFSCOPE) | (route.prefixLength < 128 ? RTF_HOST : 0)
            guard entries.count == 1,
                entry.interfaceIndex == UInt16(interface.index),
                entry.gateway == nil || entry.gateway == route.nextHop,
                (entry.flags & requiredFlags) == requiredFlags,
                (entry.flags & forbiddenFlags) == 0
            else { return .changed }
            if !interfaceVerified && ipv6RouteIndex == nil {
                guard try calls.interface(named: interface.name) == interface else { return .changed }
            }
            return entry.flags & RTF_STATIC != 0 ? .matches : .compatibleDirectRoute
        }
    }

    private static func targetRouteSets(in changes: [HelperTunNetworkChange]) -> (
        v4: Set<TunIPv4Prefix>, v6: Set<HelperTunIPv6RouteKey>
    ) {
        var v4 = Set<TunIPv4Prefix>()
        var v6 = Set<HelperTunIPv6RouteKey>()
        func insertV4Descendants(_ r: HelperTunIPv4Route) {
            v4.insert(r.destination)
            if r.destination.length <= 3, let children = r.splitSubroutes() {
                for child in children { insertV4Descendants(child) }
            }
        }
        func insertV6Descendants(_ r: HelperTunIPv6Route) {
            v6.insert(r.key)
            if r.prefixLength <= 3, let children = r.splitSubroutes() {
                for child in children { insertV6Descendants(child) }
            }
        }
        for change in changes {
            switch change {
            case .route(let r):
                insertV4Descendants(r)
            case .ipv6(.route(let r)):
                insertV6Descendants(r)
            case .address, .ipv6(.address):
                break
            }
        }
        return (v4, v6)
    }

    private struct ForeignTunnelRoutes {
        let ipv4: [TunIPv4Prefix: String]
        let ipv6: [HelperTunIPv6RouteKey: String]
        let broadIPv4: [TunIPv4Prefix: String]
        let broadIPv6: [HelperTunIPv6RouteKey: String]

        init(
            ipv4: [TunIPv4Prefix: [HelperTunRouteEntry]]?,
            ipv6: [HelperTunIPv6RouteKey: [HelperTunIPv6RouteEntry]]?,
            ownIndex: UInt16, calls: any HelperTunNetworkSystemCalls
        ) {
            var names: [UInt16: String] = [:]
            func foreignNames<Key, Entry>(_ table: [Key: [Entry]]?, index: KeyPath<Entry, UInt16>) -> [Key:
                String]
            {
                table?.compactMapValues { entries in
                    for entry in entries {
                        let id = entry[keyPath: index]
                        guard id != ownIndex else { continue }
                        let name = names[id] ?? calls.interfaceName(forIndex: id) ?? ""
                        names[id] = name
                        if DarwinHelperTunNetworkApplying.isTunnelBSDName(name) { return name }
                    }
                    return nil
                } ?? [:]
            }
            self.ipv4 = foreignNames(ipv4, index: \.interfaceIndex)
            self.ipv6 = foreignNames(ipv6, index: \.interfaceIndex)
            broadIPv4 = self.ipv4.filter { $0.key.length <= 4 }
            broadIPv6 = self.ipv6.filter { $0.key.prefixLength <= 4 }
        }

        func coveringRoute(_ change: HelperTunNetworkChange) -> (name: String, narrow: Bool)? {
            func covering<Key>(
                _ target: Key, in foreign: [Key: String], parent: (Key) -> Key?, isNarrow: (Key) -> Bool
            ) -> (String, Bool)? {
                guard !foreign.isEmpty else { return nil }
                var prefix: Key? = target
                while let key = prefix {
                    if let name = foreign[key] { return (name, isNarrow(key)) }
                    prefix = parent(key)
                }
                return nil
            }
            switch change {
            case .route(let route):
                return covering(route.destination, in: ipv4, parent: \.splitTunnelParent) { $0.length >= 8 }
            case .ipv6(.route(let route)):
                return covering(route.key, in: ipv6, parent: \.splitTunnelParent) { $0.prefixLength >= 16 }
            default: return nil
            }
        }

        func shouldYield(_ change: HelperTunNetworkChange) throws -> Bool {
            let broad: String? =
                switch change {
                case .route(let route):
                    broadIPv4.first {
                        DarwinHelperTunNetworkApplying.ipv4Overlaps($0.key, route.destination)
                    }?.value
                case .ipv6(.route(let route)):
                    broadIPv6.first { $0.key.overlaps(route.key) }?.value
                default: nil
                }
            let covering = coveringRoute(change)
            if let name = broad ?? covering.flatMap({ $0.narrow ? nil : $0.name }) {
                throw tunNetworkFault(
                    .resourceOccupied, "A requested TUN route overlaps another tunnel (\(name))")
            }
            return covering != nil
        }
    }

    /// When a physical interface (`en0`) holds a broad default/global prefix (`<= /3`), split recursively
    /// into more-specific sub-routes instead of silently dropping global tunnel capture (`[2.4]`).
    private static func splitBroadPhysicalConflict(_ change: HelperTunNetworkChange)
        -> [HelperTunNetworkChange]?
    {
        switch change {
        case .route(let r) where r.destination.length <= 3:
            return r.splitSubroutes()?.map(HelperTunNetworkChange.route)
        case .ipv6(.route(let r)) where r.prefixLength <= 3:
            return r.splitSubroutes()?.map { .ipv6(.route($0)) }
        default:
            return nil
        }
    }

    private func classifyRouteRecursive(
        _ change: HelperTunNetworkChange,
        on interface: HelperTunInterfaceIdentity,
        utunIndex: UInt16,
        preV4Index: [TunIPv4Prefix: [HelperTunRouteEntry]]?,
        preV6Index: [HelperTunIPv6RouteKey: [HelperTunIPv6RouteEntry]]?,
        foreignRoutes: ForeignTunnelRoutes,
        allowExistingMatch: Bool,
        surviving: inout [HelperTunNetworkChange],
        toAdd: inout [HelperTunNetworkChange]
    ) throws {
        if try foreignRoutes.shouldYield(change) { return }

        let obs = try observe(
            change,
            on: interface,
            ipv4Addrs: nil,
            ipv4RouteIndex: preV4Index,
            ipv6RouteIndex: preV6Index,
            interfaceVerified: true)
        switch obs {
        case .compatibleDirectRoute:
            // A directly connected subnet or point-to-point peer can already be routed by the kernel.
            return
        case .matches:
            if allowExistingMatch {
                surviving.append(change)
            } else {
                let isV6 = if case .ipv6 = change { true } else { false }
                throw tunNetworkFault(
                    .resourceOccupied,
                    isV6
                        ? "The requested IPv6 TUN entry is already present"
                        : "The requested TUN network entry is already present")
            }
        case .absent:
            toAdd.append(change)
        case .changed:
            let onTunnel: Bool
            switch change {
            case .route(let r):
                onTunnel = preV4Index?[r.destination]?.contains { $0.interfaceIndex == utunIndex } == true
            case .ipv6(.route(let r)):
                onTunnel = preV6Index?[r.key]?.contains { $0.interfaceIndex == utunIndex } == true
            default:
                return
            }
            if onTunnel {
                throw tunNetworkFault(
                    .resourceOccupied, "An incompatible route already exists on \(interface.name)")
            }
            if let subroutes = Self.splitBroadPhysicalConflict(change) {
                for sub in subroutes {
                    try classifyRouteRecursive(
                        sub,
                        on: interface,
                        utunIndex: utunIndex,
                        preV4Index: preV4Index,
                        preV6Index: preV6Index,
                        foreignRoutes: foreignRoutes,
                        allowExistingMatch: allowExistingMatch,
                        surviving: &surviving,
                        toAdd: &toAdd)
                }
            }
        }
    }

    func addBatch(
        _ changes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity,
        owned: inout [HelperTunNetworkChange]
    ) throws {
        guard !changes.isEmpty else { return }
        try validate(interface)
        for change in changes { try validate(change) }
        try requireCurrent(interface)

        let hasV4Addr = changes.contains { if case .address = $0 { true } else { false } }
        let (targetV4, targetV6) = Self.targetRouteSets(in: changes)
        let hasV4Route = !targetV4.isEmpty
        let hasV6Route = !targetV6.isEmpty
        let utunIndex = UInt16(interface.index)

        let preV4Addrs = hasV4Addr ? try calls.addresses(on: interface.name) : nil
        let preV4Index =
            hasV4Route
            ? try HelperTunRouteMessages.index(
                in: calls.dumpRouteTable()[...],
                onlyPrefixes: targetV4,
                includeConflictingRoutes: true)
            : nil
        let preV6Index =
            hasV6Route
            ? try HelperTunRouteMessages.ipv6Index(
                in: calls.dumpIPv6RouteTable()[...],
                interfaceIndex: utunIndex,
                onlyKeys: targetV6,
                includeConflictingRoutes: true)
            : nil

        let foreignRoutes = ForeignTunnelRoutes(
            ipv4: preV4Index, ipv6: preV6Index, ownIndex: utunIndex, calls: calls)
        var surviving: [HelperTunNetworkChange] = []
        var actionableChanges: [HelperTunNetworkChange] = []
        actionableChanges.reserveCapacity(changes.count)

        for change in changes {
            switch change {
            case .address, .ipv6(.address):
                let obs = try observe(
                    change,
                    on: interface,
                    ipv4Addrs: preV4Addrs,
                    ipv4RouteIndex: nil,
                    ipv6RouteIndex: nil,
                    interfaceVerified: true)
                guard obs == .absent else {
                    let isV6 = if case .ipv6 = change { true } else { false }
                    throw tunNetworkFault(
                        .resourceOccupied,
                        isV6
                            ? "The requested IPv6 TUN entry is already present"
                            : "The requested TUN network entry is already present")
                }
                actionableChanges.append(change)
            case .route, .ipv6(.route):
                try classifyRouteRecursive(
                    change,
                    on: interface,
                    utunIndex: utunIndex,
                    preV4Index: preV4Index,
                    preV6Index: preV6Index,
                    foreignRoutes: foreignRoutes,
                    allowExistingMatch: false,
                    surviving: &surviving,
                    toAdd: &actionableChanges)
            }
        }
        try apply(actionableChanges, on: interface, owned: &owned)
    }

    private func apply(
        _ changes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity,
        owned: inout [HelperTunNetworkChange]
    ) throws {
        guard !changes.isEmpty else { return }
        var written: [HelperTunNetworkChange] = []
        defer { owned.append(contentsOf: written) }
        do {
            try calls.applyBatch(changes, on: interface, written: &written)
            try requireCurrent(interface)
        } catch let failure {
            do { try removeBatchIfUnchanged(&written, on: interface) } catch {
                throw tunNetworkFault(
                    .recoveryBlocked, "\(failure.localizedDescription)\n\(error.localizedDescription)")
            }
            throw failure
        }
    }

    func reconcileRoutes(
        _ routes: [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity,
        owned: inout [HelperTunNetworkChange]
    ) throws {
        guard !routes.isEmpty else {
            try removeBatchIfUnchanged(&owned, on: interface)
            return
        }
        try validate(interface)
        for change in routes { try validate(change) }
        try requireCurrent(interface)

        let (targetV4, targetV6) = Self.targetRouteSets(in: routes + owned)
        let hasV4Route = !targetV4.isEmpty
        let hasV6Route = !targetV6.isEmpty
        let utunIndex = UInt16(interface.index)

        let preV4Index =
            hasV4Route
            ? try HelperTunRouteMessages.index(
                in: calls.dumpRouteTable()[...],
                onlyPrefixes: targetV4,
                includeConflictingRoutes: true)
            : nil
        let preV6Index =
            hasV6Route
            ? try HelperTunRouteMessages.ipv6Index(
                in: calls.dumpIPv6RouteTable()[...],
                interfaceIndex: utunIndex,
                onlyKeys: targetV6,
                includeConflictingRoutes: true)
            : nil

        // Relinquish entries that disappeared or changed before applying the new batch.
        // Even a later failure cannot give this session ownership of their replacements.
        owned = try owned.filter {
            try observe(
                $0, on: interface, ipv4Addrs: nil, ipv4RouteIndex: preV4Index,
                ipv6RouteIndex: preV6Index, interfaceVerified: true) == .matches
        }
        let foreignRoutes = ForeignTunnelRoutes(
            ipv4: preV4Index, ipv6: preV6Index, ownIndex: utunIndex, calls: calls)
        var surviving: [HelperTunNetworkChange] = []
        var missingToAdd: [HelperTunNetworkChange] = []

        func removeOwned(_ entries: [HelperTunNetworkChange]) throws {
            guard !entries.isEmpty else { return }
            let retiring = Set(entries)
            var pending = entries
            owned.removeAll { retiring.contains($0) }
            defer { owned.append(contentsOf: pending) }
            try removeBatchIfUnchanged(&pending, on: interface)
        }
        // A foreign VPN may have started since activation. Yield our more specific routes
        // even if a broad conflict will reject the requested plan below.
        try removeOwned(owned.filter { foreignRoutes.coveringRoute($0) != nil })
        for change in routes {
            try classifyRouteRecursive(
                change,
                on: interface,
                utunIndex: utunIndex,
                preV4Index: preV4Index,
                preV6Index: preV6Index,
                foreignRoutes: foreignRoutes,
                allowExistingMatch: true,
                surviving: &surviving,
                toAdd: &missingToAdd)
        }

        let matching = Set(surviving)
        let obsolete = owned.filter { !matching.contains($0) }
        try apply(missingToAdd, on: interface, owned: &owned)
        try removeOwned(obsolete)
    }

    func removeBatchIfUnchanged(
        _ changes: inout [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity
    ) throws {
        guard !changes.isEmpty else { return }
        try validate(interface)
        guard try calls.interface(named: interface.name) == interface else {
            changes.removeAll()
            return
        }
        let (v4, v6) = Self.targetRouteSets(in: changes)
        let v4Index =
            v4.isEmpty
            ? nil
            : try HelperTunRouteMessages.index(
                in: calls.dumpRouteTable()[...], onlyPrefixes: v4)
        let v6Index =
            v6.isEmpty
            ? nil
            : try HelperTunRouteMessages.ipv6Index(
                in: calls.dumpIPv6RouteTable()[...], interfaceIndex: UInt16(interface.index), onlyKeys: v6)
        let addresses =
            changes.contains { if case .address = $0 { true } else { false } }
            ? try calls.addresses(on: interface.name) : nil
        do {
            var relinquished = Set<HelperTunNetworkChange>()
            defer { changes.removeAll { relinquished.contains($0) } }
            for change in changes {
                let observation = try observe(
                    change, on: interface, ipv4Addrs: addresses,
                    ipv4RouteIndex: v4Index, ipv6RouteIndex: v6Index, interfaceVerified: true)
                if observation != .matches { relinquished.insert(change) }
            }
        }
        if !changes.isEmpty { try calls.rollbackBatch(&changes, on: interface) }
    }

    private func validate(_ interface: HelperTunInterfaceIdentity) throws {
        guard interface.name.hasPrefix("utun"), let unit = UInt32(interface.name.dropFirst(4)),
            interface.name == "utun\(unit)", interface.index > 0, interface.index <= UInt16.max
        else { throw tunNetworkFault(.invalidInput, "Invalid TUN interface identity") }
    }

    private func requireCurrent(_ interface: HelperTunInterfaceIdentity) throws {
        guard try calls.interface(named: interface.name) == interface else {
            throw tunNetworkFault(
                .recoveryBlocked, "The TUN interface identity changed before a network write")
        }
    }

    private func validate(_ change: HelperTunNetworkChange) throws {
        switch change {
        case .address(let address):
            let inverseMask = ~address.netmask
            guard TunIPv4.isUnicast(address.local), TunIPv4.isUnicast(address.peer), address.netmask != 0,
                inverseMask & (inverseMask &+ 1) == 0
            else { throw tunNetworkFault(.invalidInput, "Invalid IPv4 point-to-point TUN address") }
        case .route(let route):
            guard TunIPv4.isUnicast(route.gateway) else {
                throw tunNetworkFault(.invalidInput, "Invalid IPv4 TUN gateway")
            }
        case .ipv6:
            break
        }
    }
}

struct HelperTunRouteEntry: Equatable, Sendable {
    let interfaceIndex: UInt16
    let gateway: UInt32?
    let flags: Int32
}

struct HelperTunIPv6AddressEntry: Equatable, Sendable {
    let prefixLength: UInt8
    let peer: HelperTunIPv6Value?
}

struct HelperTunIPv6RouteEntry: Equatable, Sendable {
    let interfaceIndex: UInt16
    let gateway: HelperTunIPv6Value?
    let flags: Int32
    let scope: UInt32?
}

protocol HelperTunNetworkSystemCalls: Sendable {
    func interface(named name: String) throws -> HelperTunInterfaceIdentity?
    func interfaceName(forIndex index: UInt16) -> String?
    func mtu(on name: String) throws -> Int32
    func setMTU(_ mtu: Int32, on name: String) throws
    func addresses(on name: String) throws -> [HelperTunIPv4InterfaceAddress]
    func ipv6Addresses(matching local: HelperTunIPv6Value, on interface: HelperTunInterfaceIdentity) throws
        -> [HelperTunIPv6AddressEntry]
    func dumpRouteTable() throws -> [UInt8]
    func dumpIPv6RouteTable() throws -> [UInt8]
    func routes(matching prefix: TunIPv4Prefix) throws -> [HelperTunRouteEntry]
    func add(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws
    func delete(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws
    func applyBatch(
        _ changes: [HelperTunNetworkChange],
        on interface: HelperTunInterfaceIdentity,
        written: inout [HelperTunNetworkChange]
    ) throws
    func rollbackBatch(
        _ changes: inout [HelperTunNetworkChange],
        on interface: HelperTunInterfaceIdentity
    ) throws
}

extension HelperTunNetworkSystemCalls {
    func interfaceName(forIndex index: UInt16) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(IFNAMSIZ)) { buf in
            buf.initialize(repeating: 0)
            guard let base = buf.baseAddress, Darwin.if_indextoname(UInt32(index), base) != nil else {
                return nil
            }
            return String(cString: base)
        }
    }

    func routes(matching prefix: TunIPv4Prefix) throws -> [HelperTunRouteEntry] {
        let snapshot = try dumpRouteTable()
        return try HelperTunRouteMessages.entries(in: snapshot[...], matching: prefix)
    }

    func recordAdd(
        _ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity,
        written: inout [HelperTunNetworkChange], add: () throws -> Void
    ) throws {
        do {
            try add()
            written.append(change)
        } catch let fault as HelperFault where fault.code == .resourceOccupied {
            switch change {
            case .route, .ipv6(.route):
                // A concurrent matching route satisfies the plan, but belongs outside this batch's rollback.
                let observation = try DarwinHelperTunNetworkApplying(calls: self).observe(
                    change, on: interface)
                guard observation == .matches || observation == .compatibleDirectRoute else { throw fault }
            default: throw fault
            }
        }
    }

    func applyBatch(
        _ changes: [HelperTunNetworkChange],
        on interface: HelperTunInterfaceIdentity,
        written: inout [HelperTunNetworkChange]
    ) throws {
        for change in changes {
            try recordAdd(change, on: interface, written: &written) { try add(change, on: interface) }
        }
    }

    func rollbackBatch(
        _ changes: inout [HelperTunNetworkChange], on interface: HelperTunInterfaceIdentity
    ) throws {
        while let change = changes.last {
            try delete(change, on: interface)
            changes.removeLast()
        }
    }
}

func tunNetworkFault(_ code: HelperFaultCode, _ message: String) -> HelperFault {
    HelperFault(code: code, stage: "tun.network", message: message)
}
