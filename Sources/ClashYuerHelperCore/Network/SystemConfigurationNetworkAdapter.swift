import ClashYuerHelperProtocol
import Darwin
import Foundation
import Synchronization
import SystemConfiguration

/// The preferences file was committed, so disconnect recovery must still own this change.
struct CommittedNetworkSettingsError: Error {
    let fault: HelperFault
}

protocol HelperSystemNetworkAdapting: Sendable {
    var hasProxyBackup: Bool { get }
    var hasDNSBackup: Bool { get }
    func setSystemProxy(_ fields: HelperProxyFields) throws
    func clearSystemProxy(force: Bool, sweep: Bool) throws
    func setDNS(_ servers: [String]) throws
    func clearDNS(force: Bool, sweep: Bool) throws
}

extension HelperSystemNetworkAdapting {
    func clearSystemProxy(force: Bool = false) throws {
        try clearSystemProxy(force: force, sweep: force)
    }

    func clearDNS(force: Bool = false) throws {
        try clearDNS(force: force, sweep: force)
    }
}

/// SystemConfiguration adapter for reading/writing macOS proxy & DNS settings across active physical network services.
final class SystemConfigurationNetworkAdapter: HelperSystemNetworkAdapting, Sendable {
    struct SavedProxyState: Codable, Equatable, Sendable {
        var fields: HelperProxyFields
        var rawPACURLString: String?
        var autoDiscoveryEnabled: Bool?

        init(fields: HelperProxyFields, rawPACURLString: String? = nil, autoDiscoveryEnabled: Bool? = nil) {
            self.fields = fields
            self.rawPACURLString = rawPACURLString
            self.autoDiscoveryEnabled = autoDiscoveryEnabled
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.fields) {
                fields = try container.decode(HelperProxyFields.self, forKey: .fields)
                rawPACURLString = try container.decodeIfPresent(String.self, forKey: .rawPACURLString)
                autoDiscoveryEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoDiscoveryEnabled)
            } else {
                let legacy = try HelperProxyFields(from: decoder)
                fields = legacy
                rawPACURLString = legacy.pacURL?.absoluteString
                autoDiscoveryEnabled = nil
            }
        }
    }

    struct Baseline: Codable, Equatable, Sendable {
        var proxiesByService: [String: SavedProxyState]?
        var appliedProxiesByService: [String: SavedProxyState]?
        var dnsByService: [String: [String]]?
        var appliedDNSByService: [String: [String]]?
        // Before a commit the preferences on disk may still contain the preceding override.
        var previousProxiesByService: [String: SavedProxyState]?
        var previousDNSByService: [String: [String]]?
        var pendingApply: Set<PreferenceKind>?
    }

    enum PreferenceKind: String, Codable, Sendable { case proxy, dns }

    private enum BaselineReadOutcome {
        case missing
        case loaded(Baseline)
        case corruptRegularFile(String)
        case untrustedPath(String)
    }

    private let baselineLock = Mutex<Baseline?>(nil)
    private let baselineURL: URL
    private let requireRootOwnership: Bool

    init(
        baselineURL: URL = URL(fileURLWithPath: "/Library/Application Support/ClashYuerHelper/baseline.json"),
        requireRootOwnership: Bool = true
    ) {
        self.baselineURL = baselineURL
        self.requireRootOwnership = requireRootOwnership
    }

    private func withBaselineLock<T>(_ body: (inout Baseline?) throws -> T) rethrows -> T {
        try baselineLock.withLock { cachedBaseline in
            try body(&cachedBaseline)
        }
    }

    var hasProxyBackup: Bool {
        let baseline = loadBaseline()
        return baseline.proxiesByService != nil || baseline.pendingApply?.contains(.proxy) == true
    }
    var hasDNSBackup: Bool {
        let baseline = loadBaseline()
        return baseline.dnsByService != nil || baseline.pendingApply?.contains(.dns) == true
    }

    static func validateProxyFields(_ fields: HelperProxyFields) throws {
        let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]
        for (label, ep) in [("HTTP", fields.http), ("HTTPS", fields.https), ("SOCKS", fields.socks)]
        where ep.enabled {
            guard allowedHosts.contains(ep.host.lowercased()), (1...65535).contains(ep.port) else {
                throw HelperFault(
                    code: .invalidInput,
                    stage: "network.preferences",
                    message: "System \(label) proxy must target a valid loopback port.")
            }
        }
        if fields.pacEnabled || fields.pacURL != nil {
            guard let url = fields.pacURL,
                url.scheme?.lowercased() == "http",
                let host = url.host?.lowercased(), allowedHosts.contains(host),
                let port = url.port, (1...65535).contains(port)
            else {
                throw HelperFault(
                    code: .invalidInput,
                    stage: "network.preferences",
                    message: "System PAC URL must target a valid local http://127.0.0.1:<port> endpoint.")
            }
        }
        if fields.bypass.count > 256 || fields.bypass.contains(where: { $0.utf8.count > 512 }) {
            throw HelperFault(
                code: .invalidInput, stage: "network.preferences", message: "Proxy bypass list is too large.")
        }
    }

    static func validateDNSServers(_ servers: [String]) throws {
        guard !servers.isEmpty, servers.count <= 16 else {
            throw HelperFault(
                code: .invalidInput, stage: "network.preferences",
                message: "DNS server list must contain 1 to 16 entries.")
        }
        for server in servers {
            if let ipv4 = TunIPv4.parse(server) {
                guard TunIPv4.isAllowedAutoDNS(ipv4) else {
                    throw HelperFault(
                        code: .invalidInput,
                        stage: "network.preferences",
                        message: "DNS server must be a loopback, private, or FakeIP IPv4 address: \(server)")
                }
            } else if let ipv6 = TunIPv6Address(server) {
                guard ipv6.isAllowedAutoDNS else {
                    throw HelperFault(
                        code: .invalidInput,
                        stage: "network.preferences",
                        message: "DNS server must be a loopback or ULA IPv6 address: \(server)")
                }
            } else {
                throw HelperFault(
                    code: .invalidInput,
                    stage: "network.preferences",
                    message: "Invalid DNS server IP literal: \(server)")
            }
        }
    }

    private func candidateServiceIDs(
        active: [String],
        previouslyTracked: Dictionary<String, some Any>.Keys?
    ) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for id in active where seen.insert(id).inserted {
            ordered.append(id)
        }
        if let previouslyTracked {
            for id in previouslyTracked.sorted() where seen.insert(id).inserted {
                ordered.append(id)
            }
        }
        return ordered
    }

    func setSystemProxy(_ fields: HelperProxyFields) throws {
        try Self.validateProxyFields(fields)
        try setPreference(
            .proxy, type: kSCNetworkProtocolTypeProxies, original: \.proxiesByService,
            applied: \.appliedProxiesByService, previous: \.previousProxiesByService,
            stillApplied: Self.hasSameProxyRouting,
            checkSkipped: { id, current, last, previous in
                if Self.skippedProxyNeedsUpdate(current, target: fields, last: last, previous: previous) {
                    throw self.fault(
                        .resourceOccupied,
                        "Service \(id) still uses an active proxy endpoint and has externally modified settings."
                    )
                }
            },
            rebaseOriginal: { current, original, applied, previous in
                Self.restoredProxy(
                    current: current, original: original, applied: applied, previous: previous, force: false)
            }, read: Self.decodeProxyState
        ) { existing in
            Self.encodeProxy(
                fields, rawPACURLOverride: fields.pacURL?.absoluteString, autoDiscoveryOverride: false,
                preserving: existing)
        }
    }

    func setDNS(_ servers: [String]) throws {
        try Self.validateDNSServers(servers)
        try setPreference(
            .dns, type: kSCNetworkProtocolTypeDNS, original: \.dnsByService,
            applied: \.appliedDNSByService, previous: \.previousDNSByService,
            read: { $0[kSCPropNetDNSServerAddresses as String] as? [String] ?? [] }
        ) { existing in
            var updated = existing
            updated[kSCPropNetDNSServerAddresses as String] = servers
            return updated
        }
    }

    private func setPreference<Value: Equatable>(
        _ kind: PreferenceKind, type: CFString, original: WritableKeyPath<Baseline, [String: Value]?>,
        applied: WritableKeyPath<Baseline, [String: Value]?>,
        previous: WritableKeyPath<Baseline, [String: Value]?>,
        stillApplied: (Value, Value) -> Bool = (==),
        checkSkipped: (String, Value, Value, Value?) throws -> Void = { _, _, _, _ in },
        rebaseOriginal: (Value, Value, Value?, Value?) -> Value = { _, original, _, _ in original },
        read: ([String: Any]) -> Value, update: ([String: Any]) -> [String: Any]
    ) throws {
        try withBaselineLock { cached in
            let initial = try loadBaselineForMutationLocked(&cached, resetIfCorrupt: false)
            try withLockedPreferences { prefs in
                var journal = initial
                var originals = initial[keyPath: original] ?? [:]
                var appliedValues = initial[keyPath: applied] ?? [:]
                var preceding = initial[keyPath: previous] ?? [:]
                var confirmed = Set<String>()
                var changed = false
                for id in candidateServiceIDs(
                    active: try activeServiceIDs(in: prefs), previouslyTracked: originals.keys)
                {
                    guard let entry = try? protocolEntry(serviceID: id, type: type, in: prefs) else {
                        continue
                    }
                    let current = read(entry.values)
                    if let saved = originals[id], let last = appliedValues[id],
                        current != saved, !stillApplied(current, last),
                        preceding[id].map({ stillApplied(current, $0) }) != true
                    {
                        // Staged SCPreferences changes are discarded if any service blocks this transition.
                        try checkSkipped(id, current, last, preceding[id])
                        continue
                    }
                    let updated = update(entry.values)
                    let candidate = read(updated)
                    if !(entry.values as NSDictionary).isEqual(to: updated) {
                        guard SCNetworkProtocolSetConfiguration(entry.proto, updated as CFDictionary) else {
                            throw fault(
                                .io, "Failed to set \(kind.rawValue) configuration for service \(id).")
                        }
                        changed = true
                        originals[id] =
                            originals[id].map {
                                rebaseOriginal(current, $0, appliedValues[id], preceding[id])
                            } ?? current
                        preceding[id] = current != originals[id] && current != candidate ? current : nil
                    }
                    if originals[id] != nil { appliedValues[id] = candidate }
                    confirmed.insert(id)
                }
                if changed {
                    journal[keyPath: original] = originals
                    journal[keyPath: applied] = appliedValues
                    journal[keyPath: previous] = preceding.isEmpty ? nil : preceding
                }
                var committed = false
                try commitAndApply(
                    kind, changed: changed, baseline: &cached, committed: &committed,
                    journal: journal, commit: { SCPreferencesCommitChanges(prefs) },
                    apply: { SCPreferencesApplyChanges(prefs) },
                    acknowledge: { baseline in
                        if !appliedValues.isEmpty { baseline[keyPath: applied] = appliedValues }
                        let remaining = baseline[keyPath: previous]?.filter { !confirmed.contains($0.key) }
                        baseline[keyPath: previous] = remaining?.isEmpty == false ? remaining : nil
                    })
            }
        }
    }

    private static func hasSameProxyRouting(_ lhs: SavedProxyState, _ rhs: SavedProxyState) -> Bool {
        lhs.fields.http == rhs.fields.http && lhs.fields.https == rhs.fields.https
            && lhs.fields.socks == rhs.fields.socks
            && lhs.fields.pacEnabled == rhs.fields.pacEnabled
            && (!lhs.fields.pacEnabled
                || (lhs.rawPACURLString ?? lhs.fields.pacURL?.absoluteString)
                    == (rhs.rawPACURLString ?? rhs.fields.pacURL?.absoluteString))
    }

    static func skippedProxyNeedsUpdate(
        _ current: SavedProxyState, target: HelperProxyFields, last: SavedProxyState,
        previous: SavedProxyState?
    ) -> Bool {
        let bypass = current.fields.bypass
        let bypassNeedsUpdate =
            bypass != target.bypass && (bypass == last.fields.bypass || bypass == previous?.fields.bypass)
        for key in [\HelperProxyFields.http, \.https, \.socks] {
            let live = current.fields[keyPath: key]
            if live.enabled, live != target[keyPath: key] || bypassNeedsUpdate,
                live == last.fields[keyPath: key] || live == previous?.fields[keyPath: key]
            {
                return true
            }
        }
        let activeURL = current.rawPACURLString ?? current.fields.pacURL?.absoluteString
        return usesRecordedPAC(current, last: last, previous: previous)
            && (!target.pacEnabled || target.pacURL?.absoluteString != activeURL || bypassNeedsUpdate)
    }

    private static func usesRecordedPAC(
        _ current: SavedProxyState, last: SavedProxyState, previous: SavedProxyState?
    )
        -> Bool
    {
        func endpoint(_ state: SavedProxyState?) -> URLComponents? {
            guard let state, state.fields.pacEnabled,
                let raw = state.rawPACURLString ?? state.fields.pacURL?.absoluteString,
                var url = URLComponents(string: raw)
            else { return nil }
            url.query = nil
            url.fragment = nil
            return url
        }
        guard let active = endpoint(current) else { return false }
        return active == endpoint(last) || active == endpoint(previous)
    }

    static func restoredProxy(
        current: SavedProxyState, original: SavedProxyState, applied: SavedProxyState?,
        previous: SavedProxyState? = nil, force: Bool
    ) -> SavedProxyState {
        guard !force, let applied else { return original }
        var restored = current
        func owned<T: Equatable>(_ key: KeyPath<SavedProxyState, T>) -> Bool {
            current[keyPath: key] == applied[keyPath: key]
                || previous.map { current[keyPath: key] == $0[keyPath: key] } == true
        }
        if owned(\.fields.http) { restored.fields.http = original.fields.http }
        if owned(\.fields.https) { restored.fields.https = original.fields.https }
        if owned(\.fields.socks) { restored.fields.socks = original.fields.socks }
        if owned(\.fields.bypass) { restored.fields.bypass = original.fields.bypass }
        if owned(\.autoDiscoveryEnabled) { restored.autoDiscoveryEnabled = original.autoDiscoveryEnabled }
        func samePAC(_ state: SavedProxyState) -> Bool {
            current.fields.pacEnabled == state.fields.pacEnabled
                && (current.rawPACURLString ?? current.fields.pacURL?.absoluteString)
                    == (state.rawPACURLString ?? state.fields.pacURL?.absoluteString)
        }
        if usesRecordedPAC(current, last: applied, previous: previous) || samePAC(applied)
            || previous.map(samePAC) == true
        {
            restored.fields.pacEnabled = original.fields.pacEnabled
            restored.fields.pacURL = original.fields.pacURL
            restored.rawPACURLString = original.rawPACURLString
        }
        return restored
    }

    static func shouldRestoreDNS(
        current: [String], original: [String], applied: [String]?, previous: [String]? = nil
    ) -> Bool {
        current != original && (current == applied || current == previous)
    }

    private static func isLoopbackProxyHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    static func clearingResidualLoopbackProxies(in existing: [String: Any]) -> [String: Any]? {
        let fields = decodeProxyState(existing).fields
        var updated = existing
        var changed = false
        for (endpoint, enabled, host, port) in [
            (fields.http, kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort),
            (
                fields.https, kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy,
                kSCPropNetProxiesHTTPSPort
            ),
            (
                fields.socks, kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy,
                kSCPropNetProxiesSOCKSPort
            ),
        ] where endpoint.enabled && isLoopbackProxyHost(endpoint.host) {
            updated[enabled as String] = 0
            updated[host as String] = nil
            updated[port as String] = nil
            changed = true
        }
        if fields.pacEnabled, let host = fields.pacURL?.host, isLoopbackProxyHost(host) {
            updated[kSCPropNetProxiesProxyAutoConfigEnable as String] = 0
            updated[kSCPropNetProxiesProxyAutoConfigURLString as String] = nil
            changed = true
        }
        return changed ? updated : nil
    }

    func clearSystemProxy(force: Bool, sweep: Bool) throws {
        try withBaselineLock { cachedBaseline in
            var baseline = try loadBaselineForMutationLocked(&cachedBaseline, resetIfCorrupt: force && sweep)
            guard let saved = baseline.proxiesByService else {
                guard sweep || baseline.pendingApply?.contains(.proxy) == true else { return }
                // Baseline missing/corrupt during explicit System Network Recovery: sweep residual loopback proxies.
                try withLockedPreferences { prefs in
                    let activeIDs = sweep ? try activeServiceIDs(in: prefs) : []
                    var anyModified = false
                    var firstSweepError: Error?
                    for id in activeIDs {
                        guard
                            let entry = try? protocolEntry(
                                serviceID: id, type: kSCNetworkProtocolTypeProxies, in: prefs)
                        else { continue }
                        guard let cleaned = Self.clearingResidualLoopbackProxies(in: entry.values) else {
                            continue
                        }
                        if SCNetworkProtocolSetConfiguration(entry.proto, cleaned as CFDictionary) {
                            anyModified = true
                        } else if firstSweepError == nil {
                            firstSweepError = fault(
                                .io, "Failed to clear residual proxy configuration for service \(id).")
                        }
                    }
                    var committed = false
                    try commitAndApply(
                        prefs, .proxy, changed: anyModified, baseline: &cachedBaseline, committed: &committed)
                    if let firstSweepError { throw firstSweepError }
                }
                return
            }

            var remaining = saved
            var remainingApplied = baseline.appliedProxiesByService ?? [:]
            var firstError: Error?

            try withLockedPreferences { prefs in
                var anyModified = false
                for (id, original) in saved {
                    guard
                        let entry = try? protocolEntry(
                            serviceID: id, type: kSCNetworkProtocolTypeProxies, in: prefs)
                    else {
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    let currentDecoded = Self.decodeProxyState(entry.values)
                    let target = Self.restoredProxy(
                        current: currentDecoded, original: original,
                        applied: remainingApplied[id], previous: baseline.previousProxiesByService?[id],
                        force: force)
                    if currentDecoded == target {
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    let restored = Self.encodeProxy(
                        target.fields, rawPACURLOverride: target.rawPACURLString,
                        autoDiscoveryOverride: target.autoDiscoveryEnabled,
                        preserving: entry.values,
                        preserveDisabledEndpoints: true)
                    if (entry.values as NSDictionary).isEqual(to: restored) {
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    if SCNetworkProtocolSetConfiguration(entry.proto, restored as CFDictionary) {
                        anyModified = true
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                    } else if firstError == nil {
                        firstError = fault(.io, "Failed to restore proxy configuration for service \(id).")
                    }
                }

                var committed = false
                try commitAndApply(
                    prefs, .proxy, changed: anyModified, baseline: &cachedBaseline, committed: &committed)
            }

            baseline.pendingApply = cachedBaseline?.pendingApply
            // Persist/unlink baseline OUTSIDE `SCPreferencesLock` (`[5.7]`).
            baseline.previousProxiesByService = baseline.previousProxiesByService?.filter {
                remaining[$0.key] != nil
            }
            baseline.proxiesByService = remaining.isEmpty ? nil : remaining
            baseline.appliedProxiesByService =
                remaining.isEmpty ? nil : (remainingApplied.isEmpty ? nil : remainingApplied)
            try saveBaselineLocked(&cachedBaseline, baseline)
            if let firstError { throw firstError }
        }
    }

    func clearDNS(force: Bool, sweep: Bool) throws {
        try withBaselineLock { cachedBaseline in
            var baseline = try loadBaselineForMutationLocked(&cachedBaseline, resetIfCorrupt: force && sweep)
            guard let saved = baseline.dnsByService else {
                // A ULA or FakeIP address alone does not identify a ClashYuer DNS lease.
                guard baseline.pendingApply?.contains(.dns) == true else { return }
                try withLockedPreferences { prefs in
                    var committed = false
                    try commitAndApply(
                        prefs, .dns, changed: false, baseline: &cachedBaseline, committed: &committed)
                }
                return
            }

            var remaining = saved
            var remainingApplied = baseline.appliedDNSByService ?? [:]
            var firstError: Error?

            try withLockedPreferences { prefs in
                var anyModified = false
                for (id, original) in saved {
                    guard
                        let entry = try? protocolEntry(
                            serviceID: id, type: kSCNetworkProtocolTypeDNS, in: prefs)
                    else {
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    let currentServers =
                        entry.values[kSCPropNetDNSServerAddresses as String] as? [String] ?? []
                    if currentServers == original {
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    if !Self.shouldRestoreDNS(
                        current: currentServers,
                        original: original,
                        applied: remainingApplied[id], previous: baseline.previousDNSByService?[id])
                    {
                        // Relinquish service when user/other VPN superseded DNS externally (`[2.9]`).
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    var restored = entry.values
                    restored[kSCPropNetDNSServerAddresses as String] = original.isEmpty ? nil : original
                    if SCNetworkProtocolSetConfiguration(entry.proto, restored as CFDictionary) {
                        anyModified = true
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                    } else if firstError == nil {
                        firstError = fault(.io, "Failed to restore DNS configuration for service \(id).")
                    }
                }

                var committed = false
                try commitAndApply(
                    prefs, .dns, changed: anyModified, baseline: &cachedBaseline, committed: &committed)
            }

            baseline.pendingApply = cachedBaseline?.pendingApply
            // Persist/unlink baseline OUTSIDE `SCPreferencesLock` (`[5.7]`).
            baseline.previousDNSByService = baseline.previousDNSByService?.filter { remaining[$0.key] != nil }
            baseline.dnsByService = remaining.isEmpty ? nil : remaining
            baseline.appliedDNSByService =
                remaining.isEmpty ? nil : (remainingApplied.isEmpty ? nil : remainingApplied)
            try saveBaselineLocked(&cachedBaseline, baseline)
            if let firstError { throw firstError }
        }
    }

    // MARK: - Bounded Non-Blocking SCPreferences Helpers

    private func makePreferences() throws -> SCPreferences {
        guard let prefs = SCPreferencesCreate(nil, HelperProductIdentity.name as CFString, nil) else {
            throw fault(.io, "SCPreferencesCreate failed.")
        }
        return prefs
    }

    private func withLockedPreferences<T>(_ body: (SCPreferences) throws -> T) throws -> T {
        let prefs = try makePreferences()
        var locked = false
        var backoffUs: useconds_t = 4_000
        for attempt in 0..<8 {
            if SCPreferencesLock(prefs, false) {
                locked = true
                break
            }
            if attempt < 7 {
                Darwin.usleep(backoffUs)
                backoffUs = min(40_000, backoffUs * 2)
            }
        }
        guard locked else {
            throw fault(.resourceOccupied, "SystemConfiguration preferences are currently locked; retry.")
        }
        defer { SCPreferencesUnlock(prefs) }
        SCPreferencesSynchronize(prefs)
        return try body(prefs)
    }

    private func activeServiceIDs(in prefs: SCPreferences) throws -> [String] {
        let services: [SCNetworkService]
        if let currentSet = SCNetworkSetCopyCurrent(prefs),
            let setServices = SCNetworkSetCopyServices(currentSet) as? [SCNetworkService]
        {
            services = setServices
        } else if let allServices = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] {
            services = allServices
        } else {
            throw fault(.io, "SCNetworkServiceCopyAll failed.")
        }

        return services.compactMap { service -> String? in
            guard SCNetworkServiceGetEnabled(service),
                let serviceID = SCNetworkServiceGetServiceID(service) as String?,
                Self.isEligibleService(service)
            else { return nil }
            return serviceID
        }
    }

    private static let excludedInterfaceTypes: Set<String> = [
        kSCNetworkInterfaceTypePPP as String,
        kSCNetworkInterfaceTypeIPSec as String,
        kSCNetworkInterfaceTypeL2TP as String,
        "PPTP",
        kSCNetworkInterfaceTypeBluetooth as String,
        "Bridge",
        kSCNetworkInterfaceTypeModem as String,
        kSCNetworkInterfaceTypeSerial as String,
        "VPN",
    ]

    static func shouldIncludeInterface(types: [String], bsdName: String?) -> Bool {
        for type in types where excludedInterfaceTypes.contains(type) {
            return false
        }
        if VirtualInterfaceFilter.isExcludedBSDName(bsdName) {
            return false
        }
        return true
    }

    private static func isEligibleService(_ service: SCNetworkService) -> Bool {
        var types: [String] = []
        var bsdName: String?
        var cursor = SCNetworkServiceGetInterface(service)
        while let iface = cursor {
            if let type = SCNetworkInterfaceGetInterfaceType(iface) as String? {
                types.append(type)
            }
            if bsdName == nil, let bsd = SCNetworkInterfaceGetBSDName(iface) as String? {
                bsdName = bsd
            }
            cursor = SCNetworkInterfaceGetInterface(iface)
        }
        return shouldIncludeInterface(types: types, bsdName: bsdName)
    }

    private func protocolEntry(serviceID: String, type: CFString, in prefs: SCPreferences) throws
        -> (proto: SCNetworkProtocol, values: [String: Any])
    {
        guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString),
            let proto = SCNetworkServiceCopyProtocol(service, type)
        else { throw fault(.notFound, "Network service \(serviceID) unavailable.") }
        let dict = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
        return (proto, dict)
    }

    private func commitAndApply(
        _ prefs: SCPreferences, _ kind: PreferenceKind, changed: Bool, baseline: inout Baseline?,
        committed: inout Bool
    ) throws {
        try commitAndApply(
            kind, changed: changed, baseline: &baseline, committed: &committed,
            commit: { SCPreferencesCommitChanges(prefs) }, apply: { SCPreferencesApplyChanges(prefs) })
    }

    func commitAndApply(
        _ kind: PreferenceKind, changed: Bool, baseline: inout Baseline?, committed: inout Bool,
        journal: Baseline? = nil, commit: () -> Bool, apply: () -> Bool,
        acknowledge: (inout Baseline) -> Void = { _ in }
    ) throws {
        let previous = baseline ?? Baseline()
        let pending = previous.pendingApply?.contains(kind) == true
        guard changed || pending else { return }
        var recorded = journal ?? previous
        recorded.pendingApply = (recorded.pendingApply ?? []).union([kind])
        if recorded != previous {
            try saveBaselineLocked(&baseline, recorded)
        }
        if changed && !commit() {
            if recorded != previous { try saveBaselineLocked(&baseline, previous) }
            throw fault(.io, "SCPreferencesCommitChanges failed.")
        }
        committed = true
        guard apply() else {
            throw CommittedNetworkSettingsError(
                fault: fault(.io, "SCPreferencesApplyChanges failed after commit."))
        }
        acknowledge(&recorded)
        recorded.pendingApply?.remove(kind)
        if recorded.pendingApply?.isEmpty == true { recorded.pendingApply = nil }
        do { try saveBaselineLocked(&baseline, recorded) } catch {
            throw CommittedNetworkSettingsError(
                fault: fault(.io, "Could not acknowledge applied preferences: \(error.localizedDescription)"))
        }
    }

    static func decodeProxyState(_ values: [String: Any]) -> SavedProxyState {
        func ep(_ en: CFString, _ host: CFString, _ port: CFString) -> HelperProxyEndpoint {
            HelperProxyEndpoint(
                enabled: (values[en as String] as? NSNumber)?.boolValue ?? false,
                host: values[host as String] as? String ?? "",
                port: (values[port as String] as? NSNumber)?.intValue ?? 0)
        }
        let rawPAC = values[kSCPropNetProxiesProxyAutoConfigURLString as String] as? String
        let autoDiscovery = (values[kSCPropNetProxiesProxyAutoDiscoveryEnable as String] as? NSNumber)?
            .boolValue
        let fields = HelperProxyFields(
            http: ep(kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort),
            https: ep(kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort),
            socks: ep(kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort),
            pacEnabled: (values[kSCPropNetProxiesProxyAutoConfigEnable as String] as? NSNumber)?.boolValue
                ?? false,
            pacURL: rawPAC.flatMap(URL.init(string:)),
            bypass: values[kSCPropNetProxiesExceptionsList as String] as? [String] ?? [])
        return SavedProxyState(fields: fields, rawPACURLString: rawPAC, autoDiscoveryEnabled: autoDiscovery)
    }

    static func encodeProxy(
        _ fields: HelperProxyFields,
        rawPACURLOverride: String?,
        autoDiscoveryOverride: Bool?,
        preserving original: [String: Any],
        preserveDisabledEndpoints: Bool = false
    ) -> [String: Any] {
        var values = original
        func set(_ ep: HelperProxyEndpoint, _ en: CFString, _ host: CFString, _ port: CFString) {
            values[en as String] = ep.enabled ? 1 : 0
            if ep.enabled || preserveDisabledEndpoints {
                values[host as String] = ep.host.isEmpty ? nil : ep.host
                values[port as String] = ep.port == 0 ? nil : ep.port
            } else {
                values[host as String] = nil
                values[port as String] = nil
            }
        }
        set(fields.http, kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort)
        set(
            fields.https, kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy,
            kSCPropNetProxiesHTTPSPort)
        set(
            fields.socks, kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy,
            kSCPropNetProxiesSOCKSPort)
        values[kSCPropNetProxiesProxyAutoConfigEnable as String] = fields.pacEnabled ? 1 : 0
        let pacString = rawPACURLOverride ?? fields.pacURL?.absoluteString
        values[kSCPropNetProxiesProxyAutoConfigURLString as String] =
            (pacString?.isEmpty == false) ? pacString : nil
        if let autoDiscoveryOverride {
            values[kSCPropNetProxiesProxyAutoDiscoveryEnable as String] = autoDiscoveryOverride ? 1 : 0
        } else {
            values[kSCPropNetProxiesProxyAutoDiscoveryEnable as String] = nil
        }
        values[kSCPropNetProxiesExceptionsList as String] = fields.bypass.isEmpty ? nil : fields.bypass
        return values
    }

    // MARK: - Secure Baseline Backup (O_NOFOLLOW + fstat uid==0 + 0600 + Corrupt Recovery)

    func loadBaseline() -> Baseline {
        withBaselineLock { cachedBaseline in
            if let cached = cachedBaseline { return cached }
            switch readBaselineOutcomeLocked() {
            case .missing:
                let empty = Baseline()
                cachedBaseline = empty
                return empty
            case .loaded(let decoded):
                cachedBaseline = decoded
                return decoded
            case .corruptRegularFile, .untrustedPath:
                return Baseline()
            }
        }
    }

    private func loadBaselineForMutationLocked(
        _ cachedBaseline: inout Baseline?,
        resetIfCorrupt: Bool
    ) throws -> Baseline {
        if let cached = cachedBaseline { return cached }
        switch readBaselineOutcomeLocked() {
        case .missing:
            let empty = Baseline()
            cachedBaseline = empty
            return empty
        case .loaded(let decoded):
            cachedBaseline = decoded
            return decoded
        case .corruptRegularFile(let reason):
            if resetIfCorrupt {
                try saveBaselineLocked(&cachedBaseline, Baseline())
                return Baseline()
            }
            throw fault(.recoveryBlocked, reason)
        case .untrustedPath(let reason):
            throw fault(.permissionDenied, reason)
        }
    }

    func saveBaseline(_ baseline: Baseline) throws {
        try withBaselineLock { cachedBaseline in
            try saveBaselineLocked(&cachedBaseline, baseline)
        }
    }

    private func saveBaselineLocked(_ cachedBaseline: inout Baseline?, _ baseline: Baseline) throws {
        if baseline.proxiesByService == nil && baseline.dnsByService == nil
            && baseline.pendingApply?.isEmpty != false
        {
            var st = stat()
            if lstat(baselineURL.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFREG,
                    (!requireRootOwnership || st.st_uid == 0)
                else {
                    throw fault(
                        .permissionDenied, "Refusing to unlink non-regular or untrusted baseline file.")
                }
                if Darwin.unlink(baselineURL.path) != 0 && errno != ENOENT {
                    throw fault(.io, "Failed to unlink baseline file (errno \(errno)).")
                }
            }
            cachedBaseline = Baseline()
            return
        }
        let dir = baselineURL.deletingLastPathComponent()
        try ensureSecureDirectory(dir)
        let data = try JSONEncoder().encode(baseline)
        guard data.count <= Self.maximumBaselineBytes else {
            throw fault(.io, "Network recovery baseline is too large.")
        }
        try writeSecureBaselineFile(data, in: dir)
        cachedBaseline = baseline
    }

    private static let maximumBaselineBytes = 1_048_576

    private func readBaselineOutcomeLocked() -> BaselineReadOutcome {
        switch SafeFileIO.readRegularFile(
            atPath: baselineURL.path,
            maxBytes: Self.maximumBaselineBytes,
            allowEmpty: false,
            requireRootOwnership: requireRootOwnership,
            forbidGroupOtherWrite: true)
        {
        case .failure(.missing):
            return .missing
        case .failure(.untrusted(let reason)):
            return .untrustedPath(reason)
        case .failure(.corruptOrOutOfBounds(let reason)):
            return .corruptRegularFile(reason)
        case .success(let data):
            guard let decoded = try? JSONDecoder().decode(Baseline.self, from: data) else {
                return .corruptRegularFile("Baseline file is corrupt or unreadable.")
            }
            return .loaded(decoded)
        }
    }

    private func ensureSecureDirectory(_ dir: URL) throws {
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR,
                (!requireRootOwnership || st.st_uid == 0),
                (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
            else {
                throw fault(
                    .permissionDenied, "Helper baseline directory failed ownership/symlink security check.")
            }
            return
        }
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw fault(.io, "Helper baseline directory could not be verified after creation.")
        }
    }

    private func writeSecureBaselineFile(_ data: Data, in dir: URL) throws {
        var targetStat = stat()
        if lstat(baselineURL.path, &targetStat) == 0 {
            guard (targetStat.st_mode & S_IFMT) == S_IFREG,
                (!requireRootOwnership || targetStat.st_uid == 0)
            else {
                throw fault(
                    .permissionDenied, "Refusing to overwrite non-regular or untrusted baseline file.")
            }
        }
        let tempPath = dir.appendingPathComponent(".baseline-\(UUID().uuidString).tmp").path
        let fd = Darwin.open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw fault(.io, "Failed to create baseline temp file (errno \(errno)).")
        }
        var closed = false
        defer {
            if !closed { Darwin.close(fd) }
        }
        do {
            try data.withUnsafeBytes { raw in
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw fault(.io, "Failed to write baseline temp file (errno \(errno)).")
                    }
                    written += n
                }
            }
            guard Darwin.fchmod(fd, 0o600) == 0 else {
                throw fault(.io, "Failed to set baseline temp file permissions (errno \(errno)).")
            }
            guard Darwin.fsync(fd) == 0 else {
                throw fault(.io, "Failed to fsync baseline temp file (errno \(errno)).")
            }
            closed = true
            guard Darwin.close(fd) == 0 else {
                throw fault(.io, "Failed to close baseline temp file (errno \(errno)).")
            }
            guard Darwin.rename(tempPath, baselineURL.path) == 0 else {
                throw fault(.io, "Failed to atomically replace baseline file (errno \(errno)).")
            }
        } catch {
            if !closed {
                Darwin.close(fd)
                closed = true
            }
            _ = Darwin.unlink(tempPath)
            throw error
        }
    }

    private func fault(_ code: HelperFaultCode, _ msg: String) -> HelperFault {
        HelperFault(code: code, stage: "network.preferences", message: msg)
    }
}
