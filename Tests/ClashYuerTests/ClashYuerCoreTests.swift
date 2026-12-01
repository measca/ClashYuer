import ClashYuerHelperProtocol
import Foundation
import XCTest

@testable import ClashYuerKit

final class ClashYuerCoreTests: XCTestCase {
    private func makeTempStorage() -> AppStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-test-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return AppStorage(rootURL: dir)
    }

    func testStorageSaveLoadAndCorruptPreservation() throws {
        let storage = makeTempStorage()
        var state = storage.loadState()
        XCTAssertFalse(state.settings.controller.secret.isEmpty)

        state.settings.proxy.listeners.mixed.number = 7899
        var sub = Subscription(name: "Test Sub", kind: .local)
        sub.selectedNodes = ["Proxy": "HK-01", "Streaming": "JP-02"]
        state.subscriptions.append(sub)
        state.selectedSubscriptionID = sub.id
        try storage.saveState(state)

        // Second save updates state.json.bak
        state.settings.proxy.allowLAN = true
        try storage.saveState(state)

        let reloaded = storage.loadState()
        XCTAssertEqual(reloaded.settings.proxy.listeners.mixed.number, 7899)
        XCTAssertTrue(reloaded.settings.proxy.allowLAN)
        XCTAssertEqual(reloaded.subscriptions.first?.selectedNodes["Proxy"], "HK-01")

        // Corrupt primary state.json -> must preserve state.corrupt-*.json AND recover from .bak
        try Data("{not-valid-json".utf8).write(to: storage.stateFileURL)
        let recovered = storage.loadStateWithNotice()
        XCTAssertNotNil(recovered.recoveryNotice)
        XCTAssertEqual(recovered.data.settings.proxy.listeners.mixed.number, 7899)
        XCTAssertEqual(recovered.data.subscriptions.count, 1)

        let files = try FileManager.default.contentsOfDirectory(atPath: storage.rootURL.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("state.corrupt-") && $0.hasSuffix(".json") })
    }

    func testLegacyJSONUpgradeForwardAndBackwardCompatibility() throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let subID = UUID()
        // Sparse old JSON: missing many keys, includes unknown enum value, deprecated key, and 1 malformed subscription
        let legacyJSON = """
            {
              "schemaVersion": 1,
              "deprecatedTopLevelField": "ignore-me",
              "settings": {
                "general": {
                  "appearance": "future-neon-mode",
                  "language": "en"
                },
                "proxy": {
                  "listeners": {
                    "mixed": { "number": 7897, "enabled": true }
                  }
                }
              },
              "subscriptions": [
                { "id": "\(subID.uuidString)", "name": "Old Sub" },
                { "broken": true }
              ],
              "selectedSubscriptionID": "\(subID.uuidString)"
            }
            """
        try Data(legacyJSON.utf8).write(to: storage.stateFileURL)

        let loaded = storage.loadStateWithNotice()
        XCTAssertNil(loaded.recoveryNotice)
        // Unknown enum falls back to default without breaking the file
        XCTAssertEqual(loaded.data.settings.general.appearance, .system)
        XCTAssertEqual(loaded.data.settings.general.language, .english)
        // Existing setting preserved
        XCTAssertEqual(loaded.data.settings.proxy.listeners.mixed.number, 7897)
        // Missing fields get defaults
        XCTAssertEqual(loaded.data.settings.tun.mtu, 9000)
        // Lossy array keeps valid subscription and skips malformed entry
        XCTAssertEqual(loaded.data.subscriptions.count, 1)
        XCTAssertEqual(loaded.data.subscriptions.first?.id, subID)
        XCTAssertEqual(loaded.data.subscriptions.first?.selectedNodes, [:])
    }

    func testSettingsPortAndMTUValidation() {
        let valid = AppSettings()
        XCTAssertNoThrow(try valid.validate())

        // Port collision: mixed == controller
        var clashController = AppSettings()
        clashController.proxy.listeners.mixed = ListenerPort(number: 9090, enabled: true)
        clashController.controller.port = 9090
        XCTAssertThrowsError(try clashController.validate())

        // Port collision: mixed == http
        var clashListeners = AppSettings()
        clashListeners.proxy.listeners.mixed = ListenerPort(number: 7890, enabled: true)
        clashListeners.proxy.listeners.http = ListenerPort(number: 7890, enabled: true)
        XCTAssertThrowsError(try clashListeners.validate())

        // Invalid port range
        var invalidPort = AppSettings()
        invalidPort.controller.port = 70000
        XCTAssertThrowsError(try invalidPort.validate())

        // Invalid MTU
        var invalidMTU = AppSettings()
        invalidMTU.tun.mtu = 200
        XCTAssertThrowsError(try invalidMTU.validate())
    }

    @MainActor
    func testZeroListenerSafeguardsAndPreferProxyFallback() async throws {
        // 1. Listener availability helpers detect disabled vs enabled proxy listeners (Mixed/HTTP/SOCKS)
        let none = ListenerSettings(
            mixed: ListenerPort(number: 7890, enabled: false),
            http: ListenerPort(number: 7891, enabled: false),
            socks: ListenerPort(number: 7892, enabled: false))
        XCTAssertFalse(none.hasProxyListener)
        XCTAssertFalse(none.hasAnyEnabledListener)

        var socksOnly = none
        socksOnly.socks.enabled = true
        XCTAssertTrue(socksOnly.hasProxyListener)
        XCTAssertTrue(socksOnly.hasAnyEnabledListener)

        // 2. SystemNetworkManager rejects BOTH manual and PAC modes when no proxy listener is enabled
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "clashyuer-zero-listeners-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = AppStorage(rootURL: dir)
        let networkManager = SystemNetworkManager(storage: storage)

        do {
            try await networkManager.applySystemProxy(
                settings: SystemProxySettings(mode: .manual, enabled: true),
                listeners: none)
            XCTFail("Manual system proxy must fail without HTTP/SOCKS/Mixed listener")
        } catch {}

        do {
            try await networkManager.applySystemProxy(
                settings: SystemProxySettings(mode: .pac, enabled: true),
                listeners: none)
            XCTFail("PAC system proxy must fail without HTTP/SOCKS/Mixed listener")
        } catch {}

        // 3. AppState auto-disables systemProxy on save when proxy listeners are all off, and blocks re-enabling
        let state = AppState(storage: storage)
        state.settings.systemProxy.enabled = true
        state.settings.proxy.allowLAN = true
        state.settings.proxy.listeners = none
        await state.saveSettingsAndSyncCore()
        XCTAssertFalse(
            state.settings.systemProxy.enabled,
            "Saving with zero proxy listeners must auto-disable system proxy")
        XCTAssertTrue(state.settings.proxy.allowLAN, "Allow LAN preference must be preserved while disabled")
        XCTAssertFalse(state.hasProxyListener)

        await state.setSystemProxyEnabled(true)
        XCTAssertFalse(
            state.settings.systemProxy.enabled,
            "Enabling system proxy must be blocked when no proxy listener is enabled")
    }

    func testYAMLCodecMergeAndAliasRejection() throws {
        let base = try YAMLCodec.parseMapping(
            """
            mode: rule
            dns:
              enable: false
              enhanced-mode: fake-ip
            """)
        let overlay = try YAMLCodec.parseMapping(
            """
            dns:
              enable: true
              enhanced-mode: null
            ipv6: true
            """)
        let merged = YAMLCodec.merge(base, overlay: overlay)
        XCTAssertEqual(merged["ipv6"], .scalar(.boolean(true)))
        if case .mapping(let dns) = merged["dns"] {
            XCTAssertEqual(dns["enable"], .scalar(.boolean(true)))
            XCTAssertNil(dns["enhanced-mode"])
        } else {
            XCTFail("Expected dns mapping")
        }

        // Safe anchor/alias & merge-key (`<<:`) expansion works within node/depth budget
        let aliased = try YAMLCodec.parseMapping(
            """
            base: &base
              timeout: 300
              url: https://example.com
            group:
              <<: *base
              name: Auto
            listA: &list [1, 2]
            listB: *list
            """)
        if case .mapping(let grp) = aliased["group"] {
            XCTAssertEqual(grp["timeout"], .scalar(.integer(300)))
            XCTAssertEqual(grp["name"], .scalar(.string("Auto")))
        } else {
            XCTFail("Expected merged group mapping")
        }
        XCTAssertEqual(aliased["listB"], .sequence([.scalar(.integer(1)), .scalar(.integer(2))]))

        // Exponential alias bomb (billion laughs) must be rejected by node budget
        XCTAssertThrowsError(
            try YAMLCodec.parseMapping(
                """
                a: &a ["x", "x", "x", "x", "x", "x", "x", "x", "x", "x"]
                b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
                c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
                d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
                e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
                f: &f [*e, *e, *e, *e, *e, *e, *e, *e, *e, *e]
                """))

        // Comment-only or empty override YAML is allowed by parseOptionalMapping
        XCTAssertEqual(try YAMLCodec.parseOptionalMapping("# comment only\n   \n"), [:])
    }

    func testYAMLCodecClashPartyOverrideModifiers() throws {
        let base = try YAMLCodec.parseMapping(
            """
            rules:
              - DOMAIN,mid1.example.com,PROXY
              - MATCH,PROXY
            dns:
              enable: true
              ipv6: true
              enhanced-mode: fake-ip
              nameserver:
                - 1.1.1.1
              nameserver-policy:
                "+.cn":
                  - 114.114.114.114
            sniffer:
              enable: true
              force-dns-mapping: true
              sniff:
                HTTP:
                  ports: [80]
                TLS:
                  ports: [443]
            """)

        // 1. Prepend (+key), append (key+), nested prepend/append, force-replace (key!), and <key> escapes
        let overlay1 = try YAMLCodec.parseMapping(
            """
            +rules:
              - DOMAIN,top.example.com,DIRECT
            rules+:
              - DOMAIN,bottom.example.com,REJECT
            dns:
              +nameserver:
                - 223.5.5.5
              nameserver+:
                - 8.8.8.8
              nameserver-policy:
                +<+.cn>:
                  - 223.5.5.5
                <+.cn>+:
                  - 119.29.29.29
                "+.lan":
                  - 192.168.1.1
            sniffer!:
              enable: false
            extra:
              +items:
                - first
            """)

        let merged1 = YAMLCodec.merge(base, overlay: overlay1)

        // +rules and rules+
        XCTAssertEqual(
            merged1["rules"],
            .sequence([
                .scalar(.string("DOMAIN,top.example.com,DIRECT")),
                .scalar(.string("DOMAIN,mid1.example.com,PROXY")),
                .scalar(.string("MATCH,PROXY")),
                .scalar(.string("DOMAIN,bottom.example.com,REJECT")),
            ]))
        XCTAssertNil(merged1["+rules"])
        XCTAssertNil(merged1["rules+"])

        // Nested dns prepend/append + escaped <+.cn> + literal +.lan
        guard case .mapping(let dns) = merged1["dns"] else {
            return XCTFail("Expected dns mapping")
        }
        XCTAssertEqual(dns["ipv6"], .scalar(.boolean(true)))
        XCTAssertEqual(
            dns["nameserver"],
            .sequence([
                .scalar(.string("223.5.5.5")),
                .scalar(.string("1.1.1.1")),
                .scalar(.string("8.8.8.8")),
            ]))
        guard case .mapping(let policy) = dns["nameserver-policy"] else {
            return XCTFail("Expected nameserver-policy mapping")
        }
        XCTAssertEqual(
            policy["+.cn"],
            .sequence([
                .scalar(.string("223.5.5.5")),
                .scalar(.string("114.114.114.114")),
                .scalar(.string("119.29.29.29")),
            ]))
        XCTAssertEqual(
            policy["+.lan"],
            .sequence([
                .scalar(.string("192.168.1.1"))
            ]))

        // sniffer! force-replaces entire block (drops force-dns-mapping and sniff)
        XCTAssertEqual(
            merged1["sniffer"],
            .mapping([
                "enable": .scalar(.boolean(false))
            ]))
        XCTAssertNil(merged1["sniffer!"])

        // Modifier inside a brand-new section that didn't exist in base
        XCTAssertEqual(
            merged1["extra"],
            .mapping([
                "items": .sequence([.scalar(.string("first"))])
            ]))

        // 2. Unified 4-stage priority (`key -> key! -> +key -> key+`):
        //    - Any `key!` discards subscription base AND all plain `key` entries (whether before or after `key!`),
        //      symmetrically for both sequences (`rules!:` vs `rules:`) and mappings (`dns!:` vs `dns:`).
        //    - Multiple `key!` blocks across files merge from a blank base using identical normal `key` rules
        //      (deep-merging `dns!:` mappings including `nameserver-policy`, plus nested `+key` / `key+` arrays).
        let earlyPlainOverlay = try YAMLCodec.parseMapping(
            """
            rules:
              - DOMAIN,early-plain-ignored.example.com,PROXY
            dns:
              ipv6: false
              nameserver-policy:
                early-plain.example.com:
                  - 9.9.9.9
            """)
        let coreOverlay = try YAMLCodec.parseMapping(
            """
            rules!:
              - DOMAIN,core-base.example.com,DIRECT
            +rules:
              - DOMAIN,global-top.example.com,DIRECT
            rules+:
              - DOMAIN,global-bot.example.com,REJECT
            dns!:
              enable: true
              fake-ip-filter:
                - +.lan
              nameserver:
                - 223.5.5.5
              nameserver-policy:
                rule-set:cn-domain:
                  - https://dns.alidns.com/dns-query
            """)
        let latePlainOverlay = try YAMLCodec.parseMapping(
            """
            rules:
              - DOMAIN,late-plain-ignored.example.com,PROXY
            dns:
              enhanced-mode: redir-host
              nameserver-policy:
                late-plain.example.com:
                  - 8.8.8.8
            """)
        let cnForceOverlay = try YAMLCodec.parseMapping(
            """
            dns!:
              fake-ip-filter+:
                - rule-set:cn-domain
            """)
        let privateForceOverlay = try YAMLCodec.parseMapping(
            """
            +rules:
              - DOMAIN,private-top.example.com,DIRECT
            dns!:
              +fake-ip-filter:
                - .yl.work
              nameserver-policy:
                "<+.yl.work>":
                  - 192.168.60.1
            """)

        let mergedChain = YAMLCodec.merge(
            base,
            overlays: [
                earlyPlainOverlay, coreOverlay, latePlainOverlay, cnForceOverlay, privateForceOverlay,
            ])
        // `rules!:` shields against both early & late plain `rules:`, while `+rules` and `rules+` wrap top & bottom
        XCTAssertEqual(
            mergedChain["rules"],
            .sequence([
                .scalar(.string("DOMAIN,private-top.example.com,DIRECT")),
                .scalar(.string("DOMAIN,global-top.example.com,DIRECT")),
                .scalar(.string("DOMAIN,core-base.example.com,DIRECT")),
                .scalar(.string("DOMAIN,global-bot.example.com,REJECT")),
            ]))
        // `dns!:` shields against subscription `dns` AND early/late plain `dns:`, while deep-merging all `dns!:` blocks!
        XCTAssertEqual(
            mergedChain["dns"],
            .mapping([
                "enable": .scalar(.boolean(true)),
                "fake-ip-filter": .sequence([
                    .scalar(.string(".yl.work")),
                    .scalar(.string("+.lan")),
                    .scalar(.string("rule-set:cn-domain")),
                ]),
                "nameserver": .sequence([.scalar(.string("223.5.5.5"))]),
                "nameserver-policy": .mapping([
                    "rule-set:cn-domain": .sequence([
                        .scalar(.string("https://dns.alidns.com/dns-query"))
                    ]),
                    "+.yl.work": .sequence([.scalar(.string("192.168.60.1"))]),
                ]),
            ]))

        // 3. Multiple `rules!:` sequences replace in order (matching normal `rules:` mode), while multiple `dns!:`
        //    mappings continue deep-merging `nameserver-policy` and replacing child arrays/scalars per normal `key` rules;
        //    empty `+rules:` / `rules+:` (`null`) remain safe no-ops.
        let subForceAndPatchOverlay = try YAMLCodec.parseMapping(
            """
            rules!:
              - MATCH,DIRECT
            +rules:
              - DOMAIN,sub-top.example.com,PROXY
            rules+:
              - DOMAIN,sub-bot.example.com,DIRECT
            dns!:
              enable: false
              nameserver:
                - 1.1.1.1
              nameserver-policy:
                "+.sub.example.com":
                  - 10.0.0.53
            """)
        let emptyPatchOverlay = try YAMLCodec.parseMapping(
            """
            +rules:
              # commented-out items parse as null and must not delete rules
            rules+:
            """)
        let mergedForce = YAMLCodec.merge(
            base,
            overlays: [
                coreOverlay, privateForceOverlay, subForceAndPatchOverlay, emptyPatchOverlay,
            ])
        XCTAssertEqual(
            mergedForce["rules"],
            .sequence([
                .scalar(.string("DOMAIN,sub-top.example.com,PROXY")),
                .scalar(.string("DOMAIN,private-top.example.com,DIRECT")),
                .scalar(.string("DOMAIN,global-top.example.com,DIRECT")),
                .scalar(.string("MATCH,DIRECT")),
                .scalar(.string("DOMAIN,global-bot.example.com,REJECT")),
                .scalar(.string("DOMAIN,sub-bot.example.com,DIRECT")),
            ]))
        XCTAssertEqual(
            mergedForce["dns"],
            .mapping([
                "enable": .scalar(.boolean(false)),
                "fake-ip-filter": .sequence([
                    .scalar(.string(".yl.work")),
                    .scalar(.string("+.lan")),
                ]),
                "nameserver": .sequence([.scalar(.string("1.1.1.1"))]),
                "nameserver-policy": .mapping([
                    "rule-set:cn-domain": .sequence([
                        .scalar(.string("https://dns.alidns.com/dns-query"))
                    ]),
                    "+.yl.work": .sequence([.scalar(.string("192.168.60.1"))]),
                    "+.sub.example.com": .sequence([.scalar(.string("10.0.0.53"))]),
                ]),
            ]))

        // 3b. Lazy `+key` / `key+` inside `key!` when no plain sub-array exists in the reset block
        let lazyForceOverlay = try YAMLCodec.parseMapping(
            """
            dns!:
              enable: true
              +nameserver:
                - 223.5.5.5
              nameserver+:
                - 119.29.29.29
              +fake-ip-filter:
                - .yl.work
              nameserver-policy:
                +<+.cn>:
                  - 223.5.5.5
                <+.cn>+:
                  - 119.29.29.29
            """)
        let mergedLazyForce = YAMLCodec.merge(base, overlay: lazyForceOverlay)
        XCTAssertEqual(
            mergedLazyForce["dns"],
            .mapping([
                "enable": .scalar(.boolean(true)),
                "fake-ip-filter": .sequence([.scalar(.string(".yl.work"))]),
                "nameserver": .sequence([
                    .scalar(.string("223.5.5.5")),
                    .scalar(.string("119.29.29.29")),
                ]),
                "nameserver-policy": .mapping([
                    "+.cn": .sequence([
                        .scalar(.string("223.5.5.5")),
                        .scalar(.string("119.29.29.29")),
                    ])
                ]),
            ]))

        // 4. `MihomoDriver.extractValidationError` strips leading `level=info` lines and trailing `test failed` boilerplate
        let rawMihomoFailure = """
            time="2026-11-30T11:51:58.650188000+08:00" level=info msg="Start initial configuration in progress"
            time="2026-11-30T11:51:58.653002000+08:00" level=info msg="Geodata Loader mode: memconservative"
            time="2026-11-30T11:51:58.653015000+08:00" level=info msg="Geosite Matcher implementation: succinct"
            time="2026-11-30T11:51:58.653446000+08:00" level=error msg="not found rule-set: cn-domain"
            configuration file /tmp/config.candidate-123.yaml test failed
            """
        XCTAssertEqual(
            MihomoDriver.extractValidationError(from: rawMihomoFailure),
            "not found rule-set: cn-domain")
        XCTAssertEqual(
            MihomoDriver.extractValidationError(from: "Validation failed: invalid-trigger\n"),
            "Validation failed: invalid-trigger")
    }

    func testMihomoCompileOverridesStoreSelectedPreviewAndTunPlan() throws {
        let driver = MihomoDriver()
        var settings = AppSettings()
        settings.controller.port = 9095
        settings.controller.secret = "super-secret-token"
        settings.tunEnabled = true
        settings.tun.device = "utun1999"
        settings.proxy.listeners.mixed = ListenerPort(number: 7890, enabled: true)

        let subYAML = """
            proxies:
              - name: HK-1
                type: ss
                server: 1.2.3.4
                port: 443
                cipher: aes-128-gcm
                password: pass
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [HK-1, DIRECT]
            rules:
              - MATCH,Proxy
            """
        let overrideYAML = """
            dns:
              fake-ip-range: 198.18.0.1/16
            """

        let input = CoreCompileInput(
            subscriptionYAML: subYAML, overrideYAMLs: [overrideYAML], settings: settings)
        let compiled = try driver.compile(input)
        XCTAssertTrue(compiled.tunEnabled)
        XCTAssertTrue(compiled.autoDNSAllowed)
        XCTAssertEqual(compiled.controllerEndpoint.port, 9095)
        XCTAssertTrue(compiled.yaml.contains("super-secret-token"))
        XCTAssertTrue(compiled.yaml.contains("store-selected: true"))
        XCTAssertNotNil(compiled.tunPlan)
        XCTAssertEqual(compiled.tunPlan?.device, "utun1999")

        // Explicit override `store-selected: false` must be respected
        let disableStoreOverride = """
            profile:
              store-selected: false
            """
        let compiledNoStore = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: subYAML, overrideYAMLs: [disableStoreOverride], settings: settings))
        XCTAssertTrue(compiledNoStore.yaml.contains("store-selected: false"))

        // Deterministic SHA-256 across identical compiles (powers SHA-256 skip-restart)
        let compiledAgain = try driver.compile(input)
        XCTAssertEqual(compiled.sha256, compiledAgain.sha256)

        // Preview matches the exact compiled YAML build output (including overrides and raw secret)
        let (preview, previewTruncated) = try driver.compilePreview(input, maxPreviewBytes: 512 * 1024)
        XCTAssertFalse(previewTruncated)
        XCTAssertEqual(preview, compiled.yaml)
        XCTAssertTrue(preview.contains("super-secret-token"))
        XCTAssertFalse(preview.contains("\ncounts:\n"))
    }

    func testTerminalProxyCommandGeneration() {
        let mixed = ListenerSettings(mixed: .init(number: 7890, enabled: true))
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed),
            "export https_proxy=http://127.0.0.1:7890 http_proxy=http://127.0.0.1:7890 all_proxy=socks5://127.0.0.1:7890"
        )
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "192.168.1.23", shell: .bashZsh),
            "export https_proxy=http://192.168.1.23:7890 http_proxy=http://192.168.1.23:7890 all_proxy=socks5://192.168.1.23:7890"
        )
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "192.168.1.23", shell: .cmd),
            "set http_proxy=http://192.168.1.23:7890\nset https_proxy=http://192.168.1.23:7890\nset all_proxy=socks5://192.168.1.23:7890"
        )
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "192.168.1.23", shell: .powerShell),
            "$env:HTTP_PROXY=\"http://192.168.1.23:7890\"; $env:HTTPS_PROXY=\"http://192.168.1.23:7890\"; $env:ALL_PROXY=\"socks5://192.168.1.23:7890\""
        )

        let httpOnly = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: true),
            socks: .init(number: 7892, enabled: false))
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: httpOnly, host: "10.0.0.8", shell: .cmd),
            "set http_proxy=http://10.0.0.8:7891\nset https_proxy=http://10.0.0.8:7891")

        let none = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: false))
        for shell in TerminalProxyShell.allCases {
            XCTAssertEqual(AppSettings.terminalProxyCommand(for: none, shell: shell), "")
        }

        XCTAssertTrue(AppSettings.isLANIPv4("10.0.0.5"))
        XCTAssertTrue(AppSettings.isLANIPv4("172.16.0.1"))
        XCTAssertTrue(AppSettings.isLANIPv4("172.31.255.254"))
        XCTAssertTrue(AppSettings.isLANIPv4("192.168.1.100"))
        XCTAssertFalse(AppSettings.isLANIPv4("127.0.0.1"))
        XCTAssertFalse(AppSettings.isLANIPv4("169.254.1.2"))
        XCTAssertFalse(AppSettings.isLANIPv4("198.18.0.1"))
        XCTAssertFalse(AppSettings.isLANIPv4("172.32.0.1"))
        XCTAssertFalse(AppSettings.isLANIPv4("8.8.8.8"))

        let hosts = AppSettings.localProxyHosts()
        XCTAssertEqual(hosts.first, "127.0.0.1")
        XCTAssertTrue(hosts.dropFirst().allSatisfy { AppSettings.isLANIPv4($0) })
    }

    func testCoreDriverRegistrySupportsPluggableEngines() throws {
        let mihomo = MihomoDriver()
        XCTAssertEqual(mihomo.id, "mihomo")
        XCTAssertEqual(mihomo.displayName, "Mihomo")
    }

    func testSubscriptionUsageHeaderParsing() {
        let usage = SourceFetcher.parseUsageHeader(
            "upload=1024; download=2048; total=1048576; expire=1893456000")
        XCTAssertEqual(usage?.uploadBytes, 1024)
        XCTAssertEqual(usage?.downloadBytes, 2048)
        XCTAssertEqual(usage?.totalBytes, 1048576)
        XCTAssertNotNil(usage?.expireAt)
    }

    func testPACRenderAndValidation() throws {
        let template = AppStorage.defaultPACScript()
        let rendered = PACServer.render(
            template: template, listeners: ListenerSettings(mixed: .init(number: 7895, enabled: true)))
        XCTAssertTrue(rendered.contains("127.0.0.1:7895"))
        XCTAssertNoThrow(try PACServer.validate(script: rendered))

        let splitRendered = PACServer.render(
            template: template,
            listeners: ListenerSettings(
                mixed: .init(number: 7890, enabled: false),
                http: .init(number: 7891, enabled: true),
                socks: .init(number: 7892, enabled: true)))
        XCTAssertTrue(splitRendered.contains("PROXY 127.0.0.1:7891"))
        XCTAssertTrue(splitRendered.contains("SOCKS5 127.0.0.1:7892"))
        XCTAssertNoThrow(try PACServer.validate(script: splitRendered))

        XCTAssertThrowsError(try PACServer.validate(script: "var x = 1;"))
        XCTAssertThrowsError(try PACServer.validate(script: "function FindProxyForURL( {"))
    }

    func testBundledAgeBinaryAndPlaintextPassthrough() throws {
        let plain = try AgeDecryptor.decryptIfNeeded(Data("mode: rule\n".utf8), identityKey: nil)
        XCTAssertEqual(plain, "mode: rule\n")
    }

    func testSubscriptionCompactRelativeUpdatedTimeUnits() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let now = cal.date(
            from: DateComponents(year: 2026, month: 11, day: 26, hour: 12, minute: 0, second: 0))!

        // Seconds (0s and 59s)
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(for: now, english: false, now: now, calendar: cal),
            "0秒前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-42), english: false, now: now, calendar: cal), "42秒前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-42), english: true, now: now, calendar: cal), "42s ago")

        // Minutes (1m 59s -> strictly 1m, ignoring remaining 59s)
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-119), english: false, now: now, calendar: cal), "1分钟前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-119), english: true, now: now, calendar: cal), "1m ago")

        // Hours (3h 59m 59s -> strictly 3h, ignoring remaining minutes/seconds)
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-(3 * 3600 + 3599)), english: false, now: now, calendar: cal),
            "3小时前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-(3 * 3600 + 3599)), english: true, now: now, calendar: cal),
            "3h ago")

        // Days (5d 23h -> strictly 5d)
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-(5 * 86_400 + 23 * 3600)), english: false, now: now,
                calendar: cal), "5天前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-(5 * 86_400 + 23 * 3600)), english: true, now: now, calendar: cal
            ), "5d ago")

        // Months (3 months + 20 days -> strictly 3 months)
        let threeMonthsAgo = cal.date(
            from: DateComponents(year: 2026, month: 8, day: 1, hour: 10, minute: 0, second: 0))!
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: threeMonthsAgo, english: false, now: now, calendar: cal), "3个月前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: threeMonthsAgo, english: true, now: now, calendar: cal), "3mo ago")

        // Years (2 years + 9 months -> strictly 2 years)
        let twoYearsAgo = cal.date(
            from: DateComponents(year: 2024, month: 2, day: 10, hour: 0, minute: 0, second: 0))!
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: twoYearsAgo, english: false, now: now, calendar: cal), "2年前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: twoYearsAgo, english: true, now: now, calendar: cal), "2y ago")

        // Remaining quota percentage edge cases (0%, 1...99% clamp when partial, 100%, nil when unlimited)
        XCTAssertNil(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 100, downloadBytes: 200, totalBytes: 0)))
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 0, downloadBytes: 0, totalBytes: 500_000)), 100)
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 1, downloadBytes: 0, totalBytes: 500_000_000)), 99)
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 250, downloadBytes: 250, totalBytes: 1000)), 50)
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 999_999, downloadBytes: 0, totalBytes: 1_000_000)), 1)
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 1000, downloadBytes: 500, totalBytes: 1000)), 0)
    }

    func testLocalizationSwitching() {
        XCTAssertEqual(L10n.text("mode.rule", language: .simplifiedChinese), "规则")
        XCTAssertEqual(L10n.text("mode.rule", language: .english), "Rule")
        // Verify all 5 previously missing keys resolve cleanly in both zh-Hans and en
        let requiredKeys = [
            "ui.noProxyGroups",
            "core.installFirst",
            "sources.selectFirst",
            "toast.dnsCleared",
            "toast.fakeIPCleared",
        ]
        for key in requiredKeys {
            let zh = L10n.text(key, language: .simplifiedChinese)
            let en = L10n.text(key, language: .english)
            XCTAssertNotEqual(zh, key, "Missing zh-Hans localization for \(key)")
            XCTAssertNotEqual(en, key, "Missing en localization for \(key)")
        }
    }

    func testHelperProtocolCodableRoundtrip() throws {
        let cmd = HelperCommand.setSystemProxy(
            HelperProxyFields(
                http: .init(enabled: true, host: "127.0.0.1", port: 7890),
                bypass: ["localhost", "127.0.0.1"]))
        let data = try JSONEncoder().encode(cmd)
        let decoded = try JSONDecoder().decode(HelperCommand.self, from: data)
        if case .setSystemProxy(let fields) = decoded {
            XCTAssertEqual(fields.http.port, 7890)
            XCTAssertEqual(fields.bypass, ["localhost", "127.0.0.1"])
        } else {
            XCTFail("Unexpected decoded command")
        }
    }

    @MainActor
    func testSubscriptionHeadersLegacyDecodeAndInlineOverride() async throws {
        XCTAssertEqual(
            SourceFetcher.parseWebsiteHeader("https://portal.example.com/user")?.absoluteString,
            "https://portal.example.com/user")
        XCTAssertNil(SourceFetcher.parseWebsiteHeader("javascript:alert(1)"))
        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("12"), 720)
        XCTAssertNil(SourceFetcher.parseUpdateIntervalHeader("0"))

        // Legacy Subscription JSON with removed/extra fields must decode cleanly
        let legacyJSON = """
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Legacy",
              "kind": "remote",
              "url": "https://example.com/sub.yaml",
              "followSuggestedName": true,
              "fixedIntervalEnabled": true,
              "autoUpdateIntervalMinutes": 120
            }
            """
        let decoded = try JSONDecoder().decode(Subscription.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.autoUpdateEnabled)
        XCTAssertEqual(decoded.effectiveAutoUpdateIntervalMinutes, 120)
        XCTAssertNil(decoded.authorization)
        XCTAssertEqual(decoded.inlineOverrideYAML, "")

        // Legacy GeneralSettings JSON with removed launchCoreOnAppOpen must decode cleanly
        let legacyGeneralJSON = """
            {
              "launchAtLogin": true,
              "launchCoreOnAppOpen": false,
              "appearance": "dark",
              "language": "zh-Hans",
              "menuDisplay": "icon_only"
            }
            """
        let decodedGeneral = try JSONDecoder().decode(
            GeneralSettings.self, from: Data(legacyGeneralJSON.utf8))
        XCTAssertTrue(decodedGeneral.launchAtLogin)
        XCTAssertEqual(decodedGeneral.appearance, .dark)
        XCTAssertEqual(decodedGeneral.menuDisplay, .iconOnly)

        // Unknown/deprecated mode or tunEnabled types fall back cleanly to defaults via decodeOrDefault
        let malformedModeJSON = """
            {
              "mode": { "legacyObject": true },
              "tunEnabled": "not-a-bool"
            }
            """
        let fallbackSettings = try JSONDecoder().decode(AppSettings.self, from: Data(malformedModeJSON.utf8))
        XCTAssertEqual(fallbackSettings.mode, .rule)
        XCTAssertFalse(fallbackSettings.tunEnabled)

        // Inline override YAML participates in previewCompiledConfig and rejects invalid YAML on save
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cy-sub-inline-\(UUID().uuidString)")
        let storage = AppStorage(rootURL: dir)
        try storage.ensureDirectories()
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = AppState(storage: storage)
        try await state.addLocalSubscription(
            name: "InlineTest", yaml: "mode: rule\nproxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n")
        var sub = try XCTUnwrap(state.data.subscriptions.first)
        sub.inlineOverrideYAML = "rules:\n  - DOMAIN,inline.example,DIRECT\n  - MATCH,DIRECT\n"
        try await state.updateSubscription(sub)
        let preview = try state.previewCompiledConfig(for: sub.id)
        XCTAssertTrue(
            preview.contains("DOMAIN,inline.example,DIRECT"),
            "Compiled preview should include merged inline override rules: \(preview)")

        var broken = sub
        broken.inlineOverrideYAML = "- not-a-mapping"
        do {
            try await state.updateSubscription(broken)
            XCTFail("Expected invalid inline override YAML to throw")
        } catch {
            XCTAssertEqual(state.data.subscriptions.first?.inlineOverrideYAML, sub.inlineOverrideYAML)
        }
    }

    func testBatch1SecurityBoundaryAndValidationHardening() async throws {
        // 1. Private file permissions (0o600) on state.json and subscription bodies
        let storage = makeTempStorage()
        var state = storage.loadState()
        let sub = Subscription(name: "Secret", kind: .local)
        state.subscriptions.append(sub)
        try storage.saveState(state)
        try storage.writeSubscriptionBody("mode: rule\n", id: sub.id)

        let stateAttrs = try FileManager.default.attributesOfItem(atPath: storage.stateFileURL.path)
        let stateMode = (stateAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(stateMode & 0o777, 0o600, "state.json must be written with 0600 permissions")

        let subAttrs = try FileManager.default.attributesOfItem(
            atPath: storage.subscriptionFileURL(id: sub.id).path)
        let subMode = (subAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(subMode & 0o777, 0o600, "subscription YAML must be written with 0600 permissions")

        // 2. SourceFetcher overflow protection & RFC 6266 filename*= precedence
        let overflowUsage = SourceFetcher.parseUsageHeader(
            "upload=1e30; download=NaN; total=99999999999999999999999; expire=1e30")
        XCTAssertNil(overflowUsage, "Malformed/overflow usage values must not trap or produce bogus usage")
        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("999999999999999999"), 43200)
        XCTAssertNil(SourceFetcher.parseUpdateIntervalHeader("999999999999999999999999999"))
        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("24"), 1440)
        XCTAssertEqual(
            SourceFetcher.parseSuggestedName(
                "attachment; filename=\"fallback.yaml\"; filename*=UTF-8''%E4%B8%AD%E6%96%87%E8%AE%A2%E9%98%85.YAML"
            ),
            "中文订阅")

        // 3. PACServer rejects non-function FindProxyForURL and busts cache via ?v=N
        XCTAssertThrowsError(try PACServer.validate(script: "var FindProxyForURL = 42;"))
        let server = PACServer()
        defer { Task { await server.stop() } }
        let url1 = try await server.start(
            template: AppStorage.defaultPACScript(), listeners: ListenerSettings())
        let urlSame = try await server.update(
            template: AppStorage.defaultPACScript(), listeners: ListenerSettings(), forceCacheBust: false)
        XCTAssertEqual(
            url1.absoluteString, urlSame?.absoluteString,
            "Unchanged PAC script with forceCacheBust: false must keep ?v=N stable")
        let url2 = try await server.update(
            template: AppStorage.defaultPACScript(), listeners: ListenerSettings(), forceCacheBust: true)
        XCTAssertTrue(url1.absoluteString.contains("/proxy.pac?v="))
        XCTAssertNotEqual(url1.absoluteString, url2?.absoluteString, "PAC update must bump ?v=N version")

        // 4. TunStack legacy "mips" decodes safely as .mixed; AppSettings.validate covers device/IPv6 MTU/GEO interval
        let legacyTun = try JSONDecoder().decode(TunSettings.self, from: Data(#"{"stack":"mips"}"#.utf8))
        XCTAssertEqual(legacyTun.stack, .mixed)

        var badDevice = AppSettings()
        badDevice.tun.device = "en0"
        XCTAssertThrowsError(try badDevice.validate())

        var badIPv6MTU = AppSettings()
        badIPv6MTU.tunEnabled = true
        badIPv6MTU.proxy.ipv6 = true
        badIPv6MTU.tun.mtu = 1000
        XCTAssertThrowsError(try badIPv6MTU.validate())

        var badGeoInterval = AppSettings()
        badGeoInterval.geo.autoUpdate = true
        badGeoInterval.geo.intervalHours = 0
        XCTAssertThrowsError(try badGeoInterval.validate())

        // 5. MihomoTunPlanBuilder custom fake-ip DNS derivation & .0 network host correction
        let customTunMapping = try YAMLCodec.parseMapping(
            """
            tun:
              enable: true
              device: utun1989
              mtu: 9000
              auto-route: true
              inet4-address:
                - 198.19.0.0/16
            dns:
              enable: true
              fake-ip-range: 198.19.0.1/16
            """)
        let plan = try XCTUnwrap(MihomoTunPlanBuilder.build(from: customTunMapping))
        let expectedLocal = try XCTUnwrap(TunIPv4.parse("198.19.0.1"))
        XCTAssertEqual(
            plan.addresses.first,
            .ipv4(local: expectedLocal, peer: expectedLocal, prefixLength: 30),
            "Network .0 address must be nudged to host .1")
        let dnsServers = MihomoTunPlanBuilder.resolvedAutoDNSServers(from: customTunMapping)
        XCTAssertEqual(dnsServers.first, "198.19.0.2")
    }

    @MainActor
    func testBatch2CorruptJSONDetectionLogPersistenceSemverAndToastTimer() async throws {
        // 1. PersistedData rejects empty/garbage JSON objects so corrupt preservation + .bak fallback triggers
        let storage = makeTempStorage()
        var initial = storage.loadState()
        initial.settings.proxy.listeners.mixed.number = 7912
        try storage.saveState(initial)
        // Second save ensures state.json.bak has the saved state
        try storage.saveState(initial)

        try Data(#"{"garbage": 123}"#.utf8).write(to: storage.stateFileURL)
        let recovered = storage.loadStateWithNotice()
        XCTAssertNotNil(recovered.recoveryNotice, "Unrecognized JSON object must trigger corrupt recovery")
        XCTAssertEqual(recovered.data.settings.proxy.listeners.mixed.number, 7912)

        // 2. App logs persist into logs/app.log
        let state = AppState(storage: storage)
        state.appendLog(.info, "Batch 2 persistent log line")
        storage.flushLogsSync()
        let logContent = try String(contentsOf: storage.appLogURL, encoding: .utf8)
        XCTAssertTrue(logContent.contains("Batch 2 persistent log line"))
        XCTAssertEqual(storage.coreStderrURL.deletingLastPathComponent().lastPathComponent, "logs")

        // 3. Semantic version & engineID comparison for availableCoreUpdate
        XCTAssertTrue(AppState.isVersion("v1.19.10", newerThan: "v1.19.9"))
        XCTAssertFalse(AppState.isVersion("v1.19.9", newerThan: "v1.19.10"))
        XCTAssertFalse(AppState.isVersion("v1.19.10", newerThan: "v1.19.10"))
        XCTAssertTrue(AppState.isVersion("v1.20.0", newerThan: "v1.20.0-alpha.1"))

        let install = CoreInstallation(
            engineID: "mihomo", version: "v1.19.10", binaryPath: "/tmp/m", sha256: "abc")
        state.data.installations = [install]
        state.data.selectedInstallationID = install.id
        let dummyAsset = CoreReleaseAsset(
            id: "a", name: "a", downloadURL: URL(string: "https://example.com/a")!, expectedSize: 1,
            expectedSHA256: nil)
        // Older version -> nil
        state.latestRelease = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.9", repository: "r", assets: [dummyAsset])
        XCTAssertNil(state.availableCoreUpdate)
        // Different engine -> nil
        state.latestRelease = CoreReleaseInfo(
            engineID: "sing-box", version: "v9.0.0", repository: "r", assets: [dummyAsset])
        XCTAssertNil(state.availableCoreUpdate)
        // Newer same engine -> available
        state.latestRelease = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.11", repository: "r", assets: [dummyAsset])
        XCTAssertNotNil(state.availableCoreUpdate)

        // 4. showToast resets timer on duplicate message
        state.showToast("Copied", style: .success, duration: .milliseconds(120))
        try await Task.sleep(for: .milliseconds(70))
        state.showToast("Copied", style: .success, duration: .milliseconds(250))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.statusToast, "Copied", "Re-showing identical toast must cancel earlier timer")
        state.dismissToast()
        XCTAssertNil(state.statusToast)
    }

    @MainActor
    func testBatch3SinglePassYAMLDiagnosticsAppearanceAndBoundedProviderRead() async throws {
        // 1. Single-pass libyaml parses scalars accurately and reports line/column on syntax errors
        let parsed = try YAMLCodec.parseMapping(
            """
            flag: true
            quotedBool: "true"
            count: 42
            hexNum: 0x10
            ratio: 1.5
            emptyVal: null
            """)
        XCTAssertEqual(parsed["flag"], .scalar(.boolean(true)))
        XCTAssertEqual(parsed["quotedBool"], .scalar(.string("true")))
        XCTAssertEqual(parsed["count"], .scalar(.integer(42)))
        XCTAssertEqual(parsed["hexNum"], .scalar(.integer(16)))
        XCTAssertEqual(parsed["ratio"], .scalar(.decimal(1.5)))
        XCTAssertEqual(parsed["emptyVal"], .scalar(.null))

        do {
            _ = try YAMLCodec.parseMapping("a: 1\nb: [unclosed\n")
            XCTFail("Expected malformed YAML to throw")
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            XCTAssertTrue(msg.contains("line"), "Syntax error must include line diagnostics: \(msg)")
        }

        // 2. resolvedAppearance returns nil for .system so macOS tracks system appearance live
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        state.settings.general.appearance = .system
        XCTAssertNil(state.resolvedAppearance)
        state.settings.general.appearance = .dark
        XCTAssertEqual(state.resolvedAppearance?.name, .darkAqua)
        state.settings.general.appearance = .light
        XCTAssertEqual(state.resolvedAppearance?.name, .aqua)

        // 3. Cached providerFileURL & bounded async readProviderContentAsync
        try storage.ensureDirectories()
        let providerRel = "providers/rule-providers/sample.yaml"
        let providerURL = storage.runtimeDir.appendingPathComponent(providerRel)
        try FileManager.default.createDirectory(
            at: providerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bigBody = String(repeating: "payload-line-0123456789\n", count: 200)
        try Data(bigBody.utf8).write(to: providerURL)
        let runtimeYAML = """
            rule-providers:
              demo:
                type: http
                path: "\(providerRel)"
            """
        try Data(runtimeYAML.utf8).write(to: storage.runtimeConfigURL)
        let info = ProviderInfo(
            name: "demo", kind: .rule, vehicleType: "HTTP", format: "yaml", count: 200, updatedAt: nil)
        XCTAssertEqual(state.providerFileURL(for: info)?.standardizedFileURL, providerURL.standardizedFileURL)
        let truncatedZH = await state.readProviderContentAsync(for: info, maxBytes: 128)
        XCTAssertTrue(truncatedZH?.text.contains("已截断") == true)
        state.settings.general.language = .english
        let truncatedEN = await state.readProviderContentAsync(for: info, maxBytes: 128)
        XCTAssertTrue(truncatedEN?.text.contains("Truncated:") == true)
    }

    @MainActor
    func testFloatingToastTargetFrameAndErrorToastIsolation() async throws {
        // 1. Plan B isolation: reportError(showToast: false) records lastError without emitting a Toast
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        state.reportError(AppError.coreProcessFailed("Settings local error"), showToast: false)
        XCTAssertEqual(state.lastError, "Settings local error")
        XCTAssertNil(
            state.statusToast, "Settings-scoped errors must not fire a duplicate error Toast")

        // 2. External reportError (default showToast: true) emits an .error Toast rendered via FloatingToastController
        state.reportError(AppError.network("Menu bar error"))
        XCTAssertEqual(state.statusToast, "Menu bar error")
        XCTAssertEqual(state.statusToastStyle, .error)
        let floatingBanner = FloatingToastBanner(
            message: state.statusToast ?? "",
            style: state.statusToastStyle)
        XCTAssertEqual(floatingBanner.message, "Menu bar error")
        state.dismissToast()

        // 2b. Top-center target frame math: 12pt below menu bar & Notch-safe in full-screen spaces
        let screenRect = NSRect(x: 0, y: 0, width: 1512, height: 982)
        // maxY = 944 (38pt Notch/menu bar)
        let desktopVisible = NSRect(x: 0, y: 56, width: 1512, height: 888)
        let samplePanelSize = NSSize(width: 260, height: 72)
        let desktopFrame = FloatingToastController.targetPanelFrame(
            panelSize: samplePanelSize,
            screenFrame: screenRect,
            visibleFrame: desktopVisible,
            topSafeInset: 38
        )
        XCTAssertEqual(desktopFrame.midX, desktopVisible.midX, accuracy: 1.0)
        let desktopPillTopY = desktopFrame.maxY - FloatingToastMetrics.topShadowPad
        XCTAssertEqual(
            desktopPillTopY,
            desktopVisible.maxY - FloatingToastMetrics.topMarginBelowMenuBar,
            accuracy: 1.0
        )

        // Full-screen space where visibleFrame expands to full screenFrame, but Notch (38pt) still exists:
        let fullScreenFrame = FloatingToastController.targetPanelFrame(
            panelSize: samplePanelSize,
            screenFrame: screenRect,
            visibleFrame: screenRect,
            topSafeInset: 38
        )
        let fullScreenPillTopY = fullScreenFrame.maxY - FloatingToastMetrics.topShadowPad
        XCTAssertEqual(
            fullScreenPillTopY,
            screenRect.maxY - 38 - FloatingToastMetrics.topMarginBelowMenuBar,
            accuracy: 1.0,
            "Top-center toast must clear hardware Notch even when visibleFrame spans full screen"
        )

        // 2c. Single-line Toast invariant: embedded newlines and long messages never wrap onto multiple lines
        XCTAssertEqual(
            FloatingToastBanner.singleLineMessage("第一行提示\n  第二行详情\t第三段"),
            "第一行提示 第二行详情 第三段"
        )
        let toastCtrl = FloatingToastController(state: state)
        toastCtrl.install()
        defer { toastCtrl.shutdown() }
        let longMultilineMsg =
            "已刷新全部远程订阅\n" + String(repeating: "这是一段超长的错误或状态提示文案用于验证胶囊绝不换行", count: 4)
        state.showToast(longMultilineMsg, style: .info, duration: .seconds(5))
        for _ in 0..<20 where toastCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        let presentedPanel = try XCTUnwrap(toastCtrl.panelWindow)
        let expectedSingleLinePanelHeight =
            FloatingToastMetrics.pillHeight
            + FloatingToastMetrics.topShadowPad
            + FloatingToastMetrics.bottomShadowPad
        XCTAssertEqual(
            presentedPanel.frame.height,
            expectedSingleLinePanelHeight,
            accuracy: 1.0,
            "Toast pill must stay strictly single-line without vertical wrapping"
        )
        state.dismissToast()

        // 2d. Multi-display StatusBar template image invariant: native `isTemplate` image with fixed logical canvas
        //     backed by explicit `1x` + `2x` `NSBitmapImageRep`s (no `NSCustomImageRep` closure or ICC churn).
        let templateImg = StatusItemContentView.makeTemplateStatusImage(
            style: .iconAndSpeed,
            spec: ("ClashYuerRunning", 1.0),
            upText: "128 KB/s",
            downText: "8.4 MB/s"
        )
        XCTAssertTrue(templateImg.isTemplate, "Status bar image must use native AppKit template rendering")
        XCTAssertEqual(templateImg.size, NSSize(width: 66, height: 18))
        XCTAssertEqual(templateImg.representations.count, 2)
        XCTAssertTrue(templateImg.representations.allSatisfy { $0 is NSBitmapImageRep })
        XCTAssertEqual(Set(templateImg.representations.map(\.pixelsWide)), [66, 132])
        let cachedRepeatImg = StatusItemContentView.makeTemplateStatusImage(
            style: .iconAndSpeed,
            spec: ("ClashYuerRunning", 1.0),
            upText: "128 KB/s",
            downText: "8.4 MB/s"
        )
        XCTAssertTrue(
            templateImg === cachedRepeatImg, "Repeated identical speed frames must hit bounded cache")

        // 3. Settings save with showSavedToast: false skips redundant "Saved" Toast
        await state.saveSettingsAndSyncCore(showErrorToast: false, showSavedToast: false)
        XCTAssertNil(state.lastError)
        XCTAssertNil(
            state.statusToast, "Settings Save button already shows green Saved state; skip duplicate Toast")

        // 4. Semantic Toast style: enabling system proxy with no proxy listener emits .warning Toast
        state.settings.proxy.listeners = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: false))
        await state.setSystemProxyEnabled(true)
        XCTAssertEqual(state.statusToastStyle, .warning)
        state.dismissToast()

        // 5. Batch 1 CW-1 & CW-5: direct error return values & scoped busy flags
        let cacheErr = await state.clearDNSCache(showErrorToast: false, showSuccessToast: false)
        XCTAssertNotNil(
            cacheErr,
            "Clearing DNS cache while core is stopped must return explicit error instead of silent success")
        XCTAssertNil(state.statusToast)

        state.isDownloadingCore = true
        XCTAssertFalse(
            state.isCoreLifecycleBusy, "Core binary download must not lock core lifecycle controls")
        XCTAssertTrue(state.isBusy)
        state.isDownloadingCore = false
    }

    @MainActor
    func testBatch2CoreReliabilityAndSecurityBoundaries() throws {
        // 1. CoreManager.decodeWaitStatus decodes normal exit code and signal termination accurately
        XCTAssertEqual(CoreManager.decodeWaitStatus(1 << 8), 1)
        XCTAssertEqual(CoreManager.decodeWaitStatus(0), 0)
        XCTAssertEqual(CoreManager.decodeWaitStatus(SIGKILL), -Int32(SIGKILL))

        // 2. AgeDecryptor.isEncrypted handles UTF-8 BOM and leading whitespace on PEM armored input
        var bomArmored = Data([0xEF, 0xBB, 0xBF])
        bomArmored.append(Data("  \n-----BEGIN AGE ENCRYPTED FILE-----\n".utf8))
        XCTAssertTrue(AgeDecryptor.isEncrypted(bomArmored))
        XCTAssertFalse(AgeDecryptor.isEncrypted(Data("mode: rule\n".utf8)))

        // 3. AppSettings.validate rejects allowLAN with empty secret & utun > Int16.max (localized)
        var settings = AppSettings()
        settings.general.language = .english
        settings.controller.allowLAN = true
        settings.controller.secret = ""
        XCTAssertThrowsError(try settings.validate()) { err in
            XCTAssertTrue(err.localizedDescription.localizedCaseInsensitiveContains("secret"))
        }
        settings.general.language = .simplifiedChinese
        XCTAssertThrowsError(try settings.validate()) { err in
            XCTAssertTrue(err.localizedDescription.contains("密钥"))
        }

        settings.general.language = .english
        settings.controller.allowLAN = false
        settings.tun.device = "utun32768"
        XCTAssertThrowsError(try settings.validate()) { err in
            XCTAssertTrue(err.localizedDescription.contains("utun"))
        }
        settings.tun.device = "utun32767"
        XCTAssertNoThrow(try settings.validate())

        // 4. writeOverrideBody enforces 0600 permissions
        let storage = makeTempStorage()
        let oid = UUID()
        try storage.writeOverrideBody("mode: rule\n", id: oid)
        let attrs = try FileManager.default.attributesOfItem(atPath: storage.overrideFileURL(id: oid).path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        // 5. loadBoundedProviderContent detects NUL-byte binary files and localizes label
        let binURL = storage.runtimeDir.appendingPathComponent("sample.bin")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: binURL)
        let binEN = AppState.loadBoundedProviderContent(
            url: binURL, format: nil, maxBytes: 1024, english: true)
        XCTAssertEqual(binEN?.isMonospaced, false)
        XCTAssertTrue(binEN?.text.hasPrefix("Binary ·") == true)
        let binZH = AppState.loadBoundedProviderContent(
            url: binURL, format: nil, maxBytes: 1024, english: false)
        XCTAssertTrue(binZH?.text.hasPrefix("二进制文件 ·") == true)

        // 6. loadBoundedProviderContent trims trailing split UTF-8 bytes when truncated
        let utf8URL = storage.runtimeDir.appendingPathComponent("utf8.txt")
        let repeatedChinese = String(repeating: "代理规则测试\n", count: 50)  // 3-byte UTF-8 chars
        try Data(repeatedChinese.utf8).write(to: utf8URL)
        // Truncate at a byte count guaranteed to cut inside a 3-byte Chinese character
        let truncResult = AppState.loadBoundedProviderContent(
            url: utf8URL, format: "text", maxBytes: 5, english: true)
        XCTAssertEqual(truncResult?.isMonospaced, true)
        XCTAssertTrue(truncResult?.text.contains("Truncated") == true)
    }

    func testV3Batch1YAMLScalarFidelityEmitterOverridePriorityAndStreamingGunzip() throws {
        // 1. BUG-1 & DES-5: Unquoted leading-zero passwords and hex short-ids with 'e' MUST stay strings and round-trip quoted!
        let vlessYAML = """
            proxies:
              - name: Reality-HK
                type: vless
                short-id: 12e4
                alt-short-id: 00e1
                password: 01234567
                port: 443
                zero-num: 0
                sci-float: 1.5e-3
            """
        let parsed = try YAMLCodec.parseMapping(vlessYAML)
        guard case .sequence(let proxies) = parsed["proxies"],
            case .mapping(let node) = proxies.first
        else {
            return XCTFail("Expected parsed proxies sequence")
        }
        XCTAssertEqual(node["short-id"], .scalar(.string("12e4")))
        XCTAssertEqual(node["alt-short-id"], .scalar(.string("00e1")))
        XCTAssertEqual(node["password"], .scalar(.string("01234567")))
        XCTAssertEqual(node["port"], .scalar(.integer(443)))
        XCTAssertEqual(node["zero-num"], .scalar(.integer(0)))
        XCTAssertEqual(node["sci-float"], .scalar(.decimal(0.0015)))

        let serialized = try YAMLCodec.serialize(parsed)
        XCTAssertTrue(
            serialized.contains("\"12e4\""),
            "Ambiguous hex short-id must be double-quoted on output: \(serialized)")
        XCTAssertTrue(
            serialized.contains("\"01234567\""),
            "Leading-zero string must be double-quoted on output: \(serialized)")
        let reparsed = try YAMLCodec.parseMapping(serialized)
        XCTAssertEqual(reparsed, parsed, "CYaml direct emitter must round-trip AST losslessly")

        // 2. BUG-3: User Overrides MUST win over AppSettings UI fields (while Host IPC seal still protects controller/secret)
        let driver = MihomoDriver()
        var settings = AppSettings()
        settings.proxy.ipv6 = false
        settings.proxy.tcpConcurrent = true
        settings.proxy.logLevel = .info
        settings.tunEnabled = true
        settings.tun.mtu = 9000
        settings.controller.port = 9095
        settings.controller.secret = "host-sealed-secret"

        let subYAML = """
            proxies: []
            proxy-groups: []
            rule-providers:
              apple:
                type: http
                behavior: domain
                url: https://example.com/apple.yaml
            rules:
              - MATCH,DIRECT
            """
        let userOverride = """
            ipv6: true
            tcp-concurrent: false
            log-level: debug
            tun:
              mtu: 1500
              +route-exclude-address:
                - 10.99.0.0/16
            secret: attacker-override-secret
            external-controller-unix: /tmp/evil.sock
            """
        let compiled = try driver.compile(
            CoreCompileInput(subscriptionYAML: subYAML, overrideYAMLs: [userOverride], settings: settings))
        let effective = try YAMLCodec.parseMapping(compiled.yaml)
        XCTAssertEqual(
            effective["ipv6"], .scalar(.boolean(true)), "User override must win over AppSettings.proxy.ipv6")
        XCTAssertEqual(
            effective["tcp-concurrent"], .scalar(.boolean(false)),
            "User override must win over AppSettings.proxy.tcpConcurrent")
        XCTAssertEqual(
            effective["log-level"], .scalar(.string("debug")),
            "User override must win over AppSettings.proxy.logLevel")
        if case .mapping(let tun) = effective["tun"] {
            XCTAssertEqual(
                tun["mtu"], .scalar(.integer(1500)), "User override must win over AppSettings.tun.mtu")
            XCTAssertEqual(
                tun["enable"], .scalar(.boolean(true)), "Host TUN toggle seal must remain authoritative")
            XCTAssertEqual(
                tun["route-exclude-address"],
                .sequence(
                    (["10.99.0.0/16"] + TunSettings.defaultRouteExclude).map { .scalar(.string($0)) }
                ))
        } else {
            XCTFail("Expected tun mapping")
        }
        XCTAssertEqual(
            effective["secret"], .scalar(.string("host-sealed-secret")),
            "Host secret seal must not be overridden")
        XCTAssertNil(
            effective["external-controller-unix"], "Host security seal must strip external-controller-unix")
        XCTAssertNotNil(
            compiled.providerPaths["rule-providers|apple"], "Compile must pre-collect providerPaths")

        // 3. MEM-1: launchSpec fast top-level `tun` splice matches full parse + mutate without re-parsing entire document
        let spec = try driver.launchSpec(
            binaryURL: URL(fileURLWithPath: "/usr/bin/true"),
            configURL: URL(fileURLWithPath: "/tmp/config.yaml"),
            workDir: URL(fileURLWithPath: "/tmp"),
            compiled: compiled,
            inheritedTunFD: 3,
            tunDeviceName: "utun77")
        let splicedYAML = try XCTUnwrap(spec.configOverrideYAML)
        let splicedParsed = try YAMLCodec.parseMapping(splicedYAML)
        if case .mapping(let splicedTun) = splicedParsed["tun"] {
            XCTAssertEqual(splicedTun["file-descriptor"], .scalar(.integer(3)))
            XCTAssertEqual(splicedTun["device"], .scalar(.string("utun77")))
            XCTAssertEqual(splicedTun["mtu"], .scalar(.integer(1500)))
        } else {
            XCTFail("Expected spliced tun section")
        }
    }

    @MainActor
    func testV3Batch2FineGrainedObservationAndIdleTelemetryDeduplication() throws {
        let storage = makeTempStorage()
        let state = AppState(storage: storage)

        // 1. DES-1: Mutating subscriptions MUST NOT invalidate observers reading language / proxySettings
        final class Flag: @unchecked Sendable { var fired = false }
        let languageInvalidated = Flag()
        _ = withObservationTracking {
            (state.language, state.proxySettings.allowLAN)
        } onChange: {
            languageInvalidated.fired = true
        }

        state.subscriptions.append(Subscription(name: "Sub-1", kind: .local))
        state.subscriptions[0].selectedNodes["Proxy"] = "HK-01"
        XCTAssertFalse(
            languageInvalidated.fired,
            "Subscription/node mutations must not fire @Observable notifications on language or proxySettings"
        )

        // Changing generalSettings.language DOES fire the observer
        state.generalSettings.language = .english
        XCTAssertTrue(languageInvalidated.fired)

        // 2. DES-2: Once traffic waveform saturates at .zero, repeated 0 B/s samples produce ZERO @Observable wakeups
        for _ in 0..<40 {
            state.ingestTrafficSample(.zero)
        }
        let idleTrafficInvalidated = Flag()
        _ = withObservationTracking {
            (state.traffic, state.trafficHistory.count)
        } onChange: {
            idleTrafficInvalidated.fired = true
        }
        state.ingestTrafficSample(.zero)
        XCTAssertFalse(
            idleTrafficInvalidated.fired, "Idle 0 B/s sample must not wake traffic/waveform observers")

        // Sub-64KB GC jitter in memory sample must not fire @Observable wakeups
        state.ingestMemorySample(MemorySample(inUseBytes: 20 * 1024 * 1024, limitBytes: nil))
        let idleMemoryInvalidated = Flag()
        _ = withObservationTracking {
            state.memory
        } onChange: {
            idleMemoryInvalidated.fired = true
        }
        state.ingestMemorySample(MemorySample(inUseBytes: 20 * 1024 * 1024 + 4096, limitBytes: nil))
        XCTAssertFalse(
            idleMemoryInvalidated.fired, "Sub-64KB memory jitter must not fire @Observable wakeups")
        state.ingestMemorySample(MemorySample(inUseBytes: 21 * 1024 * 1024, limitBytes: nil))
        XCTAssertTrue(idleMemoryInvalidated.fired, "Memory delta >= 64KB must update observers")
    }

    @MainActor
    func testV3Batch4EditorUndoSafetyEscapePlatformShellsAndValidation() async throws {
        // 1. BUG-2: NativeYAMLEditor.applyProgrammaticText clears UndoManager & aligns surrogate pairs
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        let editor = CodeEditorTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        editor.allowsUndo = true
        window.contentView = editor
        let initialLong = String(repeating: "a", count: 160)
        editor.string = initialLong
        _ = window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 120, length: 20))
        if editor.shouldChangeText(
            in: NSRange(location: 120, length: 20), replacementString: "edited-segment")
        {
            editor.replaceCharacters(in: NSRange(location: 120, length: 20), with: "edited-segment")
            editor.didChangeText()
        }
        XCTAssertTrue(editor.undoManager?.canUndo == true)

        // Place selection at UTF-16 offset 6 (right inside the 2-unit UTF-16 emoji "🔥" at index 5..7)
        editor.setSelectedRange(NSRange(location: 6, length: 100))
        NativeYAMLEditor.applyProgrammaticText("hello🔥world", to: editor)
        XCTAssertEqual(editor.string, "hello🔥world")
        XCTAssertFalse(
            editor.undoManager?.canUndo == true, "Programmatic replacement must clear stale undo stack")
        editor.undoManager?.undo()  // Must be a safe no-op, never NSRangeException
        XCTAssertEqual(
            editor.selectedRange().location, 5, "Selection must snap cleanly to composed character boundary")
        XCTAssertEqual(editor.selectedRange().length, 7)

        // 2. BUG-5: CodeEditorTextView.cancelOperation routes Esc to onEscape without dictionary popup
        var escapeTriggered = 0
        editor.onEscape = { escapeTriggered += 1 }
        editor.cancelOperation(nil)
        XCTAssertEqual(escapeTriggered, 1)

        // While IME marked text is active, Esc must NOT fire sheet cancel
        editor.setMarkedText(
            "nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: editor.selectedRange())
        XCTAssertTrue(editor.hasMarkedText())
        editor.cancelOperation(nil)
        XCTAssertEqual(escapeTriggered, 1, "Active IME composition must not trigger sheet onEscape")
        editor.unmarkText()

        // 3. DES-7: Fish shell export command & host-scoped shell menu
        XCTAssertEqual(TerminalProxyShell.shells(forHost: "127.0.0.1"), [.bashZsh, .fish])
        XCTAssertEqual(
            TerminalProxyShell.shells(forHost: "192.168.1.20"), [.bashZsh, .fish, .cmd, .powerShell])
        let fishCmd = AppSettings.terminalProxyCommand(
            for: ListenerSettings(mixed: .init(number: 7890, enabled: true)),
            host: "127.0.0.1",
            shell: .fish)
        XCTAssertEqual(
            fishCmd,
            "set -gx https_proxy http://127.0.0.1:7890; set -gx http_proxy http://127.0.0.1:7890; set -gx all_proxy socks5://127.0.0.1:7890"
        )

        // 4. BUG-6: IPv6 + MTU < 1280 is rejected even when tunEnabled == false
        var invalidSettings = AppSettings()
        invalidSettings.tunEnabled = false
        invalidSettings.proxy.ipv6 = true
        invalidSettings.tun.mtu = 900
        XCTAssertThrowsError(try invalidSettings.validate())
        invalidSettings.tun.mtu = 1280
        XCTAssertNoThrow(try invalidSettings.validate())

        // 5. MEM-5: Async bounded subscription preview truncates safely on UTF-8 boundary
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        let bigYAML =
            "mode: rule\nproxies: []\nrules:\n"
            + String(repeating: "  - DOMAIN-SUFFIX,测试节点.example.com,DIRECT\n", count: 600)
        try await state.addLocalSubscription(name: "BigSub", yaml: bigYAML)
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        let preview = await state.readSubscriptionPreviewAsync(id: subID, maxBytes: 2048)
        XCTAssertTrue(preview.rawText.contains("---"))
        XCTAssertTrue(preview.compiledText.contains("DOMAIN-SUFFIX,测试节点.example.com,DIRECT"))
        XCTAssertTrue(preview.compiledText.contains("---"))
        XCTAssertLessThan(preview.rawText.utf8.count, 4096)
        XCTAssertLessThan(preview.compiledText.utf8.count, 4096)
    }

    @MainActor
    func testV3Batch5IconThumbnailLogPreformattingAndDuplicateGroupSafety() throws {
        // 1. MEM-6: GroupIconCache downsamples large PNGs to <= 32x32 px (~4 KB decoded instead of ~1 MB)
        let bigRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 512,
            pixelsHigh: 512,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0)!
        let pngData = try XCTUnwrap(bigRep.representation(using: .png, properties: [:]))
        let (thumb, decodedBytes) = try XCTUnwrap(
            GroupIconCache.decodeDownsampledIcon(pngData, maxPixelSize: 32))
        XCTAssertLessThanOrEqual(thumb.size.width, 32)
        XCTAssertLessThanOrEqual(thumb.size.height, 32)
        XCTAssertLessThanOrEqual(decodedBytes, 32 * 32 * 8)

        // 2. OPT-3: LogEntry preformats HH:mm:ss once on creation
        let entry = LogEntry(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000), level: .info, source: "core",
            message: "ready")
        XCTAssertEqual(entry.timeText.count, 8)
        XCTAssertEqual(entry.timeText.filter { $0 == ":" }.count, 2)

        // 3. BUG-8: Duplicate proxy group names do not fatalError when resolving latency status
        let dupA = ProxyGroup(
            name: "Auto", type: "URLTest", selected: "Node1",
            nodes: [
                ProxyNode(name: "Node1", type: "Trojan", delayMs: 42)
            ])
        let dupB = ProxyGroup(
            name: "Auto", type: "URLTest", selected: "Node2",
            nodes: [
                ProxyNode(name: "Node2", type: "Trojan", delayMs: 99)
            ])
        let groupsByName = Dictionary(
            [dupA, dupB].map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(ProxyLatencyStatus.resolve(for: dupA, groupsByName: groupsByName), .measured(42))
    }

    @MainActor
    func testFullSubscriptionBuildPreviewLiveDraftsAndSyntaxHighlighting() async throws {
        // 1. Full compiled preview reflects Global -> Subscription -> Inline overrides + raw secret without saving first
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        state.controllerSettings.port = 19090
        state.controllerSettings.secret = "raw-visible-secret-123"
        state.proxySettings.listeners.mixed = .init(number: 17890, enabled: true)

        let baseYAML = """
            proxies:
              - name: "🇭🇰 香港 01"
                type: ss
                server: hk.example.com
                port: 443
            proxy-groups:
              - name: "🚀 节点选择"
                type: select
                proxies: ["🇭🇰 香港 01", DIRECT]
            rules:
              - MATCH,🚀 节点选择
            """
        try await state.addLocalSubscription(name: "PreviewSub", yaml: baseYAML)
        let subID = try XCTUnwrap(state.subscriptions.first?.id)

        // Saved preview already produces complete Mihomo build YAML (with proxies, groups, rules, secret)
        let savedPreview = await state.readSubscriptionPreviewAsync(id: subID)
        XCTAssertTrue(savedPreview.compiledText.contains("🇭🇰 香港 01"))
        XCTAssertTrue(savedPreview.compiledText.contains("🚀 节点选择"))
        XCTAssertTrue(savedPreview.compiledText.contains("raw-visible-secret-123"))
        XCTAssertFalse(savedPreview.compiledText.contains("\ncounts:\n"))

        // Unsaved draft overrides (unsaved library override + unsaved bound override + unsaved inline override + unsaved settings)
        let draftGlobalID = UUID()
        let draftBoundID = UUID()
        var draftSettings = state.settings
        draftSettings.proxy.listeners.mixed = .init(number: 27890, enabled: true)
        draftSettings.controller.secret = "draft-secret-999"

        let draftContext = SubscriptionPreviewContext(
            enabledOverrideIDs: [draftBoundID],
            inlineOverrideYAML: """
                sniffer:
                  enable: true
                +rules:
                  - DOMAIN-SUFFIX,inline.example.com,DIRECT
                """,
            overrideLibrary: [
                draftGlobalID: """
                dns:
                  enable: true
                  nameserver:
                    - 223.5.5.5
                """,
                draftBoundID: """
                +rules:
                  - DOMAIN-SUFFIX,bound.example.com,🚀 节点选择
                """,
            ],
            globalOverrideIDs: [draftGlobalID],
            settings: draftSettings)

        let livePreview = await state.readSubscriptionPreviewAsync(id: subID, context: draftContext)
        let parsedPreview = try YAMLCodec.parseMapping(livePreview.compiledText)
        XCTAssertEqual(parsedPreview["mixed-port"], .scalar(.integer(27890)))
        XCTAssertEqual(parsedPreview["secret"], .scalar(.string("draft-secret-999")))
        if case .mapping(let dnsMap) = parsedPreview["dns"] {
            XCTAssertEqual(dnsMap["enable"], .scalar(.boolean(true)))
        } else {
            XCTFail("Expected merged dns section from unsaved global override")
        }
        if case .mapping(let snifferMap) = parsedPreview["sniffer"] {
            XCTAssertEqual(snifferMap["enable"], .scalar(.boolean(true)))
        } else {
            XCTFail("Expected merged sniffer section from unsaved inline override")
        }
        if case .sequence(let rulesSeq) = parsedPreview["rules"] {
            let ruleStrings = rulesSeq.compactMap {
                if case .scalar(.string(let s)) = $0 { return s }
                return nil
            }
            XCTAssertEqual(
                ruleStrings,
                [
                    "DOMAIN-SUFFIX,inline.example.com,DIRECT",
                    "DOMAIN-SUFFIX,bound.example.com,🚀 节点选择",
                    "MATCH,🚀 节点选择",
                ])
        } else {
            XCTFail("Expected merged rules sequence in compiled preview")
        }

        // Unsaved replacementYAML is also reflected in both tabs without touching disk
        let replacedContext = SubscriptionPreviewContext(
            replacementYAML: "proxies: []\nproxy-groups: []\nrules:\n  - DOMAIN,replaced.example,REJECT\n")
        let replacedPreview = await state.readSubscriptionPreviewAsync(id: subID, context: replacedContext)
        XCTAssertTrue(replacedPreview.rawText.contains("replaced.example"))
        XCTAssertTrue(replacedPreview.compiledText.contains("DOMAIN,replaced.example,REJECT"))
        XCTAssertTrue(try storage.readSubscriptionBody(id: subID).contains("🇭🇰 香港 01"))

        // 2. SyntaxHighlighter: YAML + Override operators + Flow collections + Clash rules
        let yamlSample = """
            # 顶部注释 🚀
            +rules:
              - DOMAIN-SUFFIX,google.com,🚀 节点选择
              - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
              - MATCH,REJECT
            dns!:
              enable: true
              listen: 0.0.0.0:1053
            proxies+:
              - { name: "🇭🇰 节点", server: hk.test, port: 443, udp: true }
            """
        let yamlSpans = SyntaxHighlighter.tokenize(yamlSample, language: .yaml)
        let nsYAML = yamlSample as NSString
        for span in yamlSpans {
            XCTAssertLessThanOrEqual(NSMaxRange(span.range), nsYAML.length)
        }
        let kindsPresent = Set(yamlSpans.map(\.kind))
        XCTAssertTrue(kindsPresent.contains(.comment))
        XCTAssertTrue(kindsPresent.contains(.overrideModifier))
        XCTAssertTrue(kindsPresent.contains(.key))
        XCTAssertTrue(kindsPresent.contains(.keyword))
        XCTAssertTrue(kindsPresent.contains(.boolean))
        XCTAssertTrue(kindsPresent.contains(.number))
        XCTAssertTrue(kindsPresent.contains(.string))
        XCTAssertTrue(kindsPresent.contains(.policyDirect))
        XCTAssertTrue(kindsPresent.contains(.policyReject))
        XCTAssertTrue(kindsPresent.contains(.policyGroup))

        // 3. SyntaxHighlighter: PAC JavaScript + `%...%` placeholders
        let pacSample = """
            /* PAC Header */
            function FindProxyForURL(url, host) {
              // Local hosts bypass proxy
              if (isPlainHostName(host)) return "DIRECT";
              var port = 7890;
              return "PROXY %proxy-host%:%mixed-port%; SOCKS5 %proxy-host%:%socks-port%; DIRECT;";
            }
            """
        let jsSpans = SyntaxHighlighter.tokenize(pacSample, language: .javascript)
        let jsKinds = Set(jsSpans.map(\.kind))
        XCTAssertTrue(jsKinds.contains(.comment))
        XCTAssertTrue(jsKinds.contains(.keyword))
        XCTAssertTrue(jsKinds.contains(.function))
        XCTAssertTrue(jsKinds.contains(.number))
        XCTAssertTrue(jsKinds.contains(.string))
        XCTAssertTrue(
            jsKinds.contains(.overrideModifier),
            "PAC %proxy-host% / %mixed-port% placeholders inside string should be highlighted")

        // 4. SyntaxHighlighter: RuleSet text & Provider auto-detection
        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .proxy, format: nil, isMonospaced: true, sampleText: "proxies: []"),
            .yaml)
        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .rule, format: "YamlRule", isMonospaced: true, sampleText: "payload:\n  - +.apple.com"),
            .yaml)
        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .rule, format: "TextRule", isMonospaced: true, sampleText: "+.google.com\n1.1.1.0/24"),
            .ruleSet)
        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .rule, format: "MrsRule", isMonospaced: false, sampleText: "MRS · 8 KB"),
            .plain)
        let ruleSetSpans = SyntaxHighlighter.tokenize(
            "# rules\n+.google.com\n192.168.0.0/16\nIP-CIDR,1.1.1.0/24,no-resolve\n",
            language: .ruleSet)
        let ruleSetKinds = Set(ruleSetSpans.map(\.kind))
        XCTAssertTrue(ruleSetKinds.contains(.comment))
        XCTAssertTrue(ruleSetKinds.contains(.overrideModifier))
        XCTAssertTrue(ruleSetKinds.contains(.number))
        XCTAssertTrue(ruleSetKinds.contains(.keyword))

        // 5. NSTextView integration: dynamic Light/Dark temporary syntax color resolution & Undo isolation
        let tv = CodeEditorTextView(usingTextLayoutManager: false)
        tv.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        tv.allowsUndo = true
        NativeYAMLEditor.applyProgrammaticText(yamlSample, to: tv, syntax: .yaml)
        XCTAssertFalse(tv.undoManager?.canUndo == true)
        let firstTempColor = try XCTUnwrap(
            tv.layoutManager?.temporaryAttribute(
                .foregroundColor,
                atCharacterIndex: 0,
                effectiveRange: nil
            ) as? NSColor
        )
        var lightRGB: CGFloat = 0
        var darkRGB: CGFloat = 0
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            lightRGB = firstTempColor.usingColorSpace(.sRGB)?.redComponent ?? 0
        }
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            darkRGB = firstTempColor.usingColorSpace(.sRGB)?.redComponent ?? 0
        }
        XCTAssertNotEqual(
            lightRGB, darkRGB, "Syntax colors must adapt dynamically between Light and Dark mode")
    }

    @MainActor
    func testComprehensiveAuditRemediationRegressions() async throws {
        // 1. decodeLossyArray: null, primitive, nested array, and malformed elements never spin-hang and preserve valid items
        let validSub = Subscription(name: "Healthy Sub", kind: .local)
        let validSubObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(validSub))
        let mixedPayload: [String: Any] = [
            "schemaVersion": 1,
            "subscriptions": [
                NSNull(),
                12345,
                "stray-string",
                [1, 2, 3],
                ["broken": true],
                validSubObj,
            ],
        ]
        let mixedData = try JSONSerialization.data(withJSONObject: mixedPayload)
        let decodedPersisted = try JSONDecoder().decode(PersistedData.self, from: mixedData)
        XCTAssertEqual(decodedPersisted.subscriptions.map(\.name), ["Healthy Sub"])

        // 2. AppStorage corrupt state.json recovery: subsequent saveState must NEVER clobber valid state.json.bak
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        var goodV1 = PersistedData()
        goodV1.subscriptions = [Subscription(name: "Good Backup V1", kind: .local)]
        try storage.saveState(goodV1)
        var goodV2 = goodV1
        goodV2.subscriptions = [Subscription(name: "Good Live V2", kind: .local)]
        try storage.saveState(goodV2)  // Copies goodV1 -> state.json.bak

        let corruptPayload = Data("{corrupt-json-snapshot".utf8)
        try corruptPayload.write(to: storage.stateFileURL)
        let loaded = storage.loadStateWithNotice()
        XCTAssertNotNil(loaded.recoveryNotice)
        XCTAssertEqual(loaded.data.subscriptions.map(\.name), ["Good Backup V1"])

        var freshState = loaded.data
        freshState.settings.general.language = .english
        try storage.saveState(freshState)
        let bakURL = storage.rootURL.appendingPathComponent("state.json.bak")
        let bakText = try String(contentsOf: bakURL, encoding: .utf8)
        XCTAssertFalse(
            bakText.contains("corrupt-json-snapshot"),
            "Saving after recovery must NOT overwrite valid state.json.bak with corrupt state.json")
        XCTAssertTrue(bakText.contains("Good Backup V1"))

        // 3. PACServer: cancellation safety, JSC infinite-loop timeout recovery, standard PAC builtins, & single-protocol render
        let cancelledTask = Task {
            try await PACServer.validateAsync(
                script: "function FindProxyForURL(url, host) { return 'DIRECT'; }")
        }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
        } catch {
            // Expected cancellation or clean completion — must never hang or leak continuation
        }

        do {
            try await PACServer.validateAsync(
                script: "function FindProxyForURL(url, host) { /* unterminated comment }",
                timeoutSeconds: 0.25)
            XCTFail("Expected malformed PAC validation to fail")
        } catch {}
        // Validation must remain responsive and default PAC must omit trailing DIRECT while bypassing IPv6 LAN
        try await PACServer.validateAsync(
            script: """
                function FindProxyForURL(url, host) {
                    if (isPlainHostName(host) || dnsDomainIs(host, ".local")) return "DIRECT";
                    if (shExpMatch(host, "*.apple.com") || isInNet( "10.0.0.5", "10.0.0.0", "255.0.0.0")) return "DIRECT";
                    return "PROXY 127.0.0.1:7890; DIRECT";
                }
                """)

        let socksOnlyListeners = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: true))
        let renderedSocksPAC = PACServer.render(
            template: AppStorage.defaultPACScript(), listeners: socksOnlyListeners)
        XCTAssertFalse(renderedSocksPAC.contains(":0"))
        XCTAssertTrue(renderedSocksPAC.contains("7892"))
        try PACServer.validate(script: renderedSocksPAC)

        // 4. Native AgeDecryptor binary + PEM ASCII-armor local subscription import via raw Data
        let fixtureDir = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/AgeRoundTrip", withExtension: nil))
        let cipherData = try Data(contentsOf: fixtureDir.appendingPathComponent("ciphertext.age"))
        let identityKey = try String(
            contentsOf: fixtureDir.appendingPathComponent("identity.txt"), encoding: .utf8)
        let expectedAgeYAML = try String(
            contentsOf: fixtureDir.appendingPathComponent("expected.yaml"), encoding: .utf8)
        let armoredText =
            "-----BEGIN AGE ENCRYPTED FILE-----\n"
            + cipherData.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END AGE ENCRYPTED FILE-----\n"
        let decryptedArmored = try AgeDecryptor.decryptIfNeeded(
            Data(armoredText.utf8), identityKey: identityKey)
        XCTAssertEqual(decryptedArmored, expectedAgeYAML)

        let appState = AppState(storage: makeTempStorage())
        try await appState.addLocalSubscription(
            name: "Encrypted Binary Sub",
            data: cipherData,
            ageIdentityKey: identityKey)
        XCTAssertEqual(appState.subscriptions.first?.name, "Encrypted Binary Sub")

        // 5. IPv6 ULA classification + MihomoTunPlan 2000::/3, multicast exclusion, & Auto-DNS connected route pinning
        let ulaAddr = try XCTUnwrap(TunIPv6Address("fd12:3456::1"))
        XCTAssertTrue(ulaAddr.isUniqueLocal)
        XCTAssertFalse(ulaAddr.isGlobalUnicast, "fc00::/7 ULA must not count as global unicast")

        let driver = MihomoDriver()
        var tunSettings = AppSettings()
        tunSettings.tunEnabled = true
        tunSettings.proxy.ipv6 = true
        let overlapSubYAML = """
            proxies: []
            proxy-groups: []
            tun:
              inet4-address:
                - 172.19.0.1/30
              inet6-address:
                - fdfe:dcba:9876::1/126
              route-exclude-address:
                - 172.16.0.0/12
                - 192.168.0.0/16
            rules:
              - MATCH,DIRECT
            """
        let compiledTun = try driver.compile(
            CoreCompileInput(subscriptionYAML: overlapSubYAML, overrideYAMLs: [], settings: tunSettings))
        let plan = try XCTUnwrap(compiledTun.tunPlan)
        XCTAssertTrue(
            compiledTun.autoDNSAllowed,
            "172.19.0.1/30 connected subnet must survive 172.16.0.0/12 exclude so Auto-DNS 172.19.0.2 is never blackholed"
        )
        let ipv4Routes = plan.routes.compactMap { route -> String? in
            guard case .ipv4(let prefix, _) = route else { return nil }
            return "\(prefix.address)/\(prefix.length)"
        }
        XCTAssertTrue(ipv4Routes.contains("172.19.0.0/30"))
        XCTAssertFalse(
            ipv4Routes.contains("224.0.0.0/4"),
            "Multicast 224.0.0.0/3 must be excluded from split routes")
        for route in plan.routes {
            if case .ipv6(let prefix, _) = route, prefix.length < 126 {
                XCTAssertEqual(prefix.address, "2000::")
                XCTAssertEqual(prefix.length, 3)
            }
        }

        // 6. MihomoDriver security stripping, provider path sandboxing & URL namespacing + YAMLCodec multi-doc & sequence replace
        let secSubYAML = """
            external-ui: /etc/passwd
            external-ui-url: https://evil.example/ui.zip
            listeners:
              - name: evil
                type: socks
                port: 9999
            rule-providers:
              escaped:
                type: file
                behavior: domain
                path: ../../state.json
              remoteA:
                type: http
                behavior: domain
                url: https://a.example/rules.yaml
            proxies: []
            proxy-groups: []
            rules:
              - MATCH,DIRECT
            """
        let secCompiledA = try driver.compile(
            CoreCompileInput(subscriptionYAML: secSubYAML, overrideYAMLs: [], settings: AppSettings()))
        let secParsed = try YAMLCodec.parseMapping(secCompiledA.yaml)
        XCTAssertNil(secParsed["external-ui"])
        XCTAssertNil(secParsed["external-ui-url"])
        XCTAssertNil(secParsed["listeners"])
        let escapedRel = try XCTUnwrap(secCompiledA.providerPaths["rule-providers|escaped"])
        XCTAssertFalse(escapedRel.contains(".."))
        XCTAssertTrue(escapedRel.hasPrefix("providers/"))

        let secCompiledB = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: secSubYAML.replacingOccurrences(
                    of: "https://a.example/rules.yaml", with: "https://b.example/rules.yaml"),
                overrideYAMLs: [],
                settings: AppSettings()))
        XCTAssertNotEqual(
            secCompiledA.providerPaths["rule-providers|remoteA"],
            secCompiledB.providerPaths["rule-providers|remoteA"],
            "Same-name HTTP providers from different URLs must not collide on disk")

        XCTAssertThrowsError(try YAMLCodec.parseMapping("mode: rule\n---\nmode: global\n"))
        let docA = try YAMLCodec.serializeDocument(
            try YAMLCodec.parseMapping("rules:\n  - DOMAIN,old.example,DIRECT\nmode: rule\nlog-level: info\n")
        )
        let docB = try YAMLCodec.serializeDocument(
            try YAMLCodec.parseMapping(
                "rules:\n  - DOMAIN,old.example,DIRECT\nmode: global\nlog-level: debug\n"))
        XCTAssertEqual(
            docA.hotPatchBaseSHA256, docB.hotPatchBaseSHA256,
            "serializeDocument single-pass hotPatchBaseSHA256 must stay invariant across mode/log-level changes"
        )
        let bigMap: YAMLMapping = [
            "rules": .sequence((0..<200).map { .scalar(.string("DOMAIN,host-\($0).example.com,DIRECT")) })
        ]
        let (previewSlice, wasTruncated) = try YAMLCodec.serializePreview(bigMap, maxPreviewBytes: 256)
        XCTAssertTrue(wasTruncated)
        XCTAssertLessThanOrEqual(previewSlice.utf8.count, 512)

        // 7. SyntaxHighlighter: JS regex with `/*` & YAML scientific notation
        let regexPAC = """
            function FindProxyForURL(url, host) {
              if (/^https?:\\/\\/example\\.com\\/*test/i.test(url)) {
                return "DIRECT";
              }
            }
            """
        let regexSpans = SyntaxHighlighter.tokenize(regexPAC, language: .javascript)
        let nsRegexPAC = regexPAC as NSString
        let returnLoc = nsRegexPAC.range(of: "return").location
        XCTAssertTrue(
            regexSpans.contains(where: { $0.range.location == returnLoc && $0.kind == .keyword }),
            "JS regex literal containing /* must not swallow subsequent keywords as a block comment")
        let sciSpans = SyntaxHighlighter.tokenize("timeout: 1.5e-3\ncount: 1e5\n", language: .yaml)
        XCTAssertEqual(sciSpans.filter { $0.kind == .number }.count, 2)
    }

    func testFullAuditPhaseRemediationRegressions() async throws {
        // 1. Structural PersistedData corruption must throw & trigger .bak recovery + cap corrupt snapshots
        let storage = makeTempStorage()
        var validState = storage.loadState()
        validState.subscriptions.append(Subscription(name: "RecoverableSub", kind: .local))
        try storage.saveState(validState)
        validState.settings.proxy.listeners.mixed.number = 7895
        try storage.saveState(validState)

        for corruptPayload in [
            #"{"schemaVersion": 1, "settings": "corrupt"}"#,
            #"{"schemaVersion": 1, "subscriptions": 123}"#,
            #"{"schemaVersion": 0}"#,
        ] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(PersistedData.self, from: Data(corruptPayload.utf8)))
        }

        for idx in 0..<7 {
            try Data("{\"schemaVersion\": 1, \"settings\": \"corrupt-\(idx)\"}".utf8)
                .write(to: storage.stateFileURL)
            let recovered = storage.loadStateWithNotice()
            XCTAssertNotNil(recovered.recoveryNotice)
            XCTAssertEqual(recovered.data.subscriptions.map(\.name), ["RecoverableSub"])
            // Re-seed primary + .bak for the next iteration
            try storage.saveState(recovered.data)
            try storage.saveState(recovered.data)
        }
        let corruptFiles = try FileManager.default.contentsOfDirectory(atPath: storage.rootURL.path)
            .filter { $0.hasPrefix("state.corrupt-") && $0.hasSuffix(".json") }
        XCTAssertLessThanOrEqual(corruptFiles.count, 5)

        // 2. ControllerSettings default CORS origins must be empty (no wildcard CSRF)
        XCTAssertEqual(ControllerSettings().allowedOrigins, [])

        // 3. YAMLCodec quoting, special floats, scalar key anchors & streaming emoji unescaping
        let trickyMap: YAMLMapping = [
            "numStr": .scalar(.string("1_000")),
            "dateStr": .scalar(.string("2026-11-28")),
            "urlColon": .scalar(.string("https://example.com:")),
            "posInf": .scalar(.decimal(.infinity)),
            "negInf": .scalar(.decimal(-.infinity)),
            "nanVal": .scalar(.decimal(.nan)),
            "emoji": .scalar(.string("🇭🇰 香港 IEPL 🚀")),
        ]
        let serializedYAML = try YAMLCodec.serialize(trickyMap)
        XCTAssertTrue(serializedYAML.contains("🇭🇰 香港 IEPL 🚀"))
        XCTAssertFalse(serializedYAML.contains("\\U"))
        let reparsedYAML = try YAMLCodec.parseMapping(serializedYAML)
        XCTAssertEqual(reparsedYAML["numStr"], .scalar(.string("1_000")))
        XCTAssertEqual(reparsedYAML["dateStr"], .scalar(.string("2026-11-28")))
        XCTAssertEqual(reparsedYAML["urlColon"], .scalar(.string("https://example.com:")))
        XCTAssertEqual(reparsedYAML["posInf"], .scalar(.decimal(.infinity)))
        XCTAssertEqual(reparsedYAML["negInf"], .scalar(.decimal(-.infinity)))
        if case .scalar(.decimal(let nanDecoded)) = reparsedYAML["nanVal"] {
            XCTAssertTrue(nanDecoded.isNaN)
        } else {
            XCTFail("Expected decoded .nan decimal")
        }

        let anchoredMap = try YAMLCodec.parseMapping("&k shared_key: 1\nnext:\n  *k: 2\n")
        XCTAssertEqual(anchoredMap["shared_key"], .scalar(.integer(1)))
        if case .mapping(let nestedAnchored) = anchoredMap["next"] {
            XCTAssertEqual(nestedAnchored["shared_key"], .scalar(.integer(2)))
        } else {
            XCTFail("Expected nested mapping with aliased scalar key")
        }

        // 4. MihomoTunPlanBuilder: /128 IPv6 point-to-point peer & Auto-DNS + /31 IPv4 prefix
        let tunYAML = try YAMLCodec.parseMapping(
            """
            ipv6: true
            dns:
              enable: true
              fake-ip-range: 198.18.0.1/16
            tun:
              enable: true
              stack: mixed
              inet4-address:
                - 198.18.0.1/31
              inet6-address:
                - fdfe:dcba:9876::1/128
            """)
        let tunPlan = try XCTUnwrap(MihomoTunPlanBuilder.build(from: tunYAML, ipv6Available: { true }))
        XCTAssertEqual(tunPlan.addresses.count, 2)
        let autoDNS = MihomoTunPlanBuilder.resolvedAutoDNSServers(from: tunYAML, ipv6Available: { true })
        XCTAssertEqual(autoDNS.count, 2)
        XCTAssertTrue(autoDNS.contains(where: { $0.contains(":") }))

        // 5. MihomoDriver: post-override port conflict detection & TCP-only dns-hijack guard
        let driver = MihomoDriver()
        var conflictSettings = AppSettings()
        conflictSettings.controller.port = 9090
        XCTAssertThrowsError(
            try driver.compile(
                CoreCompileInput(
                    subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                    overrideYAMLs: ["mixed-port!: 9090\n"],
                    settings: conflictSettings))
        )

        let tcpOnlyCompiled = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                overrideYAMLs: ["tun:\n  enable!: true\n  dns-hijack!:\n    - tcp://any:53\n"],
                settings: AppSettings()))
        XCTAssertFalse(tcpOnlyCompiled.autoDNSAllowed)

        // 6. PACServer request-line parser & single-protocol %mixed-port% rendering
        XCTAssertTrue(
            PACServer.parseHTTPRequestLine(
                from: Data("GET /proxy.pac?v=2 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
            ).isPAC)
        XCTAssertTrue(
            PACServer.parseHTTPRequestLine(
                from: Data("GET http://127.0.0.1:8080/proxy.pac?v=2 HTTP/1.1\r\n\r\n".utf8)
            ).isPAC)
        let headParsed = PACServer.parseHTTPRequestLine(
            from: Data("HEAD /proxy.pac HTTP/1.1\r\n\r\n".utf8))
        XCTAssertTrue(headParsed.isPAC && headParsed.isHead)
        XCTAssertFalse(
            PACServer.parseHTTPRequestLine(
                from: Data("GET /proxy.pac.bak HTTP/1.1\r\n\r\n".utf8)
            ).isPAC)

        var socksOnlyListeners = ListenerSettings()
        socksOnlyListeners.mixed.enabled = false
        socksOnlyListeners.http.enabled = false
        socksOnlyListeners.socks.enabled = true
        socksOnlyListeners.socks.number = 7891
        let renderedPAC = PACServer.render(
            template:
                #"function FindProxyForURL(u, h) { return "PROXY %proxy-host%:%mixed-port%; DIRECT"; }"#,
            listeners: socksOnlyListeners)
        XCTAssertTrue(renderedPAC.contains("SOCKS5 127.0.0.1:7891"))
        XCTAssertFalse(renderedPAC.contains("PROXY 127.0.0.1"))

        // 7. SemVer 2.0 prerelease numeric comparison & +build metadata stripping
        await MainActor.run {
            XCTAssertTrue(AppState.isVersion("v1.20.0-alpha.10", newerThan: "v1.20.0-alpha.2"))
            XCTAssertTrue(AppState.isVersion("v1.20.0", newerThan: "v1.20.0-rc.1"))
            XCTAssertFalse(AppState.isVersion("v1.20.0+build2", newerThan: "v1.20.0+build1"))
        }
    }

    func testComprehensiveReviewChecklistRegressions() async throws {
        // 1. [2.2]: FakeIP full CIDR pinned against broader RFC1918 route-exclude-address + inet4-address writeback
        let driver = MihomoDriver()
        var tunSettings = AppSettings()
        tunSettings.tunEnabled = true
        let fakeIPSubYAML = """
            proxies: []
            proxy-groups: []
            dns:
              enable: true
              enhanced-mode: fake-ip
              fake-ip-range: 172.19.0.1/16
            tun:
              route-exclude-address:
                - 172.16.0.0/12
            rules:
              - MATCH,DIRECT
            """
        let compiledFakeIP = try driver.compile(
            CoreCompileInput(subscriptionYAML: fakeIPSubYAML, overrideYAMLs: [], settings: tunSettings))
        let fakePlan = try XCTUnwrap(compiledFakeIP.tunPlan)
        let fakeRoutes = fakePlan.routes.compactMap { route -> String? in
            guard case .ipv4(let prefix, _) = route else { return nil }
            return "\(prefix.address)/\(prefix.length)"
        }
        XCTAssertTrue(
            fakeRoutes.contains("172.19.0.0/16"),
            "Full FakeIP CIDR must remain routed into utun despite broader 172.16.0.0/12 exclusion")
        let compiledRoot = try YAMLCodec.parseMapping(compiledFakeIP.yaml)
        if case .mapping(let compiledTunMap) = compiledRoot["tun"] {
            XCTAssertTrue(
                String(describing: compiledTunMap["inet4-address"]).contains("172.19.0.1"),
                "Resolved TUN host IPv4 address must be written back into compiled tun config")
        } else {
            XCTFail("Expected compiled tun mapping")
        }

        // 2. [1.5] & [2.10]: Strict loopback trust boundary vs SSRF non-public host blocklist
        XCTAssertTrue(SourceFetcher.isStrictLoopbackHost("127.0.0.1"))
        XCTAssertTrue(SourceFetcher.isStrictLoopbackHost("localhost."))
        XCTAssertTrue(SourceFetcher.isStrictLoopbackHost("[::1]"))
        XCTAssertFalse(
            SourceFetcher.isStrictLoopbackHost("192.168.1.1"),
            "LAN hosts must NOT satisfy strict loopback trust boundary")
        for ssrfHost in [
            "localhost.", "127.1", "0177.0.0.1", "0x7f000001", "2130706433",
            "192.168.1.1", "198.18.0.2", "100.64.0.1", "224.0.0.1",
        ] {
            XCTAssertTrue(
                SourceFetcher.isNonPublicHost(ssrfHost),
                "SSRF guard must block non-public or non-canonical host \(ssrfHost)")
        }
        XCTAssertFalse(SourceFetcher.isNonPublicHost("example.com"))
        XCTAssertFalse(SourceFetcher.isNonPublicHost("1.1.1.1"))

        // 3. [3.2] & [3.6]: Zero-AST streaming validation & alias scalar-expansion bomb rejection
        XCTAssertNoThrow(try YAMLCodec.validateMapping("mode: rule\nproxies: []\n"))
        XCTAssertThrowsError(try YAMLCodec.validateMapping("- not-a-root-mapping\n"))
        let chunk256KB = String(repeating: "A", count: 256 * 1024)
        var bombLines = ["base: &big \"\(chunk256KB)\"", "copies:"]
        for _ in 0..<70 {
            bombLines.append("  - *big")
        }
        let scalarBombYAML = bombLines.joined(separator: "\n") + "\n"
        XCTAssertThrowsError(
            try YAMLCodec.parseMapping(scalarBombYAML),
            "Alias scalar expansion >16 MB must be rejected even with <100 AST nodes")
        XCTAssertThrowsError(try YAMLCodec.validateMapping(scalarBombYAML))

        // 4. [5.5]: AgeDecryptor explicit unsupported recipient diagnostic & scrypt mixed-stanza rejection
        let fixtureDir = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/AgeRoundTrip", withExtension: nil))
        let validIdentity = try String(
            contentsOf: fixtureDir.appendingPathComponent("identity.txt"), encoding: .utf8)
        let pqAge = """
            age-encryption.org/v1
            -> mlkem768x25519 abcdef
            dGVzdA
            --- AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
            payload
            """
        do {
            _ = try AgeDecryptor.decryptIfNeeded(Data(pqAge.utf8), identityKey: validIdentity)
            XCTFail("Expected explicit error for unsupported mlkem768x25519 stanza")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("mlkem768x25519"),
                "Unexpected error message: \(error.localizedDescription)")
        }

        let mixedScryptAge = """
            age-encryption.org/v1
            -> scrypt AAAAAAAAAAAAAAAAAAAAAA 18
            dGVzdA
            -> X25519 AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
            dGVzdA
            --- AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
            payload
            """
        XCTAssertThrowsError(
            try AgeDecryptor.decryptIfNeeded(Data(mixedScryptAge.utf8), identityKey: validIdentity))

        // 5. [2.12]: SyntaxHighlighter does not misclassify IPv6 trailing `::` sequence item as YAML key
        let ipv6SeqSpans = SyntaxHighlighter.tokenize("- 2001:db8::\n", language: .yaml)
        XCTAssertFalse(
            ipv6SeqSpans.contains(where: { $0.kind == .key }),
            "IPv6 address ending in :: must not be tokenized as a YAML mapping key")

        // 6. [4.3]: LogRingBuffer O(1) circular overwrite & partial-fill removeAll() safety
        var ring = LogRingBuffer<Int>(capacity: 3)
        for v in 1...5 {
            ring.append(v)
        }
        XCTAssertEqual(ring.toArray(), [3, 4, 5])
        XCTAssertEqual(Array(ring), [3, 4, 5])

        // Regression for ~34s runtime crash (`TelemetryStore.swift` `LogRingBuffer.subscript` nil unwrap):
        // Calling `removeAll()` while partially filled (`count < capacity`), then appending up to `capacity`
        // and iterating via `allSatisfy` / `subscript` must never encounter nil slots or corrupt indices.
        var trafficRing = LogRingBuffer<Int>(capacity: 32)
        for v in 1...5 {
            trafficRing.append(v)
        }
        trafficRing.removeAll()
        XCTAssertEqual(trafficRing.count, 0)
        XCTAssertEqual(Array(trafficRing), [])
        for _ in 0..<40 {
            trafficRing.append(0)
            XCTAssertTrue(trafficRing.allSatisfy { $0 == 0 })
        }
        XCTAssertEqual(trafficRing.count, 32)
        XCTAssertEqual(Array(trafficRing), Array(repeating: 0, count: 32))

        let telemetry = await MainActor.run { () -> TelemetryStore in
            let store = TelemetryStore()
            store.isPopoverVisible = true
            for _ in 0..<5 {
                store.ingestTrafficSample(TrafficSample(uploadBytesPerSec: 128, downloadBytesPerSec: 256))
            }
            store.resetLiveMetrics()
            for _ in 0..<40 {
                store.ingestTrafficSample(.zero)
            }
            return store
        }
        let historyCount = await MainActor.run { telemetry.trafficHistory.count }
        XCTAssertEqual(historyCount, 32)
    }

    func testFullAuditRemediationRegressions() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cy-audit-regressions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        // 1. [2.14]: MihomoDriver.streamGunzip handles exact 64 KB (65,536-byte) incompressible payload + 8B trailer boundary
        var prngState: UInt64 = 0x9e37_79b9_7f4a_7c15
        var exact64KB = Data(capacity: 65_536)
        for _ in 0..<(65_536 / 8) {
            prngState ^= prngState >> 12
            prngState ^= prngState << 25
            prngState ^= prngState >> 27
            var word = (prngState &* 0x2545_f491_4f6c_dd1d).littleEndian
            withUnsafeBytes(of: &word) { exact64KB.append(contentsOf: $0) }
        }
        XCTAssertEqual(exact64KB.count, 65_536)
        let gzProcess = Process()
        gzProcess.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzProcess.arguments = ["-1", "-c"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        gzProcess.standardInput = inPipe
        gzProcess.standardOutput = outPipe
        try gzProcess.run()
        let payload64KB = exact64KB
        DispatchQueue.global().async {
            try? inPipe.fileHandleForWriting.write(contentsOf: payload64KB)
            try? inPipe.fileHandleForWriting.close()
        }
        let gzBytes = outPipe.fileHandleForReading.readDataToEndOfFile()
        gzProcess.waitUntilExit()
        XCTAssertEqual(gzProcess.terminationStatus, 0)

        let gzURL = rootDir.appendingPathComponent("core-64kb.gz")
        let extractedURL = rootDir.appendingPathComponent("core-64kb-bin")
        try gzBytes.write(to: gzURL)
        _ = try MihomoDriver.streamGunzip(from: gzURL, to: extractedURL)
        let decompressed = try Data(contentsOf: extractedURL)
        XCTAssertEqual(decompressed, exact64KB)

        // 2. [2.6]: CoreManager captures fatal error printed to STDOUT (not just STDERR) on startup exit
        let storage = AppStorage(rootURL: rootDir.appendingPathComponent("data"))
        try storage.ensureDirectories()
        let installID = UUID()
        let fakeCoreURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        let fakeScript = """
            #!/bin/sh
            if [ "$1" = "-t" ]; then
              exit 0
            fi
            echo "FATA[0000] Start Mixed(http+socks) server error: listen tcp 127.0.0.1:7890: bind: address already in use"
            exit 1
            """
        try Data(fakeScript.utf8).write(to: fakeCoreURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCoreURL.path)

        let driver = MihomoDriver()
        let manager = CoreManager(storage: storage)
        let install = CoreInstallation(
            id: installID,
            engineID: "mihomo",
            version: "v1.19.0",
            binaryPath: fakeCoreURL.path,
            sha256: "test-sha")
        var settings = AppSettings()
        settings.controller.port = {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            defer { if fd >= 0 { Darwin.close(fd) } }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            return Int(UInt16(bigEndian: bound.sin_port))
        }()
        settings.controller.secret = "test-secret"
        do {
            _ = try await manager.start(
                installation: install,
                subscription: Subscription(name: "StdoutCrashSub", kind: .local),
                subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                overrideYAMLs: [],
                settings: settings)
            XCTFail("Expected fake core exit to fail startup")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("address already in use"),
                "STDOUT fatal error must be surfaced, got: \(error.localizedDescription)")
        }

        // 3. [2.15]: TelemetryStore.clearDisplayedLogs() rotates batch generation so queued logs never resurrect
        let store = await MainActor.run { () -> TelemetryStore in
            let s = TelemetryStore()
            s.appendLog(.info, "immediate-app-log", source: "app", storage: storage)
            s.appendLog(.info, "queued-core-batch-log", source: "core", storage: storage)
            XCTAssertEqual(s.logs.count, 1)
            s.clearDisplayedLogs()
            XCTAssertTrue(s.logs.isEmpty)
            return s
        }
        try await Task.sleep(for: .milliseconds(280))
        let postFlushCount = await MainActor.run { store.logs.count }
        XCTAssertEqual(postFlushCount, 0, "Cleared queued core logs must not resurrect after 200ms flush")

        // 4. [2.16]: AppStorage.flushPendingSavesSync() waits for in-flight async writes without race or deadlock
        var statePayload = PersistedData()
        statePayload.subscriptions = [Subscription(name: "AsyncSavedSub", kind: .local)]
        storage.saveStateAsync(statePayload)
        storage.flushPendingSavesSync()
        let reloaded = AppStorage(rootURL: storage.rootURL).loadState()
        XCTAssertEqual(reloaded.subscriptions.map(\.name), ["AsyncSavedSub"])

        // 5. [2.17] & [2.20]: PACServer ignores `SOCKS5 ` inside JS comments, validates regex literals, and highlights `%proxy-chain%`
        let commentedPAC = """
            // Tip: SOCKS5 is used when HTTP is off
            function FindProxyForURL(url, host) {
              if (/"/.test(url)) return "DIRECT";
              return "PROXY %proxy-host%:%mixed-port%; DIRECT";
            }
            """
        let socksOnly = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: true))
        let renderedCommented = PACServer.render(template: commentedPAC, listeners: socksOnly)
        XCTAssertTrue(
            renderedCommented.contains("SOCKS5 127.0.0.1:7892"),
            "Comment containing 'SOCKS5 ' must NOT trick render() into deleting PROXY directive: \(renderedCommented)"
        )
        XCTAssertNoThrow(try PACServer.validate(script: renderedCommented))

        let defaultRendered = PACServer.render(
            template: AppStorage.defaultPACScript(),
            listeners: ListenerSettings(mixed: .init(number: 7890, enabled: true)))
        XCTAssertNoThrow(try PACServer.validate(script: defaultRendered))
        XCTAssertFalse(
            defaultRendered.contains("7890; DIRECT;"),
            "PAC %proxy-chain% must be fail-closed without trailing DIRECT fallback")
        XCTAssertTrue(
            defaultRendered.contains("fe[89ab]"),
            "DefaultPAC.pac must bypass IPv6 link-local fe80::/10 and ULA fc00::/7")

        let missingReturnPAC = """
            function FindProxyForURL(url, host) {
              const noop = () => 1;
              noop();
            }
            """
        XCTAssertThrowsError(try PACServer.validate(script: missingReturnPAC))

        let pacSpans = SyntaxHighlighter.tokenize("return \"%proxy-chain%\";", language: .javascript)
        XCTAssertTrue(pacSpans.contains(where: { $0.kind == .overrideModifier }))

        // 6. [2.18]: SourceFetcher RFC 5987 empty `filename*=UTF-8''` & 6to4 `2002::/16` SSRF guard
        XCTAssertEqual(
            SourceFetcher.parseSuggestedName("attachment; filename=\"ClashPro.yaml\"; filename*=UTF-8''"),
            "ClashPro")
        XCTAssertTrue(SourceFetcher.isNonPublicHost("2002:7f00:0001::1"))
        XCTAssertTrue(SourceFetcher.isNonPublicHost("2002:c0a8:0101::1"))

        // 7. [2.5], [2.7], [2.8], [3.1]: YAMLCodec underscore ints, validator parity, hotPatchBaseSHA256, null port override & TunPlan
        XCTAssertEqual(try YAMLCodec.parseMapping("mtu: 1_500\n")["mtu"], .scalar(.integer(1500)))
        XCTAssertThrowsError(try YAMLCodec.parseMapping("port: !!int \"bad\"\n"))
        XCTAssertThrowsError(try YAMLCodec.validateMapping("port: !!int \"bad\"\n"))

        let docInfo = try YAMLCodec.serializeDocument([
            "log-level": .scalar(.string("info")),
            "proxies": .sequence([]),
        ])
        let docDebug = try YAMLCodec.serializeDocument([
            "log-level": .scalar(.string("debug")),
            "proxies": .sequence([]),
        ])
        XCTAssertEqual(
            docInfo.hotPatchBaseSHA256, docDebug.hotPatchBaseSHA256,
            "Changing excluded top-level 'log-level' must not alter hotPatchBaseSHA256")

        var ipv4OnlySettings = AppSettings()
        ipv4OnlySettings.proxy.ipv6 = false
        ipv4OnlySettings.tunEnabled = true
        let compiledNullPort = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: """
                    proxies: []
                    proxy-groups: []
                    tun:
                      inet6-address:
                        - fdfe:dcba:9876::1/126
                    rules:
                      - MATCH,DIRECT
                    """,
                overrideYAMLs: ["mixed-port: null\n"],
                settings: ipv4OnlySettings,
                ipv6Available: false))
        XCTAssertFalse(
            compiledNullPort.listeners.mixed.enabled,
            "`mixed-port: null` override must mark mixed listener disabled")
        if case .mapping(let tunMap) = try YAMLCodec.parseMapping(compiledNullPort.yaml)["tun"] {
            XCTAssertNil(tunMap["inet6-address"], "IPv6 disabled must clear stale tun.inet6-address")
        }

        let customRouteMap = try YAMLCodec.parseMapping(
            """
            dns:
              enable: true
            tun:
              enable: true
              route-address:
                - 1.1.1.0/24
            """)
        let pinnedFakeIPPlan = try XCTUnwrap(
            MihomoTunPlanBuilder.build(from: customRouteMap, ipv6Available: { false }))
        let fakeIPNet = TunIPv4Prefix(address: "198.18.0.0", length: 16)!
        XCTAssertTrue(
            pinnedFakeIPPlan.routes.contains {
                if case .ipv4(let dest, _) = $0 { return dest == fakeIPNet }
                return false
            },
            "Default FakeIP 198.18.0.0/16 must remain pinned even with custom route-address and omitted fake-ip-range"
        )

        let badRouteMap = try YAMLCodec.parseMapping(
            """
            tun:
              enable: true
              route-address:
                - not-a-valid-cidr
            """)
        XCTAssertNil(MihomoTunPlanBuilder.build(from: badRouteMap, ipv6Available: { false }))
        XCTAssertThrowsError(
            try driver.compile(
                CoreCompileInput(
                    subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                    overrideYAMLs: ["tun:\n  route-address:\n    - not-a-valid-cidr\n"],
                    settings: ipv4OnlySettings,
                    ipv6Available: false)))

        // 8. [2.20]: GroupIconCache decodes vector `.svg` icons via raster fallback
        let svgSample = """
            <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">
              <circle cx="32" cy="32" r="28" fill="#007AFF"/>
            </svg>
            """
        let decodedSVG = GroupIconCache.decodeDownsampledIcon(Data(svgSample.utf8), maxPixelSize: 32)
        XCTAssertNotNil(decodedSVG, "GroupIconCache must decode vector SVG icons instead of failing")
    }

    @MainActor
    func testReviewRolloutRegressions() async throws {
        // 1. CoreOperationCoordinator never mistakes an aborted/unexecuted sync for success (`nil`)
        let coordinator = CoreOperationCoordinator()
        XCTAssertTrue(coordinator.tryAcquire())
        let waiterTask = Task { @MainActor in
            await coordinator.enqueueAndAwaitSync(
                skipIfUnchanged: true,
                stopCurrentOnFailure: false,
                silent: false,
                showErrorToast: false)
        }
        await Task.yield()
        coordinator.release()
        let drainedErr = await waiterTask.value
        XCTAssertEqual(drainedErr, CoreOperationCoordinator.abortedSyncError)

        // 2. YAMLCodec.validateMapping matches parseMapping on merge-key sequences (inline and aliased)
        let badMergeSeq = "out:\n  <<: [1, \"bad\"]\n"
        XCTAssertThrowsError(try YAMLCodec.parseMapping(badMergeSeq))
        XCTAssertThrowsError(try YAMLCodec.validateMapping(badMergeSeq))

        let badAliasedMergeSeq = "seq: &s [1]\nout:\n  <<: *s\n"
        XCTAssertThrowsError(try YAMLCodec.parseMapping(badAliasedMergeSeq))
        XCTAssertThrowsError(try YAMLCodec.validateMapping(badAliasedMergeSeq))

        let validAliasedMergeSeq = "base: &b\n  port: 7890\nseq: &s [*b]\nout:\n  <<: *s\n"
        XCTAssertNoThrow(try YAMLCodec.validateMapping(validAliasedMergeSeq))
        let parsedMerged = try YAMLCodec.parseMapping(validAliasedMergeSeq)
        if case .mapping(let outMap) = parsedMerged["out"] {
            XCTAssertEqual(outMap["port"], .scalar(.integer(7890)))
        } else {
            XCTFail("Expected merged mapping")
        }

        // 3. PACServer.validate rejects illegal tokens/empty return, accepts nested ${...} templates & arrow entrypoints
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { return @@@; }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { return ; }"))
        XCTAssertNoThrow(
            try PACServer.validate(
                script: """
                    const FindProxyForURL = (url, host) => {
                      const cfg = { port: 7890 };
                      return `PROXY 127.0.0.1:${ { p: cfg.port }.p }`;
                    };
                    """))
        XCTAssertNoThrow(
            try PACServer.validate(
                script: "const FindProxyForURL = (url, host) => \"DIRECT\";"))

        // 4. AppStorage unlinks stale inline overrides and prevents async save resurrection on deleteSubscriptionBody
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        var sub = Subscription(name: "TempSub", kind: .local)
        sub.inlineOverrideYAML = "mode: direct\n"
        var persisted = storage.loadState()
        persisted.subscriptions = [sub]
        try storage.saveState(persisted)
        let inlineURL = storage.inlineOverrideFileURL(subscriptionID: sub.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inlineURL.path))

        // Queue debounced async save containing `sub`, then immediately delete `sub` before debounce fires
        storage.saveStateAsync(persisted)
        storage.deleteSubscriptionBody(id: sub.id)
        storage.flushPendingSavesSync()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: inlineURL.path),
            "Queued async save must not resurrect deleted subscription inline override file")

        // Also verify writeStateSynchronously cleans up stale inline-<id>.yaml when subscription is removed from state
        var sub2 = Subscription(name: "TempSub2", kind: .local)
        sub2.inlineOverrideYAML = "mode: global\n"
        persisted.subscriptions = [sub2]
        try storage.saveState(persisted)
        let inlineURL2 = storage.inlineOverrideFileURL(subscriptionID: sub2.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inlineURL2.path))
        persisted.subscriptions = []
        try storage.saveState(persisted)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: inlineURL2.path),
            "Removing subscription from state must unlink orphaned inline-<id>.yaml")

        // 5. Subscription scheduler parks completely when no auto-update subscriptions exist
        let appState = AppState(storage: storage)
        try await appState.addLocalSubscription(
            name: "LocalOnly", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        appState.startSubscriptionScheduler()
        XCTAssertNil(
            appState.scheduleTask,
            "Scheduler must not spin an idle 30-minute loop when zero auto-update subscriptions exist")
    }

    @MainActor
    func testFullProjectAuditFixesRegressions() async throws {
        // 1. CoreVersionComparator rejects malformed/empty candidate versions without false positives
        XCTAssertFalse(CoreVersionComparator.isVersion("not-a-version", newerThan: "v1.19.0"))
        XCTAssertFalse(CoreVersionComparator.isVersion("", newerThan: "v1.19.1"))
        XCTAssertFalse(CoreVersionComparator.isVersion("v1..2", newerThan: "v1.1.0"))
        XCTAssertTrue(CoreVersionComparator.isVersion("v1.19.1", newerThan: ""))
        XCTAssertTrue(CoreVersionComparator.isVersion("v1.19.1", newerThan: "v1.19.1-alpha1"))

        // 2. YAMLCodec deferred `<<` merge precedence & validateMapping fast-path parity
        let mergeYAML = """
            base: &base
              before: 99
              after: 99
              inherited: 42
            target:
              before: 1
              <<: *base
              after: 2
            """
        XCTAssertNoThrow(try YAMLCodec.validateMapping(mergeYAML))
        let parsedMerge = try YAMLCodec.parseMapping(mergeYAML)
        if case .mapping(let targetMap) = parsedMerge["target"] {
            XCTAssertEqual(targetMap["before"], .scalar(.integer(1)))
            XCTAssertEqual(targetMap["after"], .scalar(.integer(2)))
            XCTAssertEqual(targetMap["inherited"], .scalar(.integer(42)))
        } else {
            XCTFail("Expected merged mapping")
        }

        // Non-scalar alias used as mapping key must be rejected by both validateMapping and parseMapping
        let invalidAliasKeyYAML = "seq: &s [1, 2]\nout:\n  *s: 3\n"
        XCTAssertThrowsError(try YAMLCodec.validateMapping(invalidAliasKeyYAML))
        XCTAssertThrowsError(try YAMLCodec.parseMapping(invalidAliasKeyYAML))

        // 3. TelemetryStore open vs occluded vs closed log throttling & ring trimming
        let storage = makeTempStorage()
        let telemetry = TelemetryStore()
        telemetry.isLogsWindowOpen = true
        telemetry.isLogsWindowVisible = false
        XCTAssertEqual(
            telemetry.effectiveLogStreamLevel(configuredLevel: .debug, isRunning: true), .debug,
            "Open-but-occluded Logs window must keep receiving .debug/.info logs")
        for i in 0..<450 {
            telemetry.appendLog(.info, "entry-\(i)", source: "app", storage: storage)
        }
        XCTAssertEqual(telemetry.logs.count, 450)

        telemetry.isLogsWindowOpen = false
        XCTAssertEqual(
            telemetry.effectiveLogStreamLevel(configuredLevel: .debug, isRunning: true), .warning)
        XCTAssertEqual(
            telemetry.effectiveLogStreamLevel(configuredLevel: .info, isRunning: true), .warning,
            "Closed Logs window must throttle .info down to .warning")
        telemetry.trimLogsWhenWindowClosed(keepCount: 200)
        XCTAssertEqual(telemetry.logs.count, 200)
        XCTAssertEqual(telemetry.logs.last?.message, "entry-449")

        // 4. PACServer SOCKS-only standalone PROXY rewrite & JS validator edge cases
        let socksOnly = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: true))
        let customSingleTokenPAC = """
            function FindProxyForURL(url, host) {
              if (host === "direct.example") return "DIRECT";
              return "PROXY %proxy-host%:%mixed-port%";
            }
            """
        let renderedCustomPAC = PACServer.render(template: customSingleTokenPAC, listeners: socksOnly)
        XCTAssertFalse(renderedCustomPAC.contains("PROXY "))
        XCTAssertTrue(renderedCustomPAC.contains("SOCKS5 127.0.0.1:7892"))
        XCTAssertNoThrow(try PACServer.validate(script: renderedCustomPAC))

        XCTAssertNoThrow(
            try PACServer.validate(
                script: """
                    globalThis.FindProxyForURL = function(url, host) {
                      if (host.endsWith(".local")) /foo\\/bar/.test(url);
                      return "DIRECT";
                    };
                    """))
        XCTAssertThrowsError(
            try PACServer.validate(
                script: "function FindProxyForURL(url, host) { var x = 123abc; return \"DIRECT\"; }"))

        // 5. TB byte formatting, SubscriptionDisplay Int64.max overflow safety, & TUN routeExclude CIDR validation
        let twoTB: Int64 = 2 * 1024 * 1024 * 1024 * 1024
        XCTAssertEqual(L10n.formatBytes(twoTB), "2.00 TB")
        let extremeUsage = SubscriptionUsage(uploadBytes: .max, downloadBytes: .max, totalBytes: .max)
        XCTAssertFalse(SubscriptionDisplay.usageText(for: extremeUsage, english: true).isEmpty)
        XCTAssertEqual(SubscriptionDisplay.usageFraction(for: extremeUsage), 1.0)
        XCTAssertEqual(SubscriptionDisplay.remainingPercent(for: extremeUsage), 0)

        var badExcludeSettings = AppSettings()
        badExcludeSettings.tun.routeExclude = ["192.168.0.0/16", "not-a-valid-cidr"]
        XCTAssertThrowsError(try badExcludeSettings.validate())
    }
}
