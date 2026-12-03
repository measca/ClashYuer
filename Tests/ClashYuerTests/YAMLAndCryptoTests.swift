import AppKit
import ClashYuerHelperProtocol
import Foundation
import XCTest

@testable import ClashYuerKit

final class YAMLAndCryptoTests: XCTestCase {
    private func requireMapping(
        _ key: String, in parent: YAMLMapping, file: StaticString = #filePath, line: UInt = #line
    ) throws -> YAMLMapping {
        let child: YAMLMapping? = if case .mapping(let value) = parent[key] { value } else { nil }
        return try XCTUnwrap(child, "Expected YAML mapping for '\(key)'", file: file, line: line)
    }

    func testYAMLCodecParsingAliasSafetyAndScalarFidelity() throws {
    private func fixtureText(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/" + name, withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8)
    }

        let base = try YAMLCodec.parseMapping("mode: rule\ndns: {enable: false, enhanced-mode: fake-ip}")
        let overlay = try YAMLCodec.parseMapping("ipv6: true\ndns: {enable: true, enhanced-mode: null}")
        let merged = YAMLCodec.merge(base, overlay: overlay)
        XCTAssertEqual(merged["ipv6"], .scalar(.boolean(true)))
        let dns = try requireMapping("dns", in: merged)
        XCTAssertEqual(dns["enable"], .scalar(.boolean(true)))
        XCTAssertNil(dns["enhanced-mode"])

        // Safe anchor/alias, deferred `<<` merge-key precedence, and scalar key aliases
        let aliased = try YAMLCodec.parseMapping(
            """
            &k shared_key: 1
            marker: &merge !!merge '<<'
            base: &base {before: 99, after: 99, inherited: 42}
            target: {*k: 2, before: 1, *merge: *base, after: 2}
            """)
        XCTAssertEqual(aliased["shared_key"], .scalar(.integer(1)))
        let expected: [String: Int64] = ["shared_key": 2, "before": 1, "after": 2, "inherited": 42]
        XCTAssertEqual(
            try requireMapping("target", in: aliased), expected.mapValues { .scalar(.integer($0)) })
        try YAMLCodec.validateMapping("base: &b {port: 7890}\nseq: &s [*b]\nout: {<<: *s}")

        // Reject billion-laughs node bomb, >16MB scalar alias bomb, multi-doc, invalid merge/alias keys, !!int bad
        let aliasChain = zip("abcdef", ["x", "*a", "*b", "*c", "*d", "*e"]).map { name, value in
            "\(name): &\(name) [" + Array(repeating: value, count: 10).joined(separator: ", ") + "]"
        }.joined(separator: "\n")
        let chunk256KB = String(repeating: "A", count: 256 * 1024)
        let scalarBomb =
            (["base: &big \"\(chunk256KB)\"", "copies:"] + Array(repeating: "  - *big", count: 70))
            .joined(separator: "\n")
        for invalid in [
            aliasChain, scalarBomb, "mode: rule\n---\nmode: global", "seq: &s [1, 2]\nout:\n  *s: 3",
            "out: {<<: [1, bad]}", "port: !!int bad",
        ] {
            XCTAssertThrowsError(try YAMLCodec.validateMapping(invalid))
            XCTAssertThrowsError(try YAMLCodec.parseMapping(invalid))
        }
        for duplicate in [
            "rules: []\nrules: []", "&k rules: []\n*k: []", "!!int '0x10': x\n16: y",
            "!!bool 'TRUE': x\ntrue: y", "&m <<: {x: 1}\n*m: {x: 2}",
        ] {
            let check: (Error) -> Void = {
                XCTAssertEqual(
                    $0.localizedDescription, "Duplicate YAML key at line 2 (first defined at line 1).")
            }
            XCTAssertThrowsError(try YAMLCodec.validateMapping(duplicate), "", check)
            XCTAssertThrowsError(try YAMLCodec.parseMapping(duplicate), "", check)
        }
        XCTAssertEqual(try YAMLCodec.parseOptionalMapping("# comment only\n   \n"), [:])

        // Scalar fidelity: leading-zero passwords, hex short-ids ("12e4"), underscore ints, special floats, emoji
        let parsedScalars = try YAMLCodec.parseMapping(
            "{short-id: 12e4, password: 01234567, mtu: 1_500, hexNum: 0x10, sciFloat: 1.5e-3, quotedBool: 'true'}"
        )
        XCTAssertEqual(parsedScalars["short-id"], .scalar(.string("12e4")))
        XCTAssertEqual(parsedScalars["password"], .scalar(.string("01234567")))
        XCTAssertEqual(parsedScalars["mtu"], .scalar(.integer(1500)))
        XCTAssertEqual(parsedScalars["hexNum"], .scalar(.integer(16)))
        XCTAssertEqual(parsedScalars["sciFloat"], .scalar(.decimal(0.0015)))
        XCTAssertEqual(parsedScalars["quotedBool"], .scalar(.string("true")))

        var roundTripMap = parsedScalars
        roundTripMap["numStr"] = .scalar(.string("1_000"))
        roundTripMap["dateStr"] = .scalar(.string("2026-11-28"))
        roundTripMap["posInf"] = .scalar(.decimal(.infinity))
        roundTripMap["nanVal"] = .scalar(.decimal(.nan))
        roundTripMap["emoji"] = .scalar(.string("🇭🇰 香港 IEPL 🚀"))
        let serialized = try YAMLCodec.serialize(roundTripMap)
        XCTAssertTrue(serialized.contains("\"12e4\""))
        XCTAssertTrue(serialized.contains("\"01234567\""))
        XCTAssertTrue(serialized.contains("🇭🇰 香港 IEPL 🚀"))
        let reparsed = try YAMLCodec.parseMapping(serialized)
        XCTAssertEqual(reparsed["numStr"], .scalar(.string("1_000")))
        XCTAssertEqual(reparsed["dateStr"], .scalar(.string("2026-11-28")))
        XCTAssertEqual(reparsed["posInf"], .scalar(.decimal(.infinity)))
        guard case .scalar(.decimal(let nanVal)) = reparsed["nanVal"] else { return XCTFail("Expected NaN") }
        XCTAssertTrue(nanVal.isNaN)

        // Single-pass serializeDocument hotPatchBaseSHA256 & bounded serializePreview
        func patchDigest(_ mode: String, _ level: String) throws -> String {
            try YAMLCodec.serializeDocument([
                "mode": .scalar(.string(mode)), "log-level": .scalar(.string(level)),
                "proxies": .sequence([]),
            ]).hotPatchBaseSHA256
        }
        XCTAssertEqual(try patchDigest("rule", "info"), try patchDigest("global", "debug"))

        let bigMap: YAMLMapping = [
            "rules": .sequence((0..<200).map { .scalar(.string("DOMAIN,host-\($0).example.com,DIRECT")) })
        ]
        let (previewSlice, wasTruncated) = try YAMLCodec.serializePreview(bigMap, maxPreviewBytes: 256)
        XCTAssertTrue(wasTruncated)
        XCTAssertLessThanOrEqual(previewSlice.utf8.count, 512)
    }

    func testYAMLCodecFourPhaseOverrideModifiers() throws {
        let base = try YAMLCodec.parseMapping(
            """
            rules: ["DOMAIN,mid.example.com,PROXY", "MATCH,PROXY"]
            dns: {enable: true, ipv6: true, nameserver: [1.1.1.1], nameserver-policy: {"+.cn": [114.114.114.114]}}
            hosts: {a.local: 1.1.1.1}
            """)

        let earlyPlain = try YAMLCodec.parseMapping(
            "rules:\n  - DOMAIN,ignored-early,PROXY\ndns:\n  ipv6: false\n")
        let forceAndPatch = try YAMLCodec.parseMapping(fixtureText("OverrideModifiers.yaml"))
        let latePlain = try YAMLCodec.parseMapping("rules:\n  - DOMAIN,ignored-late,PROXY\n")

        let merged = YAMLCodec.merge(base, overlays: [earlyPlain, forceAndPatch, latePlain])
        let rules = [
            "DOMAIN,top.example.com,DIRECT", "DOMAIN,core-base.example.com,DIRECT",
            "DOMAIN,bot.example.com,REJECT",
        ]
        XCTAssertEqual(merged["rules"], .sequence(rules.map { .scalar(.string($0)) }))
        let dns = try requireMapping("dns", in: merged)
        XCTAssertNil(dns["ipv6"])
        let servers = YAMLValue.sequence([.scalar(.string("223.5.5.5")), .scalar(.string("119.29.29.29"))])
        XCTAssertEqual(dns["nameserver"], servers)
        let policy = try requireMapping("nameserver-policy", in: dns)
        XCTAssertEqual(policy["+.cn"], servers)
        let hosts = try requireMapping("hosts", in: merged)
        XCTAssertEqual(hosts["regexp:^ad[0-9]+"], .scalar(.string("0.0.0.0")))
        XCTAssertEqual(hosts.count, 3)
    }

    func testMihomoDriverCompileSecuritySealTunPlanAndGunzip() throws {
        let driver = MihomoDriver()
        var settings = AppSettings()
        settings.controller.port = 9095
        settings.controller.secret = "host-sealed-secret"
        settings.tunEnabled = true
        settings.tun.device = "utun1999"
        settings.proxy.ipv6 = true
        settings.proxy.listeners.mixed = ListenerPort(number: 7890, enabled: true)

        let subYAML = """
            external-ui: /etc/passwd
            listeners:
              - { name: evil, type: socks, port: 9999 }
            rule-providers:
              escaped:
                type: file
                behavior: domain
                path: ../../state.json
              remoteA:
                type: http
                behavior: domain
                url: https://a.example/rules.yaml
            dns:
              enable: true
              enhanced-mode: fake-ip
              fake-ip-range: 172.19.0.1/16
            tun:
              inet4-address: [198.18.0.1/30]
              route-exclude-address: [172.16.0.0/12]
            proxies: []
            proxy-groups: []
            rules:
              - MATCH,DIRECT
            """
        let userOverride = """
            ipv6: true
            log-level: debug
            tun:
              mtu: 1500
            secret: attacker-secret
            external-controller-unix: /tmp/evil.sock
            """

        let compiled = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: subYAML, overrideYAMLs: [userOverride],
                settings: settings, ipv6Available: true))
        let root = try YAMLCodec.parseMapping(compiled.yaml)
        XCTAssertEqual(root["secret"], .scalar(.string("host-sealed-secret")))
        XCTAssertNil(root["external-ui"])
        XCTAssertNil(root["listeners"])
        XCTAssertNil(root["external-controller-unix"])
        XCTAssertEqual(root["log-level"], .scalar(.string("debug")))

        // Empty allowedOrigins emits non-wildcard sentinel origin
        let cors = try requireMapping("external-controller-cors", in: root)
        XCTAssertEqual(
            cors["allow-origins"], .sequence([.scalar(.string("https://clashyuer.invalid"))]))

        // Sandboxed provider path & URL namespacing
        let escapedRel = try XCTUnwrap(compiled.providerPaths["rule-providers|escaped"])
        XCTAssertFalse(escapedRel.contains(".."))
        XCTAssertTrue(escapedRel.hasPrefix("providers/"))

        // FakeIP 172.19.0.0/16 pinned against broader 172.16.0.0/12 exclude & overrides conflicting tun.inet4-address
        let plan = try XCTUnwrap(compiled.tunPlan)
        let ipv4Routes = plan.routes.compactMap { route -> String? in
            guard case .ipv4(let pfx, _) = route else { return nil }
            return "\(pfx.address)/\(pfx.length)"
        }
        XCTAssertTrue(ipv4Routes.contains("172.19.0.0/16"))
        XCTAssertFalse(ipv4Routes.contains("224.0.0.0/4"))

        // launchSpec fast top-level tun splice
        let spec = try driver.launchSpec(
            binaryURL: URL(fileURLWithPath: "/usr/bin/true"),
            configURL: URL(fileURLWithPath: "/tmp/config.yaml"),
            workDir: URL(fileURLWithPath: "/tmp"),
            compiled: compiled,
            inheritedTunFD: 3,
            tunDeviceName: "utun77")
        let spliced = try YAMLCodec.parseMapping(try XCTUnwrap(spec.configOverrideYAML))
        let splicedTun = try requireMapping("tun", in: spliced)
        XCTAssertEqual(splicedTun["file-descriptor"], .scalar(.integer(3)))
        XCTAssertEqual(splicedTun["device"], .scalar(.string("utun77")))

        // Strict-route IPv6 reject when ipv6 == false, TCP-only dns-hijack guard, port conflict rejection
        var strictV4 = AppSettings()
        strictV4.tunEnabled = true
        strictV4.proxy.ipv6 = false
        strictV4.tun.strictRoute = true
        let strictCompiled = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                overrideYAMLs: [], settings: strictV4, ipv6Available: true))
        XCTAssertTrue(
            try XCTUnwrap(strictCompiled.tunPlan).routes.contains {
                if case .ipv6Reject(let d, _) = $0 { return d == TunIPv6Prefix(address: "2000::", length: 3) }
                return false
            })

        let tcpOnly = try driver.compile(
            CoreCompileInput(
                subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                overrideYAMLs: ["tun:\n  enable!: true\n  dns-hijack!:\n    - tcp://any:53\n"],
                settings: AppSettings()))
        XCTAssertFalse(tcpOnly.autoDNSAllowed)

        var conflictSettings = AppSettings()
        conflictSettings.controller.port = 9090
        XCTAssertThrowsError(
            try driver.compile(
                CoreCompileInput(
                    subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                    overrideYAMLs: ["mixed-port!: 9090\n"],
                    settings: conflictSettings)))

        XCTAssertEqual(
            MihomoDriver.extractValidationError(
                from:
                    "time=\"2026-11-30T11:51:58Z\" level=info msg=\"Start\"\ntime=\"2026-11-30T11:51:58Z\" level=error msg=\"not found rule-set: cn-domain\"\nconfiguration file /tmp/c.yaml test failed\n"
            ),
            "not found rule-set: cn-domain")

        // 64KB incompressible payload streaming gunzip boundary
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cy-gunzip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        var prng: UInt64 = 0x9e37_79b9_7f4a_7c15
        var exact64KB = Data(capacity: 65_536)
        for _ in 0..<(65_536 / 8) {
            prng ^= prng >> 12
            prng ^= prng << 25
            prng ^= prng >> 27
            var w = (prng &* 0x2545_f491_4f6c_dd1d).littleEndian
            withUnsafeBytes(of: &w) { exact64KB.append(contentsOf: $0) }
        }
        let gzURL = tmpDir.appendingPathComponent("core.gz")
        let outURL = tmpDir.appendingPathComponent("core-bin")
        try TestNet.gzipData(exact64KB).write(to: gzURL)
        _ = try MihomoDriver.streamGunzip(from: gzURL, to: outURL)
        XCTAssertEqual(try Data(contentsOf: outURL), exact64KB)
    }

    func testAgeDecryptorArmorSliceAndStanzaHardening() throws {
        XCTAssertEqual(
            try AgeDecryptor.decryptIfNeeded(Data("mode: rule\n".utf8), identityKey: nil),
            "mode: rule\n")

        var bomArmored = Data([0xEF, 0xBB, 0xBF])
        bomArmored.append(Data("  \n-----BEGIN AGE ENCRYPTED FILE-----\n".utf8))
        XCTAssertTrue(AgeDecryptor.isEncrypted(bomArmored))

        let (cipherData, identity, expectedYAML, _) = try ageFixture()
        let armoredText =
            "-----BEGIN AGE ENCRYPTED FILE-----\n"
            + cipherData.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END AGE ENCRYPTED FILE-----\n"
        var padded = Data("0123456789ABCDEF".utf8)
        let start = padded.count
        padded.append(Data(armoredText.utf8))
        let slice = padded[start...]
        XCTAssertEqual(try AgeDecryptor.decryptIfNeeded(slice, identityKey: identity), expectedYAML)

        let pqAge =
            "age-encryption.org/v1\n-> mlkem768x25519 abc\ndGVzdA\n--- AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\np\n"
        XCTAssertThrowsError(try AgeDecryptor.decryptIfNeeded(Data(pqAge.utf8), identityKey: identity)) {
            err in
            XCTAssertTrue(err.localizedDescription.contains("mlkem768x25519"))
        }
        let mixedScrypt =
            "age-encryption.org/v1\n-> scrypt AAAAAAAAAAAAAAAAAAAAAA 18\ndGVzdA\n-> X25519 AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\ndGVzdA\n--- AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\np\n"
        XCTAssertThrowsError(
            try AgeDecryptor.decryptIfNeeded(Data(mixedScrypt.utf8), identityKey: identity))
    }

    @MainActor
    func testPACTemplateSizeLimitAndLegacyFile() async throws {
        let storage = makeTempStorage()
        let network = SystemNetworkManager(storage: storage)
        let prefix = "function FindProxyForURL(url, host) { return 'DIRECT'; }\n// 端口 %mixed-port%"
        let limit = 1_048_576
        let exact = prefix + String(repeating: " ", count: limit - prefix.utf8.count)
        let listeners = ListenerSettings(mixed: .init(number: 7890, enabled: true))
        try await network.savePACScript(exact, listeners: listeners, applyLive: false)
        XCTAssertTrue(try storage.readPACScript() == exact)
        let oversized = exact + " "
        XCTAssertLessThan(PACServer.render(template: oversized, listeners: listeners).utf8.count, limit)
        do {
            try await network.savePACScript(oversized, listeners: listeners, applyLive: false)
            XCTFail("An oversized template must fail even if its rendered script fits")
        } catch { XCTAssertTrue(error is AppError) }
        XCTAssertTrue(try storage.readPACScript() == exact)
        try Data(oversized.utf8).write(to: storage.pacFileURL)
        XCTAssertThrowsError(try storage.readPACScript())
        let draft = PACScriptDraftModel()
        draft.loadIfNeeded(from: storage)
        XCTAssertNotNil(draft.loadError)
        XCTAssertFalse(draft.isDirty)
        XCTAssertTrue(try Data(contentsOf: storage.pacFileURL) == Data(oversized.utf8))
        try Data(exact.utf8).write(to: storage.pacFileURL)
        draft.loadIfNeeded(from: storage)
        XCTAssertNil(draft.loadError)
        XCTAssertTrue(draft.currentScript == exact)
    }

    func testPACServerRenderClassificationAndValidation() async throws {
        let template = AppStorage.defaultPACScript()
        let rendered = PACServer.render(
            template: template, listeners: ListenerSettings(mixed: .init(number: 7895, enabled: true)))
        XCTAssertTrue(rendered.contains("127.0.0.1:7895"))
        XCTAssertFalse(rendered.contains("7895; DIRECT;"))
        XCTAssertNoThrow(try PACServer.validate(script: rendered))

        let socksOnly = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: true))
        let commentedPAC = """
            // Tip: SOCKS5 is used when HTTP is off
            function FindProxyForURL(url, host) {
              if (/"/.test(url)) return "DIRECT";
              return "PROXY %proxy-host%:%mixed-port%";
            }
            """
        let renderedSocks = PACServer.render(template: commentedPAC, listeners: socksOnly)
        XCTAssertTrue(renderedSocks.contains("SOCKS5 127.0.0.1:7892"))
        XCTAssertFalse(renderedSocks.contains("PROXY "))
        XCTAssertNoThrow(try PACServer.validate(script: renderedSocks))

        let validScripts = [
            """
            const FindProxyForURL = (url, host) => {
              const port = 15780 / 2;
              if (/^https?:\\/\\/[^/]+\\/[a-z()]+/.test(url)) return "DIRECT";
              return `PROXY 127.0.0.1:${port}`;
            };
            """,
            "const FindProxyForURL = (url, host) => \"DIRECT\";",
            "const FindProxyForURL = url => \"DIRECT\";",
            """
            function FindProxyForURL(url, host) {
              var i = 4;
              var half = i++ / 2;
              var quarter = i-- / 4;
              return /local/.test(host) ? "DIRECT" : "PROXY 127.0.0.1:7890";
            }
            """,
            #"const FindProxyForURL = (url = `${"http://a"}`, host) => `PROXY ${host}:7890`;"#,
            """
            function FindProxyForURL(url, host, opts = {}) {
              if (isPlainHostName(host)) { return "DIRECT"; }
              /[(]/.test(url);
              if (host) /[(]/.test(url);
              return "PROXY 127.0.0.1:7890; \\\r\nDIRECT";
            }
            """,
        ]
        for script in validScripts { XCTAssertNoThrow(try PACServer.validate(script: script), script) }

        let invalidScripts = [
            ("empty arrow expression", "const FindProxyForURL = (u, h) => ;"),
            ("blank script", "   "),
            ("size limit", String(repeating: " ", count: 1_048_577)),
            ("missing entry point", "var x = 1;"),
            ("non-function entry point", "var FindProxyForURL = 42;"),
            ("incomplete declaration", "function FindProxyForURL( {"),
            ("mismatched bracket", "function FindProxyForURL(u, h) { const a = [1, 2); return \"DIRECT\"; }"),
            ("unterminated comment", "function FindProxyForURL(u, h) { /* unterminated }"),
            ("unterminated string", "function FindProxyForURL(u, h) { return \"unterminated; }"),
            ("unterminated template", "function FindProxyForURL(u, h) { return `unterminated; }"),
            (
                "unterminated regex",
                "function FindProxyForURL(u, h) { if (/unterminated) return \"DIRECT\"; }"
            ),
            ("missing return", "function FindProxyForURL(u, h) { const x = 1; }"),
            ("returned identifier", "function FindProxyForURL(u, h) { const returned = \"DIRECT\"; }"),
            ("empty return", "function FindProxyForURL(u, h) { return; }"),
        ]
        for (reason, script) in invalidScripts {
            XCTAssertThrowsError(try PACServer.validate(script: script), reason)
        }

        // Mid-handshake `MihomoSession.close()` / `LoopbackWebSocketClient.close()` must abort immediately (not hang until timeout)
        let stalled = try TestNet.openStalledLoopbackListener()
        defer { Darwin.close(stalled.fd) }
        let wsClient = try LoopbackWebSocketClient(
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: stalled.port, secret: "s"),
            requestTarget: "/traffic",
            maxMessageBytes: 4096)
        let closeTask = Task.detached {
            try? await Task.sleep(for: .milliseconds(40))
            wsClient.close()
        }
        let hsStart = ContinuousClock.now
        do {
            try await wsClient.connect(timeoutSeconds: 2.5)
            XCTFail("Expected mid-handshake close() to abort connect()")
        } catch {}
        _ = await closeTask.value
        XCTAssertLessThan(
            hsStart.duration(to: .now),
            .milliseconds(500),
            "Mid-handshake LoopbackWebSocketClient.close() hung waiting for timeout instead of aborting immediately"
        )

        // LoopbackWebSocketClient boundary inputs, `.waiting(ECONNREFUSED)` fast-fail, and non-101 HTTP rejection
        let invalidRequests: [(String, CoreControllerEndpoint, String)] = [
            ("empty host", .init(host: "", port: 9090, secret: ""), "/traffic"),
            ("zero port", .init(port: 0, secret: ""), "/traffic"),
            ("newline in secret", .init(port: 9090, secret: "bad\r\nhdr"), "/traffic"),
            ("newline in target", .init(port: 9090, secret: ""), "/traffic\r\nX: 1"),
        ]
        for (reason, endpoint, target) in invalidRequests {
            XCTAssertThrowsError(
                try LoopbackWebSocketClient(endpoint: endpoint, requestTarget: target, maxMessageBytes: 4096),
                reason)
        }

        let unusedPort = try TestNet.freeLoopbackPort()
        let refusedClient = try LoopbackWebSocketClient(
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: unusedPort, secret: ""),
            requestTarget: "/traffic", maxMessageBytes: 4096)
        let refusedStart = ContinuousClock.now
        do {
            try await refusedClient.connect(timeoutSeconds: 5.0)
            XCTFail("Expected ECONNREFUSED (.waiting) to fail immediately")
        } catch {}
        XCTAssertLessThan(
            refusedStart.duration(to: .now),
            .milliseconds(600),
            "Unreachable loopback port must fail immediately on `.waiting(ECONNREFUSED)` instead of waiting for 5s timeout"
        )

        let plainHTTP = try await TestLoopbackHTTPServer.start()
        defer { plainHTTP.stop() }
        plainHTTP.setRoute("/traffic", status: 200, body: Data("{}".utf8))
        let nonUpgradeClient = try LoopbackWebSocketClient(
            endpoint: CoreControllerEndpoint(
                host: "127.0.0.1", port: try XCTUnwrap(plainHTTP.url(for: "/traffic").port), secret: ""),
            requestTarget: "/traffic", maxMessageBytes: 4096)
        do {
            try await nonUpgradeClient.connect(timeoutSeconds: 5.0)
            XCTFail("Expected HTTP 200 non-upgrade response to throw coreAPIError(200)")
        } catch {
            XCTAssertEqual((error as? AppError)?.httpStatusCode, 200)
        }

        let requestLines: [(String, PACServer.RequestClassification)] = [
            ("GET /proxy.pac?v=2", .pac(isHead: false)),
            ("HEAD /proxy.pac", .pac(isHead: true)),
            ("POST /proxy.pac", .methodNotAllowed),
            ("GET /proxy.pac.bak", .notFound),
        ]
        for (line, expected) in requestLines {
            XCTAssertEqual(
                PACServer.classifyHTTPRequestLine(from: Data("\(line) HTTP/1.1\r\n\r\n".utf8)), expected, line
            )
        }

        // ?v=N cache busting
        let server = PACServer()
        defer { Task { await server.stop() } }
        let url1 = try await server.start(template: template, listeners: ListenerSettings())
        let urlSame = try await server.update(
            template: template, listeners: ListenerSettings(), forceCacheBust: false)
        XCTAssertEqual(url1, urlSame)
        let urlBusted = try await server.update(
            template: template, listeners: ListenerSettings(), forceCacheBust: true)
        XCTAssertNotEqual(url1, urlBusted)
    }

    private static func versionError(_ session: MihomoSession) async -> AppError? {
        do {
            _ = try await session.version()
            return nil
        } catch { return error as? AppError }
    }

    func testControllerResponseSizeLimitAndHTTPErrorStatus() async throws {
        let plainHTTP = try await TestLoopbackHTTPServer.start()
        defer { plainHTTP.stop() }
        let rest = MihomoSession(endpoint: .init(port: Int(plainHTTP.port), secret: ""))
        defer { rest.close() }
        for declared in [true, false] {
            plainHTTP.setDynamicRoute("/version") { _ in
                .init(body: Data(repeating: 32, count: 65_537), includeContentLength: declared)
            }
            expectEqual(
                await Self.versionError(rest),
                .network("Core controller response exceeds the 65536-byte limit."))
        }
        plainHTTP.setRoute("/version", status: 401, body: Data(repeating: 65, count: 8192))
        expectEqual(await Self.versionError(rest)?.httpStatusCode, 401)
    }

    @MainActor
    func testControllerCloseCancelsInflightAndConcurrentRequests() async throws {
        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        server.setRoute("/version", body: Data(#"{"version":"test"}"#.utf8), delayMs: 5000)
        let rest = MihomoSession(endpoint: .init(port: Int(server.port), secret: ""))
        try await withThrowingTaskGroup(of: AppError?.self) { group in
            group.addTask { await Self.versionError(rest) }
            try await assertEventually(server.requestCount(for: "/version") > 0)
            for _ in 0..<32 { group.addTask { await Self.versionError(rest) } }
            rest.close()
            expectEqual(await Self.versionError(rest), .cancelled)
            for try await error in group { XCTAssertEqual(error, .cancelled) }
        }
    }

    @MainActor
    func testSyntaxHighlighterLanguagesAndDynamicColors() throws {
        let yamlSample = """
            # 顶部注释 🚀
            +rules:
              - DOMAIN-SUFFIX,google.com,🚀 节点选择
              - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
              - MATCH,REJECT
            dns!:
              enable: true
              port: 1053
              note: "hello"
            """
        let yamlSpans = SyntaxHighlighter.tokenize(yamlSample, language: .yaml)
        let nsYAML = yamlSample as NSString
        for span in yamlSpans {
            XCTAssertLessThanOrEqual(NSMaxRange(span.range), nsYAML.length)
        }
        let kinds = Set(yamlSpans.map(\.kind))
        for expected: SyntaxTokenKind in [
            .comment, .overrideModifier, .key, .keyword, .boolean, .number, .string,
            .policyDirect, .policyReject, .policyGroup,
        ] {
            XCTAssertTrue(kinds.contains(expected), "Missing YAML token kind \(expected)")
        }

        let ipv6Spans = SyntaxHighlighter.tokenize("- 2001:db8::\n", language: .yaml)
        XCTAssertFalse(ipv6Spans.contains { $0.kind == .key })

        // Quoted `#`, unclosed string with `#`, escaped `''`, unquoted URLs/CIDRs, & `{` inside string
        let yamlEdge = """
            - DOMAIN-SUFFIX,example.com,"🇺🇸 US #1"
            url: https://example.com/true/DIRECT/8080
            cidr: 192.168.1.0/24
            escaped: 'it''s #1'
            typing: "hello # world
            plainBrace: foo: bar "{baz}"
            """
        let yamlEdgeSpans = SyntaxHighlighter.tokenize(yamlEdge, language: .yaml)
        XCTAssertFalse(
            yamlEdgeSpans.contains { $0.kind == .comment },
            "Quoted or unclosed string `#` falsely tokenized as YAML comment: \(yamlEdgeSpans)")
        XCTAssertFalse(
            yamlEdgeSpans.contains {
                $0.kind == .boolean || $0.kind == .policyDirect || $0.kind == .number
            },
            "Unquoted URL/CIDR segments falsely tokenized as boolean/policy/number: \(yamlEdgeSpans)")
        let yamlEdgeKeys = yamlEdgeSpans.filter { $0.kind == .key }.map {
            (yamlEdge as NSString).substring(with: $0.range)
        }
        XCTAssertEqual(yamlEdgeKeys, ["url", "cidr", "escaped", "typing", "plainBrace"])

        let multilineRegexPAC = """
            function FindProxyForURL(url, host) {
              var i = 4, half = i++ / 2, quarter = i-- / 4;
              if (
                // Match HTTP/HTTPS or quote
                /^https?:\\/\\//.test(url) ||
                /"/.test(host)
              ) {
                return "PROXY %proxy-host%:%mixed-port%";
              }
              return "DIRECT";
            }
            """
        let mlSpans = SyntaxHighlighter.tokenize(multilineRegexPAC, language: .javascript)
        XCTAssertEqual(mlSpans.filter { $0.kind == .comment }.count, 1)
        XCTAssertEqual(mlSpans.filter { $0.kind == .overrideModifier }.count, 2)
        XCTAssertTrue(
            mlSpans.contains {
                $0.kind == .keyword
                    && (multilineRegexPAC as NSString).substring(with: $0.range) == "if"
            })

        let flowYAML = "- { name: \"🇺🇸 US #1\", port: 443, udp: true } # proxy\n"
        let flowSpans = SyntaxHighlighter.tokenize(flowYAML, language: .yaml)
        XCTAssertEqual(
            flowSpans.filter { $0.kind == .key }.map { (flowYAML as NSString).substring(with: $0.range) },
            ["name", "port", "udp"])
        XCTAssertEqual(flowSpans.filter { $0.kind == .comment }.count, 1)

        let bannerYAML = String(repeating: "# comment banner\n", count: 30) + "payload:\n  - '+.apple.com'\n"
        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .rule, format: nil, isMonospaced: true, sampleText: bannerYAML),
            .yaml)

        let pacSample = """
            /* PAC Header */
            function FindProxyForURL(url, host) {
              var port = 7890;
              if (/^local\\./.test(host)) return "DIRECT";
              return "PROXY %proxy-host%:%mixed-port%; DIRECT;";
            }
            """
        let jsKinds = Set(SyntaxHighlighter.tokenize(pacSample, language: .javascript).map(\.kind))
        for expected: SyntaxTokenKind in [.comment, .keyword, .function, .number, .string, .overrideModifier]
        {
            XCTAssertTrue(jsKinds.contains(expected), "Missing JS token kind \(expected)")
        }

        let ruleSetSample = "# Header\n+.google.com\nIP-CIDR,192.168.0.0/16\n"
        let rsKinds = Set(SyntaxHighlighter.tokenize(ruleSetSample, language: .ruleSet).map(\.kind))
        XCTAssertEqual(rsKinds, [.comment, .overrideModifier, .keyword, .number])

        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .rule, format: "TextRule", isMonospaced: true, sampleText: "+.google.com"),
            .ruleSet)
        XCTAssertEqual(
            SyntaxLanguage.forProvider(
                kind: .rule, format: "MrsRule", isMonospaced: false, sampleText: "MRS · 8 KB"),
            .plain)

        let tv = CodeEditorTextView(usingTextLayoutManager: false)
        tv.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        NativeYAMLEditor.applyProgrammaticText(yamlSample, to: tv, syntax: .yaml)
        let firstTempColor = try XCTUnwrap(
            tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil)
                as? NSColor)
        var lightR: CGFloat = 0
        var darkR: CGFloat = 0
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            lightR = firstTempColor.usingColorSpace(.sRGB)?.redComponent ?? 0
        }
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            darkR = firstTempColor.usingColorSpace(.sRGB)?.redComponent ?? 0
        }
        XCTAssertNotEqual(lightR, darkR)

        // Viewport threshold cap on oversized documents (> viewportHighlightThreshold)
        let hugeYAML = String(repeating: "key: 123\n", count: 70_000)
        NativeYAMLEditor.applyProgrammaticText(hugeYAML, to: tv, syntax: .yaml)
        let covered = SyntaxHighlighter.apply(to: tv, language: .yaml)
        XCTAssertLessThan(covered.length, (hugeYAML as NSString).length)
    }
}
