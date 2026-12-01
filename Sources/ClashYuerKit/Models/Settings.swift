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
        if (try? decoder.container(keyedBy: AnyKey.self)) != nil {
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { return }
        if (try? single.decode(Bool.self)) != nil { return }
        if (try? single.decode(Double.self)) != nil { return }
        if (try? single.decode(String.self)) != nil { return }
        throw DecodingError.dataCorruptedError(in: single, debugDescription: "Unsupported JSON token")
    }
}

public extension KeyedDecodingContainer {
    func decodeOrDefault<T: Decodable>(_ key: Key, default defaultValue: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? defaultValue
    }

    func decodeLossyArray<T: Decodable>(_ key: Key, strictContainer: Bool = false) throws -> [T] {
        try decodeLossyArrayWithCount(key, strictContainer: strictContainer).items
    }

    func decodeLossyArrayWithCount<T: Decodable>(
        _ key: Key, strictContainer: Bool = false
    ) throws -> (items: [T], droppedCount: Int) {
        guard contains(key) else { return ([], 0) }
        if (try? decodeNil(forKey: key)) == true { return ([], 0) }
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

public enum ProductInfo {
    public static let name = "ClashYuer"
    public static let bundleIdentifier = "com.clashyuer"
    public static let version = "1.0.0"
    public static let defaultEngineID = "mihomo"
}

public enum AppearanceMode: String, Codable, CaseIterable, Sendable {
    case system, light, dark
}

public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    private static let zhHansLocale = Locale(identifier: "zh-Hans")
    private static let enUSLocale = Locale(identifier: "en_US_POSIX")
    private static let enDisplayLocale = Locale(identifier: "en_US")

    public var locale: Locale {
        switch self {
        case .simplifiedChinese: Self.zhHansLocale
        case .english: Self.enDisplayLocale
        }
    }
}

public enum MenuDisplayMode: String, Codable, CaseIterable, Sendable {
    case iconOnly = "icon_only"
    case speedOnly = "speed_only"
    case iconAndSpeed = "icon_and_speed"
}

public enum LogLevel: String, Codable, CaseIterable, Sendable {
    case silent, error, warning, info, debug
}

public enum CoreMode: String, Codable, CaseIterable, Sendable {
    case rule, global, direct
}

public enum TunStack: String, Codable, CaseIterable, Sendable {
    case mixed, system, gvisor

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.lowercased() ?? ""
        self = TunStack(rawValue: raw) ?? .mixed
    }
}

public enum ProxyMode: String, Codable, CaseIterable, Sendable {
    case manual, pac
}

public enum TerminalProxyShell: String, CaseIterable, Sendable {
    case bashZsh
    case fish
    case cmd
    case powerShell

    public var displayTitle: String {
        switch self {
        case .bashZsh: "Bash / Zsh"
        case .fish: "Fish"
        case .cmd: "CMD"
        case .powerShell: "PowerShell"
        }
    }

    public static func shells(forHost host: String) -> [Self] {
        host == "127.0.0.1" ? [.bashZsh, .fish] : [.bashZsh, .fish, .cmd, .powerShell]
    }
}

// MARK: - Settings Structs

public struct ListenerPort: Codable, Equatable, Sendable {
    public var number: Int
    public var enabled: Bool

    public init(number: Int = 7890, enabled: Bool = false) {
        self.number = number
        self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            number: c.decodeOrDefault(.number, default: 7890),
            enabled: c.decodeOrDefault(.enabled, default: false))
    }
}

public struct ListenerSettings: Codable, Equatable, Sendable {
    public var mixed: ListenerPort
    public var http: ListenerPort
    public var socks: ListenerPort

    private enum CodingKeys: String, CodingKey {
        case mixed, http, socks
    }

    public init(
        mixed: ListenerPort = .init(number: 7890, enabled: true),
        http: ListenerPort = .init(number: 7891, enabled: false),
        socks: ListenerPort = .init(number: 7892, enabled: false)
    ) {
        self.mixed = mixed
        self.http = http
        self.socks = socks
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mixed: c.decodeOrDefault(.mixed, default: .init(number: 7890, enabled: true)),
            http: c.decodeOrDefault(.http, default: .init(number: 7891, enabled: false)),
            socks: c.decodeOrDefault(.socks, default: .init(number: 7892, enabled: false)))
    }

    public var effectiveHTTPPort: Int? {
        if http.enabled && (1...65535).contains(http.number) { return http.number }
        if mixed.enabled && (1...65535).contains(mixed.number) { return mixed.number }
        return nil
    }

    public var effectiveSOCKSPort: Int? {
        if socks.enabled && (1...65535).contains(socks.number) { return socks.number }
        if mixed.enabled && (1...65535).contains(mixed.number) { return mixed.number }
        return nil
    }

    public var primaryMixedPort: Int? {
        if mixed.enabled && (1...65535).contains(mixed.number) { return mixed.number }
        return effectiveHTTPPort ?? effectiveSOCKSPort
    }

    public var hasProxyListener: Bool {
        effectiveHTTPPort != nil || effectiveSOCKSPort != nil
    }

    public var hasAnyEnabledListener: Bool {
        hasProxyListener
    }
}

public struct GeneralSettings: Codable, Equatable, Sendable {
    public static let defaultLatencyTestURL = "http://www.gstatic.com/generate_204"
    public static let defaultLatencyTimeoutMs = 5000
    public static let defaultLatencyConcurrency = 24
    public static let latencyConcurrencyRange = 1...128
    public static let latencyTestURLPresets: [(label: String, url: String)] = [
        ("Gstatic (HTTP 204)", "http://www.gstatic.com/generate_204"),
        ("Cloudflare (HTTP 204)", "http://cp.cloudflare.com/generate_204"),
        ("Gstatic (HTTPS 204)", "https://www.gstatic.com/generate_204"),
        ("Apple Captive", "http://www.apple.com/library/test/success.html"),
        ("Firefox DetectPortal", "http://detectportal.firefox.com/success.txt"),
    ]

    public var launchAtLogin: Bool
    public var appearance: AppearanceMode
    public var language: AppLanguage
    public var menuDisplay: MenuDisplayMode
    public var latencyTestURL: String
    public var latencyConcurrency: Int
    public var latencyTimeoutMs: Int
    public var hotReloadOnSubscriptionSwitch: Bool
    public var closeConnectionsOnHotReload: Bool
    public var autoCloseConnections: Bool
    public var autoCloseGroupConnectionsOnly: Bool

    public init(
        launchAtLogin: Bool = false,
        appearance: AppearanceMode = .system,
        language: AppLanguage = .simplifiedChinese,
        menuDisplay: MenuDisplayMode = .iconAndSpeed,
        latencyTestURL: String = GeneralSettings.defaultLatencyTestURL,
        latencyConcurrency: Int = GeneralSettings.defaultLatencyConcurrency,
        latencyTimeoutMs: Int = GeneralSettings.defaultLatencyTimeoutMs,
        hotReloadOnSubscriptionSwitch: Bool = false,
        closeConnectionsOnHotReload: Bool = false,
        autoCloseConnections: Bool = true,
        autoCloseGroupConnectionsOnly: Bool = false
    ) {
        self.launchAtLogin = launchAtLogin
        self.appearance = appearance
        self.language = language
        self.menuDisplay = menuDisplay
        self.latencyTestURL = latencyTestURL
        self.latencyConcurrency = latencyConcurrency
        self.latencyTimeoutMs = latencyTimeoutMs
        self.hotReloadOnSubscriptionSwitch = hotReloadOnSubscriptionSwitch
        self.closeConnectionsOnHotReload = closeConnectionsOnHotReload
        self.autoCloseConnections = autoCloseConnections
        self.autoCloseGroupConnectionsOnly = autoCloseGroupConnectionsOnly
    }

    public init(from decoder: any Decoder) throws {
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
            hotReloadOnSubscriptionSwitch: c.decodeOrDefault(
                .hotReloadOnSubscriptionSwitch, default: false),
            closeConnectionsOnHotReload: c.decodeOrDefault(
                .closeConnectionsOnHotReload, default: false),
            autoCloseConnections: c.decodeOrDefault(.autoCloseConnections, default: true),
            autoCloseGroupConnectionsOnly: c.decodeOrDefault(
                .autoCloseGroupConnectionsOnly, default: false))
    }

    public static func isValidLatencyTestURL(_ raw: String) -> Bool {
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

public struct ProxySettings: Codable, Equatable, Sendable {
    public var listeners: ListenerSettings
    public var allowLAN: Bool
    public var ipv6: Bool
    public var tcpConcurrent: Bool
    public var logLevel: LogLevel

    public init(
        listeners: ListenerSettings = .init(),
        allowLAN: Bool = false,
        ipv6: Bool = false,
        tcpConcurrent: Bool = true,
        logLevel: LogLevel = .info
    ) {
        self.listeners = listeners
        self.allowLAN = allowLAN
        self.ipv6 = ipv6
        self.tcpConcurrent = tcpConcurrent
        self.logLevel = logLevel
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            listeners: c.decodeOrDefault(.listeners, default: .init()),
            allowLAN: c.decodeOrDefault(.allowLAN, default: false),
            ipv6: c.decodeOrDefault(.ipv6, default: false),
            tcpConcurrent: c.decodeOrDefault(.tcpConcurrent, default: true),
            logLevel: c.decodeOrDefault(.logLevel, default: .info))
    }
}

public struct TunSettings: Codable, Equatable, Sendable {
    public static let defaultDNSHijack: [String] = ["any:53"]
    public static let defaultRouteExclude: [String] = [
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
        "100.64.0.0/10", "169.254.0.0/16", "fc00::/7", "fe80::/10",
    ]

    public var stack: TunStack
    public var device: String
    public var mtu: Int
    public var strictRoute: Bool
    public var autoRoute: Bool
    public var autoDetectInterface: Bool
    public var autoDNS: Bool
    public var dnsHijack: [String]
    public var routeExclude: [String]

    public init(
        stack: TunStack = .mixed,
        device: String = "utun1989",
        mtu: Int = 9000,
        strictRoute: Bool = true,
        autoRoute: Bool = true,
        autoDetectInterface: Bool = true,
        autoDNS: Bool = true,
        dnsHijack: [String] = TunSettings.defaultDNSHijack,
        routeExclude: [String] = TunSettings.defaultRouteExclude
    ) {
        self.stack = stack
        self.device = device
        self.mtu = mtu
        self.strictRoute = strictRoute
        self.autoRoute = autoRoute
        self.autoDetectInterface = autoDetectInterface
        self.autoDNS = autoDNS
        self.dnsHijack = dnsHijack
        self.routeExclude = routeExclude
    }

    public init(from decoder: any Decoder) throws {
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

public struct SystemProxySettings: Codable, Equatable, Sendable {
    public static let defaultBypass: [String] = [
        "127.0.0.1", "localhost", "*.local", "10.0.0.0/8",
        "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "::1",
    ]

    public var mode: ProxyMode
    public var enabled: Bool
    public var bypass: [String]

    public init(
        mode: ProxyMode = .manual,
        enabled: Bool = false,
        bypass: [String] = SystemProxySettings.defaultBypass
    ) {
        self.mode = mode
        self.enabled = enabled
        self.bypass = bypass
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: c.decodeOrDefault(.mode, default: .manual),
            enabled: c.decodeOrDefault(.enabled, default: false),
            bypass: c.decodeOrDefault(.bypass, default: SystemProxySettings.defaultBypass))
    }
}

public struct GeoSettings: Codable, Equatable, Sendable {
    public static let defaultGeoIPURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat")!
    public static let defaultGeoSiteURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat")!
    public static let defaultMMDBURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/country.mmdb")!
    public static let defaultASNURL = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb")!

    public var datMode: Bool
    public var autoUpdate: Bool
    public var intervalHours: Int
    public var geoIPURL: URL
    public var geoSiteURL: URL
    public var mmdbURL: URL
    public var asnURL: URL

    public init(
        datMode: Bool = false,
        autoUpdate: Bool = true,
        intervalHours: Int = 24,
        geoIPURL: URL = GeoSettings.defaultGeoIPURL,
        geoSiteURL: URL = GeoSettings.defaultGeoSiteURL,
        mmdbURL: URL = GeoSettings.defaultMMDBURL,
        asnURL: URL = GeoSettings.defaultASNURL
    ) {
        self.datMode = datMode
        self.autoUpdate = autoUpdate
        self.intervalHours = intervalHours
        self.geoIPURL = geoIPURL
        self.geoSiteURL = geoSiteURL
        self.mmdbURL = mmdbURL
        self.asnURL = asnURL
    }

    public init(from decoder: any Decoder) throws {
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

public struct ControllerSettings: Codable, Equatable, Sendable {
    public var port: Int
    public var allowLAN: Bool
    public var allowedOrigins: [String]
    public var secret: String

    public init(
        port: Int = 9090, allowLAN: Bool = false, allowedOrigins: [String] = [], secret: String = ""
    ) {
        self.port = port
        self.allowLAN = allowLAN
        self.allowedOrigins = allowedOrigins
        self.secret = secret
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            port: c.decodeOrDefault(.port, default: 9090),
            allowLAN: c.decodeOrDefault(.allowLAN, default: false),
            allowedOrigins: c.decodeOrDefault(.allowedOrigins, default: []),
            secret: c.decodeOrDefault(.secret, default: ""))
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var general: GeneralSettings
    public var proxy: ProxySettings
    public var controller: ControllerSettings
    public var tun: TunSettings
    public var systemProxy: SystemProxySettings
    public var geo: GeoSettings
    public var mode: CoreMode
    public var tunEnabled: Bool

    public init(
        general: GeneralSettings = .init(),
        proxy: ProxySettings = .init(),
        controller: ControllerSettings = .init(),
        tun: TunSettings = .init(),
        systemProxy: SystemProxySettings = .init(),
        geo: GeoSettings = .init(),
        mode: CoreMode = .rule,
        tunEnabled: Bool = false
    ) {
        self.general = general
        self.proxy = proxy
        self.controller = controller
        self.tun = tun
        self.systemProxy = systemProxy
        self.geo = geo
        self.mode = mode
        self.tunEnabled = tunEnabled
    }

    public init(from decoder: any Decoder) throws {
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

    public struct ValidationEntry: Sendable, Equatable {
        public let id: String
        public let fieldKey: String
        public let message: String
    }

    public func collectValidationEntries(ignoringKeys: Set<String> = []) -> [ValidationEntry] {
        let en = general.language == .english
        var out: [ValidationEntry] = []

        if !ignoringKeys.contains("latencyTestURL"),
            !GeneralSettings.isValidLatencyTestURL(general.latencyTestURL)
        {
            out.append(
                ValidationEntry(
                    id: "url-latencyTestURL",
                    fieldKey: "latencyTestURL",
                    message: en
                        ? "Latency test URL must use http:// or https:// with a valid host."
                        : "测速地址需为包含有效主机的 http:// 或 https:// 链接。"))
        }
        if !ignoringKeys.contains("latencyConcurrency"),
            !GeneralSettings.latencyConcurrencyRange.contains(general.latencyConcurrency)
        {
            out.append(
                ValidationEntry(
                    id: "range-latencyConcurrency",
                    fieldKey: "latencyConcurrency",
                    message: en
                        ? "Latency test concurrency must be between 1 and 128."
                        : "延迟测试并发数需在 1–128 之间。"))
        }
        if !ignoringKeys.contains("latencyTimeout"), !(500...30000).contains(general.latencyTimeoutMs) {
            out.append(
                ValidationEntry(
                    id: "range-latencyTimeout",
                    fieldKey: "latencyTimeout",
                    message: en
                        ? "Latency timeout must be between 500 and 30000 ms."
                        : "测速超时需在 500–30000 ms 之间。"))
        }
        if !ignoringKeys.contains("controllerPort"), !(1...65535).contains(controller.port) {
            out.append(
                ValidationEntry(
                    id: "range-controllerPort",
                    fieldKey: "controllerPort",
                    message: en ? "Controller port must be between 1 and 65535." : "管理接口端口需在 1–65535 之间。"))
        }
        if controller.allowLAN && controller.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(
                ValidationEntry(
                    id: "ctrl-lan-secret",
                    fieldKey: "controllerSecret",
                    message: en
                        ? "Set a controller secret before allowing LAN access to the controller."
                        : "允许局域网访问管理接口前，请先设置访问密钥。"))
        }
        if !ignoringKeys.contains("tunMTU") {
            if !(576...65535).contains(tun.mtu) {
                out.append(
                    ValidationEntry(
                        id: "range-tunMTU",
                        fieldKey: "tunMTU",
                        message: en ? "TUN MTU must be between 576 and 65535." : "TUN MTU 需在 576–65535 之间。"))
            } else if proxy.ipv6 && tun.mtu < 1280 {
                out.append(
                    ValidationEntry(
                        id: "cross-ipv6-mtu",
                        fieldKey: "tunMTU",
                        message: en
                            ? "TUN MTU must be at least 1280 when IPv6 is enabled."
                            : "开启 IPv6 时，TUN MTU 不能小于 1280。"))
            }
        }
        if !ignoringKeys.contains("tunDevice") {
            let trimmedDevice = tun.device.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDevice.isEmpty {
                let suffix = trimmedDevice.dropFirst(4)
                let isValidUtun =
                    trimmedDevice.hasPrefix("utun")
                    && !suffix.isEmpty
                    && suffix.allSatisfy(\.isASCII)
                    && suffix.allSatisfy(\.isNumber)
                    && (Int16(suffix).map { $0 >= 0 } ?? false)
                if !isValidUtun {
                    out.append(
                        ValidationEntry(
                            id: "format-tunDevice",
                            fieldKey: "tunDevice",
                            message: en
                                ? "TUN device name must be empty or match utun0–utun32767 (e.g., utun1989)."
                                : "TUN 网卡设备名需留空或为 utun0–utun32767（如 utun1989）。"))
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
                    out.append(
                        ValidationEntry(
                            id: "format-tunRouteExclude",
                            fieldKey: "tunRouteExclude",
                            message: en
                                ? "Invalid TUN excluded route CIDR '\(trimmed)' (e.g., 192.168.0.0/16 or fd00::/8)."
                                : "TUN 排除路由 CIDR 格式无效：「\(trimmed)」（示例：192.168.0.0/16 或 fd00::/8）。"))
                    break
                }
            }
        }
        if !ignoringKeys.contains("geoInterval"), geo.autoUpdate && !(1...720).contains(geo.intervalHours) {
            out.append(
                ValidationEntry(
                    id: "range-geoInterval",
                    fieldKey: "geoInterval",
                    message: en
                        ? "GEO auto-update interval must be between 1 and 720 hours."
                        : "GEO 自动更新间隔需在 1–720 小时之间。"))
        }
        for (key, label, url) in [
            ("geoIPURL", "GeoIP", geo.geoIPURL),
            ("geoSiteURL", "GeoSite", geo.geoSiteURL),
            ("mmdbURL", "MMDB", geo.mmdbURL),
            ("asnURL", "ASN", geo.asnURL),
        ] where !ignoringKeys.contains(key) {
            let scheme = url.scheme?.lowercased() ?? ""
            if !(scheme == "http" || scheme == "https") || (url.host?.isEmpty ?? true) {
                out.append(
                    ValidationEntry(
                        id: "url-\(key)",
                        fieldKey: key,
                        message: en
                            ? "\(label) download URL must use http:// or https:// with a valid host."
                            : "\(label) 下载地址需为包含有效主机的 http:// 或 https:// 链接。"))
            }
        }

        var usedPorts: [Int: String] =
            ignoringKeys.contains("controllerPort") ? [:] : [controller.port: en ? "Controller" : "管理接口"]
        let entries: [(String, String, ListenerPort)] = [
            ("mixedPort", en ? "Mixed" : "混合端口", proxy.listeners.mixed),
            ("httpPort", "HTTP", proxy.listeners.http),
            ("socksPort", "SOCKS", proxy.listeners.socks),
        ]
        for (key, name, port) in entries where port.enabled && !ignoringKeys.contains(key) {
            if !(1...65535).contains(port.number) {
                out.append(
                    ValidationEntry(
                        id: "range-\(key)",
                        fieldKey: key,
                        message: en
                            ? "\(name) port must be between 1 and 65535."
                            : "\(name)端口需在 1–65535 之间。"))
            } else if let conflict = usedPorts[port.number] {
                out.append(
                    ValidationEntry(
                        id: "conflict-\(key)",
                        fieldKey: key,
                        message: en
                            ? "Port \(port.number) conflicts between \(conflict) and \(name)."
                            : "端口 \(port.number) 在\(conflict)与\(name)之间冲突。"))
            } else {
                usedPorts[port.number] = name
            }
        }
        return out
    }

    public func validate() throws {
        if let first = collectValidationEntries().first {
            throw AppError.invalidInput(first.message)
        }
    }

    public static func terminalProxyCommand(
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
            if let socks {
                parts.append("all_proxy=socks5://\(urlHost):\(socks)")
            }
            return "export " + parts.joined(separator: " ")

        case .fish:
            var parts: [String] = []
            if let http {
                parts.append("set -gx https_proxy http://\(urlHost):\(http)")
                parts.append("set -gx http_proxy http://\(urlHost):\(http)")
            }
            if let socks {
                parts.append("set -gx all_proxy socks5://\(urlHost):\(socks)")
            }
            return parts.joined(separator: "; ")

        case .cmd:
            var lines: [String] = []
            if let http {
                lines.append("set http_proxy=http://\(urlHost):\(http)")
                lines.append("set https_proxy=http://\(urlHost):\(http)")
            }
            if let socks {
                lines.append("set all_proxy=socks5://\(urlHost):\(socks)")
            }
            return lines.joined(separator: "\n")

        case .powerShell:
            var parts: [String] = []
            if let http {
                parts.append("$env:HTTP_PROXY=\"http://\(urlHost):\(http)\"")
                parts.append("$env:HTTPS_PROXY=\"http://\(urlHost):\(http)\"")
            }
            if let socks {
                parts.append("$env:ALL_PROXY=\"socks5://\(urlHost):\(socks)\"")
            }
            return parts.joined(separator: "; ")
        }
    }

    public static func localProxyHosts() -> [String] {
        var hosts: [String] = ["127.0.0.1"]
        var seen: Set<String> = ["127.0.0.1"]

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return hosts
        }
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

    public static func isLANIPv4(_ address: String) -> Bool {
        guard let ip = TunIPv4.parse(address) else { return false }
        let first = ip >> 24
        let second = (ip >> 16) & 0xFF
        return first == 10 || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
    }
}
