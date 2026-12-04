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
    func clearSystemProxy() throws
    func setDNS(_ servers: [String]) throws
    func clearDNS() throws
}

/// SystemConfiguration adapter for reading/writing macOS proxy & DNS settings across active physical network services.
final class SystemConfigurationNetworkAdapter: HelperSystemNetworkAdapting, Sendable {
    struct Baseline: Codable, Equatable, Sendable {
        var proxiesByService: [String: HelperProxyFields]?
        var appliedProxiesByService: [String: HelperProxyFields]?
        var dnsByService: [String: [String]]?
        var appliedDNSByService: [String: [String]]?
        // Before a commit the preferences on disk may still contain the preceding override.
        var previousProxiesByService: [String: HelperProxyFields]?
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
        baselineURL: URL = URL(fileURLWithPath: HelperProductIdentity.networkBaselinePath),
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
            requireActiveService: true,
            validateCurrent: Self.validateManualProxyAvailability,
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
                    current: current, original: original, applied: applied, previous: previous)
            }, read: Self.decodeProxyState
        ) { existing in
            Self.encodeProxy(fields, preserving: existing)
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
        requireActiveService: Bool = false,
        validateCurrent: ([String: Any]) throws -> Void = { _ in },
        checkSkipped: (String, Value, Value, Value?) throws -> Void = { _, _, _, _ in },
        rebaseOriginal: (Value, Value, Value?, Value?) -> Value = { _, original, _, _ in original },
        read: ([String: Any]) -> Value, update: ([String: Any]) -> [String: Any]
    ) throws {
        try withBaselineLock { cached in
            let initial = try loadBaselineForMutationLocked(&cached)
            try withLockedPreferences { prefs in
                var journal = initial
                var originals = initial[keyPath: original] ?? [:]
                var appliedValues = initial[keyPath: applied] ?? [:]
                var preceding = initial[keyPath: previous] ?? [:]
                var confirmed = Set<String>()
                var changed = false
                let activeIDs = try activeServiceIDs(in: prefs)
                if requireActiveService, let active = SCDynamicStoreCopyProxies(nil) as? [String: Any] {
                    try validateCurrent(active)
                }
                for id in candidateServiceIDs(active: activeIDs, previouslyTracked: originals.keys) {
                    guard let entry = try? protocolEntry(serviceID: id, type: type, in: prefs),
                        !requireActiveService || SCNetworkProtocolGetEnabled(entry.proto)
                    else { continue }
                    try validateCurrent(entry.values)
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
                if requireActiveService && (activeIDs.isEmpty || !confirmed.isSuperset(of: activeIDs)) {
                    throw fault(
                        .resourceOccupied, "Could not apply the system proxy to the active network services.")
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

    static func validateManualProxyAvailability(_ values: [String: Any]) throws {
        let automaticConfig = (values[kSCPropNetProxiesProxyAutoConfigEnable as String] as? NSNumber)?
            .boolValue
        let automaticDiscovery = (values[kSCPropNetProxiesProxyAutoDiscoveryEnable as String] as? NSNumber)?
            .boolValue
        if automaticConfig == true || automaticDiscovery == true {
            throw HelperFault(
                code: .resourceOccupied, stage: "network.preferences",
                message:
                    "Turn off automatic proxy configuration and discovery in System Settings, then retry.")
        }
    }

    private static func hasSameProxyRouting(_ lhs: HelperProxyFields, _ rhs: HelperProxyFields) -> Bool {
        lhs.http == rhs.http && lhs.https == rhs.https && lhs.socks == rhs.socks
    }

    static func skippedProxyNeedsUpdate(
        _ current: HelperProxyFields, target: HelperProxyFields, last: HelperProxyFields,
        previous: HelperProxyFields?
    ) -> Bool {
        let bypassNeedsUpdate =
            current.bypass != target.bypass
            && (current.bypass == last.bypass || current.bypass == previous?.bypass)
        for key in [\HelperProxyFields.http, \.https, \.socks] {
            let live = current[keyPath: key]
            if live.enabled, live != target[keyPath: key] || bypassNeedsUpdate,
                live == last[keyPath: key] || live == previous?[keyPath: key]
            {
                return true
            }
        }
        return false
    }

    static func restoredProxy(
        current: HelperProxyFields, original: HelperProxyFields, applied: HelperProxyFields?,
        previous: HelperProxyFields? = nil
    ) -> HelperProxyFields {
        var restored = current
        func owned<T: Equatable>(_ key: KeyPath<HelperProxyFields, T>) -> Bool {
            applied.map { current[keyPath: key] == $0[keyPath: key] } == true
                || previous.map { current[keyPath: key] == $0[keyPath: key] } == true
        }
        if owned(\.http) { restored.http = original.http }
        if owned(\.https) { restored.https = original.https }
        if owned(\.socks) { restored.socks = original.socks }
        if owned(\.bypass) { restored.bypass = original.bypass }
        return restored
    }

    static func shouldRestoreDNS(
        current: [String], original: [String], applied: [String]?, previous: [String]? = nil
    ) -> Bool {
        current != original && (current == applied || current == previous)
    }

    func clearSystemProxy() throws {
        try withBaselineLock { cachedBaseline in
            var baseline = try loadBaselineForMutationLocked(&cachedBaseline)
            guard let saved = baseline.proxiesByService else {
                guard baseline.pendingApply?.contains(.proxy) == true else { return }
                try withLockedPreferences { prefs in
                    var committed = false
                    try commitAndApply(
                        prefs, .proxy, changed: false, baseline: &cachedBaseline, committed: &committed)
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
                        applied: remainingApplied[id], previous: baseline.previousProxiesByService?[id])
                    if currentDecoded == target {
                        remaining.removeValue(forKey: id)
                        remainingApplied.removeValue(forKey: id)
                        continue
                    }
                    let restored = Self.encodeProxy(
                        target, preserving: entry.values, preserveDisabledEndpoints: true)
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

    func clearDNS() throws {
        try withBaselineLock { cachedBaseline in
            var baseline = try loadBaselineForMutationLocked(&cachedBaseline)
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

    static func decodeProxyState(_ values: [String: Any]) -> HelperProxyFields {
        func ep(_ en: CFString, _ host: CFString, _ port: CFString) -> HelperProxyEndpoint {
            HelperProxyEndpoint(
                enabled: (values[en as String] as? NSNumber)?.boolValue ?? false,
                host: values[host as String] as? String ?? "",
                port: (values[port as String] as? NSNumber)?.intValue ?? 0)
        }
        return HelperProxyFields(
            http: ep(kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort),
            https: ep(kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort),
            socks: ep(kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort),
            bypass: values[kSCPropNetProxiesExceptionsList as String] as? [String] ?? [])
    }

    static func encodeProxy(
        _ fields: HelperProxyFields, preserving original: [String: Any],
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
        values[kSCPropNetProxiesExceptionsList as String] = fields.bypass.isEmpty ? nil : fields.bypass
        return values
    }

    // MARK: - Secure Baseline Backup (O_NOFOLLOW + fstat uid==0 + 0600)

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
        _ cachedBaseline: inout Baseline?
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
