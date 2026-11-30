import ClashYuerHelperProtocol
import Foundation

// MARK: - Core Value Types

public enum CoreArchitecture: String, Codable, Sendable {
    case arm64
    case x86_64

    public static var current: CoreArchitecture {
        #if arch(arm64)
            return .arm64
        #else
            return .x86_64
        #endif
    }
}

public struct CoreCompileInput: Sendable {
    public let subscriptionYAML: String
    public let preparsedSubscription: YAMLMapping?
    public let overrideYAMLs: [String]
    public let settings: AppSettings
    public let modeOverride: CoreMode?
    public let ipv6Available: Bool?

    public init(
        subscriptionYAML: String,
        preparsedSubscription: YAMLMapping? = nil,
        overrideYAMLs: [String] = [],
        settings: AppSettings,
        modeOverride: CoreMode? = nil,
        ipv6Available: Bool? = nil
    ) {
        self.subscriptionYAML = subscriptionYAML
        self.preparsedSubscription = preparsedSubscription
        self.overrideYAMLs = overrideYAMLs
        self.settings = settings
        self.modeOverride = modeOverride
        self.ipv6Available = ipv6Available
    }
}

public struct CompiledCoreConfig: Sendable {
    public let yaml: String
    public let sha256: String
    public let hotPatchBaseSHA256: String
    public let effectiveMode: CoreMode
    public let effectiveLogLevel: LogLevel
    public let tunEnabled: Bool
    public let autoDNSAllowed: Bool
    public let tunPlan: HelperTunNetworkPlan?
    public let tunDNSServers: [String]
    public let tunSection: YAMLMapping?
    public let providerPaths: [String: String]
    public let controllerEndpoint: CoreControllerEndpoint
    public let controllerAllowLAN: Bool
    public let listeners: ListenerSettings

    public init(
        yaml: String,
        sha256: String,
        hotPatchBaseSHA256: String? = nil,
        effectiveMode: CoreMode = .rule,
        effectiveLogLevel: LogLevel = .info,
        tunEnabled: Bool,
        autoDNSAllowed: Bool,
        tunPlan: HelperTunNetworkPlan?,
        tunDNSServers: [String] = [],
        tunSection: YAMLMapping? = nil,
        providerPaths: [String: String] = [:],
        controllerEndpoint: CoreControllerEndpoint,
        controllerAllowLAN: Bool = false,
        listeners: ListenerSettings
    ) {
        self.yaml = yaml
        self.sha256 = sha256
        self.hotPatchBaseSHA256 = hotPatchBaseSHA256 ?? sha256
        self.effectiveMode = effectiveMode
        self.effectiveLogLevel = effectiveLogLevel
        self.tunEnabled = tunEnabled
        self.autoDNSAllowed = autoDNSAllowed
        self.tunPlan = tunPlan
        self.tunDNSServers = tunDNSServers
        self.tunSection = tunSection
        self.providerPaths = providerPaths
        self.controllerEndpoint = controllerEndpoint
        self.controllerAllowLAN = controllerAllowLAN
        self.listeners = listeners
    }
}

public struct CoreControllerEndpoint: Equatable, Hashable, Sendable {
    public let host: String
    public let port: Int
    public let secret: String

    public init(host: String = "127.0.0.1", port: Int, secret: String) {
        self.host = host
        self.port = port
        self.secret = secret
    }
}

public struct CoreLaunchSpec: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let workingDirectory: URL
    public let configOverrideYAML: String?

    public init(
        executableURL: URL,
        arguments: [String],
        workingDirectory: URL,
        configOverrideYAML: String? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.configOverrideYAML = configOverrideYAML
    }
}

public struct CoreObservedConfig: Equatable, Sendable {
    public let mode: CoreMode
    public let tunEnabled: Bool
    public let allowLAN: Bool
    public let ipv6: Bool
    public let logLevel: LogLevel
    public let mixedPort: Int
    public let httpPort: Int
    public let socksPort: Int

    public init(
        mode: CoreMode, tunEnabled: Bool, allowLAN: Bool, ipv6: Bool,
        logLevel: LogLevel, mixedPort: Int, httpPort: Int, socksPort: Int
    ) {
        self.mode = mode
        self.tunEnabled = tunEnabled
        self.allowLAN = allowLAN
        self.ipv6 = ipv6
        self.logLevel = logLevel
        self.mixedPort = mixedPort
        self.httpPort = httpPort
        self.socksPort = socksPort
    }

    public func with(mode: CoreMode) -> CoreObservedConfig {
        CoreObservedConfig(
            mode: mode, tunEnabled: tunEnabled, allowLAN: allowLAN, ipv6: ipv6,
            logLevel: logLevel, mixedPort: mixedPort, httpPort: httpPort, socksPort: socksPort)
    }
}

public struct CoreReleaseAsset: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let downloadURL: URL
    public let expectedSize: Int64
    public let expectedSHA256: String?
}

public struct CoreReleaseInfo: Equatable, Sendable {
    public let engineID: String
    public let version: String
    public let repository: String
    public let assets: [CoreReleaseAsset]
}
