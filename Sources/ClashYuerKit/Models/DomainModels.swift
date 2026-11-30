import Darwin
import Foundation
import Synchronization

// MARK: - Subscriptions & Overrides

public enum SubscriptionKind: String, Codable, Sendable {
    case remote
    case local
}

public enum SubscriptionProxyRoute: String, Codable, CaseIterable, Sendable {
    case direct
    case currentCore
}

public struct SubscriptionUsage: Codable, Equatable, Sendable {
    public var uploadBytes: Int64
    public var downloadBytes: Int64
    public var totalBytes: Int64
    public var expireAt: Date?

    public init(
        uploadBytes: Int64 = 0, downloadBytes: Int64 = 0, totalBytes: Int64 = 0, expireAt: Date? = nil
    ) {
        self.uploadBytes = uploadBytes
        self.downloadBytes = downloadBytes
        self.totalBytes = totalBytes
        self.expireAt = expireAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uploadBytes = c.decodeOrDefault(.uploadBytes, default: 0)
        downloadBytes = c.decodeOrDefault(.downloadBytes, default: 0)
        totalBytes = c.decodeOrDefault(.totalBytes, default: 0)
        expireAt = c.decodeOrDefault(.expireAt, default: nil)
    }
}

public struct Subscription: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var kind: SubscriptionKind
    public var url: URL?
    public var userAgent: String
    public var authorization: String?
    public var proxyRoute: SubscriptionProxyRoute
    public var autoUpdateEnabled: Bool
    public var autoUpdateIntervalMinutes: Int
    public var recommendedIntervalMinutes: Int?
    public var timeoutSeconds: Int?
    public var ageIdentityKey: String?
    public var inlineOverrideYAML: String
    public var enabledOverrideIDs: [UUID]
    public var selectedNodes: [String: String]
    public var updatedAt: Date
    public var lastError: String?
    public var usage: SubscriptionUsage?
    public var websiteURL: URL?

    public var effectiveAutoUpdateIntervalMinutes: Int? {
        guard kind == .remote, autoUpdateEnabled else { return nil }
        if autoUpdateIntervalMinutes > 0 { return autoUpdateIntervalMinutes }
        if let rec = recommendedIntervalMinutes, rec > 0 { return rec }
        return 24 * 60
    }

    public init(
        id: UUID = UUID(),
        name: String,
        kind: SubscriptionKind,
        url: URL? = nil,
        userAgent: String = "",
        authorization: String? = nil,
        proxyRoute: SubscriptionProxyRoute = .direct,
        autoUpdateEnabled: Bool? = nil,
        autoUpdateIntervalMinutes: Int = 0,
        recommendedIntervalMinutes: Int? = nil,
        timeoutSeconds: Int? = nil,
        ageIdentityKey: String? = nil,
        inlineOverrideYAML: String = "",
        enabledOverrideIDs: [UUID] = [],
        selectedNodes: [String: String] = [:],
        updatedAt: Date = Date(),
        lastError: String? = nil,
        usage: SubscriptionUsage? = nil,
        websiteURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.url = url
        self.userAgent = userAgent
        self.authorization = authorization
        self.proxyRoute = proxyRoute
        self.autoUpdateEnabled = autoUpdateEnabled ?? (autoUpdateIntervalMinutes > 0)
        self.autoUpdateIntervalMinutes = autoUpdateIntervalMinutes
        self.recommendedIntervalMinutes = recommendedIntervalMinutes
        self.timeoutSeconds = timeoutSeconds
        self.ageIdentityKey = ageIdentityKey
        self.inlineOverrideYAML = inlineOverrideYAML
        self.enabledOverrideIDs = enabledOverrideIDs
        self.selectedNodes = selectedNodes
        self.updatedAt = updatedAt
        self.lastError = lastError
        self.usage = usage
        self.websiteURL = websiteURL
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = c.decodeOrDefault(.name, default: "Subscription")
        kind = c.decodeOrDefault(.kind, default: .local)
        url = c.decodeOrDefault(.url, default: nil)
        userAgent = c.decodeOrDefault(.userAgent, default: "")
        authorization = c.decodeOrDefault(.authorization, default: nil)
        proxyRoute = c.decodeOrDefault(.proxyRoute, default: .direct)
        let interval = c.decodeOrDefault(.autoUpdateIntervalMinutes, default: 0)
        autoUpdateIntervalMinutes = interval
        autoUpdateEnabled = c.decodeOrDefault(.autoUpdateEnabled, default: interval > 0)
        recommendedIntervalMinutes = c.decodeOrDefault(.recommendedIntervalMinutes, default: nil)
        timeoutSeconds = c.decodeOrDefault(.timeoutSeconds, default: nil)
        ageIdentityKey = c.decodeOrDefault(.ageIdentityKey, default: nil)
        inlineOverrideYAML = c.decodeOrDefault(.inlineOverrideYAML, default: "")
        enabledOverrideIDs = (try? c.decodeLossyArray(.enabledOverrideIDs)) ?? []
        selectedNodes = c.decodeOrDefault(.selectedNodes, default: [:])
        updatedAt = c.decodeOrDefault(.updatedAt, default: Date())
        lastError = c.decodeOrDefault(.lastError, default: nil)
        usage = c.decodeOrDefault(.usage, default: nil)
        websiteURL = c.decodeOrDefault(.websiteURL, default: nil)
    }
}

public struct OverrideItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var enabledGlobally: Bool
    public var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, name, enabledGlobally, updatedAt
    }

    public init(id: UUID = UUID(), name: String, enabledGlobally: Bool = false, updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.enabledGlobally = enabledGlobally
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = c.decodeOrDefault(.name, default: "Override")
        enabledGlobally = c.decodeOrDefault(.enabledGlobally, default: false)
        updatedAt = c.decodeOrDefault(.updatedAt, default: Date())
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct OverrideDraftItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

// MARK: - Core Installations

public struct CoreInstallation: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var engineID: String
    public var version: String
    public var binaryPath: String
    public var sha256: String
    public var installedAt: Date

    public init(
        id: UUID = UUID(),
        engineID: String,
        version: String,
        binaryPath: String,
        sha256: String,
        installedAt: Date = Date()
    ) {
        self.id = id
        self.engineID = engineID
        self.version = version
        self.binaryPath = binaryPath
        self.sha256 = sha256
        self.installedAt = installedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        engineID = c.decodeOrDefault(.engineID, default: ProductInfo.defaultEngineID)
        version = c.decodeOrDefault(.version, default: "unknown")
        binaryPath = try c.decode(String.self, forKey: .binaryPath)
        sha256 = c.decodeOrDefault(.sha256, default: "")
        installedAt = c.decodeOrDefault(.installedAt, default: Date())
    }
}

// MARK: - Persisted App State Document

public struct PersistedData: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int = PersistedData.currentSchemaVersion
    public var settings: AppSettings = .init()
    public var subscriptions: [Subscription] = []
    public var selectedSubscriptionID: UUID?
    public var overrides: [OverrideItem] = []
    public var globalOverrideIDs: [UUID]?
    public var installations: [CoreInstallation] = []
    public var selectedInstallationID: UUID?

    public static func resolveGlobalOverrideIDs(overrides: [OverrideItem], explicit: [UUID]?) -> [UUID] {
        let validIDs = Set(overrides.map(\.id))
        if let explicit {
            var seen: Set<UUID> = []
            return explicit.filter { validIDs.contains($0) && seen.insert($0).inserted }
        }
        return overrides.filter(\.enabledGlobally).map(\.id)
    }

    public var resolvedGlobalOverrideIDs: [UUID] {
        Self.resolveGlobalOverrideIDs(overrides: overrides, explicit: globalOverrideIDs)
    }

    public var droppedEntriesDuringDecode: Int = 0

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, settings, subscriptions, selectedSubscriptionID
        case overrides, globalOverrideIDs, installations, selectedInstallationID
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard !c.allKeys.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "PersistedData JSON object contains no recognized keys."))
        }
        if c.contains(.schemaVersion), (try? c.decodeNil(forKey: .schemaVersion)) != true {
            let ver = try c.decode(Int.self, forKey: .schemaVersion)
            guard ver > 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .schemaVersion, in: c, debugDescription: "Invalid schemaVersion \(ver)")
            }
            schemaVersion = ver
        } else {
            schemaVersion = Self.currentSchemaVersion
        }
        if c.contains(.settings), (try? c.decodeNil(forKey: .settings)) != true {
            settings = try c.decode(AppSettings.self, forKey: .settings)
        } else {
            settings = .init()
        }
        let subRes: (items: [Subscription], droppedCount: Int) = try c.decodeLossyArrayWithCount(
            .subscriptions, strictContainer: true)
        subscriptions = subRes.items
        selectedSubscriptionID = c.decodeOrDefault(.selectedSubscriptionID, default: nil)
        let ovrRes: (items: [OverrideItem], droppedCount: Int) = try c.decodeLossyArrayWithCount(
            .overrides, strictContainer: true)
        var loadedOverrides = ovrRes.items
        let explicitGlobals: [UUID]? = c.decodeOrDefault(.globalOverrideIDs, default: nil)
        let resolvedGlobals = Self.resolveGlobalOverrideIDs(
            overrides: loadedOverrides, explicit: explicitGlobals)
        let globalSet = Set(resolvedGlobals)
        for idx in loadedOverrides.indices {
            loadedOverrides[idx].enabledGlobally = globalSet.contains(loadedOverrides[idx].id)
        }
        overrides = loadedOverrides
        globalOverrideIDs = resolvedGlobals
        let instRes: (items: [CoreInstallation], droppedCount: Int) = try c.decodeLossyArrayWithCount(
            .installations, strictContainer: true)
        installations = instRes.items
        selectedInstallationID = c.decodeOrDefault(.selectedInstallationID, default: nil)
        droppedEntriesDuringDecode = subRes.droppedCount + ovrRes.droppedCount + instRes.droppedCount
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(settings, forKey: .settings)
        try c.encode(subscriptions, forKey: .subscriptions)
        try c.encodeIfPresent(selectedSubscriptionID, forKey: .selectedSubscriptionID)
        try c.encode(overrides, forKey: .overrides)
        try c.encode(resolvedGlobalOverrideIDs, forKey: .globalOverrideIDs)
        try c.encode(installations, forKey: .installations)
        try c.encodeIfPresent(selectedInstallationID, forKey: .selectedInstallationID)
    }
}

// MARK: - Runtime Observation Models

public struct ProxyNode: Identifiable, Equatable, Sendable {
    private static let builtInPolicyNames: Set<String> = [
        "DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE",
    ]
    private static let builtInPolicyTypes: Set<String> = [
        "direct", "reject", "rejectdrop", "reject-drop", "pass", "compatible",
    ]

    public var id: String { name }
    public let name: String
    public let type: String
    public let alive: Bool
    public let delayMs: Int?
    public let timedOut: Bool

    public init(name: String, type: String, alive: Bool = true, delayMs: Int? = nil, timedOut: Bool = false) {
        self.name = name
        self.type = type
        self.alive = alive
        self.delayMs = delayMs
        self.timedOut = timedOut
    }

    public var isBuiltInPolicy: Bool {
        Self.isBuiltInPolicy(name: name, type: type)
    }

    public static func isBuiltInPolicy(name: String, type: String = "") -> Bool {
        builtInPolicyNames.contains(name.uppercased())
            || (!type.isEmpty && builtInPolicyTypes.contains(type.lowercased()))
    }

    public static func placingBuiltInPoliciesAtBottom(_ nodes: [ProxyNode]) -> [ProxyNode] {
        var regular: [ProxyNode] = []
        var builtIn: [ProxyNode] = []
        regular.reserveCapacity(nodes.count)
        for node in nodes {
            if node.isBuiltInPolicy {
                builtIn.append(node)
            } else {
                regular.append(node)
            }
        }
        return builtIn.isEmpty ? regular : regular + builtIn
    }
}

public struct ProxyGroup: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let type: String
    public var selected: String?
    public let hidden: Bool
    public let icon: String?
    public let testURL: String?
    public let timeoutMs: Int?
    public let nodes: [ProxyNode]

    public var isSelectable: Bool {
        type == "Selector"
    }

    public init(
        name: String, type: String, selected: String?, hidden: Bool = false,
        icon: String? = nil, testURL: String? = nil, timeoutMs: Int? = nil, nodes: [ProxyNode]
    ) {
        self.name = name
        self.type = type
        self.selected = selected
        self.hidden = hidden
        self.icon = icon
        self.testURL = testURL
        self.timeoutMs = timeoutMs
        self.nodes = nodes
    }
}

public enum RoutingRuleCategory: String, CaseIterable, Sendable {
    case domain
    case ip
    case geo
    case process
    case other

    public static func classify(_ ruleType: String) -> Self {
        let u = ruleType.uppercased()
        if u.contains("GEOIP") || u.contains("GEOSITE") {
            return .geo
        }
        if u.contains("DOMAIN") {
            return .domain
        }
        if u.contains("IP-CIDR") || u.contains("IP-ASN") || u.contains("SRC-IP") || u.contains("IP-SUFFIX") {
            return .ip
        }
        if u.contains("PROCESS") {
            return .process
        }
        return .other
    }
}

public struct RoutingRule: Identifiable, Equatable, Sendable {
    public let id: Int
    public let type: String
    public let payload: String
    public let proxy: String
    public let category: RoutingRuleCategory

    public init(id: Int, type: String, payload: String, proxy: String) {
        self.id = id
        self.type = type
        self.payload = payload
        self.proxy = proxy
        self.category = RoutingRuleCategory.classify(type)
    }

    public func matchesQuery(_ query: String) -> Bool {
        payload.localizedStandardContains(query)
            || proxy.localizedStandardContains(query)
            || type.localizedStandardContains(query)
    }
}

public enum ProviderKind: String, Sendable {
    case proxy
    case rule
}

public struct ProviderInfo: Identifiable, Equatable, Sendable {
    public var id: String { "\(kind.rawValue):\(name)" }
    public let name: String
    public let kind: ProviderKind
    public let vehicleType: String
    public let format: String?
    public let count: Int
    public let updatedAt: Date?

    public init(
        name: String,
        kind: ProviderKind,
        vehicleType: String,
        format: String? = nil,
        count: Int,
        updatedAt: Date?
    ) {
        self.name = name
        self.kind = kind
        self.vehicleType = vehicleType
        self.format = format
        self.count = count
        self.updatedAt = updatedAt
    }
}

public struct ConnectionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let host: String
    public let destinationIP: String
    public let destinationPort: String
    public let sourceIP: String
    public let sourcePort: String
    public let network: String
    public let type: String
    public let process: String
    public let processPath: String
    public let rule: String
    public let rulePayload: String
    public let chainsText: String
    public let displayDestination: String
    public let uploadBytes: Int64
    public let downloadBytes: Int64
    public let startTime: Date

    public var displayProcess: String {
        if !process.isEmpty { return process }
        guard !processPath.isEmpty else { return "" }
        return processPath.split(separator: "/").last.map(String.init) ?? ""
    }

    public init(
        id: String,
        host: String,
        destinationIP: String,
        destinationPort: String,
        sourceIP: String,
        sourcePort: String,
        network: String,
        type: String,
        process: String,
        processPath: String = "",
        rule: String,
        rulePayload: String,
        chainsText: String,
        uploadBytes: Int64,
        downloadBytes: Int64,
        startTime: Date
    ) {
        self.id = id
        self.host = host
        self.destinationIP = destinationIP
        self.destinationPort = destinationPort
        self.sourceIP = sourceIP
        self.sourcePort = sourcePort
        self.network = network
        self.type = type
        self.process = process
        self.processPath = processPath
        self.rule = rule
        self.rulePayload = rulePayload
        self.chainsText = chainsText
        let target = host.isEmpty ? destinationIP : host
        self.displayDestination = destinationPort.isEmpty ? target : "\(target):\(destinationPort)"
        self.uploadBytes = uploadBytes
        self.downloadBytes = downloadBytes
        self.startTime = startTime
    }

    public func matchesQuery(_ query: String) -> Bool {
        displayDestination.localizedStandardContains(query)
            || process.localizedStandardContains(query)
            || processPath.localizedStandardContains(query)
            || chainsText.localizedStandardContains(query)
            || rule.localizedStandardContains(query)
            || rulePayload.localizedStandardContains(query)
    }
}

public struct ConnectionSnapshot: Equatable, Sendable {
    public let downloadTotal: Int64
    public let uploadTotal: Int64
    public let connections: [ConnectionItem]

    public static let empty = ConnectionSnapshot(downloadTotal: 0, uploadTotal: 0, connections: [])
}

public struct TrafficSample: Equatable, Sendable {
    public let uploadBytesPerSec: Int64
    public let downloadBytesPerSec: Int64

    public static let zero = TrafficSample(uploadBytesPerSec: 0, downloadBytesPerSec: 0)
}

public struct MemorySample: Equatable, Sendable {
    public let inUseBytes: UInt64
    public let limitBytes: UInt64?

    public static let zero = MemorySample(inUseBytes: 0, limitBytes: nil)
}

public struct LogEntry: Identifiable, Equatable, Sendable {
    private static let idCounter = Mutex<UInt64>(0)

    private static func nextSequenceID() -> UInt64 {
        idCounter.withLock { counter in
            counter &+= 1
            return counter
        }
    }

    public let id: UInt64
    public let timestamp: Date
    public let timeText: String
    public let level: LogLevel
    public let source: String
    public let message: String

    public init(
        id: UInt64? = nil, timestamp: Date = Date(), level: LogLevel, source: String = "core", message: String
    ) {
        self.id = id ?? Self.nextSequenceID()
        self.timestamp = timestamp
        self.timeText = Self.formatHHMMSS(timestamp)
        self.level = level
        self.source = source
        self.message = message
    }

    private struct LocalOffsetCache: Sendable {
        var minuteBucket: Int64 = .min
        var offsetSeconds: Int64 = 0
    }

    private static let offsetCache = Mutex(LocalOffsetCache())

    /// Lock-free-per-second 8-byte ASCII `HH:MM:SS` formatter (`[4.2]`): queries `localtime_r` at most once per minute
    /// instead of contending on libc's timezone mutex for every debug log line.
    private static func formatHHMMSS(_ date: Date) -> String {
        let epoch = Int64(floor(date.timeIntervalSince1970))
        let minuteBucket = epoch >= 0 ? (epoch / 60) : ((epoch - 59) / 60)
        let offsetSeconds: Int64 = offsetCache.withLock { cache in
            if cache.minuteBucket == minuteBucket {
                return cache.offsetSeconds
            }
            var raw = time_t(epoch)
            var local = tm()
            localtime_r(&raw, &local)
            let offset = Int64(local.tm_gmtoff)
            cache.minuteBucket = minuteBucket
            cache.offsetSeconds = offset
            return offset
        }
        let localTotal = epoch + offsetSeconds
        var daySec = Int(localTotal % 86_400)
        if daySec < 0 { daySec += 86_400 }
        let h = UInt8(daySec / 3600)
        let m = UInt8((daySec % 3600) / 60)
        let s = UInt8(daySec % 60)
        let bytes: [UInt8] = [
            0x30 &+ (h / 10), 0x30 &+ (h % 10), 0x3A,
            0x30 &+ (m / 10), 0x30 &+ (m % 10), 0x3A,
            0x30 &+ (s / 10), 0x30 &+ (s % 10),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }
}
