import Foundation

public enum HelperProductIdentity {
    public static let name = "ClashYuerHelper"
    public static let serviceIdentifier = "com.clashyuer.helper"
    public static let clientIdentifier = "com.clashyuer"
    public static let protocolVersion = 14
    public static let networkBaselinePath =
        "/Library/Application Support/ClashYuerHelper/network-baseline.json"
}

// MARK: - Faults

public enum HelperFaultCode: String, Codable, Sendable {
    case unconfiguredSigning
    case unauthenticated
    case invalidInput
    case notFound
    case permissionDenied
    case resourceOccupied
    case recoveryBlocked
    case integrityFailure
    case io
    case transport
}

public struct HelperFault: Error, Codable, Equatable, Sendable, LocalizedError {
    public let code: HelperFaultCode
    public let stage: String
    public let message: String

    public init(code: HelperFaultCode, stage: String, message: String) {
        self.code = code
        self.stage = stage
        self.message = message
    }

    public var errorDescription: String? { message }
}

// MARK: - System Proxy & DNS Models

public struct HelperProxyEndpoint: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var host: String
    public var port: Int

    public init(enabled: Bool = false, host: String = "", port: Int = 0) {
        self.enabled = enabled
        self.host = host
        self.port = port
    }
}

public struct HelperProxyFields: Codable, Equatable, Sendable {
    public var http: HelperProxyEndpoint
    public var https: HelperProxyEndpoint
    public var socks: HelperProxyEndpoint
    public var bypass: [String]

    public init(
        http: HelperProxyEndpoint = .init(),
        https: HelperProxyEndpoint = .init(),
        socks: HelperProxyEndpoint = .init(),
        bypass: [String] = []
    ) {
        self.http = http
        self.https = https
        self.socks = socks
        self.bypass = bypass
    }
}

// MARK: - Typed TUN Network Plan Models

public enum HelperTunPlanAddress: Codable, Equatable, Sendable {
    case ipv4(local: UInt32, peer: UInt32, prefixLength: UInt8)
    case ipv6(local: TunIPv6Address, peer: TunIPv6Address?, prefixLength: UInt8)

    public static func ipv4(local localText: String, peer peerText: String, prefixLength: UInt8) -> Self? {
        guard let local = TunIPv4.parse(localText), let peer = TunIPv4.parse(peerText) else { return nil }
        return .ipv4(local: local, peer: peer, prefixLength: prefixLength)
    }

    public static func ipv6(local localText: String, peer peerText: String? = nil, prefixLength: UInt8)
        -> Self?
    {
        guard let local = TunIPv6Address(localText) else { return nil }
        if let peerText {
            guard let peer = TunIPv6Address(peerText) else { return nil }
            return .ipv6(local: local, peer: peer, prefixLength: prefixLength)
        }
        return .ipv6(local: local, peer: nil, prefixLength: prefixLength)
    }
}

public enum HelperTunPlanRoute: Codable, Equatable, Sendable {
    case ipv4(destination: TunIPv4Prefix, gateway: UInt32)
    case ipv6(destination: TunIPv6Prefix, gateway: TunIPv6Address)
    case ipv6Reject(destination: TunIPv6Prefix, gateway: TunIPv6Address)
}

public struct HelperTunNetworkPlan: Codable, Equatable, Sendable {
    public static let maximumOperations = HelperXPC.maximumFrameBytes / 256

    public let device: String?
    public let mtu: UInt16
    public let addresses: [HelperTunPlanAddress]
    public let routes: [HelperTunPlanRoute]

    public var requiresIPv6: Bool {
        addresses.contains { if case .ipv6 = $0 { true } else { false } }
            || routes.contains {
                switch $0 {
                case .ipv6, .ipv6Reject: true
                case .ipv4: false
                }
            }
    }

    public init(
        device: String?, mtu: UInt16, addresses: [HelperTunPlanAddress],
        routes: [HelperTunPlanRoute]
    ) {
        self.device = device
        self.mtu = mtu
        self.addresses = addresses
        self.routes = routes
    }
}

public struct HelperTunSessionInfo: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let deviceName: String

    public init(sessionID: UUID, deviceName: String) {
        self.sessionID = sessionID
        self.deviceName = deviceName
    }
}

public struct HelperStatus: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let hasActiveProxyOverride: Bool
    public let hasActiveDNSOverride: Bool
    public let activeTunDevice: String?

    public init(
        protocolVersion: Int,
        hasActiveProxyOverride: Bool,
        hasActiveDNSOverride: Bool,
        activeTunDevice: String?
    ) {
        self.protocolVersion = protocolVersion
        self.hasActiveProxyOverride = hasActiveProxyOverride
        self.hasActiveDNSOverride = hasActiveDNSOverride
        self.activeTunDevice = activeTunDevice
    }
}

// MARK: - XPC Request & Response

public enum HelperCommand: Codable, Sendable {
    case ping
    case setSystemProxy(HelperProxyFields)
    case clearSystemProxy
    case setDNS([String])
    case clearDNS
    case registerCoreProcess(pid: Int32, binaryPath: String)
    case unregisterCoreProcess(pid: Int32)
    case activateTun(sessionID: UUID)
    case closeTun(sessionID: UUID)
    case cleanupShutdown(corePID: Int32?, tunSessionID: UUID?, clearProxy: Bool, clearDNS: Bool)
}

public enum HelperReply: Codable, Sendable {
    case ok
    case status(HelperStatus)
    case tunOpened(HelperTunSessionInfo)
    case failure(HelperFault)
}

@objc(ClashYuerHelperXPCInterface)
public protocol HelperXPCInterface {
    func send(_ request: Data, reply: @escaping (Data) -> Void)
    func openTun(_ planData: Data, reply: @escaping (Data, FileHandle?) -> Void)
}

public enum HelperXPC {
    public static let maximumFrameBytes = 1024 * 1024

    private nonisolated(unsafe) static let sharedInterface: NSXPCInterface = {
        let interface = NSXPCInterface(with: HelperXPCInterface.self)
        let selector = #selector(HelperXPCInterface.openTun(_:reply:))
        if let dataClasses = NSSet(object: NSData.self) as? Set<AnyHashable>,
            let handleClasses = NSSet(object: FileHandle.self) as? Set<AnyHashable>
        {
            interface.setClasses(dataClasses, for: selector, argumentIndex: 0, ofReply: false)
            interface.setClasses(dataClasses, for: selector, argumentIndex: 0, ofReply: true)
            interface.setClasses(handleClasses, for: selector, argumentIndex: 1, ofReply: true)
        }
        return interface
    }()

    private struct Request<Payload: Codable>: Codable {
        let version: Int
        let payload: Payload
    }

    public static func encodeRequest<T: Codable>(_ payload: T) throws -> Data {
        try encode(Request(version: HelperProductIdentity.protocolVersion, payload: payload))
    }

    public static func decodeRequest<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let request = try decode(Request<T>.self, from: data)
        guard request.version == HelperProductIdentity.protocolVersion else {
            throw HelperFault(
                code: .invalidInput,
                stage: "xpc.version",
                message: "Incompatible Helper protocol. Re-authorize the Privileged Helper.")
        }
        return request.payload
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    public static func makeInterface() -> NSXPCInterface {
        sharedInterface
    }
}
