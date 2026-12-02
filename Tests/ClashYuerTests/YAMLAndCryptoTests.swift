import AppKit
import ClashYuerHelperProtocol
import Foundation
import XCTest

@testable import ClashYuerKit

final class YAMLAndCryptoTests: XCTestCase {
    // MARK: - 1. YAMLCodec Parsing, Alias Bomb Guards, Scalar Fidelity & Serialization

    func testYAMLCodecParsingAliasSafetyAndScalarFidelity() throws {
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

        // Safe anchor/alias, deferred `<<` merge-key precedence, and scalar key aliases
        let aliased = try YAMLCodec.parseMapping(
            """
            &k shared_key: 1
            base: &base
              before: 99
              after: 99
              inherited: 42
            target:
              *k: 2
              before: 1
              <<: *base
              after: 2
            """)
        XCTAssertEqual(aliased["shared_key"], .scalar(.integer(1)))
        if case .mapping(let tgt) = aliased["target"] {
            XCTAssertEqual(tgt["shared_key"], .scalar(.integer(2)))
            XCTAssertEqual(tgt["before"], .scalar(.integer(1)))
            XCTAssertEqual(tgt["after"], .scalar(.integer(2)))
            XCTAssertEqual(tgt["inherited"], .scalar(.integer(42)))
        } else {
            XCTFail("Expected target mapping")
        }
        XCTAssertNoThrow(
            try YAMLCodec.validateMapping("base: &b\n  port: 7890\nseq: &s [*b]\nout:\n  <<: *s\n"))

        // Reject billion-laughs node bomb, >16MB scalar alias bomb, multi-doc, invalid merge/alias keys, !!int bad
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
        let chunk256KB = String(repeating: "A", count: 256 * 1024)
        let scalarBomb =
            (["base: &big \"\(chunk256KB)\"", "copies:"] + Array(repeating: "  - *big", count: 70))
            .joined(separator: "\n")
        XCTAssertThrowsError(try YAMLCodec.parseMapping(scalarBomb))
        XCTAssertThrowsError(try YAMLCodec.validateMapping(scalarBomb))
        XCTAssertThrowsError(try YAMLCodec.parseMapping("mode: rule\n---\nmode: global\n"))
        XCTAssertThrowsError(try YAMLCodec.validateMapping("seq: &s [1, 2]\nout:\n  *s: 3\n"))
        XCTAssertThrowsError(try YAMLCodec.validateMapping("out:\n  <<: [1, \"bad\"]\n"))
        XCTAssertThrowsError(try YAMLCodec.parseMapping("port: !!int \"bad\"\n"))
        XCTAssertThrowsError(try YAMLCodec.validateMapping("port: !!int \"bad\"\n"))
        XCTAssertEqual(try YAMLCodec.parseOptionalMapping("# comment only\n   \n"), [:])

        // Scalar fidelity: leading-zero passwords, hex short-ids ("12e4"), underscore ints, special floats, emoji
        let scalarYAML = """
            short-id: 12e4
            password: 01234567
            mtu: 1_500
            hexNum: 0x10
            sciFloat: 1.5e-3
            quotedBool: "true"
            """
        let parsedScalars = try YAMLCodec.parseMapping(scalarYAML)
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
        if case .scalar(.decimal(let nanVal)) = reparsed["nanVal"] {
            XCTAssertTrue(nanVal.isNaN)
        } else {
            XCTFail("Expected .nan decimal")
        }

        // Single-pass serializeDocument hotPatchBaseSHA256 & bounded serializePreview
        let docA = try YAMLCodec.serializeDocument([
            "mode": .scalar(.string("rule")), "log-level": .scalar(.string("info")), "proxies": .sequence([]),
        ])
        let docB = try YAMLCodec.serializeDocument([
            "mode": .scalar(.string("global")), "log-level": .scalar(.string("debug")),
            "proxies": .sequence([]),
        ])
        XCTAssertEqual(docA.hotPatchBaseSHA256, docB.hotPatchBaseSHA256)

        let bigMap: YAMLMapping = [
            "rules": .sequence((0..<200).map { .scalar(.string("DOMAIN,host-\($0).example.com,DIRECT")) })
        ]
        let (previewSlice, wasTruncated) = try YAMLCodec.serializePreview(bigMap, maxPreviewBytes: 256)
        XCTAssertTrue(wasTruncated)
        XCTAssertLessThanOrEqual(previewSlice.utf8.count, 512)
    }

    // MARK: - 2. YAMLCodec 4-Phase Override Engine (`key -> key! -> +key -> key+`)

    func testYAMLCodecFourPhaseOverrideModifiers() throws {
        let base = try YAMLCodec.parseMapping(
            """
            rules:
              - DOMAIN,mid.example.com,PROXY
              - MATCH,PROXY
            dns:
              enable: true
              ipv6: true
              nameserver: [1.1.1.1]
              nameserver-policy:
                "+.cn": [114.114.114.114]
            hosts:
              a.local: 1.1.1.1
            """)

        let earlyPlain = try YAMLCodec.parseMapping(
            "rules:\n  - DOMAIN,ignored-early,PROXY\ndns:\n  ipv6: false\n")
        let forceAndPatch = try YAMLCodec.parseMapping(
            """
            rules!:
              - DOMAIN,core-base.example.com,DIRECT
            +rules:
              - DOMAIN,top.example.com,DIRECT
            rules+:
              - DOMAIN,bot.example.com,REJECT
            dns!:
              enable: true
              +nameserver: [223.5.5.5]
              nameserver+: [119.29.29.29]
              nameserver-policy:
                +<+.cn>: [223.5.5.5]
                <+.cn>+: [119.29.29.29]
            +hosts:
              b.local: 2.2.2.2
            hosts+:
              "regexp:^ad[0-9]+": 0.0.0.0
            """)
        let latePlain = try YAMLCodec.parseMapping("rules:\n  - DOMAIN,ignored-late,PROXY\n")

        let merged = YAMLCodec.merge(base, overlays: [earlyPlain, forceAndPatch, latePlain])
        XCTAssertEqual(
            merged["rules"],
            .sequence([
                .scalar(.string("DOMAIN,top.example.com,DIRECT")),
                .scalar(.string("DOMAIN,core-base.example.com,DIRECT")),
                .scalar(.string("DOMAIN,bot.example.com,REJECT")),
            ]))
        if case .mapping(let dns) = merged["dns"] {
            XCTAssertNil(dns["ipv6"])
            XCTAssertEqual(
                dns["nameserver"],
                .sequence([.scalar(.string("223.5.5.5")), .scalar(.string("119.29.29.29"))]))
            if case .mapping(let policy) = dns["nameserver-policy"] {
                XCTAssertEqual(
                    policy["+.cn"],
                    .sequence([.scalar(.string("223.5.5.5")), .scalar(.string("119.29.29.29"))]))
            } else {
                XCTFail("Expected nameserver-policy")
            }
        } else {
            XCTFail("Expected dns mapping")
        }
        if case .mapping(let hosts) = merged["hosts"] {
            XCTAssertEqual(hosts["regexp:^ad[0-9]+"], .scalar(.string("0.0.0.0")))
            XCTAssertEqual(hosts.count, 3)
        } else {
            XCTFail("Expected hosts mapping")
        }
    }

    // MARK: - 3. MihomoDriver Compile, Security Seal, TunPlan & Streaming Gunzip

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
        if case .mapping(let cors) = root["external-controller-cors"] {
            XCTAssertEqual(
                cors["allow-origins"], .sequence([.scalar(.string("https://clashyuer.invalid"))]))
        } else {
            XCTFail("Expected external-controller-cors")
        }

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
        if case .mapping(let splicedTun) = spliced["tun"] {
            XCTAssertEqual(splicedTun["file-descriptor"], .scalar(.integer(3)))
            XCTAssertEqual(splicedTun["device"], .scalar(.string("utun77")))
        } else {
            XCTFail("Expected spliced tun")
        }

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

    // MARK: - 4. AgeDecryptor Armor, Slice & Stanza Hardening

    func testAgeDecryptorArmorSliceAndStanzaHardening() throws {
        XCTAssertEqual(
            try AgeDecryptor.decryptIfNeeded(Data("mode: rule\n".utf8), identityKey: nil),
            "mode: rule\n")

        var bomArmored = Data([0xEF, 0xBB, 0xBF])
        bomArmored.append(Data("  \n-----BEGIN AGE ENCRYPTED FILE-----\n".utf8))
        XCTAssertTrue(AgeDecryptor.isEncrypted(bomArmored))

        let fixtureDir = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/AgeRoundTrip", withExtension: nil))
        let cipherData = try Data(contentsOf: fixtureDir.appendingPathComponent("ciphertext.age"))
        let identity = try String(
            contentsOf: fixtureDir.appendingPathComponent("identity.txt"), encoding: .utf8)
        let expectedYAML = try String(
            contentsOf: fixtureDir.appendingPathComponent("expected.yaml"), encoding: .utf8)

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

    // MARK: - 5. PACServer Rendering, Request Classification & Structural Validation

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

        // Valid arrow, regex character-class `[...]`, division `100 / 2`, & template literal PAC scripts
        XCTAssertNoThrow(
            try PACServer.validate(
                script: """
                    const FindProxyForURL = (url, host) => {
                      const port = 15780 / 2;
                      if (/^https?:\\/\\/[^/]+\\/[a-z()]+/.test(url)) return "DIRECT";
                      return `PROXY 127.0.0.1:${port}`;
                    };
                    """))
        XCTAssertNoThrow(
            try PACServer.validate(script: "const FindProxyForURL = (url, host) => \"DIRECT\";"))
        XCTAssertNoThrow(
            try PACServer.validate(script: "const FindProxyForURL = url => \"DIRECT\";"))
        XCTAssertNoThrow(
            try PACServer.validate(
                script: """
                    function FindProxyForURL(url, host) {
                      var i = 4;
                      var half = i++ / 2;
                      var quarter = i-- / 4;
                      return /local/.test(host) ? "DIRECT" : "PROXY 127.0.0.1:7890";
                    }
                    """))
        XCTAssertNoThrow(
            try PACServer.validate(
                script: #"const FindProxyForURL = (url = `${"http://a"}`, host) => `PROXY ${host}:7890`;"#))
        XCTAssertNoThrow(
            try PACServer.validate(
                script: """
                    function FindProxyForURL(url, host, opts = {}) {
                      if (isPlainHostName(host)) { return "DIRECT"; }
                      /[(]/.test(url);
                      if (host) /[(]/.test(url);
                      return "PROXY 127.0.0.1:7890; \\\r\nDIRECT";
                    }
                    """))

        // Reject empty, >1 MB, missing/non-function FindProxyForURL, missing/empty return, `returned` identifier, unbalanced brackets, and unterminated comment/string/template/regex
        XCTAssertThrowsError(try PACServer.validate(script: "const FindProxyForURL = (u, h) => ;"))
        XCTAssertThrowsError(try PACServer.validate(script: "   "))
        XCTAssertThrowsError(
            try PACServer.validate(script: String(repeating: " ", count: 1_048_577)))
        XCTAssertThrowsError(try PACServer.validate(script: "var x = 1;"))
        XCTAssertThrowsError(try PACServer.validate(script: "var FindProxyForURL = 42;"))
        XCTAssertThrowsError(try PACServer.validate(script: "function FindProxyForURL( {"))
        XCTAssertThrowsError(
            try PACServer.validate(
                script: "function FindProxyForURL(u, h) { const a = [1, 2); return \"DIRECT\"; }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { /* unterminated }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { return \"unterminated; }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { return `unterminated; }"))
        XCTAssertThrowsError(
            try PACServer.validate(
                script: "function FindProxyForURL(u, h) { if (/unterminated) return \"DIRECT\"; }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { const x = 1; }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { const returned = \"DIRECT\"; }"))
        XCTAssertThrowsError(
            try PACServer.validate(script: "function FindProxyForURL(u, h) { return; }"))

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
        XCTAssertThrowsError(
            try LoopbackWebSocketClient(
                endpoint: CoreControllerEndpoint(host: "", port: 9090, secret: ""),
                requestTarget: "/traffic", maxMessageBytes: 4096))
        XCTAssertThrowsError(
            try LoopbackWebSocketClient(
                endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 0, secret: ""),
                requestTarget: "/traffic", maxMessageBytes: 4096))
        XCTAssertThrowsError(
            try LoopbackWebSocketClient(
                endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 9090, secret: "bad\r\nhdr"),
                requestTarget: "/traffic", maxMessageBytes: 4096))
        XCTAssertThrowsError(
            try LoopbackWebSocketClient(
                endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 9090, secret: ""),
                requestTarget: "/traffic\r\nX: 1", maxMessageBytes: 4096))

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

        // HTTP request-line classification
        XCTAssertEqual(
            PACServer.classifyHTTPRequestLine(from: Data("GET /proxy.pac?v=2 HTTP/1.1\r\n\r\n".utf8)),
            .pac(isHead: false))
        XCTAssertEqual(
            PACServer.classifyHTTPRequestLine(from: Data("HEAD /proxy.pac HTTP/1.1\r\n\r\n".utf8)),
            .pac(isHead: true))
        XCTAssertEqual(
            PACServer.classifyHTTPRequestLine(from: Data("POST /proxy.pac HTTP/1.1\r\n\r\n".utf8)),
            .methodNotAllowed)
        XCTAssertEqual(
            PACServer.classifyHTTPRequestLine(from: Data("GET /proxy.pac.bak HTTP/1.1\r\n\r\n".utf8)),
            .notFound)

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

    // MARK: - 6. SyntaxHighlighter Tokenization & Dynamic Appearance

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
