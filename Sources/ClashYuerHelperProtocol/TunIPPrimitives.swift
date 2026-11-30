import Darwin
import Foundation

// MARK: - Shared IPv4, IPv6, and Interface Filter Primitives

public enum VirtualInterfaceFilter {
    public static let excludedBSDPrefixes: [String] = [
        "lo", "utun", "tun", "tap", "ppp", "ipsec", "bridge",
        "awdl", "llw", "anpi", "gif", "stf", "vmenet", "vmnet", "vboxnet",
    ]

    public static func isExcludedBSDName(_ name: String?) -> Bool {
        guard let lowered = name?.lowercased(), !lowered.isEmpty else { return false }
        return excludedBSDPrefixes.contains { lowered.hasPrefix($0) }
    }
}

public enum TunIPv4 {
    public static func parse(_ text: String) -> UInt32? {
        guard !text.isEmpty, !text.utf8.contains(0) else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return nil }
            if part.count > 1 && part.first == "0" { return nil }
            guard part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                let octet = UInt32(part), octet <= 255
            else { return nil }
            result = (result << 8) | octet
        }
        return result
    }

    public static func format(_ value: UInt32) -> String {
        "\(UInt8(truncatingIfNeeded: value >> 24)).\(UInt8(truncatingIfNeeded: value >> 16)).\(UInt8(truncatingIfNeeded: value >> 8)).\(UInt8(truncatingIfNeeded: value))"
    }

    public static func isUnicast(_ address: UInt32) -> Bool {
        let firstOctet = address >> 24
        return firstOctet > 0 && firstOctet < 224 && firstOctet != 127
    }

    public static func isLoopback(_ address: UInt32) -> Bool {
        (address >> 24) == 127
    }

    public static func isLinkLocal(_ address: UInt32) -> Bool {
        (address >> 16) == 0xa9fe
    }

    /// True only for loopback, RFC 1918 private, CGNAT (`100.64.0.0/10`), or FakeIP (`198.18.0.0/15`) unicast IPv4 DNS addresses.
    public static func isAllowedAutoDNS(_ address: UInt32) -> Bool {
        if isLoopback(address) {
            let hostPart = address & 0x00ff_ffff
            return hostPart != 0 && hostPart != 0x00ff_ffff
        }
        guard isUnicast(address), !isLinkLocal(address) else { return false }
        return (address >> 24) == 10
            || (address & 0xfff0_0000) == 0xac10_0000
            || (address >> 16) == 0xc0a8
            || (address & 0xffc0_0000) == 0x6440_0000
            || (address & 0xfffe_0000) == 0xc612_0000
    }

    public static func netmask(_ length: UInt8) -> UInt32 {
        if length == 0 { return 0 }
        if length >= 32 { return UInt32.max }
        return UInt32.max << (32 - Int(length))
    }
}

public struct TunIPv4Prefix: Codable, Hashable, Sendable {
    public let rawAddress: UInt32
    public let length: UInt8

    private enum CodingKeys: String, CodingKey {
        case rawAddress
        case length
    }

    public var address: String { TunIPv4.format(rawAddress) }
    public var netmask: UInt32 { TunIPv4.netmask(length) }

    public init?(rawAddress: UInt32, length: UInt8) {
        guard length <= 32, rawAddress & TunIPv4.netmask(length) == rawAddress else { return nil }
        self.rawAddress = rawAddress
        self.length = length
    }

    public init?(address text: String, length: UInt8) {
        guard let parsed = TunIPv4.parse(text) else { return nil }
        self.init(rawAddress: parsed, length: length)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(UInt32.self, forKey: .rawAddress)
        let len = try container.decode(UInt8.self, forKey: .length)
        guard let valid = Self(rawAddress: raw, length: len) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Invalid IPv4 prefix length or unmasked host bits."))
        }
        self = valid
    }
}

public struct TunIPv6Address: Codable, Hashable, Sendable {
    public let value: UInt128

    private enum CodingKeys: String, CodingKey {
        case high
        case low
    }

    public init?(_ text: String) {
        var address = in6_addr()
        guard text.utf8.count < INET6_ADDRSTRLEN,
            !text.utf8.contains(0),
            !text.contains("%"),
            inet_pton(AF_INET6, text, &address) == 1
        else { return nil }
        self.init(withUnsafeBytes(of: address) { UInt128(bigEndian: $0.loadUnaligned(as: UInt128.self)) })
        guard !isScoped || embeddedScope == 0 else { return nil }
    }

    public init(_ value: UInt128) {
        self.value = value
    }

    public init(high: UInt64, low: UInt64) {
        self.value = (UInt128(high) << 64) | UInt128(low)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let high = try container.decode(UInt64.self, forKey: .high)
        let low = try container.decode(UInt64.self, forKey: .low)
        let candidate = Self(high: high, low: low)
        guard !candidate.isMappedIPv4, !candidate.isScoped || candidate.embeddedScope == 0 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Invalid mapped or embedded-scope IPv6 address."))
        }
        self = candidate
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(UInt64(truncatingIfNeeded: value >> 64), forKey: .high)
        try container.encode(UInt64(truncatingIfNeeded: value), forKey: .low)
    }

    public var text: String {
        var address = value.bigEndian
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(INET6_ADDRSTRLEN)) { buffer in
            buffer.initialize(repeating: 0)
            guard let base = buffer.baseAddress,
                inet_ntop(AF_INET6, &address, base, socklen_t(buffer.count)) != nil
            else {
                return "::"
            }
            return String(cString: base)
        }
    }

    public var isLoopback: Bool { value == 1 }

    public var isMappedIPv4: Bool { value >> 32 == 0xffff }

    public var isLinkLocal: Bool { value >> 118 == 0x3fa }

    public var isScoped: Bool {
        if value >> 120 == 0xff { return (1...2).contains((value >> 112) & 0xf) }
        return isLinkLocal
    }

    public var embeddedScope: UInt16 { UInt16(truncatingIfNeeded: value >> 96) }

    public var removingEmbeddedScope: Self { Self(value & ~(UInt128(UInt16.max) << 96)) }

    public var isUniqueLocal: Bool { (value >> 121) == 0x7e }

    public var isInterfaceUnicast: Bool { value > 1 && value >> 120 != 0xff && !isMappedIPv4 }

    /// True only for RFC 4291 global unicast IPv6 addresses (`2000::/3`).
    public var isGlobalUnicast: Bool { (value >> 125) == 1 }

    /// True only for loopback (`::1`) or ULA (`fc00::/7`) unicast IPv6 Auto-DNS addresses.
    public var isAllowedAutoDNS: Bool { isLoopback || (isUniqueLocal && !isScoped) }

    public var socketAddress: sockaddr_in6 {
        socketAddress(scopedTo: nil)
    }

    public func socketAddress(scopedTo index: UInt32?) -> sockaddr_in6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = withUnsafeBytes(of: value.bigEndian) { $0.loadUnaligned(as: in6_addr.self) }
        if isScoped, let index { address.sin6_scope_id = index }
        return address
    }

    public func masked(to length: UInt8) -> Self {
        Self(value & Self.netmask(length).value)
    }

    public static func netmask(_ length: UInt8) -> Self {
        if length == 0 { return Self(0) }
        if length >= 128 { return Self(UInt128.max) }
        return Self(UInt128.max << (128 - Int(length)))
    }
}

public struct TunIPv6Prefix: Codable, Hashable, Sendable {
    public let rawAddress: TunIPv6Address
    public let length: UInt8

    private enum CodingKeys: String, CodingKey {
        case rawAddress
        case length
    }

    public var address: String { rawAddress.text }

    public init?(rawAddress: TunIPv6Address, length: UInt8) {
        guard length <= 128,
            !rawAddress.isMappedIPv4,
            !rawAddress.isScoped || rawAddress.embeddedScope == 0,
            rawAddress.masked(to: length) == rawAddress
        else { return nil }
        self.rawAddress = rawAddress
        self.length = length
    }

    public init?(address text: String, length: UInt8) {
        guard let parsed = TunIPv6Address(text) else { return nil }
        self.init(rawAddress: parsed, length: length)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(TunIPv6Address.self, forKey: .rawAddress)
        let len = try container.decode(UInt8.self, forKey: .length)
        guard let valid = Self(rawAddress: raw, length: len) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Invalid IPv6 prefix length or unmasked host bits."))
        }
        self = valid
    }
}
