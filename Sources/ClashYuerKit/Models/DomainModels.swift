import Darwin
import Foundation
import Synchronization

// MARK: - Subscriptions & Overrides

enum SubscriptionKind: String, Codable, Sendable {
    case remote, local
}

enum SubscriptionProxyRoute: String, Codable, CaseIterable, Sendable {
    case direct, currentCore
}

struct SubscriptionUsage: Equatable, Sendable {
    var uploadBytes: Int64 = 0
    var downloadBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var expireAt: Date? = nil
}

extension SubscriptionUsage: Codable {
    private enum CodingKeys: String, CodingKey {
        case uploadBytes, downloadBytes, totalBytes, expireAt
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            uploadBytes: c.decodeOrDefault(.uploadBytes, default: 0),
            downloadBytes: c.decodeOrDefault(.downloadBytes, default: 0),
            totalBytes: c.decodeOrDefault(.totalBytes, default: 0),
            expireAt: c.decodeOrDefault(.expireAt, default: nil))
    }
}

struct Subscription: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var kind: SubscriptionKind
    var url: URL?
    var userAgent: String
    var authorization: String?
    var proxyRoute: SubscriptionProxyRoute
    var autoUpdateEnabled: Bool
    var autoUpdateIntervalMinutes: Int
    var recommendedIntervalMinutes: Int?
    var timeoutSeconds: Int?
    var ageIdentityKey: String?
    var inlineOverrideYAML: String
    var enabledOverrideIDs: [UUID]
    var selectedNodes: [String: String]
    var updatedAt: Date
    var lastError: String?
    var usage: SubscriptionUsage?
    var websiteURL: URL?

    func rebasingBindings(from base: [UUID], onto latest: Subscription, in library: [OverrideItem]) -> Self {
        let known = Set(library.map(\.id))
        let edited = enabledOverrideIDs.filter(known.contains)
        let live = latest.enabledOverrideIDs.filter(known.contains)
        var result = self
        if base == latest.enabledOverrideIDs || enabledOverrideIDs == base {
            result.enabledOverrideIDs = base == latest.enabledOverrideIDs ? edited : live
            return result
        }
        let before = Set(base)
        let liveSet = Set(live)
        let editedSet = Set(edited)
        let shared = before.intersection(editedSet).intersection(liveSet)
        if edited.filter(shared.contains) == base.filter(shared.contains) {
            // The editor retained the original order. Keep any intervening reorder or restoration.
            let retained = live.filter { !before.contains($0) || editedSet.contains($0) }
            result.enabledOverrideIDs = Self.insertingMissingBindings(
                from: edited, to: retained, including: editedSet.subtracting(before),
                unanchoredAt: retained.count)
        } else {
            let reordered = edited.filter { !before.contains($0) || liveSet.contains($0) }
            result.enabledOverrideIDs = Self.insertingMissingBindings(
                from: live, to: reordered, including: liveSet.subtracting(before))
        }
        return result
    }

    static func insertingMissingBindings(
        from original: [UUID], to current: [UUID], including addedIDs: Set<UUID>, unanchoredAt: Int = 0
    ) -> [UUID] {
        guard !addedIDs.isEmpty else { return current }
        let positions = Dictionary(
            current.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        // Anchor missing bindings beside surviving original neighbors without reordering current edits.
        var insertion = original.lazy.compactMap { positions[$0] }.first ?? unanchoredAt
        var additions: [Int: [UUID]] = [:]
        for id in original {
            if let position = positions[id] {
                insertion = position + 1
            } else if addedIDs.contains(id) {
                additions[insertion, default: []].append(id)
            }
        }
        var result: [UUID] = []
        for (index, id) in current.enumerated() {
            if let restored = additions[index] { result.append(contentsOf: restored) }
            result.append(id)
        }
        if let trailing = additions[current.count] { result.append(contentsOf: trailing) }
        return result
    }

    var effectiveAutoUpdateIntervalMinutes: Int? {
        guard kind == .remote, autoUpdateEnabled else { return nil }
        if autoUpdateIntervalMinutes > 0 { return autoUpdateIntervalMinutes }
        if let rec = recommendedIntervalMinutes, rec > 0 { return rec }
        return 24 * 60
    }

    init(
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

    init(from decoder: any Decoder) throws {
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

struct OverrideItem: Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var enabledGlobally: Bool = false
    var updatedAt: Date = Date()
}

extension OverrideItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, enabledGlobally, updatedAt
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            name: c.decodeOrDefault(.name, default: "Override"),
            enabledGlobally: c.decodeOrDefault(.enabledGlobally, default: false),
            updatedAt: c.decodeOrDefault(.updatedAt, default: Date()))
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

struct OverrideDraftItem: Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
}

// MARK: - Core Installations

struct CoreInstallation: Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var engineID: String = ProductInfo.defaultEngineID
    var version: String
    var binaryPath: String
    var sha256: String
    var installedAt: Date = Date()
}

extension CoreInstallation: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, engineID, version, binaryPath, sha256, installedAt
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            engineID: c.decodeOrDefault(.engineID, default: ProductInfo.defaultEngineID),
            version: c.decodeOrDefault(.version, default: "unknown"),
            binaryPath: try c.decode(String.self, forKey: .binaryPath),
            sha256: c.decodeOrDefault(.sha256, default: ""),
            installedAt: c.decodeOrDefault(.installedAt, default: Date()))
    }
}

// MARK: - Persisted App State Document

struct PersistedData: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = PersistedData.currentSchemaVersion
    var settings: AppSettings = .init()
    var subscriptions: [Subscription] = []
    var selectedSubscriptionID: UUID?
    var overrides: [OverrideItem] = []
    var globalOverrideIDs: [UUID]?
    var installations: [CoreInstallation] = []
    var selectedInstallationID: UUID?
    var droppedEntriesDuringDecode: Int = 0
    var duplicateIDsDuringDecode = 0

    static func resolveGlobalOverrideIDs(overrides: [OverrideItem], explicit: [UUID]?) -> [UUID] {
        let validIDs = Set(overrides.map(\.id))
        if let explicit {
            var seen: Set<UUID> = []
            return explicit.filter { validIDs.contains($0) && seen.insert($0).inserted }
        }
        return overrides.filter(\.enabledGlobally).map(\.id)
    }

    var resolvedGlobalOverrideIDs: [UUID] {
        Self.resolveGlobalOverrideIDs(overrides: overrides, explicit: globalOverrideIDs)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, settings, subscriptions, selectedSubscriptionID
        case overrides, globalOverrideIDs, installations, selectedInstallationID
    }

    init() {}

    init(from decoder: any Decoder) throws {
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
        var malformed = 0
        var duplicates = 0
        func records<T: Decodable & Identifiable>(_ key: CodingKeys) throws -> [T] {
            let batch: (items: [T], droppedCount: Int) = try c.decodeLossyArrayWithCount(
                key, strictContainer: true)
            malformed += batch.droppedCount
            var seen: Set<T.ID> = []
            let kept = batch.items.filter { seen.insert($0.id).inserted }
            duplicates += batch.items.count - kept.count
            return kept
        }
        subscriptions = try records(.subscriptions)
        selectedSubscriptionID = c.decodeOrDefault(.selectedSubscriptionID, default: nil)
        var loadedOverrides: [OverrideItem] = try records(.overrides)
        let explicitGlobals: [UUID]? = c.decodeOrDefault(.globalOverrideIDs, default: nil)
        let resolvedGlobals = Self.resolveGlobalOverrideIDs(
            overrides: loadedOverrides, explicit: explicitGlobals)
        let globalSet = Set(resolvedGlobals)
        for idx in loadedOverrides.indices {
            loadedOverrides[idx].enabledGlobally = globalSet.contains(loadedOverrides[idx].id)
        }
        overrides = loadedOverrides
        globalOverrideIDs = resolvedGlobals
        installations = try records(.installations)
        selectedInstallationID = c.decodeOrDefault(.selectedInstallationID, default: nil)
        duplicateIDsDuringDecode = duplicates
        droppedEntriesDuringDecode = malformed
    }

    func encode(to encoder: any Encoder) throws {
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

struct ProxyNode: Identifiable, Equatable, Sendable {
    private static let builtInPolicyNames: Set<String> = [
        "DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE",
    ]
    private static let builtInPolicyTypes: Set<String> = [
        "direct", "reject", "rejectdrop", "reject-drop", "pass", "compatible",
    ]

    var id: String { name }
    let name: String
    let type: String
    var alive: Bool = true
    var delayMs: Int? = nil
    var timedOut: Bool = false

    var isBuiltInPolicy: Bool {
        Self.isBuiltInPolicy(name: name, type: type)
    }

    static func isBuiltInPolicy(name: String, type: String = "") -> Bool {
        builtInPolicyNames.contains(name.uppercased())
            || (!type.isEmpty && builtInPolicyTypes.contains(type.lowercased()))
    }

    static func placingBuiltInPoliciesAtBottom(_ nodes: [ProxyNode]) -> [ProxyNode] {
        var regular: [ProxyNode] = []
        var builtIn: [ProxyNode] = []
        regular.reserveCapacity(nodes.count)
        for node in nodes {
            if node.isBuiltInPolicy { builtIn.append(node) } else { regular.append(node) }
        }
        return builtIn.isEmpty ? regular : regular + builtIn
    }
}

struct ProxyGroup: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let type: String
    var selected: String?
    var hidden: Bool = false
    var icon: String? = nil
    var testURL: String? = nil
    var timeoutMs: Int? = nil
    var nodes: [ProxyNode]

    var isSelectable: Bool { type == "Selector" }
}

enum RoutingRuleCategory: String, CaseIterable, Sendable {
    case domain, ip, geo, process, other

    static func classify(_ ruleType: String) -> Self {
        let u = ruleType.uppercased()
        if u.contains("GEOIP") || u.contains("GEOSITE") { return .geo }
        if u.contains("DOMAIN") { return .domain }
        if u.contains("IP-CIDR") || u.contains("IP-ASN") || u.contains("SRC-IP") || u.contains("IP-SUFFIX") {
            return .ip
        }
        if u.contains("PROCESS") { return .process }
        return .other
    }
}

struct RoutingRule: Identifiable, Equatable, Sendable {
    let id: Int
    let type: String
    let payload: String
    let proxy: String
    let category: RoutingRuleCategory

    init(id: Int, type: String, payload: String, proxy: String) {
        self.id = id
        self.type = type
        self.payload = payload
        self.proxy = proxy
        self.category = RoutingRuleCategory.classify(type)
    }

    func matchesQuery(_ query: String) -> Bool {
        payload.localizedStandardContains(query)
            || proxy.localizedStandardContains(query)
            || type.localizedStandardContains(query)
    }
}

enum ProviderKind: String, Sendable {
    case proxy, rule
}

struct ProviderInfo: Identifiable, Equatable, Sendable {
    var id: String { "\(kind.rawValue):\(name)" }
    let name: String
    let kind: ProviderKind
    let vehicleType: String
    var format: String? = nil
    let count: Int
    let updatedAt: Date?
}

struct ConnectionItem: Identifiable, Equatable, Sendable {
    let id: String
    let host: String
    let destinationIP: String
    let destinationPort: String
    let sourceIP: String
    let sourcePort: String
    let network: String
    let type: String
    let process: String
    let processPath: String
    let rule: String
    let rulePayload: String
    let chainsText: String
    let displayDestination: String
    let uploadBytes: Int64
    let downloadBytes: Int64
    let startTime: Date

    var displayProcess: String {
        if !process.isEmpty { return process }
        guard !processPath.isEmpty else { return "" }
        return processPath.split(separator: "/").last.map(String.init) ?? ""
    }

    init(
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

    func matchesQuery(_ query: String) -> Bool {
        displayDestination.localizedStandardContains(query)
            || process.localizedStandardContains(query)
            || processPath.localizedStandardContains(query)
            || chainsText.localizedStandardContains(query)
            || rule.localizedStandardContains(query)
            || rulePayload.localizedStandardContains(query)
    }
}

struct ConnectionSnapshot: Equatable, Sendable {
    let downloadTotal: Int64
    let uploadTotal: Int64
    let connections: [ConnectionItem]
}

struct TrafficSample: Equatable, Sendable {
    let uploadBytesPerSec: Int64
    let downloadBytesPerSec: Int64
    static let zero = TrafficSample(uploadBytesPerSec: 0, downloadBytesPerSec: 0)
}

struct MemorySample: Equatable, Sendable {
    let inUseBytes: UInt64
    let limitBytes: UInt64?
    static let zero = MemorySample(inUseBytes: 0, limitBytes: nil)
}

struct LogEntry: Identifiable, Equatable, Sendable {
    private static let idCounter = Mutex<UInt64>(0)

    private static func nextSequenceID() -> UInt64 {
        idCounter.withLock { counter in
            counter &+= 1
            return counter
        }
    }

    let id: UInt64
    let timestamp: Date
    let timeText: String
    let level: LogLevel
    let source: String
    let message: String

    init(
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

    private static func formatHHMMSS(_ date: Date) -> String {
        let epoch = Int64(floor(date.timeIntervalSince1970))
        let minuteBucket = epoch >= 0 ? (epoch / 60) : ((epoch - 59) / 60)
        let offsetSeconds: Int64 = offsetCache.withLock { cache in
            if cache.minuteBucket == minuteBucket { return cache.offsetSeconds }
            var raw = time_t(epoch)
            var local = tm()
            localtime_r(&raw, &local)
            let offset = Int64(local.tm_gmtoff)
            cache.minuteBucket = minuteBucket
            cache.offsetSeconds = offset
            return offset
        }
        var daySec = Int((epoch + offsetSeconds) % 86_400)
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
