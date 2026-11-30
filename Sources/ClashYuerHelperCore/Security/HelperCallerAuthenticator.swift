import ClashYuerHelperProtocol
import Darwin
import Foundation
import Security
import Synchronization

/// Validates incoming XPC connections to ClashYuerHelper using kernel audit-token enforcement
/// (`NSXPCConnection.setCodeSigningRequirement`, immune to PID reuse / execve races) plus dynamic
/// `CS_VALID` + Hardened Runtime verification across both signed and local admin-authorized builds (`[1.2]`).
final class HelperCallerAuthenticator: Sendable {
    enum Mode: Equatable, Sendable {
        case developerID(team: String, requirement: String)
        case appleDevelopment(team: String, requirement: String)
        case localAuthorized
        case misconfigured(String)
    }

    private struct LocalCDHashCache: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t
        let cdHash: String
    }

    static let developerIDLeafOID = "field.1.2.840.113635.100.6.1.13"
    static let appleDevelopmentLeafOID = "field.1.2.840.113635.100.6.1.2"
    static let disallowGetTaskAllowClause =
        "!(entitlement[\"com.apple.security.get-task-allow\"] exists)"
    private static let localClientCDHashPath =
        "/Library/Application Support/ClashYuerHelper/local-client-cdhash"

    private struct VerifiedPeerCache: Equatable, Sendable {
        let pid: pid_t
        let uniqueStamp: UInt64
        let requirement: String
    }

    private struct CachedRequirement: @unchecked Sendable {
        let expression: String
        let secRequirement: SecRequirement
    }

    let mode: Mode
    private let cdHashPath: String
    private let requireRootOwnership: Bool
    private let verifyPeerRuntime: Bool
    private let cache = Mutex<
        (cdHash: LocalCDHashCache?, requirement: CachedRequirement?, peer: VerifiedPeerCache?)
    >((nil, nil, nil))

    init(
        cdHashPath: String = HelperCallerAuthenticator.localClientCDHashPath,
        requireRootOwnership: Bool = true,
        verifyPeerRuntime: Bool? = nil
    ) {
        self.cdHashPath = cdHashPath
        self.requireRootOwnership = requireRootOwnership
        self.verifyPeerRuntime = verifyPeerRuntime ?? requireRootOwnership
        self.mode = Self.detectSelfMode()
    }

    init(
        mode: Mode,
        cdHashPath: String = HelperCallerAuthenticator.localClientCDHashPath,
        requireRootOwnership: Bool = true,
        verifyPeerRuntime: Bool? = nil
    ) {
        self.mode = mode
        self.cdHashPath = cdHashPath
        self.requireRootOwnership = requireRootOwnership
        self.verifyPeerRuntime = verifyPeerRuntime ?? requireRootOwnership
    }

    static func developerIDRequirement(
        clientIdentifier: String = HelperProductIdentity.clientIdentifier, team: String
    ) -> String {
        "anchor apple generic and identifier \"\(clientIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[\(developerIDLeafOID)] exists and \(disallowGetTaskAllowClause)"
    }

    static func appleDevelopmentRequirement(
        clientIdentifier: String = HelperProductIdentity.clientIdentifier, team: String
    ) -> String {
        "anchor apple generic and identifier \"\(clientIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[\(appleDevelopmentLeafOID)] exists and \(disallowGetTaskAllowClause)"
    }

    static func localRequirement(
        clientIdentifier: String = HelperProductIdentity.clientIdentifier, cdHash: String
    ) -> String {
        "identifier \"\(clientIdentifier)\" and cdhash H\"\(cdHash)\" and \(disallowGetTaskAllowClause)"
    }

    private static func hasLeafOID(_ oid: String, in staticCode: SecStaticCode) -> Bool {
        var req: SecRequirement?
        let expr = "anchor apple generic and certificate leaf[\(oid)] exists" as CFString
        guard SecRequirementCreateWithString(expr, [], &req) == errSecSuccess, let req else {
            return false
        }
        return SecStaticCodeCheckValidity(staticCode, [], req) == errSecSuccess
    }

    private static func detectSelfMode() -> Mode {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let values = info as? [String: Any]
        else {
            return .misconfigured("Helper could not inspect its own code signature.")
        }

        let flags = (values[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isAdhoc = (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let hasRuntime = (flags & SecCodeSignatureFlags.runtime.rawValue) != 0
        let team = values[kSecCodeInfoTeamIdentifier as String] as? String

        if isAdhoc && (team == nil || team?.isEmpty == true) {
            guard hasRuntime else {
                return .misconfigured(
                    "Local Helper must be signed with Hardened Runtime (--options runtime).")
            }
            return .localAuthorized
        }

        guard SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
            hasRuntime,
            let team, team.count == 10
        else {
            return .misconfigured(
                "Signed Helper failed strict self-validation, Team ID, or Hardened Runtime check.")
        }

        if hasLeafOID(developerIDLeafOID, in: staticCode) {
            return .developerID(team: team, requirement: developerIDRequirement(team: team))
        }
        if hasLeafOID(appleDevelopmentLeafOID, in: staticCode) {
            return .appleDevelopment(team: team, requirement: appleDevelopmentRequirement(team: team))
        }
        return .misconfigured("Signed Helper lacks a recognized Developer ID or Apple Development leaf OID.")
    }

    func resolveRequirement() throws -> String {
        switch mode {
        case .developerID(_, let requirement), .appleDevelopment(_, let requirement):
            return requirement
        case .localAuthorized:
            guard let expectedCDHash = loadCachedTrustedCDHash() else {
                throw HelperFault(
                    code: .unconfiguredSigning, stage: "auth",
                    message: "Helper local client trust manifest is missing or untrusted.")
            }
            return Self.localRequirement(cdHash: expectedCDHash)
        case .misconfigured(let reason):
            throw HelperFault(code: .unconfiguredSigning, stage: "auth", message: reason)
        }
    }

    func verify(_ connection: NSXPCConnection) throws {
        let requirement = try resolveRequirement()
        let secRequirement: SecRequirement
        if let cached = cache.withLock({ $0.requirement }), cached.expression == requirement {
            secRequirement = cached.secRequirement
        } else {
            var created: SecRequirement?
            guard SecRequirementCreateWithString(requirement as CFString, [], &created) == errSecSuccess,
                let created
            else {
                throw HelperFault(
                    code: .unconfiguredSigning, stage: "auth",
                    message: "Invalid XPC code-signing requirement.")
            }
            cache.withLock {
                $0.requirement = CachedRequirement(expression: requirement, secRequirement: created)
            }
            secRequirement = created
        }
        // Arm kernel audit-token enforcement immediately on the XPC connection before inspecting flags.
        connection.setCodeSigningRequirement(requirement)
        let peerPID = connection.processIdentifier
        switch mode {
        case .developerID, .appleDevelopment:
            try verifyPeerHardenedRuntimeCached(
                pid: peerPID, requirementText: requirement, expectedRequirement: secRequirement)
        case .localAuthorized:
            if verifyPeerRuntime {
                try verifyPeerHardenedRuntimeCached(
                    pid: peerPID, requirementText: requirement, expectedRequirement: secRequirement)
            }
        case .misconfigured:
            break
        }
    }

    private static func processStartStamp(pid: pid_t) -> UInt64? {
        guard pid > 1 else { return nil }
        var rusage = rusage_info_v0()
        let ok = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V0, rebound) == 0
            }
        }
        if ok, rusage.ri_proc_start_abstime != 0 {
            return rusage.ri_proc_start_abstime
        }
        var bsdInfo = proc_bsdinfo()
        let infoSize = proc_pidinfo(
            pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard infoSize == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
        let stamp = (bsdInfo.pbi_start_tvsec &* 1_000_000) &+ bsdInfo.pbi_start_tvusec
        return stamp == 0 ? nil : stamp
    }

    private func verifyPeerHardenedRuntimeCached(
        pid: pid_t,
        requirementText: String,
        expectedRequirement: SecRequirement
    ) throws {
        let preStamp = Self.processStartStamp(pid: pid)
        if let preStamp,
            let hit = cache.withLock({ $0.peer }),
            hit.pid == pid,
            hit.uniqueStamp == preStamp,
            hit.requirement == requirementText
        {
            return
        }
        try Self.verifyPeerHardenedRuntime(pid: pid, expectedRequirement: expectedRequirement)
        if let preStamp, Self.processStartStamp(pid: pid) == preStamp {
            cache.withLock {
                $0.peer = VerifiedPeerCache(
                    pid: pid, uniqueStamp: preStamp, requirement: requirementText)
            }
        }
    }

    /// Ensures connecting XPC peers pass strict code validity against `expectedRequirement`, run with
    /// Hardened Runtime (`CS_RUNTIME`), and do not carry `com.apple.security.get-task-allow` injection rights.
    private static func verifyPeerHardenedRuntime(
        pid: pid_t,
        expectedRequirement: SecRequirement
    ) throws {
        guard pid > 1 else {
            throw HelperFault(code: .unauthenticated, stage: "auth", message: "Invalid XPC peer PID.")
        }
        var guest: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        let attrs = [kSecGuestAttributePid: pid] as CFDictionary
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guest) == errSecSuccess, let guest,
            SecCodeCheckValidity(guest, SecCSFlags(rawValue: kSecCSStrictValidate), expectedRequirement)
                == errSecSuccess,
            SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(staticCode, infoFlags, &info) == errSecSuccess,
            let values = info as? [String: Any]
        else {
            throw HelperFault(
                code: .unauthenticated, stage: "auth",
                message: "XPC peer failed dynamic code signature validity check.")
        }
        let flags = (values[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        guard (flags & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
            throw HelperFault(
                code: .unauthenticated, stage: "auth",
                message: "XPC peer must have Hardened Runtime enabled.")
        }
        if let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
            (entitlements["com.apple.security.get-task-allow"] as? Bool) == true
        {
            throw HelperFault(
                code: .unauthenticated, stage: "auth",
                message: "Refusing XPC peer with com.apple.security.get-task-allow entitlement.")
        }
    }

    private func loadCachedTrustedCDHash() -> String? {
        var st = stat()
        if lstat(cdHashPath, &st) == 0,
            (st.st_mode & S_IFMT) == S_IFREG,
            (!requireRootOwnership || st.st_uid == 0),
            (st.st_mode & (S_IWGRP | S_IWOTH)) == 0,
            let hit = cache.withLock({ $0.cdHash }),
            hit.dev == st.st_dev,
            hit.ino == st.st_ino,
            hit.mtimeSec == st.st_mtimespec.tv_sec,
            hit.mtimeNsec == st.st_mtimespec.tv_nsec,
            hit.size == st.st_size
        {
            return hit.cdHash
        }
        guard
            case .success(let (data, fdStat)) = SafeFileIO.readRegularFileWithStat(
                atPath: cdHashPath,
                maxBytes: 1024,
                allowEmpty: false,
                requireRootOwnership: requireRootOwnership,
                forbidGroupOtherWrite: true),
            let raw = String(data: data, encoding: .utf8)
        else {
            cache.withLock { $0.cdHash = nil }
            return nil
        }
        let loaded = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard loaded.count == 40, loaded.allSatisfy(\.isHexDigit) else {
            cache.withLock { $0.cdHash = nil }
            return nil
        }
        let entry = LocalCDHashCache(
            dev: fdStat.st_dev,
            ino: fdStat.st_ino,
            mtimeSec: fdStat.st_mtimespec.tv_sec,
            mtimeNsec: fdStat.st_mtimespec.tv_nsec,
            size: fdStat.st_size,
            cdHash: loaded)
        cache.withLock { $0.cdHash = entry }
        return loaded
    }

    /// Reads the authorized client CDHash using `O_NOFOLLOW` + `fstat` so symlink/TOCTOU swaps cannot bypass root ownership.
    static func loadTrustedCDHash(path: String, requireRootOwnership: Bool = true) -> String? {
        guard
            let trimmed = SafeFileIO.readTrimmedUTF8(
                atPath: path,
                maxBytes: 1024,
                requireRootOwnership: requireRootOwnership,
                forbidGroupOtherWrite: true),
            trimmed.count == 40,
            trimmed.allSatisfy(\.isHexDigit)
        else { return nil }
        return trimmed
    }
}
