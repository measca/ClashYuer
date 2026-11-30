import ClashYuerHelperProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import zlib

public struct MihomoDriver: Sendable {
    public static let repository = "MetaCubeX/mihomo"
    public static let latestReleaseURL = URL(
        string: "https://api.github.com/repos/\(repository)/releases/latest")!

    public let id = "mihomo"
    public let displayName = "Mihomo"

    public init() {}

    // MARK: - Compile & Bounded Preview

    public func compile(_ input: CoreCompileInput) throws -> CompiledCoreConfig {
        let effective = try buildEffectiveMapping(input)
        let serialized = try YAMLCodec.serializeDocument(
            effective.mapping,
            estimatedBytes: max(4096, input.subscriptionYAML.utf8.count))
        let tunSection: YAMLMapping? = if case .mapping(let t) = effective.mapping["tun"] { t } else { nil }
        let endpoint = CoreControllerEndpoint(
            host: "127.0.0.1",
            port: input.settings.controller.port,
            secret: input.settings.controller.secret)
        return CompiledCoreConfig(
            yaml: serialized.yaml,
            sha256: serialized.sha256,
            hotPatchBaseSHA256: serialized.hotPatchBaseSHA256,
            effectiveMode: effective.effectiveMode,
            effectiveLogLevel: effective.effectiveLogLevel,
            tunEnabled: effective.tunEnabled,
            autoDNSAllowed: effective.autoDNSAllowed,
            tunPlan: effective.tunPlan,
            tunDNSServers: effective.tunDNSServers,
            tunSection: tunSection,
            providerPaths: effective.providerPaths,
            controllerEndpoint: endpoint,
            controllerAllowLAN: input.settings.controller.allowLAN,
            listeners: effective.listeners)
    }

    public func compilePreview(
        _ input: CoreCompileInput,
        maxPreviewBytes: Int
    ) throws -> (yaml: String, truncated: Bool) {
        let effective = try buildEffectiveMapping(input)
        return try YAMLCodec.serializePreview(effective.mapping, maxPreviewBytes: maxPreviewBytes)
    }

    private struct EffectiveMappingResult {
        let mapping: YAMLMapping
        let effectiveMode: CoreMode
        let effectiveLogLevel: LogLevel
        let tunEnabled: Bool
        let autoDNSAllowed: Bool
        let tunPlan: HelperTunNetworkPlan?
        let tunDNSServers: [String]
        let providerPaths: [String: String]
        let listeners: ListenerSettings
    }

    /// Priority order:
    /// 1. Subscription base YAML
    /// 2. AppSettings UI fields (ports, proxy flags, mode, TUN settings, GEO settings, `store-selected: true`)
    /// 3. User Overrides (Global -> Subscription -> Inline)
    /// 4. Host IPC/Security seal (`external-controller`, `secret`, CORS, TUN FD/IP ownership, provider paths)
    private func buildEffectiveMapping(_ input: CoreCompileInput) throws -> EffectiveMappingResult {
        var mapping = try input.preparsedSubscription ?? YAMLCodec.parseMapping(input.subscriptionYAML)

        let s = input.settings
        let l = s.proxy.listeners
        mapping["mixed-port"] = .scalar(.integer(Int64(l.mixed.enabled ? l.mixed.number : 0)))
        mapping["port"] = .scalar(.integer(Int64(l.http.enabled ? l.http.number : 0)))
        mapping["socks-port"] = .scalar(.integer(Int64(l.socks.enabled ? l.socks.number : 0)))
        mapping["redir-port"] = .scalar(.integer(0))
        mapping["tproxy-port"] = .scalar(.integer(0))
        mapping["allow-lan"] = .scalar(.boolean(s.proxy.allowLAN))
        mapping["ipv6"] = .scalar(.boolean(s.proxy.ipv6))
        mapping["tcp-concurrent"] = .scalar(.boolean(s.proxy.tcpConcurrent))
        mapping["log-level"] = .scalar(.string(s.proxy.logLevel.rawValue))
        mapping["mode"] = .scalar(.string((input.modeOverride ?? s.mode).rawValue))

        let tunEnabled = s.tunEnabled
        var baseTun: YAMLMapping = if case .mapping(let m) = mapping["tun"] { m } else { [:] }
        baseTun.removeValue(forKey: "file-descriptor")
        baseTun["enable"] = .scalar(.boolean(tunEnabled))
        baseTun["stack"] = .scalar(.string(s.tun.stack.rawValue))
        let trimmedDevice = s.tun.device.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDevice.isEmpty {
            baseTun.removeValue(forKey: "device")
        } else {
            baseTun["device"] = .scalar(.string(trimmedDevice))
        }
        baseTun["mtu"] = .scalar(.integer(Int64(s.tun.mtu)))
        baseTun["strict-route"] = .scalar(.boolean(s.tun.strictRoute))
        baseTun["auto-route"] = .scalar(.boolean(s.tun.autoRoute))
        baseTun["auto-detect-interface"] = .scalar(.boolean(s.tun.autoDetectInterface))
        baseTun["dns-hijack"] = .sequence(s.tun.dnsHijack.map { .scalar(.string($0)) })
        if !s.tun.routeExclude.isEmpty {
            var existingExcludes: [String] = []
            if case .sequence(let seq) = baseTun["route-exclude-address"] {
                existingExcludes = seq.compactMap {
                    if case .scalar(.string(let v)) = $0 { return v }
                    return nil
                }
            }
            var seen = Set<String>()
            let merged = (existingExcludes + s.tun.routeExclude).filter { seen.insert($0).inserted }
            baseTun["route-exclude-address"] = .sequence(merged.map { .scalar(.string($0)) })
        }
        mapping["tun"] = .mapping(baseTun)

        mapping["geodata-mode"] = .scalar(.boolean(s.geo.datMode))
        mapping["geo-auto-update"] = .scalar(.boolean(s.geo.autoUpdate))
        mapping["geo-update-interval"] = .scalar(.integer(Int64(s.geo.intervalHours)))
        mapping["geox-url"] = .mapping([
            "geoip": .scalar(.string(s.geo.geoIPURL.absoluteString)),
            "geosite": .scalar(.string(s.geo.geoSiteURL.absoluteString)),
            "mmdb": .scalar(.string(s.geo.mmdbURL.absoluteString)),
            "asn": .scalar(.string(s.geo.asnURL.absoluteString)),
        ])

        var profile: YAMLMapping = if case .mapping(let m) = mapping["profile"] { m } else { [:] }
        if profile["store-selected"] == nil {
            profile["store-selected"] = .scalar(.boolean(true))
        }
        mapping["profile"] = .mapping(profile)

        // Layer 3: User Overrides (Global -> Subscription -> Inline)
        var parsedOverlays: [YAMLMapping] = []
        for overlayText in input.overrideYAMLs {
            if overlayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let parsed = try YAMLCodec.parseOptionalMapping(overlayText)
            if !parsed.isEmpty { parsedOverlays.append(parsed) }
        }
        if !parsedOverlays.isEmpty {
            mapping = YAMLCodec.merge(mapping, overlays: parsedOverlays)
        }
        if let modeOverride = input.modeOverride {
            mapping["mode"] = .scalar(.string(modeOverride.rawValue))
        }

        let effectiveMode: CoreMode = {
            if case .scalar(.string(let raw)) = mapping["mode"],
                let parsed = CoreMode(rawValue: raw.lowercased())
            {
                return parsed
            }
            return input.modeOverride ?? s.mode
        }()
        let effectiveLogLevel: LogLevel = {
            if case .scalar(.string(let raw)) = mapping["log-level"],
                let parsed = LogLevel(rawValue: raw.lowercased())
            {
                return parsed
            }
            return s.proxy.logLevel
        }()

        // Layer 4: Host IPC/Security & TUN ownership seal
        var tun: YAMLMapping = if case .mapping(let m) = mapping["tun"] { m } else { [:] }
        tun.removeValue(forKey: "file-descriptor")
        tun["enable"] = .scalar(.boolean(tunEnabled))
        if !tunEnabled {
            tun.removeValue(forKey: "device")
            tun.removeValue(forKey: "inet4-address")
            tun.removeValue(forKey: "inet6-address")
        }
        mapping["tun"] = .mapping(tun)

        if tunEnabled {
            var dns: YAMLMapping = if case .mapping(let m) = mapping["dns"] { m } else { [:] }
            dns["enable"] = .scalar(.boolean(true))
            mapping["dns"] = .mapping(dns)
        }

        let ipv6Available =
            tunEnabled ? (input.ipv6Available ?? MihomoTunIPv6.available()) : false
        let tunArtifacts: MihomoTunPlanBuilder.ResolvedTunArtifacts?
        if tunEnabled {
            guard
                let built = MihomoTunPlanBuilder.buildArtifacts(
                    from: mapping, ipv6Available: ipv6Available)
            else {
                throw AppError.invalidInput(
                    "Unable to build TUN network plan for current settings (check MTU / fake-ip-range / routes)."
                )
            }
            tunArtifacts = built
        } else {
            tunArtifacts = nil
        }
        if let tunArtifacts {
            tun["inet4-address"] = .sequence([.scalar(.string(tunArtifacts.inet4CIDR))])
            if !tunArtifacts.inet6CIDRs.isEmpty {
                tun["inet6-address"] = .sequence(tunArtifacts.inet6CIDRs.map { .scalar(.string($0)) })
            } else {
                tun.removeValue(forKey: "inet6-address")
            }
            mapping["tun"] = .mapping(tun)
        }

        let dnsEnabled: Bool =
            if case .mapping(let d) = mapping["dns"] {
                d["enable"] == .scalar(.boolean(true))
            } else { false }
        let effectiveAutoRoute: Bool =
            if case .scalar(.boolean(let ar)) = tun["auto-route"] {
                ar
            } else { s.tun.autoRoute }
        let effectiveDNSHijack: [String] = {
            if case .sequence(let items) = tun["dns-hijack"] {
                return items.compactMap { if case .scalar(.string(let str)) = $0 { str } else { nil } }
            }
            return s.tun.dnsHijack
        }()

        let candidateDNSServers = tunArtifacts?.autoDNSServers ?? []
        let hijackedDNSServers = candidateDNSServers.filter { server in
            Self.isDNSServerHijacked(server, by: effectiveDNSHijack)
        }
        let autoDNSAllowed =
            tunEnabled && dnsEnabled && effectiveAutoRoute && !hijackedDNSServers.isEmpty

        let host = s.controller.allowLAN ? "0.0.0.0" : "127.0.0.1"
        mapping["external-controller"] = .scalar(.string("\(host):\(s.controller.port)"))
        if !s.controller.secret.isEmpty {
            mapping["secret"] = .scalar(.string(s.controller.secret))
        } else {
            mapping.removeValue(forKey: "secret")
        }
        mapping["external-controller-cors"] = .mapping([
            "allow-origins": .sequence(s.controller.allowedOrigins.map { .scalar(.string($0)) })
        ])
        for key in [
            "external-controller-unix",
            "external-controller-pipe",
            "external-controller-tls",
            "external-ui",
            "external-ui-url",
            "external-ui-name",
            "external-doh-server",
            "listeners",
        ] {
            mapping.removeValue(forKey: key)
        }

        var providerPaths: [String: String] = [:]
        for section in ["proxy-providers", "rule-providers"] {
            guard case .mapping(var providers) = mapping[section] else { continue }
            for name in providers.keys.sorted() {
                guard case .mapping(var provider) = providers[name] else { continue }
                let ext: String = {
                    if case .scalar(.string(let fmt)) = provider["format"] {
                        switch fmt.lowercased() {
                        case "mrs": return "mrs"
                        case "text": return "txt"
                        default: break
                        }
                    }
                    return "yaml"
                }()
                if case .scalar(.string(let providerType)) = provider["type"],
                    providerType.lowercased() == "http"
                {
                    let urlKey: String =
                        if case .scalar(.string(let u)) = provider["url"] { u } else { "" }
                    let hash = AppStorage.sha256Hex(Data("\(urlKey)|\(name)".utf8))
                    let relPath = "providers/\(section)/\(hash).\(ext)"
                    provider["path"] = .scalar(.string(relPath))
                    providers[name] = .mapping(provider)
                    providerPaths["\(section)|\(name)"] = relPath
                } else if case .scalar(.string(let rawPath)) = provider["path"], !rawPath.isEmpty {
                    if let safeRel = Self.sanitizedRelativeProviderPath(rawPath) {
                        provider["path"] = .scalar(.string(safeRel))
                        providers[name] = .mapping(provider)
                        providerPaths["\(section)|\(name)"] = safeRel
                    } else {
                        let hash = AppStorage.sha256Hex(Data("file|\(rawPath)|\(name)".utf8))
                        let quarantined = "providers/\(section)/sandboxed-\(hash).\(ext)"
                        provider["path"] = .scalar(.string(quarantined))
                        providers[name] = .mapping(provider)
                        providerPaths["\(section)|\(name)"] = quarantined
                    }
                }
            }
            mapping[section] = .mapping(providers)
        }

        // If an Override explicitly set `mixed-port: null` (removing the key we seeded at Layer 2),
        // treat that listener as disabled (`0`) rather than reverting to `fallback` (`[2.8]`).
        func resolvedListener(_ key: String, fallback: ListenerPort) throws -> ListenerPort {
            guard let val = mapping[key] else {
                mapping[key] = .scalar(.integer(0))
                return ListenerPort(number: fallback.number, enabled: false)
            }
            if case .scalar(.null) = val {
                mapping[key] = .scalar(.integer(0))
                return ListenerPort(number: fallback.number, enabled: false)
            }
            guard case .scalar(.integer(let num)) = val else {
                throw AppError.invalidInput("Invalid '\(key)' override: expected an integer port.")
            }
            if num == 0 {
                return ListenerPort(number: fallback.number, enabled: false)
            }
            guard (1...65535).contains(num) else {
                throw AppError.invalidInput("Invalid '\(key)' port \(num): must be between 1 and 65535.")
            }
            return ListenerPort(number: Int(num), enabled: true)
        }
        let effectiveListeners = ListenerSettings(
            mixed: try resolvedListener("mixed-port", fallback: l.mixed),
            http: try resolvedListener("port", fallback: l.http),
            socks: try resolvedListener("socks-port", fallback: l.socks))
        mapping["redir-port"] = .scalar(.integer(0))
        mapping["tproxy-port"] = .scalar(.integer(0))

        var usedPorts: [Int: String] = [s.controller.port: "external-controller"]
        for (label, port) in [
            ("mixed-port", effectiveListeners.mixed),
            ("port", effectiveListeners.http),
            ("socks-port", effectiveListeners.socks),
        ] where port.enabled {
            if let existing = usedPorts[port.number] {
                throw AppError.invalidInput(
                    "Port \(port.number) conflicts between \(existing) and \(label) after applying overrides."
                )
            }
            usedPorts[port.number] = label
        }

        return EffectiveMappingResult(
            mapping: mapping,
            effectiveMode: effectiveMode,
            effectiveLogLevel: effectiveLogLevel,
            tunEnabled: tunEnabled,
            autoDNSAllowed: autoDNSAllowed,
            tunPlan: tunArtifacts?.plan,
            tunDNSServers: hijackedDNSServers,
            providerPaths: providerPaths,
            listeners: effectiveListeners)
    }

    /// Checks whether `dns-hijack` intercepts UDP port 53 for `server` across IPv4/IPv6 literals, portless rules, and CIDRs.
    static func isDNSServerHijacked(_ server: String, by hijackRules: [String]) -> Bool {
        let parsedV4 = TunIPv4.parse(server)
        let parsedV6 = parsedV4 == nil ? TunIPv6Address(server) : nil
        let isIPv6 = parsedV6 != nil || server.contains(":")

        return hijackRules.contains { raw in
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.hasPrefix("tcp://") else { return false }
            let stripped =
                normalized.hasPrefix("udp://")
                ? String(normalized.dropFirst("udp://".count))
                : normalized
            if stripped == "any" || stripped == "any:53" || stripped == ":53" {
                return true
            }
            if !isIPv6 && (stripped == "0.0.0.0" || stripped == "0.0.0.0:53") {
                return true
            }
            if isIPv6 && (stripped == "::" || stripped == "[::]" || stripped == "[::]:53") {
                return true
            }

            let hostPart: String
            if stripped.hasPrefix("[") {
                guard let closeIdx = stripped.firstIndex(of: "]") else { return false }
                let portSuffix = stripped[stripped.index(after: closeIdx)...]
                guard portSuffix.isEmpty || portSuffix == ":53" else { return false }
                hostPart = String(stripped[stripped.index(after: stripped.startIndex)..<closeIdx])
            } else if !isIPv6, let colonIdx = stripped.lastIndex(of: ":") {
                let portSuffix = stripped[colonIdx...]
                guard portSuffix == ":53" else { return false }
                hostPart = String(stripped[..<colonIdx])
            } else {
                hostPart = stripped
            }

            if let target4 = parsedV4 {
                if let ruleIP4 = TunIPv4.parse(hostPart) {
                    return ruleIP4 == target4
                }
                if let ruleCIDR4 = MihomoTunPrefix<UInt32>(hostPart, address: TunIPv4.parse) {
                    return ruleCIDR4.contains(target4)
                }
                return false
            }
            if let target6 = parsedV6 {
                if let ruleIP6 = TunIPv6Address(hostPart) {
                    return ruleIP6.value == target6.value
                }
                if let ruleCIDR6 = MihomoTunIPv6.Prefix(hostPart, address: MihomoTunIPv6.address) {
                    return ruleCIDR6.contains(target6.value)
                }
                return false
            }
            return hostPart == server.lowercased()
        }
    }

    public static func sanitizedRelativeProviderPath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.hasPrefix("/"),
            !trimmed.hasPrefix("~"),
            !trimmed.contains("\0")
        else { return nil }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var normalized: [String] = []
        for part in components {
            if part.isEmpty || part == "." { continue }
            if part == ".." { return nil }
            normalized.append(part)
        }
        guard !normalized.isEmpty else { return nil }
        return normalized.joined(separator: "/")
    }

    // MARK: - Launch, Validation, Version Probe

    public func validate(binaryURL: URL, configURL: URL, workDir: URL) async throws {
        let result = try await runShortTool(
            executable: binaryURL,
            arguments: ["-t", "-d", workDir.path, "-f", configURL.path],
            workDir: workDir)
        if result.exitCode != 0 {
            let detail = Self.extractValidationError(from: result.output)
            throw AppError.coreValidationFailed(detail.isEmpty ? "Mihomo config validation failed." : detail)
        }
    }

    /// Extracts actionable error diagnostics from `mihomo -t` output, stripping leading `level=info`
    /// startup lines and the trailing `configuration file ... test failed` summary line.
    public static func extractValidationError(from rawOutput: String) -> String {
        let lines =
            rawOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }

        var errorMessages: [String] = []
        var plainLines: [String] = []

        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("configuration file ") && lower.hasSuffix(" test failed") {
                continue
            }
            if let level = parseLogrusLevel(from: line) {
                switch level {
                case "error", "fatal", "panic":
                    let msg = extractLogrusMessage(from: line)
                    if !msg.isEmpty {
                        errorMessages.append(msg)
                    }
                default:
                    continue
                }
            } else {
                plainLines.append(line)
            }
        }

        if !errorMessages.isEmpty {
            let combined = errorMessages + plainLines
            return combined.joined(separator: "\n")
        }
        if !plainLines.isEmpty {
            return plainLines.suffix(4).joined(separator: "\n")
        }
        return lines.last ?? ""
    }

    private static func parseLogrusLevel(from line: String) -> String? {
        guard line.hasPrefix("time=") || line.hasPrefix("level=") else { return nil }
        guard let range = line.range(of: "level=") else { return nil }
        let rest = line[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace }
        guard !token.isEmpty else { return nil }
        return token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
    }

    private static func extractLogrusMessage(from line: String) -> String {
        guard let msgRange = line.range(of: "msg=") else { return line }
        let after = line[msgRange.upperBound...]
        guard after.first == "\"" else {
            return String(after).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var result = ""
        var index = after.index(after: after.startIndex)
        var escaped = false
        while index < after.endIndex {
            let ch = after[index]
            if escaped {
                switch ch {
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                default: result.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                break
            } else {
                result.append(ch)
            }
            index = after.index(after: index)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func probeVersion(binaryURL: URL) async throws -> String {
        let result = try await runShortTool(
            executable: binaryURL,
            arguments: ["-v"],
            workDir: binaryURL.deletingLastPathComponent())
        guard result.exitCode == 0 else {
            throw AppError.coreProcessFailed("Failed to probe Mihomo version.")
        }
        let line = result.output.split(separator: "\n").first.map(String.init) ?? ""
        if let token = line.split(separator: " ").first(where: {
            $0.hasPrefix("v") || $0.first?.isNumber == true
        }) {
            return String(token)
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func launchSpec(
        binaryURL: URL,
        configURL: URL,
        workDir: URL,
        compiled: CompiledCoreConfig,
        inheritedTunFD: Int32?,
        tunDeviceName: String?
    ) throws -> CoreLaunchSpec {
        var overrideYAML: String?
        if let inheritedTunFD {
            if var tun = compiled.tunSection {
                tun["file-descriptor"] = .scalar(.integer(Int64(inheritedTunFD)))
                if let tunDeviceName { tun["device"] = .scalar(.string(tunDeviceName)) }
                let replacementBlock = try YAMLCodec.serialize(["tun": .mapping(tun)])
                overrideYAML = Self.replaceTopLevelYAMLSection(
                    named: "tun", in: compiled.yaml, with: replacementBlock)
            }
            if overrideYAML == nil {
                var mapping = try YAMLCodec.parseMapping(compiled.yaml)
                if case .mapping(var tun) = mapping["tun"] {
                    tun["file-descriptor"] = .scalar(.integer(Int64(inheritedTunFD)))
                    if let tunDeviceName { tun["device"] = .scalar(.string(tunDeviceName)) }
                    mapping["tun"] = .mapping(tun)
                    overrideYAML = try YAMLCodec.serialize(mapping)
                }
            }
        }
        return CoreLaunchSpec(
            executableURL: binaryURL,
            arguments: ["-d", workDir.path, "-f", configURL.path],
            workingDirectory: workDir,
            configOverrideYAML: overrideYAML)
    }

    /// Replaces a top-level block mapping section emitted by `YAMLCodec.serialize` in-place via `UTF8View`
    /// indices without allocating intermediate `[UInt8]` / `Data` copies of multi-MB documents.
    private static func replaceTopLevelYAMLSection(
        named key: String, in yaml: String, with replacementBlock: String
    ) -> String? {
        let utf8 = yaml.utf8
        let headerBytes = Array("\(key):".utf8)
        let end = utf8.endIndex
        var lineStart = utf8.startIndex

        while lineStart < end {
            var lineEnd = lineStart
            while lineEnd < end && utf8[lineEnd] != 0x0A {
                utf8.formIndex(after: &lineEnd)
            }
            let nextLine = lineEnd < end ? utf8.index(after: lineEnd) : end

            var cursor = lineStart
            var matchedHeader = true
            for hb in headerBytes {
                guard cursor < lineEnd, utf8[cursor] == hb else {
                    matchedHeader = false
                    break
                }
                utf8.formIndex(after: &cursor)
            }

            if matchedHeader, cursor == lineEnd || utf8[cursor] == 0x20 {
                var sectionEnd = nextLine
                if cursor == lineEnd {
                    while sectionEnd < end {
                        var subEnd = sectionEnd
                        while subEnd < end && utf8[subEnd] != 0x0A {
                            utf8.formIndex(after: &subEnd)
                        }
                        if sectionEnd == subEnd || utf8[sectionEnd] == 0x20 {
                            sectionEnd = subEnd < end ? utf8.index(after: subEnd) : end
                        } else {
                            break
                        }
                    }
                }
                let needsNewline = !replacementBlock.hasSuffix("\n") && sectionEnd < end
                var result = ""
                result.reserveCapacity(utf8.count + replacementBlock.utf8.count + (needsNewline ? 1 : 0))
                result.append(contentsOf: yaml[..<lineStart])
                result.append(replacementBlock)
                if needsNewline {
                    result.append("\n")
                }
                if sectionEnd < end {
                    result.append(contentsOf: yaml[sectionEnd...])
                }
                return result
            }
            lineStart = nextLine
        }
        return nil
    }

    public func makeSession(endpoint: CoreControllerEndpoint) -> MihomoSession {
        MihomoSession(endpoint: endpoint)
    }

    // MARK: - Release Discovery & Streaming Download

    private static func makeDirectSession(timeoutSeconds: TimeInterval = 20) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = max(60, timeoutSeconds * 2)
        return URLSession(configuration: config)
    }

    public func latestRelease(architecture: CoreArchitecture) async throws -> CoreReleaseInfo {
        let session = Self.makeDirectSession(timeoutSeconds: 20)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(
            url: Self.latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppError.network("GitHub release check failed.")
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            return try await latestReleaseViaWebRedirect(architecture: architecture, session: session)
        }
        guard http.statusCode == 200 else {
            throw AppError.network("GitHub release check failed (HTTP \(http.statusCode)).")
        }
        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        let arch = architecture == .arm64 ? "arm64" : "amd64"
        let prefix = "mihomo-darwin-\(arch)-"
        let exactName = "\(prefix)\(dto.tagName).gz"
        let matchingAssets = dto.assets.compactMap { asset -> CoreReleaseAsset? in
            guard asset.name.hasPrefix(prefix), asset.name.hasSuffix(".gz"),
                !asset.name.contains("compatible")
            else { return nil }
            let sha =
                asset.digest?.hasPrefix("sha256:") == true
                ? String(asset.digest!.dropFirst("sha256:".count))
                : nil
            return CoreReleaseAsset(
                id: String(asset.id),
                name: asset.name,
                downloadURL: asset.browserDownloadURL,
                expectedSize: asset.size,
                expectedSHA256: sha)
        }
        let selectedAsset =
            matchingAssets.first { $0.name == exactName }
            ?? matchingAssets.first { !$0.name.contains("-go1") }
            ?? matchingAssets.first
        guard let selectedAsset else {
            throw AppError.notFound("No compatible macOS Mihomo asset found in \(dto.tagName).")
        }
        return CoreReleaseInfo(
            engineID: id, version: dto.tagName, repository: Self.repository, assets: [selectedAsset])
    }

    private func latestReleaseViaWebRedirect(
        architecture: CoreArchitecture, session: URLSession
    ) async throws -> CoreReleaseInfo {
        let latestPage = URL(string: "https://github.com/\(Self.repository)/releases/latest")!
        var req = URLRequest(url: latestPage, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "HEAD"
        req.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse,
            (200...399).contains(http.statusCode),
            let finalURL = resp.url,
            finalURL.scheme?.lowercased() == "https",
            finalURL.host?.lowercased() == "github.com",
            let tag = finalURL.pathComponents.last,
            tag.hasPrefix("v"),
            tag.count > 1,
            tag.dropFirst().allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" || $0 == "+")
            })
        else {
            throw AppError.network("GitHub API rate limit reached and fallback release redirect failed.")
        }
        let arch = architecture == .arm64 ? "arm64" : "amd64"
        let assetName = "mihomo-darwin-\(arch)-\(tag).gz"
        let downloadURL = URL(
            string: "https://github.com/\(Self.repository)/releases/download/\(tag)/\(assetName)")!

        let expectedSHA = try await fetchWebAssetSHA256(tag: tag, assetName: assetName, session: session)
        let asset = CoreReleaseAsset(
            id: assetName, name: assetName, downloadURL: downloadURL, expectedSize: 0,
            expectedSHA256: expectedSHA)
        return CoreReleaseInfo(engineID: id, version: tag, repository: Self.repository, assets: [asset])
    }

    private func fetchWebAssetSHA256(
        tag: String, assetName: String, session: URLSession
    ) async throws -> String {
        for candidateSuffix in ["\(assetName).sha256", "sha256sum", "checksums.txt"] {
            if let checksumURL = URL(
                string: "https://github.com/\(Self.repository)/releases/download/\(tag)/\(candidateSuffix)")
            {
                var req = URLRequest(
                    url: checksumURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                req.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await session.data(for: req),
                    let http = resp as? HTTPURLResponse, http.statusCode == 200,
                    let text = String(data: data, encoding: .utf8),
                    let parsed = Self.extractHexSHA256(
                        for: assetName,
                        fromChecksumText: text,
                        allowSingleUnnamedHash: candidateSuffix.hasSuffix(".sha256"))
                {
                    return parsed
                }
            }
        }

        guard
            let assetsURL = URL(
                string: "https://github.com/\(Self.repository)/releases/expanded_assets/\(tag)")
        else {
            throw AppError.network("Could not construct GitHub assets metadata URL.")
        }
        var req = URLRequest(url: assetsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
            let html = String(data: data, encoding: .utf8)
        else {
            throw AppError.network(
                "GitHub API rate limit reached and release checksum metadata could not be verified.")
        }
        let escaped = NSRegularExpression.escapedPattern(for: assetName)
        let pattern = escaped + "(?:(?!</li|<li)[\\s\\S]){0,1500}?sha256:([0-9a-fA-F]{64})"
        if let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
            let range = Range(match.range(at: 1), in: html)
        {
            return String(html[range]).lowercased()
        }
        throw AppError.network(
            "Could not verify SHA-256 checksum for \(assetName) from GitHub release metadata.")
    }

    static func extractHexSHA256(
        for assetName: String,
        fromChecksumText text: String,
        allowSingleUnnamedHash: Bool = false
    ) -> String? {
        let nonEmptyLines = text.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        for rawLine in nonEmptyLines {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first, first.count == 64, first.allSatisfy(\.isHexDigit) else { continue }
            if parts.count == 1 {
                if allowSingleUnnamedHash && nonEmptyLines.count == 1 {
                    return first.lowercased()
                }
                continue
            }
            let nameField = parts.dropFirst().joined(separator: " ").trimmingCharacters(
                in: CharacterSet(charactersIn: "*./"))
            if nameField == assetName || nameField.hasSuffix("/\(assetName)") {
                return first.lowercased()
            }
        }
        return nil
    }

    public func downloadAndExtract(
        asset: CoreReleaseAsset,
        to destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        let scheme = asset.downloadURL.scheme?.lowercased() ?? ""
        let host = asset.downloadURL.host ?? ""
        let isLocalLoopback = SourceFetcher.isStrictLoopbackHost(host)
        guard scheme == "https" || (scheme == "http" && isLocalLoopback) else {
            throw AppError.invalidInput("Core release download requires HTTPS.")
        }
        if !isLocalLoopback && (asset.expectedSHA256?.isEmpty != false) {
            throw AppError.network(
                "Refusing to install remote core archive without a verified SHA-256 digest.")
        }

        var request = URLRequest(
            url: asset.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
        let archiveFileURL = try await downloadFileWithProgress(
            request: request,
            expectedSize: asset.expectedSize,
            allowPlainLoopback: isLocalLoopback,
            onProgress: onProgress)
        defer { try? FileManager.default.removeItem(at: archiveFileURL) }

        let extractTask = Task.detached(priority: .userInitiated) {
            try Self.streamGunzip(
                from: archiveFileURL,
                to: destinationURL,
                expectedArchiveSHA256: asset.expectedSHA256)
        }
        return try await withTaskCancellationHandler {
            try await extractTask.value
        } onCancel: {
            extractTask.cancel()
        }
    }

    private func downloadFileWithProgress(
        request: URLRequest,
        expectedSize: Int64,
        allowPlainLoopback: Bool,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        try Task.checkCancellation()
        let cancelHook = CancellationHookBox()
        defer { cancelHook.clear() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = OnceContinuation(continuation)
                let delegate = CoreDownloadDelegate(
                    expectedSize: expectedSize,
                    allowPlainLoopback: allowPlainLoopback,
                    onProgress: onProgress,
                    once: once)
                let config = URLSessionConfiguration.ephemeral
                config.connectionProxyDictionary = [:]
                config.timeoutIntervalForRequest = 120
                config.timeoutIntervalForResource = 300
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                delegate.setSession(session)
                let task = session.downloadTask(with: request)
                let registered = cancelHook.register {
                    task.cancel()
                    session.invalidateAndCancel()
                    _ = once.resume(throwing: CancellationError())
                }
                if registered {
                    task.resume()
                }
            }
        } onCancel: {
            cancelHook.cancel()
        }
    }

    // MARK: - Subprocess & Single-Pass Streaming Gunzip Helpers

    private func runShortTool(
        executable: URL,
        arguments: [String],
        workDir: URL,
        timeoutSeconds: Double = 15
    ) async throws -> (exitCode: Int32, output: String) {
        do {
            let out = try await SubprocessRunner.run(
                executable: executable,
                arguments: arguments,
                workDir: workDir,
                mergeStderrIntoStdout: true,
                timeoutSeconds: timeoutSeconds)
            let text = String(data: out.stdout, encoding: .utf8) ?? ""
            return (out.exitCode, text)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppError.coreProcessFailed(error.localizedDescription)
        }
    }

    static func streamGunzip(
        from sourceURL: URL,
        to destinationURL: URL,
        expectedArchiveSHA256: String? = nil
    ) throws -> String {
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stagingURL = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let outFD = Darwin.open(stagingURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o755)
        guard outFD >= 0 else {
            throw AppError.coreProcessFailed("Failed to create temporary core binary file (errno \(errno)).")
        }
        var outClosed = false
        var renamed = false
        defer {
            if !outClosed { Darwin.close(outFD) }
            if !renamed { try? FileManager.default.removeItem(at: stagingURL) }
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw AppError.coreProcessFailed("Failed to initialize zlib decompressor.")
        }
        defer { inflateEnd(&stream) }

        let maxDecompressedBytes = 128 * 1024 * 1024
        let chunkSize = 64 * 1024
        var outBuffer = [UInt8](repeating: 0, count: chunkSize)
        var archiveHasher = expectedArchiveSHA256 != nil ? SHA256() : nil
        var binaryHasher = SHA256()
        var totalWritten = 0
        var sawInput = false
        var finalStatus: Int32 = Z_OK

        while finalStatus == Z_OK {
            try Task.checkCancellation()
            guard let inChunk = try inHandle.read(upToCount: chunkSize), !inChunk.isEmpty else {
                break
            }
            sawInput = true
            archiveHasher?.update(data: inChunk)

            finalStatus = try inChunk.withUnsafeBytes { rawIn in
                guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else {
                    return Z_DATA_ERROR
                }
                stream.next_in = UnsafeMutablePointer(mutating: baseIn)
                stream.avail_in = uInt(rawIn.count)

                var status: Int32 = Z_OK
                // Continue calling `inflate` whenever `avail_out == 0` even if `avail_in == 0`,
                // so exact 64 KB boundary blocks still consume the 8-byte gzip trailer (`[2.14]`).
                repeat {
                    status = try outBuffer.withUnsafeMutableBytes { rawOut in
                        guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                            return Z_MEM_ERROR
                        }
                        stream.next_out = outPtr
                        stream.avail_out = uInt(chunkSize)
                        let step = inflate(&stream, Z_NO_FLUSH)
                        guard step == Z_OK || step == Z_STREAM_END else {
                            return step
                        }
                        let produced = chunkSize - Int(stream.avail_out)
                        if produced > 0 {
                            totalWritten += produced
                            if totalWritten > maxDecompressedBytes {
                                throw AppError.coreProcessFailed(
                                    "Decompressed core archive exceeds 128 MB safety limit.")
                            }
                            binaryHasher.update(
                                bufferPointer: UnsafeRawBufferPointer(start: outPtr, count: produced))
                            var remaining = produced
                            var offset = 0
                            while remaining > 0 {
                                let w = Darwin.write(
                                    outFD, UnsafeRawPointer(outPtr).advanced(by: offset), remaining)
                                if w < 0 {
                                    if errno == EINTR { continue }
                                    throw AppError.coreProcessFailed(
                                        "Failed writing extracted core binary (errno \(errno)).")
                                }
                                offset += w
                                remaining -= w
                            }
                        }
                        return step
                    }
                } while status == Z_OK && (stream.avail_in > 0 || stream.avail_out == 0)
                return status
            }
        }

        if let expected = expectedArchiveSHA256, var archiveHasher {
            // Drain any trailing bytes past `Z_STREAM_END` into archiveHasher so compressed SHA-256 is exact.
            while let extra = try inHandle.read(upToCount: chunkSize), !extra.isEmpty {
                archiveHasher.update(data: extra)
            }
            let actualArchiveHex = HexEncoding.lowercaseHex(archiveHasher.finalize(), count: 32)
            guard actualArchiveHex.lowercased() == expected.lowercased() else {
                throw AppError.network("Downloaded archive SHA-256 mismatch.")
            }
        }

        guard sawInput else {
            throw AppError.coreProcessFailed("Downloaded .gz core archive is empty.")
        }
        guard finalStatus == Z_STREAM_END, totalWritten > 0 else {
            throw AppError.coreProcessFailed("Failed to decompress .gz core archive.")
        }

        _ = Darwin.fchmod(outFD, 0o755)
        _ = Darwin.fsync(outFD)
        Darwin.close(outFD)
        outClosed = true

        guard Darwin.rename(stagingURL.path, destinationURL.path) == 0 else {
            throw AppError.coreProcessFailed("Failed to finalize extracted core binary (errno \(errno)).")
        }
        renamed = true
        return HexEncoding.lowercaseHex(binaryHasher.finalize(), count: 32)
    }
}

private struct GitHubReleaseDTO: Decodable {
    struct Asset: Decodable {
        let id: Int64
        let name: String
        let size: Int64
        let browserDownloadURL: URL
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case id, name, size, digest
            case browserDownloadURL = "browser_download_url"
        }
    }
    let tagName: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }
}

private final class CoreDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private static let maxArchiveBytes: Int64 = 128 * 1024 * 1024

    private struct State {
        var lastReportedPercent = -1
        var session: URLSession?
    }

    private let state = Mutex(State())
    private let fallbackExpectedSize: Int64
    private let allowPlainLoopback: Bool
    private let onProgress: (@Sendable (Double) -> Void)?
    private let once: OnceContinuation<URL>

    init(
        expectedSize: Int64,
        allowPlainLoopback: Bool,
        onProgress: (@Sendable (Double) -> Void)?,
        once: OnceContinuation<URL>
    ) {
        self.fallbackExpectedSize = expectedSize
        self.allowPlainLoopback = allowPlainLoopback
        self.onProgress = onProgress
        self.once = once
    }

    func setSession(_ session: URLSession) {
        state.withLock { $0.session = session }
    }

    private func finish(_ result: Result<URL, Error>) {
        let sess = state.withLock { s -> URLSession? in
            let current = s.session
            s.session = nil
            return current
        }
        sess?.invalidateAndCancel()
        let resumed = once.resume(with: result)
        if !resumed, case .success(let orphanedURL) = result {
            try? FileManager.default.removeItem(at: orphanedURL)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
            let nextScheme = nextURL.scheme?.lowercased(),
            let nextHost = nextURL.host, !nextHost.isEmpty
        else {
            task.cancel()
            completionHandler(nil)
            finish(.failure(AppError.network("Blocked invalid redirect during core download.")))
            return
        }
        if allowPlainLoopback {
            guard
                (nextScheme == "https" || nextScheme == "http")
                    && SourceFetcher.isStrictLoopbackHost(nextHost)
            else {
                task.cancel()
                completionHandler(nil)
                finish(
                    .failure(AppError.network("Blocked non-loopback redirect during local core download.")))
                return
            }
        } else {
            guard nextScheme == "https" && !SourceFetcher.isNonPublicHost(nextHost) else {
                task.cancel()
                completionHandler(nil)
                finish(
                    .failure(
                        AppError.network(
                            "Blocked insecure or private-network redirect during core download.")))
                return
            }
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > Self.maxArchiveBytes
            || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > Self.maxArchiveBytes)
        {
            downloadTask.cancel()
            finish(.failure(AppError.network("Downloaded core archive exceeds 128 MB limit.")))
            return
        }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : fallbackExpectedSize
        guard total > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(total)))
        let percent = Int((fraction * 100).rounded())
        let shouldReport = state.withLock { s -> Bool in
            guard percent != s.lastReportedPercent else { return false }
            s.lastReportedPercent = percent
            return true
        }
        if shouldReport {
            onProgress?(fraction)
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(AppError.network("Core download received a non-HTTP response.")))
            return
        }
        guard http.statusCode == 200 else {
            finish(.failure(AppError.network("Core download failed (HTTP \(http.statusCode)).")))
            return
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: location.path),
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
            fileSize > Self.maxArchiveBytes
        {
            finish(.failure(AppError.network("Downloaded core archive exceeds 128 MB limit.")))
            return
        }
        let stagingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-core-\(UUID().uuidString).gz")
        do {
            try FileManager.default.moveItem(at: location, to: stagingURL)
            onProgress?(1.0)
            finish(.success(stagingURL))
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        } else {
            finish(.failure(AppError.network("Core download did not return file data.")))
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        finish(.failure(error ?? CancellationError()))
    }
}
