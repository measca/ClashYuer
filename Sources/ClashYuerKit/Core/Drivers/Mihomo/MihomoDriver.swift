import ClashYuerHelperProtocol
import Foundation

// MARK: - Core Value Types

enum CoreArchitecture: String, Codable, Sendable {
    case arm64, x86_64

    static var current: CoreArchitecture {
        #if arch(arm64)
            .arm64
        #else
            .x86_64
        #endif
    }
}

struct CoreCompileInput: Sendable {
    let subscriptionYAML: String
    var preparsedSubscription: YAMLMapping? = nil
    var overrideYAMLs: [String] = []
    let settings: AppSettings
    var modeOverride: CoreMode? = nil
    var ipv6Available: Bool? = nil
}

struct CompiledCoreConfig: Sendable {
    let yaml: String
    let sha256: String
    let hotPatchBaseSHA256: String
    let effectiveMode: CoreMode
    let effectiveLogLevel: LogLevel
    let effectiveIPv6: Bool
    let tunEnabled: Bool
    let autoDNSAllowed: Bool
    let tunPlan: HelperTunNetworkPlan?
    let tunDNSServers: [String]
    let tunSection: YAMLMapping?
    let providerPaths: [String: String]
    let controllerEndpoint: CoreControllerEndpoint
    let controllerAllowLAN: Bool
    let controllerAllowedOrigins: [String]
    let listeners: ListenerSettings

    init(
        yaml: String,
        sha256: String,
        hotPatchBaseSHA256: String? = nil,
        effectiveMode: CoreMode = .rule,
        effectiveLogLevel: LogLevel = .info,
        effectiveIPv6: Bool = false,
        tunEnabled: Bool,
        autoDNSAllowed: Bool,
        tunPlan: HelperTunNetworkPlan?,
        tunDNSServers: [String] = [],
        tunSection: YAMLMapping? = nil,
        providerPaths: [String: String] = [:],
        controllerEndpoint: CoreControllerEndpoint,
        controllerAllowLAN: Bool = false,
        controllerAllowedOrigins: [String] = [],
        listeners: ListenerSettings
    ) {
        self.yaml = yaml
        self.sha256 = sha256
        self.hotPatchBaseSHA256 = hotPatchBaseSHA256 ?? sha256
        self.effectiveMode = effectiveMode
        self.effectiveLogLevel = effectiveLogLevel
        self.effectiveIPv6 = effectiveIPv6
        self.tunEnabled = tunEnabled
        self.autoDNSAllowed = autoDNSAllowed
        self.tunPlan = tunPlan
        self.tunDNSServers = tunDNSServers
        self.tunSection = tunSection
        self.providerPaths = providerPaths
        self.controllerEndpoint = controllerEndpoint
        self.controllerAllowLAN = controllerAllowLAN
        self.controllerAllowedOrigins = controllerAllowedOrigins
        self.listeners = listeners
    }
}

struct CoreControllerEndpoint: Equatable, Hashable, Sendable {
    var host: String = "127.0.0.1"
    let port: Int
    let secret: String
}

struct CoreLaunchSpec: Sendable {
    let executableURL: URL
    let arguments: [String]
    let workingDirectory: URL
    var configOverrideYAML: String? = nil
}

struct CoreObservedConfig: Equatable, Sendable {
    let mode: CoreMode
    let tunEnabled: Bool
    let allowLAN: Bool
    let ipv6: Bool
    let logLevel: LogLevel
    let mixedPort: Int
    let httpPort: Int
    let socksPort: Int

    func with(mode: CoreMode) -> CoreObservedConfig {
        CoreObservedConfig(
            mode: mode, tunEnabled: tunEnabled, allowLAN: allowLAN, ipv6: ipv6,
            logLevel: logLevel, mixedPort: mixedPort, httpPort: httpPort, socksPort: socksPort)
    }
}

// MARK: - Mihomo Driver

struct MihomoDriver: Sendable {
    static let repository = "MetaCubeX/mihomo"
    static let latestReleaseURL = URL(
        string: "https://api.github.com/repos/\(repository)/releases/latest")!

    let id = "mihomo"
    let displayName = "Mihomo"

    // MARK: - Compile & Bounded Preview

    func compile(_ input: CoreCompileInput) throws -> CompiledCoreConfig {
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
            effectiveIPv6: effective.effectiveIPv6,
            tunEnabled: effective.tunEnabled,
            autoDNSAllowed: effective.autoDNSAllowed,
            tunPlan: effective.tunPlan,
            tunDNSServers: effective.tunDNSServers,
            tunSection: tunSection,
            providerPaths: effective.providerPaths,
            controllerEndpoint: endpoint,
            controllerAllowLAN: input.settings.controller.allowLAN,
            controllerAllowedOrigins: input.settings.controller.allowedOrigins,
            listeners: effective.listeners)
    }

    func compilePreview(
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
        let effectiveIPv6: Bool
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
        baseTun["route-exclude-address"] = .sequence(s.tun.routeExclude.map { .scalar(.string($0)) })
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

        var parsedOverlays: [YAMLMapping] = []
        for overlayText in input.overrideYAMLs
        where !overlayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = try YAMLCodec.parseOptionalMapping(overlayText)
            if !parsed.isEmpty { parsedOverlays.append(parsed) }
        }
        if !parsedOverlays.isEmpty {
            mapping = YAMLCodec.merge(mapping, overlays: parsedOverlays)
        }
        if let modeOverride = input.modeOverride {
            mapping["mode"] = .scalar(.string(modeOverride.rawValue))
        }

        let effectiveMode: CoreMode =
            if case .scalar(.string(let raw)) = mapping["mode"], let p = CoreMode(rawValue: raw.lowercased())
            {
                p
            } else {
                input.modeOverride ?? s.mode
            }
        let effectiveLogLevel: LogLevel =
            if case .scalar(.string(let raw)) = mapping["log-level"],
                let p = LogLevel(rawValue: raw.lowercased())
            {
                p
            } else {
                s.proxy.logLevel
            }
        let effectiveIPv6: Bool =
            if case .scalar(.boolean(let flag)) = mapping["ipv6"] { flag } else { s.proxy.ipv6 }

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

        let ipv6Available = tunEnabled ? (input.ipv6Available ?? MihomoTunIPv6.available()) : false
        let tunArtifacts: MihomoTunPlanBuilder.ResolvedTunArtifacts?
        if tunEnabled {
            guard let built = MihomoTunPlanBuilder.buildArtifacts(from: mapping, ipv6Available: ipv6Available)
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

            if case .mapping(var dns) = mapping["dns"] {
                let existingFakeIP: String =
                    if case .scalar(.string(let s)) = dns["fake-ip-range"] {
                        s.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else { "" }
                if existingFakeIP.isEmpty,
                    let resolvedPrefix = MihomoTunPrefix<UInt32>(
                        tunArtifacts.inet4CIDR, address: TunIPv4.parse),
                    resolvedPrefix.address != TunIPv4.parse("198.18.0.1")
                {
                    let enhancedMode: String =
                        if case .scalar(.string(let em)) = dns["enhanced-mode"] { em.lowercased() } else {
                            ""
                        }
                    let syncedLen =
                        (enhancedMode == "fake-ip" && resolvedPrefix.length > 28) ? 28 : resolvedPrefix.length
                    dns["fake-ip-range"] = .scalar(
                        .string("\(TunIPv4.format(resolvedPrefix.address))/\(syncedLen)"))
                    mapping["dns"] = .mapping(dns)
                }
            }
        }

        let dnsEnabled: Bool =
            if case .mapping(let d) = mapping["dns"] { d["enable"] == .scalar(.boolean(true)) } else { false }
        let effectiveAutoRoute: Bool =
            if case .scalar(.boolean(let ar)) = tun["auto-route"] { ar } else { s.tun.autoRoute }
        let effectiveDNSHijack: [String] =
            if case .sequence(let items) = tun["dns-hijack"] {
                items.compactMap { if case .scalar(.string(let str)) = $0 { str } else { nil } }
            } else {
                s.tun.dnsHijack
            }
        let hijackedDNSServers = (tunArtifacts?.autoDNSServers ?? []).filter {
            Self.isDNSServerHijacked($0, by: effectiveDNSHijack)
        }
        let autoDNSAllowed = tunEnabled && dnsEnabled && effectiveAutoRoute && !hijackedDNSServers.isEmpty

        let host = s.controller.allowLAN ? "0.0.0.0" : "127.0.0.1"
        mapping["external-controller"] = .scalar(.string("\(host):\(s.controller.port)"))
        if !s.controller.secret.isEmpty {
            mapping["secret"] = .scalar(.string(s.controller.secret))
        } else {
            mapping.removeValue(forKey: "secret")
        }

        var corsMapping: YAMLMapping =
            if case .mapping(let existingCors) = mapping["external-controller-cors"] { existingCors } else {
                [:]
            }
        let effectiveOrigins =
            s.controller.allowedOrigins.isEmpty ? ["https://clashyuer.invalid"] : s.controller.allowedOrigins
        corsMapping["allow-origins"] = .sequence(effectiveOrigins.map { .scalar(.string($0)) })
        if case .scalar(.boolean) = corsMapping["allow-private-network"] {
        } else {
            corsMapping["allow-private-network"] = .scalar(.boolean(!s.controller.allowedOrigins.isEmpty))
        }
        mapping["external-controller-cors"] = .mapping(corsMapping)
        for key in [
            "external-controller-unix", "external-controller-pipe", "external-controller-tls",
            "external-ui", "external-ui-url", "external-ui-name", "external-doh-server", "listeners",
        ] {
            mapping.removeValue(forKey: key)
        }

        var providerPaths: [String: String] = [:]
        for section in ["proxy-providers", "rule-providers"] {
            guard case .mapping(var providers) = mapping[section] else { continue }
            for name in providers.keys.sorted() {
                guard case .mapping(var provider) = providers[name] else { continue }
                let ext: String =
                    if case .scalar(.string(let fmt)) = provider["format"] {
                        switch fmt.lowercased() {
                        case "mrs": "mrs"
                        case "text": "txt"
                        default: "yaml"
                        }
                    } else { "yaml" }
                if case .scalar(.string(let providerType)) = provider["type"],
                    providerType.lowercased() == "http"
                {
                    let urlKey = if case .scalar(.string(let u)) = provider["url"] { u } else { "" }
                    let hash = AppStorage.sha256Hex(Data("\(urlKey)|\(name)".utf8))
                    let relPath = "providers/\(section)/\(hash).\(ext)"
                    provider["path"] = .scalar(.string(relPath))
                    providers[name] = .mapping(provider)
                    providerPaths["\(section)|\(name)"] = relPath
                } else if case .scalar(.string(let rawPath)) = provider["path"], !rawPath.isEmpty {
                    let resolvedRel =
                        Self.sanitizedRelativeProviderPath(rawPath)
                        ?? "providers/\(section)/sandboxed-\(AppStorage.sha256Hex(Data("file|\(rawPath)|\(name)".utf8))).\(ext)"
                    provider["path"] = .scalar(.string(resolvedRel))
                    providers[name] = .mapping(provider)
                    providerPaths["\(section)|\(name)"] = resolvedRel
                }
            }
            mapping[section] = .mapping(providers)
        }

        func resolvedListener(_ key: String, fallback: ListenerPort) throws -> ListenerPort {
            guard let val = mapping[key], val != .scalar(.null) else {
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
            effectiveIPv6: effectiveIPv6,
            tunEnabled: tunEnabled,
            autoDNSAllowed: autoDNSAllowed,
            tunPlan: tunArtifacts?.plan,
            tunDNSServers: hijackedDNSServers,
            providerPaths: providerPaths,
            listeners: effectiveListeners)
    }

    static func isDNSServerHijacked(_ server: String, by hijackRules: [String]) -> Bool {
        let parsedV4 = TunIPv4.parse(server)
        let parsedV6 = parsedV4 == nil ? TunIPv6Address(server) : nil
        let isIPv6 = parsedV6 != nil || server.contains(":")

        return hijackRules.contains { raw in
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.hasPrefix("tcp://") else { return false }
            let stripped = normalized.hasPrefix("udp://") ? String(normalized.dropFirst(6)) : normalized
            if stripped == "any" || stripped == "any:53" || stripped == ":53" { return true }
            if !isIPv6 && (stripped == "0.0.0.0" || stripped == "0.0.0.0:53") { return true }
            if isIPv6 && (stripped == "::" || stripped == "[::]" || stripped == "[::]:53") { return true }

            let hostPart: String
            if stripped.hasPrefix("[") {
                guard let closeIdx = stripped.firstIndex(of: "]") else { return false }
                let portSuffix = stripped[stripped.index(after: closeIdx)...]
                guard portSuffix.isEmpty || portSuffix == ":53" else { return false }
                hostPart = String(stripped[stripped.index(after: stripped.startIndex)..<closeIdx])
            } else if !isIPv6, let colonIdx = stripped.lastIndex(of: ":") {
                guard stripped[colonIdx...] == ":53" else { return false }
                hostPart = String(stripped[..<colonIdx])
            } else {
                hostPart = stripped
            }

            if let target4 = parsedV4 {
                if let ruleIP4 = TunIPv4.parse(hostPart) { return ruleIP4 == target4 }
                if let ruleCIDR4 = MihomoTunPrefix<UInt32>(hostPart, address: TunIPv4.parse) {
                    return ruleCIDR4.contains(target4)
                }
                return false
            }
            if let target6 = parsedV6 {
                if let ruleIP6 = TunIPv6Address(hostPart) { return ruleIP6.value == target6.value }
                if let ruleCIDR6 = MihomoTunIPv6.Prefix(hostPart, address: MihomoTunIPv6.address) {
                    return ruleCIDR6.contains(target6.value)
                }
                return false
            }
            return hostPart == server.lowercased()
        }
    }

    static func sanitizedRelativeProviderPath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.contains("\0")
        else {
            return nil
        }
        var normalized: [String] = []
        for part in trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
            if part.isEmpty || part == "." { continue }
            if part == ".." { return nil }
            normalized.append(part)
        }
        return normalized.isEmpty ? nil : normalized.joined(separator: "/")
    }

    // MARK: - Launch, Validation, Version Probe

    func validate(binaryURL: URL, configURL: URL, workDir: URL) async throws {
        let result = try await runShortTool(
            executable: binaryURL,
            arguments: ["-t", "-d", workDir.path, "-f", configURL.path],
            workDir: workDir)
        if result.exitCode != 0 {
            let detail = Self.extractValidationError(from: result.output)
            throw AppError.coreValidationFailed(detail.isEmpty ? "Mihomo config validation failed." : detail)
        }
    }

    static func extractValidationError(from rawOutput: String) -> String {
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
                if level == "error" || level == "fatal" || level == "panic" {
                    let msg = extractLogrusMessage(from: line)
                    if !msg.isEmpty { errorMessages.append(msg) }
                }
            } else {
                plainLines.append(line)
            }
        }
        if !errorMessages.isEmpty {
            return (errorMessages + plainLines).joined(separator: "\n")
        }
        if !plainLines.isEmpty {
            return plainLines.suffix(4).joined(separator: "\n")
        }
        return lines.last ?? ""
    }

    private static func parseLogrusLevel(from line: String) -> String? {
        guard line.hasPrefix("time=") || line.hasPrefix("level="),
            let range = line.range(of: "level=")
        else { return nil }
        let token = line[range.upperBound...].prefix { !$0.isWhitespace }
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
                case "\"", "\\": result.append(ch)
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

    func probeVersion(binaryURL: URL) async throws -> String {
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

    func launchSpec(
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

    private static func replaceTopLevelYAMLSection(
        named key: String, in yaml: String, with replacementBlock: String
    ) -> String? {
        let utf8 = yaml.utf8
        let headerBytes = Array("\(key):".utf8)
        let end = utf8.endIndex
        var lineStart = utf8.startIndex

        while lineStart < end {
            var lineEnd = lineStart
            while lineEnd < end && utf8[lineEnd] != 0x0A { utf8.formIndex(after: &lineEnd) }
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
                        while subEnd < end && utf8[subEnd] != 0x0A { utf8.formIndex(after: &subEnd) }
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
                if needsNewline { result.append("\n") }
                if sectionEnd < end { result.append(contentsOf: yaml[sectionEnd...]) }
                return result
            }
            lineStart = nextLine
        }
        return nil
    }

    func makeSession(endpoint: CoreControllerEndpoint) -> MihomoSession {
        MihomoSession(endpoint: endpoint)
    }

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
            return (out.exitCode, String(data: out.stdout, encoding: .utf8) ?? "")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppError.coreProcessFailed(error.localizedDescription)
        }
    }
}
