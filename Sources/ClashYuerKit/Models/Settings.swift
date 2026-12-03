import ClashYuerHelperProtocol
import Darwin
import Foundation

// MARK: - Resilient Decoding Helpers

struct IgnoredJSONValue: Decodable {
    private static let maxDepth = 32

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count <= Self.maxDepth else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Exceeded maximum JSON nesting depth")
            )
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            while !unkeyed.isAtEnd {
                let before = unkeyed.currentIndex
                if (try? unkeyed.decode(IgnoredJSONValue.self)) == nil, unkeyed.currentIndex == before {
                    break
                }
            }
            return
        }
        if (try? decoder.container(keyedBy: AnyKey.self)) != nil { return }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { return }
        if (try? single.decode(Bool.self)) != nil { return }
        if (try? single.decode(Double.self)) != nil { return }
        if (try? single.decode(String.self)) != nil { return }
        throw DecodingError.dataCorruptedError(in: single, debugDescription: "Unsupported JSON token")
    }
}

extension KeyedDecodingContainer {
    func decodeOrDefault<T: Decodable>(_ key: Key, default defaultValue: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? defaultValue
    }

    func decodeLossyArray<T: Decodable>(_ key: Key, strictContainer: Bool = false) throws -> [T] {
        try decodeLossyArrayWithCount(key, strictContainer: strictContainer).items
    }

    func decodeLossyArrayWithCount<T: Decodable>(
        _ key: Key, strictContainer: Bool = false
    ) throws -> (items: [T], droppedCount: Int) {
        guard contains(key), (try? decodeNil(forKey: key)) != true else { return ([], 0) }
        var container: UnkeyedDecodingContainer
        do {
            container = try nestedUnkeyedContainer(forKey: key)
        } catch {
            if strictContainer { throw error }
            return ([], 0)
        }
        var result: [T] = []
        var dropped = 0
        while !container.isAtEnd {
            let beforeIndex = container.currentIndex
            if let value = try? container.decode(T.self) {
                result.append(value)
            } else {
                dropped += 1
                if (try? container.decode(IgnoredJSONValue.self)) == nil,
                    container.currentIndex == beforeIndex
                {
                    break
                }
            }
        }
        return (result, dropped)
    }
}

// MARK: - Product & Enums

enum ProductInfo {
    static let name = "ClashYuer"
    static let version = "1.0.0"
    static let defaultEngineID = "mihomo"
}

enum AppearanceMode: String, Codable, CaseIterable, Sendable {
    case system, light, dark
}

enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"
}

enum MenuDisplayMode: String, Codable, CaseIterable, Sendable {
    case iconOnly = "icon_only"
    case speedOnly = "speed_only"
    case iconAndSpeed = "icon_and_speed"
}

enum LogLevel: String, Codable, CaseIterable, Sendable {
    case silent, error, warning, info, debug
}

enum CoreMode: String, Codable, CaseIterable, Sendable {
    case rule, global, direct
}

enum TunStack: String, Codable, CaseIterable, Sendable {
    case mixed, system, gvisor

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.lowercased() ?? ""
        self = TunStack(rawValue: raw) ?? .mixed
    }
}

enum ProxyMode: String, Codable, CaseIterable, Sendable {
    case manual, pac
}

enum TerminalProxyShell: String, CaseIterable, Sendable {
    case bashZsh, fish, cmd, powerShell

    var displayTitle: String {
        switch self {
        case .bashZsh: "Bash / Zsh"
        case .fish: "Fish"
        case .cmd: "CMD"
        case .powerShell: "PowerShell"
        }
    }

    static func shells(forHost host: String) -> [Self] {
        host == "127.0.0.1" ? [.bashZsh, .fish] : [.bashZsh, .fish, .cmd, .powerShell]
    }
}

// MARK: - Settings Structs

struct ListenerPort: Equatable, Sendable {
    var number: Int = 7890
    var enabled: Bool = false
}

extension ListenerPort: Codable {
    private enum CodingKeys: String, CodingKey { case number, enabled }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            number: c.decodeOrDefault(.number, default: 7890),
            enabled: c.decodeOrDefault(.enabled, default: false))
    }
}

struct ListenerSettings: Equatable, Sendable {
    var mixed: ListenerPort = .init(number: 7890, enabled: true)
    var http: ListenerPort = .init(number: 7891, enabled: false)
    var socks: ListenerPort = .init(number: 7892, enabled: false)

    var effectiveHTTPPort: Int? {
        if http.enabled && (1...65535).contains(http.number) { return http.number }
        if mixed.enabled && (1...65535).contains(mixed.number) { return mixed.number }
        return nil
    }

    var effectiveSOCKSPort: Int? {
        if socks.enabled && (1...65535).contains(socks.number) { return socks.number }
        if mixed.enabled && (1...65535).contains(mixed.number) { return mixed.number }
        return nil
    }

    var primaryMixedPort: Int? {
        if mixed.enabled && (1...65535).contains(mixed.number) { return mixed.number }
        return effectiveHTTPPort ?? effectiveSOCKSPort
    }

    var hasProxyListener: Bool {
        effectiveHTTPPort != nil || effectiveSOCKSPort != nil
    }
}

extension ListenerSettings: Codable {
    private enum CodingKeys: String, CodingKey { case mixed, http, socks }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mixed: c.decodeOrDefault(.mixed, default: .init(number: 7890, enabled: true)),
            http: c.decodeOrDefault(.http, default: .init(number: 7891, enabled: false)),
            socks: c.decodeOrDefault(.socks, default: .init(number: 7892, enabled: false)))
    }
}

struct GeneralSettings: Equatable, Sendable {
    static let defaultLatencyTestURL = "http://www.gstatic.com/generate_204"
    static let defaultLatencyTimeoutMs = 5000
    static let defaultLatencyConcurrency = 24
    static let latencyConcurrencyRange = 1...128
    static let latencyTestURLPresets: [(label: String, url: String)] = [
        ("Gstatic (HTTP 204)", "http://www.gstatic.com/generate_204"),
        ("Cloudflare (HTTP 204)", "http://cp.cloudflare.com/generate_204"),
        ("Gstatic (HTTPS 204)", "https://www.gstatic.com/generate_204"),
        ("Apple Captive", "http://www.apple.com/library/test/success.html"),
        ("Firefox DetectPortal", "http://detectportal.firefox.com/success.txt"),
    ]

    var launchAtLogin: Bool = false
    var appearance: AppearanceMode = .system
    var language: AppLanguage = .simplifiedChinese
    var menuDisplay: MenuDisplayMode = .iconAndSpeed
    var latencyTestURL: String = GeneralSettings.defaultLatencyTestURL
    var latencyConcurrency: Int = GeneralSettings.defaultLatencyConcurrency
    var latencyTimeoutMs: Int = GeneralSettings.defaultLatencyTimeoutMs
    var hotReloadOnSubscriptionSwitch: Bool = false
    var closeConnectionsOnHotReload: Bool = false
    var autoCloseConnections: Bool = true
    var autoCloseGroupConnectionsOnly: Bool = false

    static func isValidLatencyTestURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty,
            components.url != nil
        else { return false }
        return true
    }
}

extension GeneralSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case launchAtLogin, appearance, language, menuDisplay, latencyTestURL
        case latencyConcurrency, latencyTimeoutMs, hotReloadOnSubscriptionSwitch
        case closeConnectionsOnHotReload, autoCloseConnections, autoCloseGroupConnectionsOnly
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedURL = c.decodeOrDefault(.latencyTestURL, default: Self.defaultLatencyTestURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            launchAtLogin: c.decodeOrDefault(.launchAtLogin, default: false),
            appearance: c.decodeOrDefault(.appearance, default: .system),
            language: c.decodeOrDefault(.language, default: .simplifiedChinese),
            menuDisplay: c.decodeOrDefault(.menuDisplay, default: .iconAndSpeed),
            latencyTestURL: decodedURL.isEmpty ? Self.defaultLatencyTestURL : decodedURL,
            latencyConcurrency: c.decodeOrDefault(
                .latencyConcurrency, default: Self.defaultLatencyConcurrency),
            latencyTimeoutMs: c.decodeOrDefault(.latencyTimeoutMs, default: Self.defaultLatencyTimeoutMs),
            hotReloadOnSubscriptionSwitch: c.decodeOrDefault(.hotReloadOnSubscriptionSwitch, default: false),
            closeConnectionsOnHotReload: c.decodeOrDefault(.closeConnectionsOnHotReload, default: false),
            autoCloseConnections: c.decodeOrDefault(.autoCloseConnections, default: true),
            autoCloseGroupConnectionsOnly: c.decodeOrDefault(.autoCloseGroupConnectionsOnly, default: false))
    }
}

struct ProxySettings: Equatable, Sendable {
    var listeners: ListenerSettings = .init()
    var allowLAN: Bool = false
    var ipv6: Bool = false
    var tcpConcurrent: Bool = true
    var logLevel: LogLevel = .info
}

extension ProxySettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case listeners, allowLAN, ipv6, tcpConcurrent, logLevel
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            listeners: c.decodeOrDefault(.listeners, default: .init()),
            allowLAN: c.decodeOrDefault(.allowLAN, default: false),
            ipv6: c.decodeOrDefault(.ipv6, default: false),
            tcpConcurrent: c.decodeOrDefault(.tcpConcurrent, default: true),
            logLevel: c.decodeOrDefault(.logLevel, default: .info))
    }
}

struct TunSettings: Equatable, Sendable {
    static func strictIPv6MTURequirement(_ language: AppLanguage) -> String {
        L10n.tr(
            language, "严格路由需要阻断 IPv6 流量时，TUN MTU 至少需要 1280。",
            "Strict routing requires a TUN MTU of at least 1280 when it must block IPv6 traffic.")
    }
    static let defaultDNSHijack: [String] = ["any:53"]
    static let defaultRouteExclude: [String] = [
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
        "100.64.0.0/10", "169.254.0.0/16", "fc00::/7", "fe80::/10",
    ]

    var stack: TunStack = .mixed
    var device: String = "utun1989"
    var mtu: Int = 9000
    var strictRoute: Bool = true
    var autoRoute: Bool = true
    var autoDetectInterface: Bool = true
    var autoDNS: Bool = true
    var dnsHijack: [String] = TunSettings.defaultDNSHijack
    var routeExclude: [String] = TunSettings.defaultRouteExclude
}

extension TunSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case stack, device, mtu, strictRoute, autoRoute, autoDetectInterface, autoDNS, dnsHijack, routeExclude
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            stack: c.decodeOrDefault(.stack, default: .mixed),
            device: c.decodeOrDefault(.device, default: "utun1989"),
            mtu: c.decodeOrDefault(.mtu, default: 9000),
            strictRoute: c.decodeOrDefault(.strictRoute, default: true),
            autoRoute: c.decodeOrDefault(.autoRoute, default: true),
            autoDetectInterface: c.decodeOrDefault(.autoDetectInterface, default: true),
            autoDNS: c.decodeOrDefault(.autoDNS, default: true),
            dnsHijack: c.decodeOrDefault(.dnsHijack, default: Self.defaultDNSHijack),
            routeExclude: c.decodeOrDefault(.routeExclude, default: Self.defaultRouteExclude))
    }
}

struct SystemProxySettings: Equatable, Sendable {
    static let defaultBypass: [String] = [
        "127.0.0.1", "localhost", "*.local", "10.0.0.0/8",
        "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "::1",
    ]

    var mode: ProxyMode = .manual
    var enabled: Bool = false
    var bypass: [String] = SystemProxySettings.defaultBypass
}

extension SystemProxySettings: Codable {
    private enum CodingKeys: String, CodingKey { case mode, enabled, bypass }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: c.decodeOrDefault(.mode, default: .manual),
            enabled: c.decodeOrDefault(.enabled, default: false),
            bypass: c.decodeOrDefault(.bypass, default: SystemProxySettings.defaultBypass))
    }
}

struct GeoSettings: Equatable, Sendable {
    static let defaultGeoIPURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat")!
    static let defaultGeoSiteURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat")!
    static let defaultMMDBURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/country.mmdb")!
    static let defaultASNURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb")!

    var datMode: Bool = false
    var autoUpdate: Bool = true
    var intervalHours: Int = 24
    var geoIPURL: URL = GeoSettings.defaultGeoIPURL
    var geoSiteURL: URL = GeoSettings.defaultGeoSiteURL
    var mmdbURL: URL = GeoSettings.defaultMMDBURL
    var asnURL: URL = GeoSettings.defaultASNURL
}

extension GeoSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case datMode, autoUpdate, intervalHours, geoIPURL, geoSiteURL, mmdbURL, asnURL
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            datMode: c.decodeOrDefault(.datMode, default: false),
            autoUpdate: c.decodeOrDefault(.autoUpdate, default: true),
            intervalHours: c.decodeOrDefault(.intervalHours, default: 24),
            geoIPURL: c.decodeOrDefault(.geoIPURL, default: Self.defaultGeoIPURL),
            geoSiteURL: c.decodeOrDefault(.geoSiteURL, default: Self.defaultGeoSiteURL),
            mmdbURL: c.decodeOrDefault(.mmdbURL, default: Self.defaultMMDBURL),
            asnURL: c.decodeOrDefault(.asnURL, default: Self.defaultASNURL))
    }
}

struct ControllerSettings: Equatable, Sendable {
    var port: Int = 9090
    var allowLAN: Bool = false
    var allowedOrigins: [String] = []
    var secret: String = ""
}

extension ControllerSettings: Codable {
    private enum CodingKeys: String, CodingKey { case port, allowLAN, allowedOrigins, secret }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            port: c.decodeOrDefault(.port, default: 9090),
            allowLAN: c.decodeOrDefault(.allowLAN, default: false),
            allowedOrigins: c.decodeOrDefault(.allowedOrigins, default: []),
            secret: c.decodeOrDefault(.secret, default: ""))
    }
}

struct AppSettings: Equatable, Sendable {
    var general: GeneralSettings = .init()
    var proxy: ProxySettings = .init()
    var controller: ControllerSettings = .init()
    var tun: TunSettings = .init()
    var systemProxy: SystemProxySettings = .init()
    var geo: GeoSettings = .init()
    var mode: CoreMode = .rule
    var tunEnabled: Bool = false

    struct ValidationEntry: Sendable, Equatable {
        let id: String
        let fieldKey: String
        let message: String
    }

    var tunMTURange: ClosedRange<Int> { (proxy.ipv6 ? 1280 : 576)...65535 }

    func collectValidationEntries(ignoringKeys: Set<String> = []) -> [ValidationEntry] {
        let en = general.language == .english
        var out: [ValidationEntry] = []
        func emit(_ id: String, _ key: String, _ zh: String, _ enMsg: String) {
            out.append(ValidationEntry(id: id, fieldKey: key, message: en ? enMsg : zh))
        }

        if !ignoringKeys.contains("latencyTestURL"),
            !GeneralSettings.isValidLatencyTestURL(general.latencyTestURL)
        {
            emit(
                "url-latencyTestURL", "latencyTestURL",
                "测速地址需为包含有效主机的 http:// 或 https:// 链接。",
                "Latency test URL must use http:// or https:// with a valid host.")
        }
        if !ignoringKeys.contains("latencyConcurrency"),
            !GeneralSettings.latencyConcurrencyRange.contains(general.latencyConcurrency)
        {
            emit(
                "range-latencyConcurrency", "latencyConcurrency",
                "延迟测试并发数需在 1–128 之间。",
                "Latency test concurrency must be between 1 and 128.")
        }
        if !ignoringKeys.contains("latencyTimeout"), !(500...30000).contains(general.latencyTimeoutMs) {
            emit(
                "range-latencyTimeout", "latencyTimeout",
                "测速超时需在 500–30000 ms 之间。",
                "Latency timeout must be between 500 and 30000 ms.")
        }
        if !ignoringKeys.contains("controllerPort"), !(1...65535).contains(controller.port) {
            emit(
                "range-controllerPort", "controllerPort",
                "管理接口端口需在 1–65535 之间。",
                "Controller port must be between 1 and 65535.")
        }
        if controller.allowLAN && controller.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            emit(
                "ctrl-lan-secret", "controllerSecret",
                "允许局域网访问管理接口前，请先设置访问密钥。",
                "Set a controller secret before allowing LAN access to the controller.")
        }
        if !ignoringKeys.contains("tunMTU") {
            if !(576...65535).contains(tun.mtu) {
                emit(
                    "range-tunMTU", "tunMTU", "TUN MTU 需在 576–65535 之间。",
                    "TUN MTU must be between 576 and 65535.")
            } else if !tunMTURange.contains(tun.mtu) {
                emit(
                    "cross-ipv6-mtu", "tunMTU",
                    "开启 IPv6 时，TUN MTU 不能小于 1280。",
                    "TUN MTU must be at least 1280 when IPv6 is enabled.")
            }
        }
        if !ignoringKeys.contains("tunDevice") {
            let trimmedDevice = tun.device.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDevice.isEmpty {
                let suffix = trimmedDevice.dropFirst(4)
                let isValidUtun =
                    trimmedDevice.hasPrefix("utun") && !suffix.isEmpty
                    && suffix.allSatisfy({ $0.isASCII && $0.isNumber })
                    && (Int16(suffix).map { $0 >= 0 } ?? false)
                if !isValidUtun {
                    emit(
                        "format-tunDevice", "tunDevice",
                        "TUN 网卡设备名需留空或为 utun0–utun32767（如 utun1989）。",
                        "TUN device name must be empty or match utun0–utun32767 (e.g., utun1989).")
                }
            }
        }
        if !ignoringKeys.contains("tunRouteExclude") {
            for rawExclude in tun.routeExclude {
                let trimmed = rawExclude.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let isValidCIDR =
                    (MihomoTunPrefix<UInt32>(trimmed, address: TunIPv4.parse) != nil)
                    || (MihomoTunIPv6.Prefix(trimmed, address: MihomoTunIPv6.address) != nil)
                if !isValidCIDR {
                    emit(
                        "format-tunRouteExclude", "tunRouteExclude",
                        "TUN 排除路由 CIDR 格式无效：「\(trimmed)」（示例：192.168.0.0/16 或 fd00::/8）。",
                        "Invalid TUN excluded route CIDR '\(trimmed)' (e.g., 192.168.0.0/16 or fd00::/8).")
                    break
                }
            }
        }
        if !ignoringKeys.contains("systemProxyBypass") {
            if systemProxy.bypass.count > 256 {
                emit(
                    "range-systemProxyBypassCount", "systemProxyBypass",
                    "绕过系统代理列表最多支持 256 个条目。",
                    "System proxy bypass list cannot exceed 256 entries.")
            } else if let oversize = systemProxy.bypass.first(where: { $0.utf8.count > 512 }) {
                let preview = String(oversize.prefix(24))
                emit(
                    "range-systemProxyBypassItem", "systemProxyBypass",
                    "绕过系统代理条目「\(preview)…」超过 512 字节上限。",
                    "System proxy bypass entry '\(preview)…' exceeds 512 bytes.")
            }
        }
        if !ignoringKeys.contains("geoInterval"), geo.autoUpdate && !(1...720).contains(geo.intervalHours) {
            emit(
                "range-geoInterval", "geoInterval",
                "GEO 自动更新间隔需在 1–720 小时之间。",
                "GEO auto-update interval must be between 1 and 720 hours.")
        }
        for (key, label, url) in [
            ("geoIPURL", "GeoIP", geo.geoIPURL),
            ("geoSiteURL", "GeoSite", geo.geoSiteURL),
            ("mmdbURL", "MMDB", geo.mmdbURL),
            ("asnURL", "ASN", geo.asnURL),
        ] where !ignoringKeys.contains(key) {
            let scheme = url.scheme?.lowercased() ?? ""
            if !(scheme == "http" || scheme == "https") || (url.host?.isEmpty ?? true) {
                emit(
                    "url-\(key)", key,
                    "\(label) 下载地址需为包含有效主机的 http:// 或 https:// 链接。",
                    "\(label) download URL must use http:// or https:// with a valid host.")
            }
        }

        var usedPorts: [Int: String] =
            ignoringKeys.contains("controllerPort") ? [:] : [controller.port: en ? "Controller" : "管理接口"]
        for (key, name, port) in [
            ("mixedPort", en ? "Mixed" : "混合端口", proxy.listeners.mixed),
            ("httpPort", "HTTP", proxy.listeners.http),
            ("socksPort", "SOCKS", proxy.listeners.socks),
        ] where port.enabled && !ignoringKeys.contains(key) {
            if !(1...65535).contains(port.number) {
                emit(
                    "range-\(key)", key,
                    "\(name)端口需在 1–65535 之间。",
                    "\(name) port must be between 1 and 65535.")
            } else if let conflict = usedPorts[port.number] {
                emit(
                    "conflict-\(key)", key,
                    "端口 \(port.number) 在\(conflict)与\(name)之间冲突。",
                    "Port \(port.number) conflicts between \(conflict) and \(name).")
            } else {
                usedPorts[port.number] = name
            }
        }
        return out
    }

    func validate() throws {
        if let first = collectValidationEntries().first {
            throw AppError.invalidInput(first.message)
        }
    }

    static func terminalProxyCommand(
        for listeners: ListenerSettings,
        host: String = "127.0.0.1",
        shell: TerminalProxyShell = .bashZsh
    ) -> String {
        let http = listeners.effectiveHTTPPort
        let socks = listeners.effectiveSOCKSPort
        guard http != nil || socks != nil else { return "" }

        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed.utf8.allSatisfy({ byte in
                (byte >= 0x30 && byte <= 0x39)
                    || (byte >= 0x41 && byte <= 0x5A)
                    || (byte >= 0x61 && byte <= 0x7A)
                    || byte == 0x2E || byte == 0x3A || byte == 0x2D
                    || byte == 0x5B || byte == 0x5D
            })
        else { return "" }
        let hasOpenBracket = trimmed.contains("[")
        let hasCloseBracket = trimmed.contains("]")
        if hasOpenBracket || hasCloseBracket {
            guard trimmed.hasPrefix("["), trimmed.hasSuffix("]"),
                trimmed.dropFirst().dropLast().allSatisfy({ $0 != "[" && $0 != "]" })
            else { return "" }
        }
        let urlHost = (trimmed.contains(":") && !hasOpenBracket) ? "[\(trimmed)]" : trimmed

        switch shell {
        case .bashZsh:
            var parts: [String] = []
            if let http {
                parts.append("https_proxy=http://\(urlHost):\(http)")
                parts.append("http_proxy=http://\(urlHost):\(http)")
            }
            if let socks { parts.append("all_proxy=socks5://\(urlHost):\(socks)") }
            return "export " + parts.joined(separator: " ")
        case .fish:
            var parts: [String] = []
            if let http {
                parts.append("set -gx https_proxy http://\(urlHost):\(http)")
                parts.append("set -gx http_proxy http://\(urlHost):\(http)")
            }
            if let socks { parts.append("set -gx all_proxy socks5://\(urlHost):\(socks)") }
            return parts.joined(separator: "; ")
        case .cmd:
            var lines: [String] = []
            if let http {
                lines.append("set http_proxy=http://\(urlHost):\(http)")
                lines.append("set https_proxy=http://\(urlHost):\(http)")
            }
            if let socks { lines.append("set all_proxy=socks5://\(urlHost):\(socks)") }
            return lines.joined(separator: "\n")
        case .powerShell:
            var parts: [String] = []
            if let http {
                parts.append("$env:HTTP_PROXY=\"http://\(urlHost):\(http)\"")
                parts.append("$env:HTTPS_PROXY=\"http://\(urlHost):\(http)\"")
            }
            if let socks { parts.append("$env:ALL_PROXY=\"socks5://\(urlHost):\(socks)\"") }
            return parts.joined(separator: "; ")
        }
    }

    static func localProxyHosts() -> [String] {
        var hosts: [String] = ["127.0.0.1"]
        var seen: Set<String> = ["127.0.0.1"]

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return hosts }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                (flags & IFF_RUNNING) != 0,
                (flags & IFF_LOOPBACK) == 0,
                (flags & IFF_POINTOPOINT) == 0,
                let addr = ptr.pointee.ifa_addr,
                addr.pointee.sa_family == UInt8(AF_INET),
                Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size
            else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            if VirtualInterfaceFilter.isExcludedBSDName(name) || name.lowercased().hasPrefix("ap") {
                continue
            }

            var sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let ip: String? = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(INET_ADDRSTRLEN)) {
                buf in
                guard let base = buf.baseAddress,
                    inet_ntop(AF_INET, &sinAddr, base, socklen_t(INET_ADDRSTRLEN)) != nil
                else { return nil }
                return String(cString: base)
            }
            guard let ip, isLANIPv4(ip), seen.insert(ip).inserted else { continue }
            hosts.append(ip)
        }
        return hosts
    }

    static func isLANIPv4(_ address: String) -> Bool {
        guard let ip = TunIPv4.parse(address) else { return false }
        let first = ip >> 24
        let second = (ip >> 16) & 0xFF
        return first == 10 || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
    }
}

extension AppSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case general, proxy, controller, tun, systemProxy, geo, mode, tunEnabled
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            general: c.decodeOrDefault(.general, default: .init()),
            proxy: c.decodeOrDefault(.proxy, default: .init()),
            controller: c.decodeOrDefault(.controller, default: .init()),
            tun: c.decodeOrDefault(.tun, default: .init()),
            systemProxy: c.decodeOrDefault(.systemProxy, default: .init()),
            geo: c.decodeOrDefault(.geo, default: .init()),
            mode: c.decodeOrDefault(.mode, default: .rule),
            tunEnabled: c.decodeOrDefault(.tunEnabled, default: false))
    }
}
