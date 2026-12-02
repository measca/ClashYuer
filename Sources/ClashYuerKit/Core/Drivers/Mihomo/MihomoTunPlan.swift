import ClashYuerHelperProtocol
import Darwin
import Foundation

/// Resolves the Darwin utun interface addresses, routes, and DNS plan needed when
/// launching Mihomo with an inherited utun file descriptor from ClashYuerHelper.
enum MihomoTunPlanBuilder {
    private typealias IPv4Prefix = MihomoTunPrefix<UInt32>
    private typealias IPv6Prefix = MihomoTunIPv6.Prefix

    private static let defaultIPv4SystemExcludes: [IPv4Prefix] = [
        .init(address: 0x0000_0000, length: 8),  // 0.0.0.0/8 ("this" network)
        .init(address: 0x7f00_0000, length: 8),  // 127.0.0.0/8 (loopback)
        .init(address: 0xa9fe_0000, length: 16),  // 169.254.0.0/16 (link-local)
        .init(address: 0xe000_0000, length: 3),  // 224.0.0.0/3 (multicast 224/4 + reserved/broadcast 240/4)
    ]

    private static let defaultIPv6GlobalBase: [IPv6Prefix] = [
        .init(address: UInt128(0x2000) << 112, length: 3)
    ]

    private static let strictIPv6CaptureBase: [IPv6Prefix] = [
        .init(address: UInt128(0x2000) << 112, length: 3),
        .init(address: UInt128(0xfc00) << 112, length: 7),
    ]

    private static let strictIPv6GuardPrefix = IPv6Prefix(
        address: (UInt128(0xfdfe_dcba_9876_0000) << 64) | 1,
        length: 126)

    private static let defaultIPv6SystemExcludes: [IPv6Prefix] = [
        .init(address: 0, length: 128),  // ::/128 (unspecified)
        .init(address: 1, length: 128),  // ::1/128 (loopback)
        .init(address: UInt128(0xfe80) << 112, length: 10),  // fe80::/10 (link-local)
        .init(address: UInt128(0xff00) << 112, length: 8),  // ff00::/8 (multicast)
    ]

    struct ResolvedTunArtifacts {
        let plan: HelperTunNetworkPlan
        let inet4CIDR: String
        let inet6CIDRs: [String]
        let autoDNSServers: [String]
    }

    static func build(
        from config: YAMLMapping,
        ipv6Available: () -> Bool = MihomoTunIPv6.available
    ) -> HelperTunNetworkPlan? {
        buildArtifacts(from: config, ipv6Available: ipv6Available())?.plan
    }

    static func buildArtifacts(
        from config: YAMLMapping,
        ipv6Available: Bool
    ) -> ResolvedTunArtifacts? {
        guard case .mapping(let tun) = config["tun"],
            tun["enable"] == .scalar(.boolean(true))
        else { return nil }

        guard let device = parseDeviceName(tun["device"]) else { return nil }
        let autoRoute = bool(tun["auto-route"]) ?? true
        let strictRoute = bool(tun["strict-route"]) ?? true
        let stackName = (str(tun["stack"]) ?? "mixed").lowercased()
        let stack = TunStack(rawValue: stackName) ?? .mixed
        guard let mtu = parseMTU(tun["mtu"]) else { return nil }
        let ipv6Enabled = bool(config["ipv6"]) ?? false

        let dnsMap: YAMLMapping = if case .mapping(let m) = config["dns"] { m } else { [:] }
        guard let pair4 = resolveIPv4HostAndPeer(dnsMap["fake-ip-range"], tunInet4: tun["inet4-address"]),
            TunIPv4.isUnicast(pair4.local),
            let explicitFakeIP6 = parseFakeIP6Prefix(dnsMap["fake-ip-range6"]),
            let configuredV6 = parseIPv6Addresses(tun["inet6-address"]),
            let includes = parseRoutePrefixes(in: tun, suffix: "route-address"),
            let excludes = parseRoutePrefixes(in: tun, suffix: "route-exclude-address")
        else { return nil }

        let local = pair4.local
        let addresses6 = (ipv6Enabled && !configuredV6.isEmpty && ipv6Available) ? configuredV6 : []

        let connected = IPv4Prefix(address: local, length: pair4.connectedLength).network
        if stack == .system || stack == .mixed {
            guard pair4.dnsPeer.map(TunIPv4.isUnicast) == true else { return nil }
        }
        guard addresses6.isEmpty || mtu >= 1280 else { return nil }

        let ipv4Base: [IPv4Prefix] =
            includes.ipv4.isEmpty
            ? [IPv4Prefix(address: 0, length: 0)]
            : includes.ipv4
        // Always enforce system loopback/link-local/multicast exclusions even with custom `route-address`
        // so `route-address: ["0.0.0.0/0"]` never hijacks `127.0.0.0/8` or collides with `en0` `/0`.
        let ipv4Excludes: [IPv4Prefix] = defaultIPv4SystemExcludes + excludes.ipv4

        // Pin BOTH the point-to-point `/30` connected subnet AND the full FakeIP pool (explicit OR Mihomo's
        // default `198.18.0.1/16`) so `route-exclude-address` or custom `route-address` never blackholes `198.18.0.4+` (`[2.7]`).
        var pinnedV4: [IPv4Prefix] = [connected]
        let dnsEnabled = bool(dnsMap["enable"]) ?? true
        let enhancedMode = (str(dnsMap["enhanced-mode"]) ?? "fake-ip").lowercased()
        if dnsEnabled && enhancedMode == "fake-ip" {
            let fakeIPPool =
                pair4.explicitFakeIPPrefix
                ?? IPv4Prefix(address: 0xc612_0001, length: 16)  // 198.18.0.1/16
            pinnedV4.append(fakeIPPool.network)
        }

        let ipv6Base: [IPv6Prefix] =
            includes.ipv6.isEmpty
            ? (strictRoute ? strictIPv6CaptureBase : defaultIPv6GlobalBase)
            : includes.ipv6
        let ipv6Excludes: [IPv6Prefix] = defaultIPv6SystemExcludes + excludes.ipv6

        var pinnedV6: [IPv6Prefix] = []
        for prefix in addresses6 {
            if prefix.length < 128 {
                pinnedV6.append(prefix.network)
            } else if let peer6 = MihomoTunIPv6.pointToPointPeer(for: prefix) {
                pinnedV6.append(IPv6Prefix(address: peer6, length: 128))
            }
        }
        if dnsEnabled && enhancedMode == "fake-ip", !addresses6.isEmpty, let fakeIP6 = explicitFakeIP6 {
            pinnedV6.append(fakeIP6.network)
        }

        let strictRejectIPv6 =
            !ipv6Enabled && strictRoute && autoRoute && ipv6Available && mtu >= 1280
        let addressSlotCount = 1 + addresses6.count + (strictRejectIPv6 ? 1 : 0)
        let limit = HelperTunNetworkPlan.maximumOperations - addressSlotCount
        guard limit >= 0,
            let routes4 = IPv4Prefix.darwinRoutes(
                enabled: autoRoute,
                base: ipv4Base,
                excludes: ipv4Excludes,
                pinnedConnected: pinnedV4,
                systemProtectedExcludes: defaultIPv4SystemExcludes,
                limit: limit),
            let routes6 = IPv6Prefix.darwinRoutes(
                enabled: autoRoute && (!addresses6.isEmpty || strictRejectIPv6),
                base: ipv6Base,
                excludes: ipv6Excludes,
                pinnedConnected: pinnedV6,
                systemProtectedExcludes: defaultIPv6SystemExcludes,
                limit: limit - routes4.count)
        else { return nil }

        let peer4 = pair4.connectedLength == 32 ? (pair4.dnsPeer ?? local) : local
        var addresses: [HelperTunPlanAddress] = [
            .ipv4(local: local, peer: peer4, prefixLength: pair4.connectedLength)
        ]
        var inet6CIDRs: [String] = []
        for prefix in addresses6 {
            let local6 = TunIPv6Address(prefix.address)
            let peer6: TunIPv6Address?
            if prefix.length == 128 {
                guard let resolvedPeer = MihomoTunIPv6.pointToPointPeer(for: prefix) else { return nil }
                peer6 = TunIPv6Address(resolvedPeer)
            } else {
                peer6 = nil
            }
            addresses.append(.ipv6(local: local6, peer: peer6, prefixLength: prefix.length))
            inet6CIDRs.append("\(local6.text)/\(prefix.length)")
        }
        if strictRejectIPv6, !routes6.isEmpty {
            let guardLocal6 = TunIPv6Address(strictIPv6GuardPrefix.address)
            addresses.append(
                .ipv6(local: guardLocal6, peer: nil, prefixLength: strictIPv6GuardPrefix.length))
        }

        var routes: [HelperTunPlanRoute] = []
        routes.reserveCapacity(routes4.count + routes6.count)
        for r4 in routes4 {
            guard let dest = TunIPv4Prefix(rawAddress: r4.address, length: r4.length) else { return nil }
            routes.append(.ipv4(destination: dest, gateway: local))
        }
        if let first6 = addresses6.first {
            let gw6 = TunIPv6Address(first6.address)
            let localAddresses6 = Set(addresses6.map(\.address))
            for r6 in routes6 {
                // Skip self `/128` host routes matching any local IPv6 interface address (`[2.7]`).
                if r6.length == 128 && localAddresses6.contains(r6.address) {
                    continue
                }
                guard let dest = TunIPv6Prefix(rawAddress: TunIPv6Address(r6.address), length: r6.length)
                else { return nil }
                routes.append(.ipv6(destination: dest, gateway: gw6))
            }
        } else if strictRejectIPv6, !routes6.isEmpty {
            let guardGW6 = TunIPv6Address(strictIPv6GuardPrefix.address)
            for r6 in routes6 {
                if r6.length >= strictIPv6GuardPrefix.length
                    && strictIPv6GuardPrefix.network.contains(r6.address)
                {
                    continue
                }
                guard let dest = TunIPv6Prefix(rawAddress: TunIPv6Address(r6.address), length: r6.length)
                else { return nil }
                routes.append(.ipv6Reject(destination: dest, gateway: guardGW6))
            }
        }

        // Only advertise Auto-DNS peers permitted by Helper's private/FakeIP/ULA allowlist so a custom public
        // address in one family never causes `setDNS` to reject valid Auto-DNS in the other family (`[2.7]`).
        var autoDNSServers: [String] = []
        if let dns4 = pair4.dnsPeer, TunIPv4.isAllowedAutoDNS(dns4) {
            autoDNSServers.append(TunIPv4.format(dns4))
        }
        if let first6 = addresses6.first,
            let next6 = MihomoTunIPv6.pointToPointPeer(for: first6)
        {
            let addr6 = TunIPv6Address(next6)
            if addr6.isAllowedAutoDNS {
                autoDNSServers.append(addr6.text)
            }
        }

        let plan = HelperTunNetworkPlan(device: device, mtu: mtu, addresses: addresses, routes: routes)
        let inet4CIDR = "\(TunIPv4.format(local))/\(pair4.connectedLength)"
        return ResolvedTunArtifacts(
            plan: plan,
            inet4CIDR: inet4CIDR,
            inet6CIDRs: inet6CIDRs,
            autoDNSServers: autoDNSServers)
    }

    private static func parseDeviceName(_ value: YAMLValue?) -> String?? {
        guard let value, value != .scalar(.null) else { return .some(nil) }
        guard let raw = str(value) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .some(nil) }
        guard trimmed.hasPrefix("utun"),
            let index = Int16(trimmed.dropFirst(4)),
            index >= 0,
            trimmed == "utun\(index)"
        else {
            return nil
        }
        return .some(trimmed)
    }

    private static func parseMTU(_ value: YAMLValue?) -> UInt16? {
        guard let value else { return 9000 }
        if case .scalar(.null) = value { return 9000 }
        guard case .scalar(.integer(let n)) = value else { return nil }
        return n == 0 ? 9000 : UInt16(exactly: n).flatMap { $0 >= 576 ? $0 : nil }
    }

    /// Returns the DNS server address(es) corresponding to the active TUN fake-ip range for macOS Auto-DNS.
    static func resolvedAutoDNSServers(
        from config: YAMLMapping, ipv6Available: () -> Bool = MihomoTunIPv6.available
    ) -> [String] {
        resolvedAutoDNSServers(from: config, ipv6Available: ipv6Available())
    }

    static func resolvedAutoDNSServers(
        from config: YAMLMapping, ipv6Available: Bool
    ) -> [String] {
        if let artifacts = buildArtifacts(from: config, ipv6Available: ipv6Available) {
            return artifacts.autoDNSServers
        }
        let dnsMap: YAMLMapping = if case .mapping(let m) = config["dns"] { m } else { [:] }
        let tunMap: YAMLMapping = if case .mapping(let m) = config["tun"] { m } else { [:] }
        let mtu = parseMTU(tunMap["mtu"]) ?? 0
        var servers: [String] = []
        if let pair4 = resolveIPv4HostAndPeer(dnsMap["fake-ip-range"], tunInet4: tunMap["inet4-address"]),
            let dns4 = pair4.dnsPeer,
            TunIPv4.isAllowedAutoDNS(dns4)
        {
            servers.append(TunIPv4.format(dns4))
        }
        let ipv6Enabled = bool(config["ipv6"]) ?? false
        if ipv6Enabled, ipv6Available, mtu >= 1280,
            let v6 = parseIPv6Addresses(tunMap["inet6-address"])?.first,
            let next6 = MihomoTunIPv6.pointToPointPeer(for: v6)
        {
            let addr6 = TunIPv6Address(next6)
            if addr6.isAllowedAutoDNS {
                servers.append(addr6.text)
            }
        }
        return servers
    }

    private static func resolveIPv4HostAndPeer(
        _ fakeIPRange: YAMLValue?, tunInet4: YAMLValue? = nil
    ) -> (local: UInt32, dnsPeer: UInt32?, connectedLength: UInt8, explicitFakeIPPrefix: IPv4Prefix?)? {
        var explicitFakeIP: IPv4Prefix?
        if let range = str(fakeIPRange), !range.isEmpty {
            guard let parsed = IPv4Prefix(range, address: TunIPv4.parse),
                parsed.length >= 8,
                TunIPv4.isUnicast(parsed.address),
                !defaultIPv4SystemExcludes.contains(where: { $0.overlaps(parsed.network) })
            else { return nil }
            explicitFakeIP = parsed
        }

        var parsedTunInet4: IPv4Prefix?
        if let tunInet4, tunInet4 != .scalar(.null) {
            if case .sequence(let items) = tunInet4 {
                if !items.isEmpty {
                    guard let first = items.first, let raw = str(first),
                        let p = IPv4Prefix(raw, address: TunIPv4.parse),
                        TunIPv4.isUnicast(p.address)
                    else { return nil }
                    for extra in items.dropFirst() {
                        guard let rawExtra = str(extra),
                            let ep = IPv4Prefix(rawExtra, address: TunIPv4.parse),
                            TunIPv4.isUnicast(ep.address)
                        else { return nil }
                    }
                    parsedTunInet4 = p
                }
            } else if let raw = str(tunInet4) {
                if !raw.isEmpty {
                    guard let p = IPv4Prefix(raw, address: TunIPv4.parse),
                        TunIPv4.isUnicast(p.address)
                    else { return nil }
                    parsedTunInet4 = p
                }
            } else {
                return nil
            }
        }

        // Upstream Mihomo derives its TUN IPv4 stack address exclusively from `dns.fake-ip-range`
        // (`netip.PrefixFrom(dns.FakeIPRange.Addr(), 30)`), so an explicit `fake-ip-range` must take priority
        // when both are present, while standalone `tun.inet4-address` is back-filled into `dns.fake-ip-range`
        // by `MihomoDriver` so `utun` and Mihomo always bind the exact same subnet.
        let resolvedPrefix: IPv4Prefix
        if let explicitFakeIP {
            if let parsedTunInet4, explicitFakeIP.contains(parsedTunInet4.address) {
                resolvedPrefix = parsedTunInet4
            } else {
                resolvedPrefix = explicitFakeIP
            }
        } else if let parsedTunInet4 {
            resolvedPrefix = parsedTunInet4
        } else {
            guard let def = TunIPv4.parse("198.18.0.1") else { return nil }
            resolvedPrefix = IPv4Prefix(address: def, length: 16)
        }

        let net = resolvedPrefix.network.address
        var local = resolvedPrefix.address
        if resolvedPrefix.length <= 30 {
            let slot = local & 3
            if slot == 0 {
                local = (local & ~UInt32(3)) | 1
            } else if slot == 3 {
                if resolvedPrefix.length < 30 {
                    local = net | 1
                } else {
                    local = (local & ~UInt32(3)) | 2
                }
            }
            let base30 = local & ~UInt32(3)
            let dnsPeer = (local & 3) == 1 ? (base30 | 2) : (base30 | 1)
            return (local, dnsPeer, 30, explicitFakeIP)
        } else if resolvedPrefix.length == 31 {
            let peer = local ^ 1
            return (local, peer, 31, explicitFakeIP)
        } else {
            let candidate = (local & 1) == 1 ? (local &+ 1) : (local ^ 1)
            let peer = TunIPv4.isUnicast(candidate) ? candidate : (local ^ 1)
            return (local, TunIPv4.isUnicast(peer) ? peer : nil, 32, explicitFakeIP)
        }
    }

    /// Strictly validates route CIDRs and address-family matching so typos never silently degrade to `0.0.0.0/0` (`[2.7]`).
    private static func parseRoutePrefixes(in tun: YAMLMapping, suffix: String) -> (
        ipv4: [IPv4Prefix], ipv6: [IPv6Prefix]
    )? {
        var v4: [IPv4Prefix] = []
        var v6: [IPv6Prefix] = []
        for (key, allowV4, allowV6) in [
            (suffix, true, true),
            ("inet4-" + suffix, true, false),
            ("inet6-" + suffix, false, true),
        ] {
            guard let rawVal = tun[key], rawVal != .scalar(.null) else { continue }
            guard case .sequence(let items) = rawVal else { return nil }
            for item in items {
                guard let text = str(item)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
                else {
                    return nil
                }
                if let p = IPv4Prefix(text, address: TunIPv4.parse) {
                    guard allowV4 else { return nil }
                    v4.append(p.network)
                } else if let p = IPv6Prefix(text, address: MihomoTunIPv6.address) {
                    guard allowV6 else { return nil }
                    v6.append(p.network)
                } else {
                    return nil
                }
            }
        }
        return (v4, v6)
    }

    private static func parseFakeIP6Prefix(_ value: YAMLValue?) -> IPv6Prefix?? {
        guard let value, value != .scalar(.null) else { return .some(nil) }
        guard let raw = str(value)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if raw.isEmpty { return .some(nil) }
        guard let parsed = IPv6Prefix(raw, address: MihomoTunIPv6.address),
            parsed.length >= 16,
            TunIPv6Address(parsed.address).isInterfaceUnicast,
            !defaultIPv6SystemExcludes.contains(where: { $0.overlaps(parsed.network) })
        else { return nil }
        return .some(parsed)
    }

    private static func parseIPv6Addresses(_ value: YAMLValue?) -> [IPv6Prefix]? {
        guard let value else {
            return [.init(address: 0xfdfe_dcba_9876_0000_0000_0000_0000_0001, length: 126)]
        }
        if case .scalar(.null) = value {
            return []
        }
        if let single = str(value) {
            if single.isEmpty { return [] }
            guard let p = IPv6Prefix(single, address: MihomoTunIPv6.address),
                p.length > 0, TunIPv6Address(p.address).isInterfaceUnicast
            else { return nil }
            return [p]
        }
        guard case .sequence(let items) = value else { return nil }
        var parsed: [IPv6Prefix] = []
        var seenAddresses = Set<UInt128>()
        parsed.reserveCapacity(items.count)
        for item in items {
            guard let text = str(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                let p = IPv6Prefix(text, address: MihomoTunIPv6.address),
                p.length > 0,
                TunIPv6Address(p.address).isInterfaceUnicast,
                seenAddresses.insert(p.address).inserted
            else { return nil }
            parsed.append(p)
        }
        return parsed
    }

    private static func bool(_ value: YAMLValue?) -> Bool? {
        if case .scalar(.boolean(let b)) = value { b } else { nil }
    }

    private static func str(_ value: YAMLValue?) -> String? {
        if case .scalar(.string(let s)) = value { s } else { nil }
    }
}

struct MihomoTunPrefix<Address: FixedWidthInteger & UnsignedInteger & Sendable>: Hashable, Sendable {
    let address: Address
    let length: UInt8

    var network: Self { .init(address: address & mask, length: length) }
    private var mask: Address { length == 0 ? 0 : .max << (Address.bitWidth - Int(length)) }
    private var range: ClosedRange<Address> { (address & mask)...(address | ~mask) }

    func contains(_ value: Address) -> Bool { value & mask == address & mask }

    func overlaps(_ other: Self) -> Bool {
        let commonLen = min(length, other.length)
        let commonMask: Address = commonLen == 0 ? 0 : .max << (Address.bitWidth - Int(commonLen))
        return (address & commonMask) == (other.address & commonMask)
    }

    init(address: Address, length: UInt8) {
        self.address = address
        self.length = length
    }

    init?(_ text: String, address parse: (String) -> Address?) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let addr = parse(String(parts[0])),
            let len = UInt8(parts[1]), len <= Address.bitWidth, parts[1] == String(len)
        else { return nil }
        self.init(address: addr, length: len)
    }

    static func darwinRoutes(
        enabled: Bool,
        base: [Self],
        excludes: [Self],
        pinnedConnected: [Self],
        systemProtectedExcludes: [Self] = [],
        limit: Int
    ) -> [Self]? {
        guard limit >= 0 else { return nil }
        guard enabled else { return [] }
        var effectiveRanges = subtract(ranges: union(base), removing: union(excludes))
        if !pinnedConnected.isEmpty {
            effectiveRanges = mergeRanges(effectiveRanges + pinnedConnected.map(\.range))
        }
        if !systemProtectedExcludes.isEmpty {
            effectiveRanges = subtract(ranges: effectiveRanges, removing: union(systemProtectedExcludes))
        }

        var result: [Self] = []
        for r in effectiveRanges {
            guard appendCover(r, to: &result, limit: limit) else { return nil }
        }
        return result
    }

    private static func subtract(
        ranges: [ClosedRange<Address>],
        removing removed: [ClosedRange<Address>]
    ) -> [ClosedRange<Address>] {
        guard !removed.isEmpty else { return ranges }
        var out: [ClosedRange<Address>] = []
        var idx = 0
        for r in ranges {
            while idx < removed.count, removed[idx].upperBound < r.lowerBound { idx += 1 }
            var cursor: Address? = r.lowerBound
            for ex in removed[idx...] {
                guard let first = cursor else { break }
                if ex.upperBound < first { continue }
                if ex.lowerBound > r.upperBound { break }
                if ex.lowerBound > first {
                    out.append(first...(ex.lowerBound - 1))
                }
                cursor = ex.upperBound < r.upperBound ? ex.upperBound + 1 : nil
            }
            if let cursor {
                out.append(cursor...r.upperBound)
            }
        }
        return out
    }

    private static func union(_ prefixes: [Self]) -> [ClosedRange<Address>] {
        mergeRanges(prefixes.map(\.range))
    }

    private static func mergeRanges(_ ranges: [ClosedRange<Address>]) -> [ClosedRange<Address>] {
        var combined: [ClosedRange<Address>] = []
        for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = combined.last,
                last.upperBound >= r.lowerBound || last.upperBound == r.lowerBound - 1
            {
                combined[combined.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                combined.append(r)
            }
        }
        return combined
    }

    private static func appendCover(_ range: ClosedRange<Address>, to result: inout [Self], limit: Int)
        -> Bool
    {
        var cursor = range.lowerBound
        while true {
            let (count, overflow) = (range.upperBound - cursor).addingReportingOverflow(1)
            let bits = overflow ? Address.bitWidth : Address.bitWidth - 1 - count.leadingZeroBitCount
            let hostBits = min(cursor.trailingZeroBitCount, bits)
            guard result.count < limit else { return false }
            let prefix = Self(address: cursor, length: UInt8(Address.bitWidth - hostBits))
            result.append(prefix)
            let last = cursor | ~prefix.mask
            if last == range.upperBound { return true }
            cursor = last + 1
        }
    }
}

enum MihomoTunIPv6 {
    typealias Prefix = MihomoTunPrefix<UInt128>
    private static let chars = Set("0123456789abcdefABCDEF:.".utf8)

    static func address(_ text: String) -> UInt128? {
        guard text.utf8.allSatisfy(chars.contains),
            let parsed = TunIPv6Address(text),
            !parsed.isMappedIPv4
        else { return nil }
        return parsed.value
    }

    static func next(in prefix: Prefix) -> UInt128? {
        let (next, overflow) = prefix.address.addingReportingOverflow(1)
        return (!overflow && prefix.contains(next)) ? next : nil
    }

    static func pointToPointPeer(for prefix: Prefix) -> UInt128? {
        let localScoped = TunIPv6Address(prefix.address).isScoped
        func validPeer(_ raw: UInt128) -> Bool {
            let candidate = TunIPv6Address(raw)
            return candidate.isInterfaceUnicast && candidate.isScoped == localScoped
        }
        if prefix.length < 128 {
            if let inSubnet = next(in: prefix), validPeer(inSubnet) {
                return inSubnet
            }
            let alt = prefix.address ^ 1
            return (prefix.contains(alt) && validPeer(alt)) ? alt : nil
        }
        let (plusOne, over) = prefix.address.addingReportingOverflow(1)
        if !over, plusOne != prefix.address, validPeer(plusOne) {
            return plusOne
        }
        let (minusOne, under) = prefix.address.subtractingReportingOverflow(1)
        if !under, minusOne != prefix.address, validPeer(minusOne) {
            return minusOne
        }
        return nil
    }

    static func available() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return false }
        defer { freeifaddrs(head) }
        var entry: UnsafeMutablePointer<ifaddrs>? = head
        while let current = entry {
            let item = current.pointee
            entry = item.ifa_next
            let flags = Int32(item.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                (flags & IFF_LOOPBACK) == 0,
                let namePtr = item.ifa_name
            else { continue }
            let name = String(cString: namePtr)
            if VirtualInterfaceFilter.isExcludedBSDName(name) { continue }
            guard let addr = item.ifa_addr, item.ifa_netmask != nil,
                addr.pointee.sa_family == UInt8(AF_INET6),
                Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size
            else { continue }
            let ipv6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            let raw = withUnsafeBytes(of: ipv6) { UInt128(bigEndian: $0.loadUnaligned(as: UInt128.self)) }
            if TunIPv6Address(raw).isGlobalUnicast { return true }
        }
        return false
    }
}
