import AppKit
import Darwin
import Foundation
import Network
import SwiftUI
import XCTest

@testable import ClashYuerKit

private typealias AppStorage = ClashYuerKit.AppStorage

final class EndToEndIntegrationTests: XCTestCase {
    private func makeTempStorage() -> AppStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-e2e-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return AppStorage(rootURL: dir)
    }

    private func freeLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AppError.network("socket() failed") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw AppError.network("bind() failed (errno \(errno))") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    // MARK: - 1. Real Bundled `age` Binary Decryption Round-Trip

    func testRealAgeCiphertextDecryptionRoundTrip() async throws {
        let fixtures = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/AgeRoundTrip", withExtension: nil))
        let ciphertext = try Data(contentsOf: fixtures.appendingPathComponent("ciphertext.age"))
        let identity = try String(
            contentsOf: fixtures.appendingPathComponent("identity.txt"), encoding: .utf8)
        let expectedYAML = try String(
            contentsOf: fixtures.appendingPathComponent("expected.yaml"), encoding: .utf8)
        let expectedSHA = try String(
            contentsOf: fixtures.appendingPathComponent("expected-sha256.txt"), encoding: .utf8
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)

        XCTAssertTrue(AgeDecryptor.isEncrypted(ciphertext))

        // Valid key must produce exact expected plaintext & SHA-256
        let decrypted = try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: identity)
        XCTAssertEqual(decrypted, expectedYAML)
        XCTAssertEqual(AppStorage.sha256Hex(Data(decrypted.utf8)), expectedSHA)

        // Missing key must throw decryption error
        do {
            _ = try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: nil)
            XCTFail("Expected decryption error when identity key is missing")
        } catch let error as AppError {
            if case .decryption = error {} else { XCTFail("Unexpected error: \(error)") }
        }

        // Wrong key must fail cleanly
        do {
            _ = try AgeDecryptor.decryptIfNeeded(
                ciphertext,
                identityKey: "AGE-SECRET-KEY-1QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ")
            XCTFail("Expected decryption error for wrong key")
        } catch {}
    }

    // MARK: - 2. Real Loopback PACServer HTTP GET / HEAD / 404 / Hot-Reload

    func testRealPACServerLoopbackHTTPGetHeadAndHotUpdate() async throws {
        let server = PACServer()
        defer { Task { await server.stop() } }

        let template = AppStorage.defaultPACScript()
        let url = try await server.start(
            template: template,
            listeners: ListenerSettings(mixed: .init(number: 7893, enabled: true)))

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // GET /proxy.pac
        let (getData, getResp) = try await session.data(from: url)
        let getHTTP = try XCTUnwrap(getResp as? HTTPURLResponse)
        XCTAssertEqual(getHTTP.statusCode, 200)
        XCTAssertTrue(
            getHTTP.value(forHTTPHeaderField: "Content-Type")?.contains("x-ns-proxy-autoconfig") == true)
        let body = String(data: getData, encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("127.0.0.1:7893"))

        // HEAD /proxy.pac -> 200 with Content-Length > 0 and EMPTY body
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await session.data(for: headReq)
        let headHTTP = try XCTUnwrap(headResp as? HTTPURLResponse)
        XCTAssertEqual(headHTTP.statusCode, 200)
        XCTAssertTrue(headData.isEmpty, "HEAD /proxy.pac must not return response body")
        XCTAssertGreaterThan(Int(headHTTP.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0, 0)

        // GET /unknown -> 404
        let badURL = url.deletingLastPathComponent().appendingPathComponent("unknown")
        let (_, badResp) = try await session.data(from: badURL)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 404)

        // Hot-reload rendered port without restarting listener
        try await server.update(
            template: template,
            listeners: ListenerSettings(mixed: .init(number: 7899, enabled: true)))
        let (updatedData, _) = try await session.data(from: url)
        XCTAssertTrue((String(data: updatedData, encoding: .utf8) ?? "").contains("127.0.0.1:7899"))
    }

    // MARK: - 3. Real CoreManager + Real Process + Real HTTP/WebSocket MihomoSession

    func testRealCoreManagerLifecycleRestWebSocketsValidateBeforeStopAndStderr() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try freeLoopbackPort()

        // Install a real executable Mihomo protocol harness inside storage.coresDir
        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Self.writeMockMihomoBinary(to: binaryURL)

        let driver = MihomoDriver()
        let probedVersion = try await driver.probeVersion(binaryURL: binaryURL)
        XCTAssertEqual(probedVersion, "v1.19.34-test")

        let manager = CoreManager(storage: storage)
        defer { Task { await manager.stop() } }

        let installation = CoreInstallation(
            id: installID, engineID: "mihomo", version: probedVersion,
            binaryPath: binaryURL.path, sha256: "test-sha")
        let sub = Subscription(name: "E2E Profile", kind: .local)
        var settings = AppSettings()
        settings.controller.port = controllerPort
        settings.controller.secret = "e2e-secret-key"
        settings.proxy.listeners.mixed = ListenerPort(number: 17890, enabled: true)

        let validYAML = """
            proxies:
              - name: HK-01
                type: ss
                server: 1.1.1.1
                port: 443
              - name: JP-02
                type: ss
                server: 2.2.2.2
                port: 443
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [HK-01, JP-02]
            rules:
              - DOMAIN-SUFFIX,google.com,Proxy
              - MATCH,DIRECT
            """

        // 1. Start real process & confirm API readiness
        let first = try await manager.start(
            installation: installation,
            subscription: sub,
            subscriptionYAML: validYAML,
            overrideYAMLs: [],
            settings: settings)
        XCTAssertFalse(first.reusedRunning)
        let firstPID = first.info.pid
        XCTAssertGreaterThan(firstPID, 1)
        XCTAssertEqual(kill(firstPID, 0), 0, "Spawned core process must be alive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.corePIDURL.path))

        // 2. Exercise EVERY REST endpoint over real loopback HTTP with Bearer auth
        let rawSession = await manager.session()
        let session = try XCTUnwrap(rawSession)
        let ver = try await session.version()
        XCTAssertEqual(ver, "v1.19.34-test")

        let cfg = try await session.config()
        XCTAssertEqual(cfg.mode, .rule)
        XCTAssertEqual(cfg.mixedPort, 17890)

        let groups = try await session.proxyGroups()
        XCTAssertEqual(groups.count, 2)  // Proxy + GLOBAL
        XCTAssertEqual(groups.first?.name, "Proxy")
        XCTAssertEqual(groups.first?.selected, "HK-01")

        try await session.selectProxy(group: "Proxy", proxy: "JP-02")
        let updatedGroups = try await session.proxyGroups()
        XCTAssertEqual(updatedGroups.first?.selected, "JP-02")

        try await session.setMode(.global)
        let cfgAfterMode = try await session.config()
        XCTAssertEqual(cfgAfterMode.mode, .global)

        try await session.setLogLevel(.debug)
        let cfgAfterLog = try await session.config()
        XCTAssertEqual(cfgAfterLog.logLevel, .debug)

        let delay = try await session.testLatency(proxy: "JP-02", url: "https://example.com", timeoutMs: 2000)
        XCTAssertEqual(delay, 42)
        let groupDelays = try await session.testGroupLatency(
            group: "Proxy", url: "https://example.com", timeoutMs: 2000)
        XCTAssertEqual(groupDelays["JP-02"], 42)

        let rules = try await session.routingRules()
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[0].payload, "google.com")

        let providers = try await session.providers()
        XCTAssertEqual(providers.count, 2)

        let conns = try await session.connections()
        XCTAssertEqual(conns.connections.count, 1)
        try await session.closeConnection(id: "conn-1")
        try await session.closeAllConnections()
        try await session.refreshProxyProvider(name: "airport")
        try await session.refreshRuleProvider(name: "direct-rules")
        try await session.refreshGeo()
        try await session.clearFakeIPCache()

        // 3. Exercise real RFC 6455 WebSocket streams (traffic, memory, connections, logs)
        var gotTraffic: TrafficSample?
        for try await sample in session.streamTraffic() {
            gotTraffic = sample
            break
        }
        XCTAssertEqual(gotTraffic, TrafficSample(uploadBytesPerSec: 1234, downloadBytesPerSec: 5678))

        var gotMemory: MemorySample?
        for try await sample in session.streamMemory() {
            gotMemory = sample
            break
        }
        XCTAssertEqual(gotMemory?.inUseBytes, 16_777_216)

        var gotConnSnap: ConnectionSnapshot?
        for try await snap in session.streamConnections() {
            gotConnSnap = snap
            break
        }
        XCTAssertEqual(gotConnSnap?.connections.first?.host, "api.github.com")

        var gotLog: LogEntry?
        for try await entry in session.streamLogs(level: .debug) {
            gotLog = entry
            break
        }
        XCTAssertEqual(gotLog?.level, .debug)
        XCTAssertTrue(gotLog?.message.contains("debug-stream-ok") == true)

        // 4. SHA-256 skip-restart: identical inputs MUST reuse running PID without restarting
        let skipped = try await manager.start(
            installation: installation,
            subscription: sub,
            subscriptionYAML: validYAML,
            overrideYAMLs: [],
            settings: settings,
            skipIfUnchanged: true)
        XCTAssertTrue(skipped.reusedRunning)
        XCTAssertEqual(skipped.info.pid, firstPID)

        // 5. Validate-before-stop: invalid override fails `-t` and MUST keep incumbent process running!
        do {
            _ = try await manager.start(
                installation: installation,
                subscription: sub,
                subscriptionYAML: validYAML,
                overrideYAMLs: ["invalid-trigger: true"],
                settings: settings,
                skipIfUnchanged: true)
            XCTFail("Expected validation error for invalid-trigger")
        } catch let error as AppError {
            if case .coreValidationFailed(let msg) = error {
                XCTAssertTrue(msg.contains("invalid-trigger"))
            } else {
                XCTFail("Expected coreValidationFailed, got \(error)")
            }
        }
        // Incumbent PID MUST still be alive and responsive!
        XCTAssertEqual(
            kill(firstPID, 0), 0, "Incumbent core MUST remain alive after failed candidate validation")
        let stillAliveVer = try await session.version()
        XCTAssertEqual(stillAliveVer, "v1.19.34-test")

        // 6. Stop cleanly & verify process died
        await manager.stop()
        XCTAssertNotEqual(kill(firstPID, 0), 0, "Stopped core process must be terminated")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.corePIDURL.path))

        // 7. Stderr error capture on startup crash (e.g. port already in use)
        do {
            _ = try await manager.start(
                installation: installation,
                subscription: sub,
                subscriptionYAML: validYAML,
                overrideYAMLs: ["crash-on-start: true"],
                settings: settings)
            XCTFail("Expected startup failure")
        } catch let error as AppError {
            if case .coreProcessFailed(let msg) = error {
                XCTAssertTrue(
                    msg.contains("bind: address already in use"), "Expected stderr tail in error: \(msg)")
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 8. Orphan PID cleanup test: copy a real Mach-O binary (/bin/sleep) into storage.coresDir
        // so proc_pidpath matches a real core executable path, then verify cleanupOrphanCoreProcess kills it.
        let orphanBin = storage.coreBinaryURL(engineID: "mihomo", id: UUID())
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: orphanBin)
        let orphan = Process()
        orphan.executableURL = orphanBin
        orphan.arguments = ["60"]
        orphan.standardOutput = FileHandle.nullDevice
        orphan.standardError = FileHandle.nullDevice
        try orphan.run()
        addTeardownBlock {
            if orphan.isRunning { orphan.terminate() }
        }
        let orphanPID = orphan.processIdentifier
        try Data("\(orphanPID)\n".utf8).write(to: storage.corePIDURL, options: .atomic)
        XCTAssertEqual(kill(orphanPID, 0), 0)
        await manager.cleanupOrphanCoreProcess()
        // Wait up to 2s for SIGTERM exit
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline && kill(orphanPID, 0) == 0 {
            var st: Int32 = 0
            _ = waitpid(orphanPID, &st, WNOHANG)
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotEqual(kill(orphanPID, 0), 0, "Orphan process inside cores/ should be terminated")
    }

    // MARK: - 4. Real @MainActor AppState End-to-End Flow

    @MainActor
    func testRealAppStateEndToEndFlowNodeReplayProtectionsAndThrottledLogs() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Self.writeMockMihomoBinary(to: binaryURL)

        let state = AppState(storage: storage)
        state.data.settings.controller.port = controllerPort
        state.data.settings.proxy.listeners.mixed = ListenerPort(number: 17891, enabled: true)
        state.data.installations.append(
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "e2e-sha"))
        state.data.selectedInstallationID = installID

        try await state.addLocalSubscription(
            name: "Main Sub",
            yaml: """
                proxies:
                  - name: HK-01
                    type: ss
                  - name: JP-02
                    type: ss
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [HK-01, JP-02]
                rules:
                  - MATCH,Proxy
                """)
        let subID = try XCTUnwrap(state.data.selectedSubscriptionID)

        // Start core
        await state.startCore()
        XCTAssertTrue(
            state.coreState.isRunning, "AppState failed to start core: \(state.lastError ?? "none")")
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertEqual(state.proxyGroups.first?.selected, "HK-01")
        XCTAssertEqual(state.data.installations.count, 1)

        // Select proxy -> persisted in Subscription.selectedNodes
        await state.selectProxy(group: "Proxy", proxy: "JP-02")
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "JP-02")
        XCTAssertEqual(state.proxyGroups.first?.selected, "JP-02")

        // Unchanged saveSettingsAndSyncCore() MUST NOT restart core (same PID!)
        await state.saveSettingsAndSyncCore()
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        // Changed setting (allowLAN) restarts core cleanly AND replays saved node selection "JP-02"!
        state.settings.proxy.allowLAN = true
        await state.saveSettingsAndSyncCore()
        let restartedPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(restartedPID, initialPID)
        XCTAssertEqual(
            state.proxyGroups.first?.selected, "JP-02", "Saved node selection must replay after restart")

        // Switch log level to debug with Logs window open -> reconnects /logs?level=debug stream -> 200ms flush delivers to state.logs
        state.clearDisplayedLogs()
        state.isLogsWindowOpen = true
        await state.updateLogLevel(.debug)
        let logDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < logDeadline {
            if state.logs.contains(where: {
                $0.source == "core" && $0.level == .debug && $0.message.contains("debug-stream-ok")
            }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(
            state.logs.contains(where: { $0.source == "core" && $0.level == .debug }),
            "Expected debug log from live stream when Logs window is open")
        state.isLogsWindowOpen = false
        XCTAssertEqual(
            state.telemetry.effectiveLogStreamLevel(configuredLevel: .debug, isRunning: true),
            .warning,
            "Closing Logs window must throttle background .debug stream to .warning")

        // Deleting the currently running subscription seamlessly switches to the next remaining subscription
        try await state.addLocalSubscription(
            name: "Backup Sub",
            yaml: """
                proxies:
                  - name: SG-01
                    type: ss
                    server: 1.1.1.1
                    port: 443
                    cipher: aes-128-gcm
                    password: test
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [SG-01, DIRECT]
                rules:
                  - MATCH,Proxy
                """)
        let backupSubID = try XCTUnwrap(
            state.data.subscriptions.first(where: { $0.name == "Backup Sub" })?.id)
        await state.deleteSubscription(subID)
        XCTAssertEqual(state.data.subscriptions.map(\.id), [backupSubID])
        XCTAssertEqual(state.data.selectedSubscriptionID, backupSubID)
        XCTAssertTrue(state.coreState.isRunning)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, backupSubID)

        // Deleting the last remaining running subscription automatically stops core and clears selection
        await state.deleteSubscription(backupSubID)
        XCTAssertTrue(state.data.subscriptions.isEmpty)
        XCTAssertNil(state.data.selectedSubscriptionID)
        XCTAssertFalse(state.coreState.isRunning)
    }

    // MARK: - 5. REAL Official Mihomo Binary End-to-End Test (Enabled via CLASHYUER_REAL_MIHOMO_PATH)

    func testRealOfficialMihomoBinaryEndToEnd() async throws {
        guard let mihomoPath = ProcessInfo.processInfo.environment["CLASHYUER_REAL_MIHOMO_PATH"],
            FileManager.default.isExecutableFile(atPath: mihomoPath)
        else {
            throw XCTSkip("Set CLASHYUER_REAL_MIHOMO_PATH to run against a real mihomo binary.")
        }

        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try freeLoopbackPort()
        let mixedPort = try freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: mihomoPath), to: binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let driver = MihomoDriver()
        let probedVersion = try await driver.probeVersion(binaryURL: binaryURL)
        XCTAssertFalse(probedVersion.isEmpty, "Real mihomo -v must parse a version string")

        // Also test live GitHub release check (verifies 403 web-redirect fallback!)
        let release = try await driver.latestRelease(architecture: .current)
        XCTAssertTrue(
            release.version.hasPrefix("v"), "Expected real GitHub release tag, got \(release.version)")
        XCTAssertFalse(release.assets.isEmpty)

        let manager = CoreManager(storage: storage)
        defer { Task { await manager.stop() } }

        let installation = CoreInstallation(
            id: installID, engineID: "mihomo", version: probedVersion,
            binaryPath: binaryURL.path, sha256: "real-mihomo")
        let sub = Subscription(name: "Real Mihomo Test", kind: .local)

        var settings = AppSettings()
        settings.controller.port = controllerPort
        settings.controller.secret = "real-mihomo-secret"
        settings.proxy.listeners.mixed = ListenerPort(number: mixedPort, enabled: true)
        settings.proxy.logLevel = .debug
        settings.geo.autoUpdate = false

        let realYAML = """
            proxies:
              - name: Dummy-Direct
                type: http
                server: 127.0.0.1
                port: 1
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [DIRECT, REJECT, Dummy-Direct]
            rules:
              - DOMAIN,reject.example.invalid,REJECT
              - MATCH,Proxy
            """

        // 1. Start REAL Mihomo v1.19.34
        let outcome = try await manager.start(
            installation: installation,
            subscription: sub,
            subscriptionYAML: realYAML,
            overrideYAMLs: [],
            settings: settings)
        let pid = outcome.info.pid
        XCTAssertEqual(kill(pid, 0), 0)

        let rawSession = await manager.session()
        let session = try XCTUnwrap(rawSession)

        // 2. Real Mihomo REST endpoints
        let version = try await session.version()
        XCTAssertFalse(version.isEmpty)

        let cfg = try await session.config()
        XCTAssertEqual(cfg.mixedPort, mixedPort)
        XCTAssertEqual(cfg.mode, .rule)
        XCTAssertEqual(cfg.logLevel, .debug)

        let groups = try await session.proxyGroups()
        let proxyGroup = try XCTUnwrap(groups.first(where: { $0.name == "Proxy" }))
        XCTAssertEqual(proxyGroup.selected, "DIRECT")

        try await session.selectProxy(group: "Proxy", proxy: "REJECT")
        let groupsAfter = try await session.proxyGroups()
        XCTAssertEqual(groupsAfter.first(where: { $0.name == "Proxy" })?.selected, "REJECT")
        try await session.selectProxy(group: "Proxy", proxy: "DIRECT")

        try await session.setMode(.global)
        let cfgGlobal = try await session.config()
        XCTAssertEqual(cfgGlobal.mode, .global)
        try await session.setMode(.rule)

        try await session.setLogLevel(.info)
        let cfgInfo = try await session.config()
        XCTAssertEqual(cfgInfo.logLevel, .info)

        let rules = try await session.routingRules()
        XCTAssertGreaterThanOrEqual(rules.count, 2)
        XCTAssertEqual(rules[0].payload, "reject.example.invalid")

        let providers = try await session.providers()
        XCTAssertNotNil(providers)

        let conns = try await session.connections()
        XCTAssertNotNil(conns)

        try await session.clearFakeIPCache()

        // 3. Real Mihomo WebSocket streams (/traffic, /memory, /connections)
        var gotTraffic: TrafficSample?
        for try await sample in session.streamTraffic() {
            gotTraffic = sample
            break
        }
        XCTAssertNotNil(gotTraffic)

        var gotMemory: MemorySample?
        var memoryFrames = 0
        for try await sample in session.streamMemory() {
            gotMemory = sample
            memoryFrames += 1
            if sample.inUseBytes > 0 || memoryFrames >= 3 {
                break
            }
        }
        XCTAssertNotNil(gotMemory)
        XCTAssertGreaterThan(gotMemory?.inUseBytes ?? 0, 0)

        var gotWSConns: ConnectionSnapshot?
        for try await snap in session.streamConnections() {
            gotWSConns = snap
            break
        }
        XCTAssertNotNil(gotWSConns)

        // 4. Real HTTP proxy forwarding through real Mihomo mixed-port -> local PACServer!
        let pac = PACServer()
        defer { Task { await pac.stop() } }
        let targetURL = try await pac.start(
            template: AppStorage.defaultPACScript(),
            listeners: ListenerSettings(mixed: .init(number: 7890, enabled: true)))

        let proxyCfg = URLSessionConfiguration.ephemeral
        proxyCfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: mixedPort,
        ]
        let proxySession = URLSession(configuration: proxyCfg)
        defer { proxySession.invalidateAndCancel() }
        let (proxiedData, proxiedResp) = try await proxySession.data(from: targetURL)
        XCTAssertEqual((proxiedResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue((String(data: proxiedData, encoding: .utf8) ?? "").contains("FindProxyForURL"))

        // 5. Real validate-before-stop against real Mihomo `-t` (broken rule keeps real Mihomo alive!)
        do {
            _ = try await manager.start(
                installation: installation,
                subscription: sub,
                subscriptionYAML: realYAML,
                overrideYAMLs: ["rules:\n  - NOT_A_REAL_RULE_TYPE,foo,DIRECT"],
                settings: settings,
                skipIfUnchanged: true)
            XCTFail("Expected real mihomo -t to reject invalid rule type")
        } catch let error as AppError {
            if case .coreValidationFailed = error {
            } else {
                XCTFail("Expected coreValidationFailed, got \(error)")
            }
        }
        XCTAssertEqual(kill(pid, 0), 0, "Real Mihomo MUST remain running after failed -t validation")

        // 6. Real SHA-256 skip-restart keeps exact same PID
        let reused = try await manager.start(
            installation: installation,
            subscription: sub,
            subscriptionYAML: realYAML,
            overrideYAMLs: [],
            settings: settings,
            skipIfUnchanged: true)
        XCTAssertTrue(reused.reusedRunning)
        XCTAssertEqual(reused.info.pid, pid)

        // 6b. Real remote subscription fetch THROUGH running real Mihomo mixed-port (.currentCore)
        let subServer = try await LocalSubHTTPServer.start()
        defer { subServer.stop() }
        subServer.setRoute(
            "/via-core.yaml",
            response: .init(
                status: 200,
                headers: ["Subscription-Userinfo": "upload=111; download=222; total=999999"],
                body: Data(realYAML.utf8)))
        let fetchedViaCore = try await SourceFetcher.fetch(
            url: subServer.url(for: "/via-core.yaml"),
            userAgent: "ClashYuer/1.0",
            proxyRoute: .currentCore,
            runningListeners: reused.info.listeners,
            ageIdentityKey: nil)
        XCTAssertEqual(fetchedViaCore.usage?.uploadBytes, 111)
        XCTAssertEqual(fetchedViaCore.usage?.downloadBytes, 222)
        XCTAssertTrue(fetchedViaCore.yaml.contains("Dummy-Direct"))

        // 7. Stop cleanly
        await manager.stop()
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    // MARK: - 6. Real In-App Subscription Operations (Remote Add, age Remote, Refresh, Switch, Rollback, Concurrency)

    @MainActor
    func testRealRemoteSubscriptionRefreshSwitchRollbackAndConcurrency() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()

        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-sub")
        try Self.writeMockMihomoBinary(to: mockBin)

        let subServer = try await LocalSubHTTPServer.start()
        defer { subServer.stop() }

        let subAYamlV1 = """
            mode: rule
            proxies:
              - name: HK-01
                type: http
                server: 127.0.0.1
                port: 1
              - name: JP-02
                type: http
                server: 127.0.0.1
                port: 2
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [HK-01, JP-02]
            rules:
              - MATCH,Proxy
            """
        let subAYamlV2 = """
            mode: rule
            proxies:
              - name: HK-01
                type: http
                server: 127.0.0.1
                port: 1
              - name: JP-02
                type: http
                server: 127.0.0.1
                port: 2
              - name: SG-03
                type: http
                server: 127.0.0.1
                port: 3
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [HK-01, JP-02, SG-03]
            rules:
              - DOMAIN-SUFFIX,example.com,Proxy
              - MATCH,Proxy
            """
        let subAYamlInvalidCore = """
            mode: rule
            invalid-trigger: true
            rules:
              - MATCH,DIRECT
            """

        subServer.setRoute(
            "/subA",
            response: .init(
                status: 200,
                headers: [
                    "Content-Disposition": "attachment; filename=\"Airport-A.yaml\"",
                    "Subscription-Userinfo": "upload=1024; download=2048; total=10485760; expire=1893456000",
                ],
                body: Data(subAYamlV1.utf8)))

        // Serve real `age` encrypted subscription on /subB-age
        let fixtureDir = try XCTUnwrap(
            Bundle.module.url(forResource: "AgeRoundTrip", withExtension: nil, subdirectory: "Fixtures"))
        let ageIdentity = try String(
            contentsOf: fixtureDir.appendingPathComponent("identity.txt"), encoding: .utf8
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
        let ageCiphertext = try Data(contentsOf: fixtureDir.appendingPathComponent("ciphertext.age"))
        let expectedAgePlain = try String(
            contentsOf: fixtureDir.appendingPathComponent("expected.yaml"), encoding: .utf8)
        subServer.setRoute(
            "/subB-age",
            response: .init(
                status: 200,
                headers: ["Subscription-Userinfo": "upload=500; download=700; total=5000000"],
                body: ageCiphertext))

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }

        state.settings.controller.port = try freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)

        // 1. Add Remote Subscription A (direct, parses Content-Disposition + Subscription-Userinfo)
        try await state.addRemoteSubscription(
            name: "",
            url: subServer.url(for: "/subA"),
            proxyRoute: .direct)
        let subA = try XCTUnwrap(state.data.subscriptions.first)
        XCTAssertEqual(subA.name, "Airport-A")
        XCTAssertEqual(subA.usage?.uploadBytes, 1024)
        XCTAssertEqual(subA.usage?.downloadBytes, 2048)
        XCTAssertEqual(subA.usage?.totalBytes, 10_485_760)
        XCTAssertEqual(state.data.selectedSubscriptionID, subA.id)

        // 2. Add Remote `age`-encrypted Subscription B
        try await state.addRemoteSubscription(
            name: "Encrypted-B",
            url: subServer.url(for: "/subB-age"),
            proxyRoute: .direct,
            ageIdentityKey: ageIdentity)
        let subB = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Encrypted-B" })
        let subBBody = try storage.readSubscriptionBody(id: subB.id)
        XCTAssertEqual(subBBody, expectedAgePlain)

        // 3. Start core on Sub A and select node JP-02
        await state.startCore()
        let pidA1 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subA.id)
        await state.selectProxy(group: "Proxy", proxy: "JP-02")
        XCTAssertEqual(state.data.subscriptions.first { $0.id == subA.id }?.selectedNodes["Proxy"], "JP-02")

        // 4. Refresh Sub A (valid v2 update -> updates usage & YAML, restarts core, replays JP-02, shows toast)
        subServer.setRoute(
            "/subA",
            response: .init(
                status: 200,
                headers: ["Subscription-Userinfo": "upload=5000; download=9000; total=10485760"],
                body: Data(subAYamlV2.utf8)))
        await state.refreshSubscription(subA.id)

        let pidA2 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidA2, pidA1, "Refreshed YAML v2 should restart core with new config")
        let refreshedSubA = try XCTUnwrap(state.data.subscriptions.first { $0.id == subA.id })
        XCTAssertEqual(refreshedSubA.usage?.uploadBytes, 5000)
        XCTAssertEqual(refreshedSubA.usage?.downloadBytes, 9000)
        XCTAssertNil(refreshedSubA.lastError)
        XCTAssertTrue((try storage.readSubscriptionBody(id: subA.id)).contains("SG-03"))
        XCTAssertEqual(
            state.proxyGroups.first { $0.name == "Proxy" }?.selected, "JP-02",
            "Saved node must replay after refresh")
        XCTAssertNotNil(state.statusToast)

        // 5a. Refresh Sub A when server returns HTTP 500 -> running core UNCHANGED, local YAML UNTOUCHED, lastError set
        subServer.setRoute(
            "/subA", response: .init(status: 500, headers: [:], body: Data("server error".utf8)))
        await state.refreshSubscription(subA.id)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pidA2, "HTTP 500 refresh must NOT stop running core")
        XCTAssertTrue(
            (try storage.readSubscriptionBody(id: subA.id)).contains("SG-03"),
            "Old good YAML must stay intact")
        XCTAssertNotNil(state.data.subscriptions.first { $0.id == subA.id }?.lastError)

        // 5b. Refresh Sub A when server returns -t-invalid YAML -> validateCandidate rejects BEFORE overwriting disk
        subServer.setRoute(
            "/subA", response: .init(status: 200, headers: [:], body: Data(subAYamlInvalidCore.utf8)))
        await state.refreshSubscription(subA.id)
        XCTAssertEqual(
            state.coreState.runningInfo?.pid, pidA2, "Invalid remote YAML must NOT stop running core")
        XCTAssertTrue(
            (try storage.readSubscriptionBody(id: subA.id)).contains("SG-03"),
            "Invalid remote YAML must NOT overwrite disk")
        XCTAssertNotNil(state.data.subscriptions.first { $0.id == subA.id }?.lastError)

        // 6. Switch Sub A -> Sub B -> Sub A while running (both switch cleanly and replay Sub A's JP-02!)
        await state.selectSubscription(subB.id)
        let pidB = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidB, pidA2)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subB.id)
        XCTAssertEqual(state.data.selectedSubscriptionID, subB.id)

        await state.selectSubscription(subA.id)
        let pidA3 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidA3, pidB)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subA.id)
        XCTAssertEqual(
            state.proxyGroups.first { $0.name == "Proxy" }?.selected, "JP-02",
            "Switching B -> A must replay A's saved node")

        // 7. Switch to Broken Subscription C while running -> validate-before-stop keeps previous healthy core alive
        //    on Sub A and rolls back `selectedSubscriptionID` to Sub A (BUG-9).
        try await state.addLocalSubscription(name: "Broken-C", yaml: subAYamlInvalidCore)
        let subC = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Broken-C" })
        let switchErr = await state.selectSubscription(subC.id)
        XCTAssertNotNil(switchErr, "Switching to broken subscription must return validation error")
        XCTAssertEqual(
            state.data.selectedSubscriptionID, subA.id,
            "Failed switch must roll back selection to still-running Sub A")
        XCTAssertTrue(
            state.coreState.isRunning,
            "Previous healthy core must remain running when candidate fails validation")
        XCTAssertEqual(
            state.coreState.runningInfo?.pid, pidA3,
            "Running core PID must be untouched after rejected switch")
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subA.id)
        XCTAssertNotNil(state.lastError)
        XCTAssertEqual(state.proxyGroups.first { $0.name == "Proxy" }?.selected, "JP-02")

        // Switching to healthy Sub B then back to Sub A still succeeds and clears lastError
        let switchBErr = await state.selectSubscription(subB.id)
        XCTAssertNil(switchBErr)
        XCTAssertEqual(state.data.selectedSubscriptionID, subB.id)
        let switchAErr = await state.selectSubscription(subA.id)
        XCTAssertNil(switchAErr)
        XCTAssertEqual(state.data.selectedSubscriptionID, subA.id)
        let pidA4 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidA4, pidA3)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subA.id)
        XCTAssertNil(state.lastError)
        XCTAssertEqual(
            state.proxyGroups.first { $0.name == "Proxy" }?.selected, "JP-02",
            "Switching B -> A must replay A's saved node")

        // 8. Delete another subscription WHILE a slow remote refresh is in flight (must NOT crash with stale index!)
        // Put Broken-C before Sub B? Sub A is idx 0, Sub B is idx 1, Broken-C is idx 2.
        // Add Sub D at idx 3 (remote, slow), delete Broken-C (idx 2) mid-refresh so Sub D shifts from index 3 -> 2!
        subServer.setRoute("/subD", response: .init(status: 200, headers: [:], body: Data(subAYamlV1.utf8)))
        try await state.addRemoteSubscription(
            name: "Slow-D", url: subServer.url(for: "/subD"), proxyRoute: .direct)
        let subD = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Slow-D" })

        subServer.resetCount(for: "/subD")
        subServer.setRoute(
            "/subD",
            response: .init(
                status: 200,
                headers: ["Subscription-Userinfo": "upload=777; download=888; total=99999"],
                body: Data(subAYamlV2.utf8),
                delayMs: 350))

        // Also fire TWO concurrent refresh calls for Sub D to verify double-click dedupe!
        async let r1 = state.refreshSubscription(subD.id)
        async let r2 = state.refreshSubscription(subD.id)
        try await Task.sleep(for: .milliseconds(80))
        // Delete Broken-C (which sits BEFORE Slow-D in data.subscriptions) while Slow-D is mid-download!
        await state.deleteSubscription(subC.id)
        _ = await (r1, r2)

        XCTAssertEqual(
            subServer.requestCount(for: "/subD"), 1,
            "Concurrent double-click refresh must dedupe to 1 HTTP request")
        let updatedD = try XCTUnwrap(state.data.subscriptions.first { $0.id == subD.id })
        XCTAssertEqual(updatedD.usage?.uploadBytes, 777, "Sub D must update by ID after array shift")
        XCTAssertNil(updatedD.lastError)

        await state.shutdown()
    }

    // MARK: - 7. Remote Subscription Meta User-Agent & HTTP 422 Error Detail Extraction

    @MainActor
    func testRemoteSubscriptionMetaUserAgentPreventsLegacy422OnAddAndRefreshAndExtractsErrorDetails()
        async throws
    {
        // 1. Default User-Agent formatting & sanitization
        XCTAssertEqual(SourceFetcher.defaultUserAgent(coreVersion: nil), "clash.meta/v1.19 (ClashYuer)")
        XCTAssertEqual(SourceFetcher.defaultUserAgent(coreVersion: "unknown"), "clash.meta/v1.19 (ClashYuer)")
        XCTAssertEqual(
            SourceFetcher.defaultUserAgent(coreVersion: "v1.19.34"), "clash.meta/v1.19.34 (ClashYuer)")
        XCTAssertEqual(
            SourceFetcher.defaultUserAgent(coreVersion: "bad\r\nheader"), "clash.meta/v1.19 (ClashYuer)")

        // 2. HTTP error body extraction (JSON fields, plain text, HTML ignored)
        XCTAssertEqual(
            SourceFetcher.extractHTTPErrorDetail(
                from: Data(#"{"message":"当前客户端不支持 VLESS/Hysteria2，请使用 Clash.Meta"}"#.utf8)),
            "当前客户端不支持 VLESS/Hysteria2，请使用 Clash.Meta")
        XCTAssertEqual(
            SourceFetcher.extractHTTPErrorDetail(from: Data(#"{"detail":"token expired"}"#.utf8)),
            "token expired")
        XCTAssertEqual(
            SourceFetcher.extractHTTPErrorDetail(from: Data("  Unprocessable legacy client \n".utf8)),
            "Unprocessable legacy client")
        XCTAssertNil(
            SourceFetcher.extractHTTPErrorDetail(
                from: Data("<!DOCTYPE html><html><body>422</body></html>".utf8)))

        // 3. Loopback unified panel server rejecting non-Meta Clash UAs with HTTP 422
        let subServer = try await LocalSubHTTPServer.start()
        defer { subServer.stop() }

        final class HeaderRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var seenUAs: [String] = []
            private var revision = 1
            func appendUA(_ ua: String) -> Int {
                lock.withLock {
                    seenUAs.append(ua)
                    return revision
                }
            }
            func setRevision(_ rev: Int) {
                lock.withLock { revision = rev }
            }
            func snapshotUAs() -> [String] {
                lock.withLock { seenUAs }
            }
        }
        let recorder = HeaderRecorder()

        subServer.setDynamicRoute("/v2board-sub") { headers in
            let ua = headers["user-agent"] ?? ""
            let rev = recorder.appendUA(ua)
            let lower = ua.lowercased()
            let isMeta =
                lower.hasPrefix("clash.meta/") || lower.contains("clash.meta") || lower.contains("mihomo")
            guard isMeta else {
                let errJSON = #"{"message":"当前客户端不支持 VLESS/Hysteria2，请使用 Clash.Meta 内核客户端"}"#
                return .init(
                    status: 422,
                    headers: ["Content-Type": "application/json"],
                    body: Data(errJSON.utf8))
            }
            let yaml = """
                proxies:
                  - name: Meta-VLESS-\(rev)
                    type: ss
                    server: 1.1.1.1
                    port: 443
                    cipher: aes-128-gcm
                    password: test
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [Meta-VLESS-\(rev), DIRECT]
                rules:
                  - MATCH,Proxy
                """
            return .init(
                status: 200,
                headers: ["Subscription-Userinfo": "upload=100; download=200; total=10000"],
                body: Data(yaml.utf8))
        }

        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let state = AppState(storage: storage)

        // 3a. Explicit legacy `ClashYuer/1.0` UA triggers 422 AND surfaces the server's JSON message
        do {
            try await state.addRemoteSubscription(
                name: "Legacy-UA-Test",
                url: subServer.url(for: "/v2board-sub"),
                userAgent: "ClashYuer/1.0",
                proxyRoute: .direct)
            XCTFail("Expected HTTP 422 failure when forcing legacy ClashYuer/1.0 UA")
        } catch {
            let desc = error.localizedDescription
            XCTAssertTrue(
                desc.contains("HTTP 422: 当前客户端不支持 VLESS/Hysteria2，请使用 Clash.Meta 内核客户端"),
                "Unexpected error description: \(desc)")
        }

        // 3b. Default empty UA (before installing core) sends `clash.meta/v1.19 (ClashYuer)` and succeeds on Add
        try await state.addRemoteSubscription(
            name: "Meta-Auto-UA",
            url: subServer.url(for: "/v2board-sub"),
            proxyRoute: .direct)
        let sub = try XCTUnwrap(state.subscriptions.first { $0.name == "Meta-Auto-UA" })
        XCTAssertEqual(
            sub.userAgent, "", "Default UA should remain empty in model so automatic UA stays active")
        XCTAssertTrue((try storage.readSubscriptionBody(id: sub.id)).contains("Meta-VLESS-1"))

        // 3c. With an installed Mihomo core, both single refresh and Refresh All send `clash.meta/<coreVersion> (ClashYuer)`
        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Self.writeMockMihomoBinary(to: binaryURL)
        state.installations.append(
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "ua-sha"))
        state.selectedInstallationID = installID

        recorder.setRevision(2)
        let refreshErr = await state.refreshSubscription(sub.id)
        XCTAssertNil(refreshErr)
        XCTAssertTrue((try storage.readSubscriptionBody(id: sub.id)).contains("Meta-VLESS-2"))

        recorder.setRevision(3)
        let refreshAllErr = await state.refreshAllSubscriptions()
        XCTAssertNil(refreshAllErr)
        XCTAssertTrue((try storage.readSubscriptionBody(id: sub.id)).contains("Meta-VLESS-3"))

        XCTAssertEqual(
            recorder.snapshotUAs(),
            [
                "ClashYuer/1.0",
                "clash.meta/v1.19 (ClashYuer)",
                "clash.meta/v1.19.34-test (ClashYuer)",
                "clash.meta/v1.19.34-test (ClashYuer)",
            ])

        await state.shutdown()
    }

    // MARK: - 8. Popover Drill-Down Node Selection Auto-Returns & Optimistically Updates

    @MainActor
    func testPopoverNodeSelectionAutoReturnsToGroupListAndOptimisticallyUpdates() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try freeLoopbackPort()
        let mixedPort = try freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Self.writeMockMihomoBinary(to: binaryURL)

        let state = AppState(storage: storage)
        state.settings.controller.port = controllerPort
        state.settings.proxy.listeners.mixed = ListenerPort(number: mixedPort, enabled: true)
        state.installations.append(
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "drill-sha"))
        state.selectedInstallationID = installID

        try await state.addLocalSubscription(
            name: "Drill Sub",
            yaml: """
                proxies:
                  - name: HK-01
                    type: ss
                  - name: JP-02
                    type: ss
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [HK-01, JP-02]
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        XCTAssertTrue(state.coreState.isRunning)
        XCTAssertEqual(state.proxyGroups.first { $0.name == "Proxy" }?.selected, "HK-01")

        let sidePanel = ProxyGroupSidePanelController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 356, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        window.alphaValue = 0
        let host = NSHostingView(rootView: NodesPanelView(state: state, sidePanel: sidePanel))
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        // Drill into "Proxy" group and allow SwiftUI observation + LazyVStack pass to materialize rows
        sidePanel.toggleGroup("Proxy")
        XCTAssertTrue(sidePanel.isPresented)
        XCTAssertEqual(sidePanel.activeGroupName, "Proxy")
        try await Task.sleep(for: .milliseconds(60))
        host.layoutSubtreeIfNeeded()
        let fitted = NSSize(width: 356, height: ceil(host.fittingSize.height))
        window.setContentSize(fitted)
        host.frame = NSRect(origin: .zero, size: fitted)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        // Bottom padding in NodesPanelView is 8pt; bottom-most 26pt row ("JP-02") spans y = 8...34 in window coords.
        let jpRowPoint = NSPoint(x: 100, y: 21)
        let downEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: jpRowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0))
        let upEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: jpRowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0.0))
        window.sendEvent(downEvent)
        window.sendEvent(upEvent)

        // Clicking "JP-02" must synchronously dismiss the drill-down view AND optimistically update `selected`
        XCTAssertFalse(
            sidePanel.isPresented,
            "Selecting a proxy node must immediately return from group drill-down to group list")
        XCTAssertNil(sidePanel.activeGroupName)
        XCTAssertEqual(
            state.proxyGroups.first { $0.name == "Proxy" }?.selected,
            "JP-02",
            "Group row must already reflect JP-02 optimistically on the first frame after returning")

        // Wait for async PUT /proxies/Proxy + persistence to settle
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if state.selectedSubscription?.selectedNodes["Proxy"] == "JP-02" { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "JP-02")

        // Also verify rollback when core is stopped (no active session)
        await state.stopCore()
        state.proxyGroups = [
            ProxyGroup(
                name: "Proxy", type: "Selector", selected: "JP-02",
                nodes: [
                    ProxyNode(name: "HK-01", type: "Shadowsocks"),
                    ProxyNode(name: "JP-02", type: "Shadowsocks"),
                ])
        ]
        state.triggerSelectProxy(group: "Proxy", proxy: "HK-01")
        XCTAssertEqual(state.proxyGroups.first?.selected, "HK-01")
        for _ in 0..<20 where state.proxyGroups.first?.selected == "HK-01" {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(
            state.proxyGroups.first?.selected,
            "JP-02",
            "Optimistic selection must roll back cleanly if core session is unavailable")

        await state.shutdown()
    }

    // MARK: - 9. Bounded Concurrent Group Latency, Custom Test URL/Timeout, and 4-Digit Badge Layout

    @MainActor
    func testLatencyConcurrencyPoolCustomSettingsNoRestartAndFourDigitBadgeAlignment() async throws {
        // 1. Default URL is HTTP 204; legacy JSON decodes defaults; validation guards invalid URL/timeout
        XCTAssertEqual(GeneralSettings.defaultLatencyTestURL, "http://www.gstatic.com/generate_204")
        XCTAssertEqual(GeneralSettings.defaultLatencyTimeoutMs, 5000)

        let legacyGeneral = try JSONDecoder().decode(
            GeneralSettings.self,
            from: Data(
                #"{"launchAtLogin":false,"appearance":"system","language":"zh-Hans","menuDisplay":"icon_only"}"#
                    .utf8))
        XCTAssertEqual(legacyGeneral.latencyTestURL, "http://www.gstatic.com/generate_204")
        XCTAssertEqual(legacyGeneral.latencyTimeoutMs, 5000)

        var badSettings = AppSettings()
        badSettings.general.latencyTestURL = "ftp://invalid.example.com"
        XCTAssertThrowsError(try badSettings.validate())
        badSettings.general.latencyTestURL = "http://cp.cloudflare.com/generate_204"
        badSettings.general.latencyTimeoutMs = 200
        XCTAssertThrowsError(try badSettings.validate())
        badSettings.general.latencyTimeoutMs = 3500
        XCTAssertNoThrow(try badSettings.validate())

        // 2. 4-digit latency badge (`5000`) renders verbatim without thousands comma and fits inside 48pt column
        let badgeHost = NSHostingView(
            rootView: LatencyBarBadge(status: .measured(5000), language: .simplifiedChinese))
        badgeHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(
            ceil(badgeHost.fittingSize.width),
            48,
            "4-digit latency badge must not overflow the 48pt trailing slot")

        // 3. Changing latency URL/timeout in Settings saves without restarting running Mihomo core,
        //    and flat leaf-only group latency check uses per-node `/proxies/<node>/delay` pool instead of `/group/<name>/delay`.
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try freeLoopbackPort()
        let mixedPort = try freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Self.writeMockMihomoBinary(to: binaryURL)

        let state = AppState(storage: storage)
        state.settings.controller.port = controllerPort
        state.settings.controller.secret = "latency-e2e-secret"
        state.settings.proxy.listeners.mixed = ListenerPort(number: mixedPort, enabled: true)
        state.installations.append(
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "lat-sha"))
        state.selectedInstallationID = installID

        try await state.addLocalSubscription(
            name: "Latency Sub",
            yaml: """
                proxies:
                  - name: HK-01
                    type: ss
                  - name: JP-02
                    type: ss
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [HK-01, JP-02]
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        state.generalSettings.latencyTestURL = "http://cp.cloudflare.com/generate_204"
        state.generalSettings.latencyTimeoutMs = 3600
        let saveErr = await state.saveSettingsAndSyncCore(showErrorToast: false, showSavedToast: false)
        XCTAssertNil(saveErr)
        XCTAssertEqual(
            state.coreState.runningInfo?.pid,
            initialPID,
            "Saving custom latency test URL/timeout must NOT restart running Mihomo core")

        let proxyGroup = try XCTUnwrap(state.proxyGroups.first { $0.name == "Proxy" })
        await state.testGroupLatency(group: proxyGroup)
        XCTAssertTrue(
            state.testingProxies.isEmpty,
            "All per-node and group testing indicators must clear cleanly after completion")

        var statsReq = URLRequest(url: URL(string: "http://127.0.0.1:\(controllerPort)/test-delay-stats")!)
        statsReq.setValue("Bearer latency-e2e-secret", forHTTPHeaderField: "Authorization")
        let (statsData, _) = try await URLSession.shared.data(for: statsReq)
        let statsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: statsData) as? [String: Any])
        XCTAssertEqual(
            statsJSON["groupDelayCount"] as? Int,
            0,
            "testGroupLatency must use bounded per-node concurrency pool rather than unbounded /group/<name>/delay"
        )
        let proxyDelayCalls = try XCTUnwrap(statsJSON["proxyDelayCalls"] as? [[String: String]])
        XCTAssertEqual(proxyDelayCalls.count, 2)
        for call in proxyDelayCalls {
            XCTAssertEqual(call["url"], "http://cp.cloudflare.com/generate_204")
            XCTAssertEqual(call["timeout"], "3600")
        }

        // 4. Verify localized URLError.timedOut / NSError(-1001) recognition (e.g. Chinese "请求超时。")
        XCTAssertTrue(AppState.isExpectedLatencyTimeout(URLError(.timedOut)))
        XCTAssertTrue(
            AppState.isExpectedLatencyTimeout(
                NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorTimedOut,
                    userInfo: [NSLocalizedDescriptionKey: "请求超时。"])))

        // 5. Anti-starvation regression: with 4 active WebSockets open simultaneously on MihomoSession,
        //    24 concurrent 350ms `/proxies/<n>/delay` calls must dispatch in parallel (`peakInFlight >= 16`,
        //    total wall time < 2.0s) instead of queuing 3-at-a-time behind Foundation's default 6-connection cap.
        let rawSession = await state.currentSession()
        let session = try XCTUnwrap(rawSession)
        var wsTasks: [Task<Void, Never>] = []
        for stream in [
            Task { for try await _ in session.streamTraffic() {} },
            Task { for try await _ in session.streamMemory() {} },
            Task { for try await _ in session.streamConnections() {} },
            Task { for try await _ in session.streamLogs(level: .warning) {} },
        ] {
            wsTasks.append(Task { _ = try? await stream.value })
        }
        defer { wsTasks.forEach { $0.cancel() } }
        try await Task.sleep(for: .milliseconds(120))

        let parallelStart = ContinuousClock.now
        try await withThrowingTaskGroup(of: Int.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    try await session.testLatency(
                        proxy: "SlowNode-\(idx)",
                        url: "http://cp.cloudflare.com/generate_204?holdMs=350",
                        timeoutMs: 5000)
                }
            }
            for try await delay in group {
                XCTAssertEqual(delay, 42)
            }
        }
        let parallelElapsed = parallelStart.duration(to: .now)
        XCTAssertLessThan(
            parallelElapsed,
            .milliseconds(2000),
            "24 × 350ms latency checks must run truly concurrently rather than serializing in URLSession's host queue"
        )

        let (statsData2, _) = try await URLSession.shared.data(for: statsReq)
        let statsJSON2 = try XCTUnwrap(JSONSerialization.jsonObject(with: statsData2) as? [String: Any])
        let peakInFlight = try XCTUnwrap(statsJSON2["peakDelayInFlight"] as? Int)
        XCTAssertGreaterThanOrEqual(
            peakInFlight,
            16,
            "Expected high parallel REST connection pool concurrency even with 4 active WebSockets, got \(peakInFlight)"
        )

        await state.shutdown()
    }

    // MARK: - 10. Latency Concurrency Cap, Hot Reload Switching/Sync, and Scoped Connection Closing

    @MainActor
    func testClashPartyParitySettingsLatencyConcurrencyHotReloadAndConnectionClosing() async throws {
        // 1. Defaults, legacy JSON compatibility, round-trip persistence, and validation boundaries
        let freshGeneral = GeneralSettings()
        XCTAssertEqual(freshGeneral.latencyConcurrency, 24)
        XCTAssertFalse(freshGeneral.hotReloadOnSubscriptionSwitch)
        XCTAssertFalse(freshGeneral.closeConnectionsOnHotReload)
        XCTAssertTrue(freshGeneral.autoCloseConnections)
        XCTAssertFalse(freshGeneral.autoCloseGroupConnectionsOnly)

        let legacyGeneral = try JSONDecoder().decode(
            GeneralSettings.self,
            from: Data(
                #"{"launchAtLogin":false,"appearance":"system","language":"zh-Hans","menuDisplay":"icon_and_speed"}"#
                    .utf8))
        XCTAssertEqual(legacyGeneral.latencyConcurrency, 24)
        XCTAssertFalse(legacyGeneral.hotReloadOnSubscriptionSwitch)
        XCTAssertFalse(legacyGeneral.closeConnectionsOnHotReload)
        XCTAssertTrue(legacyGeneral.autoCloseConnections)
        XCTAssertFalse(legacyGeneral.autoCloseGroupConnectionsOnly)

        let customGeneral = GeneralSettings(
            latencyConcurrency: 8,
            hotReloadOnSubscriptionSwitch: true,
            closeConnectionsOnHotReload: true,
            autoCloseConnections: false,
            autoCloseGroupConnectionsOnly: true)
        let encodedGeneral = try JSONEncoder().encode(customGeneral)
        let decodedGeneral = try JSONDecoder().decode(GeneralSettings.self, from: encodedGeneral)
        XCTAssertEqual(decodedGeneral, customGeneral)

        var checkSettings = AppSettings()
        checkSettings.general.latencyConcurrency = 0
        XCTAssertThrowsError(try checkSettings.validate())
        XCTAssertEqual(checkSettings.collectValidationEntries().map(\.fieldKey), ["latencyConcurrency"])
        checkSettings.general.latencyConcurrency = 129
        XCTAssertThrowsError(try checkSettings.validate())
        checkSettings.general.latencyConcurrency = 1
        XCTAssertNoThrow(try checkSettings.validate())
        checkSettings.general.latencyConcurrency = 128
        XCTAssertNoThrow(try checkSettings.validate())
        XCTAssertEqual(SettingsValidationField.latencyConcurrency.tab, .general)

        // Verify GeneralSettingsPage / SettingsWindowView mounts cleanly in both zh-Hans and English
        let uiPreviewState = AppState(storage: makeTempStorage())
        for lang in [AppLanguage.simplifiedChinese, .english] {
            uiPreviewState.settings.general.language = lang
            let host = NSHostingView(
                rootView: SettingsWindowView(state: uiPreviewState, selection: SettingsTabBox()))
            host.frame = NSRect(x: 0, y: 0, width: 700, height: 520)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
        }

        // 2. Spin up mock core supporting PUT /configs?force=true, per-node delay concurrency tracking,
        //    and DELETE /connections vs DELETE /connections/<id> tracking.
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try freeLoopbackPort()
        let mixedPort = try freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Self.writeHotReloadAndConnMockBinary(to: binaryURL)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.isPopoverVisible = true
        state.settings.controller.port = controllerPort
        state.settings.controller.secret = "hot-reload-secret"
        state.settings.proxy.listeners.mixed = ListenerPort(number: mixedPort, enabled: true)
        state.installations.append(
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "hr-sha"))
        state.selectedInstallationID = installID

        func fetchMockStats() async throws -> [String: Any] {
            var req = URLRequest(
                url: URL(string: "http://127.0.0.1:\(controllerPort)/test-hr-stats")!)
            req.setValue("Bearer hot-reload-secret", forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: req)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func postMockControl(_ payload: [String: Any]) async throws {
            var req = URLRequest(
                url: URL(string: "http://127.0.0.1:\(controllerPort)/test-hr-control")!)
            req.httpMethod = "POST"
            req.setValue("Bearer hot-reload-secret", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            _ = try await URLSession.shared.data(for: req)
        }

        let subAYAML = """
            mode: rule
            proxies:
              - name: Node-1
                type: ss
              - name: Node-2
                type: ss
              - name: Node-3
                type: ss
              - name: Node-4
                type: ss
              - name: Node-5
                type: ss
              - name: Node-6
                type: ss
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [Node-1, Node-2, Node-3, Node-4, Node-5, Node-6]
            rules:
              - MATCH,Proxy
            """
        let subBYAML = """
            mode: rule
            proxies:
              - name: US-01
                type: ss
              - name: SG-02
                type: ss
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [US-01, SG-02]
            rules:
              - MATCH,Proxy
            """

        try await state.addLocalSubscription(name: "Sub-A", yaml: subAYAML)
        let subAID = try XCTUnwrap(state.subscriptions.first?.id)
        try await state.addLocalSubscription(name: "Sub-B", yaml: subBYAML)
        let subBID = try XCTUnwrap(state.subscriptions.first { $0.name == "Sub-B" }?.id)
        if let bIdx = state.subscriptions.firstIndex(where: { $0.id == subBID }) {
            state.subscriptions[bIdx].selectedNodes["Proxy"] = "SG-02"
        }
        state.selectedSubscriptionID = subAID
        state.saveData()

        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // 3. Verify `latencyConcurrency = 2` caps concurrent `/proxies/<name>/delay` requests to <= 2
        //    and saving GeneralSettings does NOT restart the running core.
        state.generalSettings.latencyConcurrency = 2
        state.generalSettings.latencyTestURL = "http://cp.cloudflare.com/generate_204?holdMs=120"
        let saveGeneralErr = await state.saveSettingsAndSyncCore(
            showErrorToast: false, showSavedToast: false)
        XCTAssertNil(saveGeneralErr)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        let groupA = try XCTUnwrap(state.proxyGroups.first { $0.name == "Proxy" })
        XCTAssertEqual(groupA.nodes.count, 6)
        await state.testGroupLatency(group: groupA)
        let delayStats = try await fetchMockStats()
        XCTAssertEqual(delayStats["delayCount"] as? Int, 6)
        XCTAssertEqual(
            delayStats["peakDelayInFlight"] as? Int,
            2,
            "latencyConcurrency = 2 must bound parallel per-node delay probes to 2 in-flight requests")

        // 4. Hot reload on subscription switch:
        //    Case A: hotReloadOnSubscriptionSwitch = true, closeConnectionsOnHotReload = false
        try await postMockControl(["reset": true])
        state.generalSettings.hotReloadOnSubscriptionSwitch = true
        state.generalSettings.closeConnectionsOnHotReload = false
        _ = await state.saveSettingsAndSyncCore(showErrorToast: false, showSavedToast: false)

        let switchBErr = await state.selectSubscription(subBID, showErrorToast: false)
        XCTAssertNil(switchBErr)
        XCTAssertEqual(
            state.coreState.runningInfo?.pid,
            initialPID,
            "Hot-reload subscription switch must keep the same Mihomo PID alive")
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subBID)
        XCTAssertEqual(
            state.proxyGroups.first { $0.name == "Proxy" }?.nodes.map(\.name),
            ["US-01", "SG-02"])
        XCTAssertEqual(
            state.proxyGroups.first { $0.name == "Proxy" }?.selected,
            "SG-02",
            "Saved node selection must replay onto hot-reloaded subscription")

        let statsAfterB = try await fetchMockStats()
        XCTAssertEqual(statsAfterB["reloadCount"] as? Int, 1)
        XCTAssertEqual(statsAfterB["lastReloadForce"] as? String, "true")
        XCTAssertEqual(
            statsAfterB["deleteAllCount"] as? Int,
            0,
            "closeConnectionsOnHotReload == false must preserve active connections across hot reload")

        //    Case B: hotReloadOnSubscriptionSwitch = true, closeConnectionsOnHotReload = true
        try await postMockControl(["reset": true])
        state.generalSettings.closeConnectionsOnHotReload = true
        _ = await state.saveSettingsAndSyncCore(showErrorToast: false, showSavedToast: false)

        let switchAErr = await state.selectSubscription(subAID, showErrorToast: false)
        XCTAssertNil(switchAErr)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        let statsAfterA = try await fetchMockStats()
        XCTAssertEqual(statsAfterA["reloadCount"] as? Int, 1)
        XCTAssertEqual(
            statsAfterA["deleteAllCount"] as? Int,
            1,
            "closeConnectionsOnHotReload == true must close all connections after subscription switch")

        //    Case C: Refreshing active subscription & adding an override also prefer seamless hot reload,
        //            WITHOUT closing connections even when closeConnectionsOnHotReload == true.
        try await postMockControl(["reset": true])
        let subARecord = try XCTUnwrap(state.subscriptions.first { $0.id == subAID })
        let updatedSubAYAML = subAYAML.replacingOccurrences(of: "Node-6", with: "Node-6-Updated")
        try await state.updateSubscription(subARecord, localYAML: updatedSubAYAML)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertTrue(
            state.proxyGroups.first { $0.name == "Proxy" }?.nodes.map(\.name).contains("Node-6-Updated")
                == true)
        try await state.addOverride(
            name: "IPv6On", yaml: "ipv6: true\n", enabledGlobally: true, showErrorToast: false)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        let statsAfterSync = try await fetchMockStats()
        XCTAssertEqual(statsAfterSync["reloadCount"] as? Int, 2)
        XCTAssertEqual(
            statsAfterSync["deleteAllCount"] as? Int,
            0,
            "Active subscription update and override sync must not close connections on hot reload")

        // 5. Scoped connection closing (`autoCloseConnections` & `autoCloseGroupConnectionsOnly`)
        //    Mock `/connections` exposes 4 connections:
        //      - conn-proxy-1: ["Node-1", "Proxy"]
        //      - conn-proxy-2: ["Node-1", "Auto", "Proxy"]
        //      - conn-direct:  ["DIRECT"]
        //      - conn-extra:   ["Node-1", "ProxyExtra"] (must NOT match group "Proxy"!)
        try await postMockControl(["reset": true])
        state.generalSettings.autoCloseConnections = true
        state.generalSettings.autoCloseGroupConnectionsOnly = false

        // Selecting already-selected node or mode is a no-op for connection closing
        let currentSel = try XCTUnwrap(state.proxyGroups.first { $0.name == "Proxy" }?.selected)
        await state.selectProxy(group: "Proxy", proxy: currentSel)
        await state.setMode(state.activeMode)
        let statsNoOp = try await fetchMockStats()
        XCTAssertEqual(statsNoOp["deleteAllCount"] as? Int, 0)
        XCTAssertEqual((statsNoOp["deletedIDs"] as? [String]) ?? [], [])

        // Global close on node change & mode change when `autoCloseGroupConnectionsOnly == false`
        await state.selectProxy(group: "Proxy", proxy: "Node-2")
        await state.setMode(.global)
        let statsGlobalClose = try await fetchMockStats()
        XCTAssertEqual(statsGlobalClose["deleteAllCount"] as? Int, 2)
        XCTAssertEqual((statsGlobalClose["deletedIDs"] as? [String]) ?? [], [])

        // Group-only close on node change (`triggerSelectProxy`) when `autoCloseGroupConnectionsOnly == true`,
        // while `setMode` still closes all connections globally.
        try await postMockControl(["reset": true])
        state.generalSettings.autoCloseGroupConnectionsOnly = true
        state.triggerSelectProxy(group: "Proxy", proxy: "Node-3")
        let triggerDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < triggerDeadline {
            let s = try await fetchMockStats()
            if ((s["deletedIDs"] as? [String])?.count ?? 0) >= 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let statsGroupOnly = try await fetchMockStats()
        XCTAssertEqual(statsGroupOnly["deleteAllCount"] as? Int, 0)
        XCTAssertEqual(
            Set((statsGroupOnly["deletedIDs"] as? [String]) ?? []),
            Set(["conn-proxy-1", "conn-proxy-2"]),
            "Group-scoped close must only terminate connections whose chains contain exact group 'Proxy'")

        await state.setMode(.rule)
        let statsAfterMode = try await fetchMockStats()
        XCTAssertEqual(statsAfterMode["deleteAllCount"] as? Int, 1)

        // Disabling `autoCloseConnections` suppresses connection closing on both node & mode switches
        try await postMockControl(["reset": true])
        state.generalSettings.autoCloseConnections = false
        await state.selectProxy(group: "Proxy", proxy: "Node-4")
        await state.setMode(.global)
        let statsDisabledClose = try await fetchMockStats()
        XCTAssertEqual(statsDisabledClose["deleteAllCount"] as? Int, 0)
        XCTAssertEqual((statsDisabledClose["deletedIDs"] as? [String]) ?? [], [])

        // 6. Hot-reload fallback & disabled toggle:
        //    (a) If controller rejects `PUT /configs`, CoreManager falls back cleanly to process restart.
        try await postMockControl(["failNextReload": true])
        let fallbackErr = await state.selectSubscription(subBID, showErrorToast: false)
        XCTAssertNil(fallbackErr)
        let fallbackPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(
            fallbackPID,
            initialPID,
            "Rejected PUT /configs must fall back seamlessly to a clean process restart")

        //    (b) When `hotReloadOnSubscriptionSwitch == false`, switching subscriptions restarts core PID.
        state.generalSettings.hotReloadOnSubscriptionSwitch = false
        let restartSwitchErr = await state.selectSubscription(subAID, showErrorToast: false)
        XCTAssertNil(restartSwitchErr)
        let restartedPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(restartedPID, fallbackPID)
    }

    // MARK: - Self-Contained Real Mihomo Protocol Test Executable

    private static func writeMockMihomoBinary(to url: URL) throws {
        let script = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, socket, sys, threading, time
            from http.server import HTTPServer, BaseHTTPRequestHandler
            from socketserver import ThreadingMixIn
            from urllib.parse import urlparse, parse_qs, unquote

            if "--sleep-orphan" in sys.argv:
                signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
                while True:
                    time.sleep(1)

            if "-v" in sys.argv:
                print("Mihomo Meta v1.19.34-test darwin arm64")
                sys.exit(0)

            cfg_path = None
            for i, a in enumerate(sys.argv):
                if a == "-f" and i + 1 < len(sys.argv):
                    cfg_path = sys.argv[i + 1]

            text = open(cfg_path, "r", encoding="utf-8").read() if cfg_path else ""

            if "-t" in sys.argv:
                if "invalid-trigger" in text:
                    sys.stderr.write("FATA[0000] configuration validation failed: invalid-trigger is forbidden\\n")
                    sys.exit(1)
                print("configuration test is successful")
                sys.exit(0)

            if "crash-on-start" in text:
                sys.stderr.write("FATA[0000] Start Mixed server error: listen tcp 127.0.0.1:7890: bind: address already in use\\n")
                sys.stderr.flush()
                sys.exit(1)

            def extract(pattern, default):
                m = re.search(pattern, text, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            ec = extract(r'^external-controller:\\s*(.+)$', '127.0.0.1:9090')
            port = int(ec.split(':')[-1])
            secret = extract(r'^secret:\\s*(.+)$', '')
            mixed_port = int(extract(r'^mixed-port:\\s*(\\d+)', '7890'))

            delay_lock = threading.Lock()
            state = {
                "mode": extract(r'^mode:\\s*(.+)$', 'rule'),
                "log-level": extract(r'^log-level:\\s*(.+)$', 'info'),
                "allow-lan": extract(r'^allow-lan:\\s*(.+)$', 'false') == 'true',
                "ipv6": extract(r'^ipv6:\\s*(.+)$', 'false') == 'true',
                "mixed-port": mixed_port,
                "port": 0,
                "socks-port": 0,
                "tun": {"enable": False},
                "selected": "HK-01",
                "proxy_delay_calls": [],
                "group_delay_count": 0,
                "delay_in_flight": 0,
                "peak_delay_in_flight": 0,
            }

            def ws_send_text(sock, payload):
                data = payload.encode("utf-8")
                header = bytearray([0x81])
                n = len(data)
                if n < 126:
                    header.append(n)
                elif n < 65536:
                    header.append(126)
                    header.extend(n.to_bytes(2, "big"))
                else:
                    header.append(127)
                    header.extend(n.to_bytes(8, "big"))
                sock.sendall(bytes(header) + data)

            class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
                daemon_threads = True
                allow_reuse_address = True
                def server_bind(self):
                    super(HTTPServer, self).server_bind()
                    self.server_name = "127.0.0.1"
                    self.server_port = self.server_address[1]

            class Handler(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, fmt, *args):
                    pass

                def check_auth(self):
                    if secret:
                        if self.headers.get("Authorization") != f"Bearer {secret}":
                            self.send_json(401, {"message": "unauthorized"})
                            return False
                    return True

                def send_json(self, code, obj):
                    body = json.dumps(obj).encode("utf-8")
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def handle_ws(self, path, qs):
                    key = self.headers.get("Sec-WebSocket-Key", "")
                    accept = base64.b64encode(
                        hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                    ).decode()
                    resp = (
                        "HTTP/1.1 101 Switching Protocols\\r\\n"
                        "Upgrade: websocket\\r\\n"
                        "Connection: Upgrade\\r\\n"
                        f"Sec-WebSocket-Accept: {accept}\\r\\n\\r\\n"
                    )
                    self.connection.sendall(resp.encode())
                    try:
                        for _ in range(5):
                            if path == "/traffic":
                                ws_send_text(self.connection, json.dumps({"up": 1234, "down": 5678}))
                            elif path == "/memory":
                                ws_send_text(self.connection, json.dumps({"inuse": 16777216, "oslimit": 0}))
                            elif path == "/connections":
                                ws_send_text(self.connection, json.dumps({
                                    "downloadTotal": 9000, "uploadTotal": 1000,
                                    "connections": [{
                                        "id": "conn-1",
                                        "metadata": {"network": "tcp", "type": "HTTP", "sourceIP": "127.0.0.1", "sourcePort": "50000", "destinationIP": "140.82.121.6", "destinationPort": "443", "host": "api.github.com", "process": "curl"},
                                        "upload": 100, "download": 500, "start": "2026-11-25T13:00:00Z",
                                        "chains": [state["selected"], "Proxy"], "rule": "DOMAIN-SUFFIX", "rulePayload": "github.com"
                                    }]
                                }))
                            elif path == "/logs":
                                lvl = qs.get("level", ["info"])[0]
                                ws_send_text(self.connection, json.dumps({"type": lvl, "payload": f"{lvl}-stream-ok"}))
                            time.sleep(0.05)
                    except Exception:
                        pass
                    finally:
                        self.close_connection = True

                def do_GET(self):
                    if not self.check_auth():
                        return
                    parsed = urlparse(self.path)
                    qs = parse_qs(parsed.query)
                    if self.headers.get("Upgrade", "").lower() == "websocket":
                        self.handle_ws(parsed.path, qs)
                        return
                    p = parsed.path
                    if p == "/version":
                        self.send_json(200, {"version": "v1.19.34-test"})
                    elif p == "/configs":
                        self.send_json(200, state)
                    elif p == "/proxies":
                        self.send_json(200, {"proxies": {
                            "GLOBAL": {"name": "GLOBAL", "type": "Selector", "now": "Proxy", "all": ["Proxy"]},
                            "Proxy": {"name": "Proxy", "type": "Selector", "now": state["selected"], "all": ["HK-01", "JP-02"]},
                            "HK-01": {"name": "HK-01", "type": "Shadowsocks", "alive": True, "history": [{"time": "2026-11-25T13:00:00Z", "delay": 35}]},
                            "JP-02": {"name": "JP-02", "type": "Shadowsocks", "alive": True, "history": [{"time": "2026-11-25T13:00:00Z", "delay": 42}]},
                        }})
                    elif p.startswith("/proxies/") and p.endswith("/delay"):
                        url_arg = qs.get("url", [""])[0]
                        with delay_lock:
                            state["proxy_delay_calls"].append({
                                "path": p,
                                "url": url_arg,
                                "timeout": qs.get("timeout", [""])[0],
                            })
                            state["delay_in_flight"] += 1
                            if state["delay_in_flight"] > state["peak_delay_in_flight"]:
                                state["peak_delay_in_flight"] = state["delay_in_flight"]
                        try:
                            if "holdMs=350" in url_arg:
                                time.sleep(0.35)
                            self.send_json(200, {"delay": 42})
                        finally:
                            with delay_lock:
                                state["delay_in_flight"] -= 1
                    elif p.startswith("/group/") and p.endswith("/delay"):
                        with delay_lock:
                            state["group_delay_count"] += 1
                        self.send_json(200, {"HK-01": 35, "JP-02": 42})
                    elif p == "/test-delay-stats":
                        with delay_lock:
                            snap_calls = list(state["proxy_delay_calls"])
                            snap_group = state["group_delay_count"]
                            snap_peak = state["peak_delay_in_flight"]
                        self.send_json(200, {
                            "proxyDelayCalls": snap_calls,
                            "groupDelayCount": snap_group,
                            "peakDelayInFlight": snap_peak,
                        })
                    elif p == "/rules":
                        self.send_json(200, {"rules": [
                            {"type": "DOMAIN-SUFFIX", "payload": "google.com", "proxy": "Proxy"},
                            {"type": "MATCH", "payload": "", "proxy": "DIRECT"},
                        ]})
                    elif p == "/providers/proxies":
                        self.send_json(200, {"providers": {"airport": {"name": "airport", "vehicleType": "HTTP", "proxies": [{}, {}]}}})
                    elif p == "/providers/rules":
                        self.send_json(200, {"providers": {"direct-rules": {"name": "direct-rules", "vehicleType": "HTTP", "ruleCount": 12}}})
                    elif p == "/connections":
                        self.send_json(200, {"downloadTotal": 9000, "uploadTotal": 1000, "connections": [{
                            "id": "conn-1",
                            "metadata": {"network": "tcp", "type": "HTTP", "host": "api.github.com", "destinationPort": "443", "process": "curl"},
                            "upload": 100, "download": 500, "start": "2026-11-25T13:00:00Z",
                            "chains": [state["selected"], "Proxy"], "rule": "MATCH", "rulePayload": ""
                        }]})
                    else:
                        self.send_json(404, {"message": "not found"})

                def read_json(self):
                    n = int(self.headers.get("Content-Length", "0"))
                    return json.loads(self.rfile.read(n).decode()) if n > 0 else {}

                def do_PATCH(self):
                    if not self.check_auth(): return
                    body = self.read_json()
                    for k, v in body.items():
                        state[k] = v
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_PUT(self):
                    if not self.check_auth(): return
                    p = urlparse(self.path).path
                    body = self.read_json()
                    if p.startswith("/proxies/") and "name" in body:
                        state["selected"] = body["name"]
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_DELETE(self):
                    if not self.check_auth(): return
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_POST(self):
                    if not self.check_auth(): return
                    _ = self.read_json()
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

            server = ThreadedHTTPServer(("127.0.0.1", port), Handler)
            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            server.serve_forever()
            """
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private static func writeHotReloadAndConnMockBinary(to url: URL) throws {
        let script = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, sys, threading, time
            from http.server import HTTPServer, BaseHTTPRequestHandler
            from socketserver import ThreadingMixIn
            from urllib.parse import urlparse, parse_qs, unquote

            if "-v" in sys.argv:
                print("Mihomo Meta v1.19.34-test darwin arm64")
                sys.exit(0)

            cfg_path = None
            for i, a in enumerate(sys.argv):
                if a == "-f" and i + 1 < len(sys.argv):
                    cfg_path = sys.argv[i + 1]

            if "-t" in sys.argv:
                if not cfg_path or not os.path.exists(cfg_path):
                    sys.exit(1)
                sys.exit(0)

            def load_text(p):
                return open(p, "r", encoding="utf-8").read() if p and os.path.exists(p) else ""

            def extract_from(txt, pattern, default):
                m = re.search(pattern, txt, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            def parse_nodes(txt):
                nodes = []
                in_proxies = False
                for line in txt.splitlines():
                    if re.match(r'^proxies:\\s*$', line):
                        in_proxies = True
                        continue
                    if in_proxies and re.match(r'^[^\\s#-][^:]*:', line):
                        in_proxies = False
                        continue
                    if in_proxies:
                        m = re.match(r'^\\s*(?:-\\s*)?name:\\s*(.+?)\\s*$', line)
                        if m:
                            nodes.append(m.group(1).strip().strip('"').strip("'"))
                return nodes if nodes else ["HK-01"]

            init_text = load_text(cfg_path)
            ec = extract_from(init_text, r'^external-controller:\\s*(.+)$', '127.0.0.1:9090')
            port = int(ec.split(':')[-1])
            secret = extract_from(init_text, r'^secret:\\s*(.+)$', '')
            mixed_port = int(extract_from(init_text, r'^mixed-port:\\s*(\\d+)', '7890'))
            init_nodes = parse_nodes(init_text)

            lock = threading.Lock()
            state = {
                "mode": extract_from(init_text, r'^mode:\\s*(.+)$', 'rule'),
                "log-level": extract_from(init_text, r'^log-level:\\s*(.+)$', 'info'),
                "allow-lan": extract_from(init_text, r'^allow-lan:\\s*(.+)$', 'false') == 'true',
                "ipv6": extract_from(init_text, r'^ipv6:\\s*(.+)$', 'false') == 'true',
                "mixed-port": mixed_port,
                "port": 0,
                "socks-port": 0,
                "tun": {"enable": False},
                "nodes": init_nodes,
                "selected": init_nodes[0],
                "delay_count": 0,
                "delay_in_flight": 0,
                "peak_delay_in_flight": 0,
                "reload_count": 0,
                "last_reload_force": "",
                "fail_next_reload": False,
                "delete_all_count": 0,
                "deleted_ids": [],
            }

            class Server(ThreadingMixIn, HTTPServer):
                daemon_threads = True
                allow_reuse_address = True
                def server_bind(self):
                    super(HTTPServer, self).server_bind()
                    self.server_name = "127.0.0.1"
                    self.server_port = self.server_address[1]

            class Handler(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, fmt, *args):
                    pass

                def check_auth(self):
                    if secret and self.headers.get("Authorization") != f"Bearer {secret}":
                        self.send_json(401, {"message": "unauthorized"})
                        return False
                    return True

                def send_json(self, code, obj):
                    body = json.dumps(obj).encode("utf-8")
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def read_json(self):
                    n = int(self.headers.get("Content-Length", "0"))
                    return json.loads(self.rfile.read(n).decode("utf-8")) if n > 0 else {}

                def handle_ws(self, path):
                    key = self.headers.get("Sec-WebSocket-Key", "")
                    acc = base64.b64encode(
                        hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                    ).decode()
                    self.connection.sendall(
                        f"HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: {acc}\\r\\n\\r\\n".encode()
                    )
                    try:
                        for _ in range(3):
                            if path == "/memory":
                                d = json.dumps({"inuse": 16777216, "oslimit": 0}).encode("utf-8")
                                self.connection.sendall(bytes([0x81, len(d)]) + d)
                            elif path == "/traffic":
                                d = json.dumps({"up": 0, "down": 0}).encode("utf-8")
                                self.connection.sendall(bytes([0x81, len(d)]) + d)
                            time.sleep(0.1)
                    except Exception:
                        pass
                    finally:
                        self.close_connection = True

                def do_GET(self):
                    if not self.check_auth():
                        return
                    parsed = urlparse(self.path)
                    qs = parse_qs(parsed.query)
                    if self.headers.get("Upgrade", "").lower() == "websocket":
                        self.handle_ws(parsed.path)
                        return
                    p = parsed.path
                    if p == "/version":
                        self.send_json(200, {"version": "v1.19.34-test"})
                    elif p == "/configs":
                        with lock:
                            snap = {
                                "mode": state["mode"],
                                "log-level": state["log-level"],
                                "allow-lan": state["allow-lan"],
                                "ipv6": state["ipv6"],
                                "mixed-port": state["mixed-port"],
                                "port": 0,
                                "socks-port": 0,
                                "tun": state["tun"],
                            }
                        self.send_json(200, snap)
                    elif p == "/proxies":
                        with lock:
                            nodes = list(state["nodes"])
                            sel = state["selected"] if state["selected"] in nodes else nodes[0]
                        proxies_map = {
                            "GLOBAL": {"name": "GLOBAL", "type": "Selector", "now": "Proxy", "all": ["Proxy"]},
                            "Proxy": {"name": "Proxy", "type": "Selector", "now": sel, "all": nodes},
                        }
                        for n in nodes:
                            proxies_map[n] = {"name": n, "type": "Shadowsocks", "alive": True, "history": [{"time": "2026-11-25T13:00:00Z", "delay": 38}]}
                        self.send_json(200, {"proxies": proxies_map})
                    elif p.startswith("/proxies/") and p.endswith("/delay"):
                        url_arg = qs.get("url", [""])[0]
                        with lock:
                            state["delay_count"] += 1
                            state["delay_in_flight"] += 1
                            if state["delay_in_flight"] > state["peak_delay_in_flight"]:
                                state["peak_delay_in_flight"] = state["delay_in_flight"]
                        try:
                            if "holdMs=120" in url_arg:
                                time.sleep(0.12)
                            self.send_json(200, {"delay": 40})
                        finally:
                            with lock:
                                state["delay_in_flight"] -= 1
                    elif p == "/connections":
                        with lock:
                            sel = state["selected"]
                        self.send_json(200, {
                            "downloadTotal": 1000,
                            "uploadTotal": 500,
                            "connections": [
                                {"id": "conn-proxy-1", "chains": [sel, "Proxy"]},
                                {"id": "conn-proxy-2", "chains": [sel, "Auto", "Proxy"]},
                                {"id": "conn-direct", "chains": ["DIRECT"]},
                                {"id": "conn-extra", "chains": [sel, "ProxyExtra"]},
                            ]
                        })
                    elif p == "/test-hr-stats":
                        with lock:
                            snap = {
                                "delayCount": state["delay_count"],
                                "peakDelayInFlight": state["peak_delay_in_flight"],
                                "reloadCount": state["reload_count"],
                                "lastReloadForce": state["last_reload_force"],
                                "deleteAllCount": state["delete_all_count"],
                                "deletedIDs": list(state["deleted_ids"]),
                            }
                        self.send_json(200, snap)
                    else:
                        self.send_json(200, {})

                def do_PATCH(self):
                    if not self.check_auth():
                        return
                    body = self.read_json()
                    with lock:
                        for k, v in body.items():
                            state[k] = v
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_PUT(self):
                    if not self.check_auth():
                        return
                    parsed = urlparse(self.path)
                    qs = parse_qs(parsed.query)
                    body = self.read_json()
                    if parsed.path == "/configs":
                        with lock:
                            if state["fail_next_reload"]:
                                state["fail_next_reload"] = False
                                fail = True
                            else:
                                fail = False
                        if fail:
                            self.send_json(500, {"message": "simulated hot reload failure"})
                            return
                        new_path = body.get("path", cfg_path)
                        new_txt = load_text(new_path)
                        new_nodes = parse_nodes(new_txt)
                        with lock:
                            state["reload_count"] += 1
                            state["last_reload_force"] = qs.get("force", [""])[0]
                            state["nodes"] = new_nodes
                            state["selected"] = new_nodes[0]
                            state["mode"] = extract_from(new_txt, r'^mode:\\s*(.+)$', state["mode"])
                            state["ipv6"] = extract_from(new_txt, r'^ipv6:\\s*(.+)$', 'false') == 'true'
                        self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()
                        return
                    if parsed.path.startswith("/proxies/") and "name" in body:
                        with lock:
                            state["selected"] = body["name"]
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_DELETE(self):
                    if not self.check_auth():
                        return
                    p = urlparse(self.path).path
                    with lock:
                        if p == "/connections":
                            state["delete_all_count"] += 1
                        elif p.startswith("/connections/"):
                            cid = unquote(p[len("/connections/"):])
                            state["deleted_ids"].append(cid)
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_POST(self):
                    if not self.check_auth():
                        return
                    p = urlparse(self.path).path
                    body = self.read_json()
                    if p == "/test-hr-control":
                        with lock:
                            if body.get("reset"):
                                state["delay_count"] = 0
                                state["peak_delay_in_flight"] = 0
                                state["reload_count"] = 0
                                state["last_reload_force"] = ""
                                state["delete_all_count"] = 0
                                state["deleted_ids"] = []
                            if "failNextReload" in body:
                                state["fail_next_reload"] = bool(body["failNextReload"])
                        self.send_json(200, {"ok": True})
                        return
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

            server = Server(("127.0.0.1", port), Handler)
            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            server.serve_forever()
            """
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

/// Lightweight real loopback HTTP server for testing remote subscription fetches, headers, delays, and failures.
private final class LocalSubHTTPServer: @unchecked Sendable {
    struct RouteResponse: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
        let delayMs: Int

        init(status: Int, headers: [String: String], body: Data, delayMs: Int = 0) {
            self.status = status
            self.headers = headers
            self.body = body
            self.delayMs = delayMs
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalSubHTTPServer")
    private let lock = NSLock()
    private var routes: [String: RouteResponse] = [:]
    private var dynamicRoutes: [String: @Sendable ([String: String]) -> RouteResponse] = [:]
    private var counts: [String: Int] = [:]
    var port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start() async throws -> LocalSubHTTPServer {
        let listener = try NWListener(using: .tcp)
        let queue = DispatchQueue(label: "LocalSubHTTPServer.listener")
        let server = LocalSubHTTPServer(listener: listener, port: 0)
        listener.newConnectionHandler = { [weak server] conn in
            server?.handle(conn)
        }

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryFire() -> Bool {
                lock.withLock {
                    guard !done else { return false }
                    done = true
                    return true
                }
            }
        }
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue, once.tryFire() {
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if once.tryFire() {
                        cont.resume(throwing: err)
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        server.port = boundPort
        return server
    }

    func url(for path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func setRoute(_ path: String, response: RouteResponse) {
        lock.withLock {
            dynamicRoutes.removeValue(forKey: path)
            routes[path] = response
        }
    }

    func setDynamicRoute(
        _ path: String,
        handler: @escaping @Sendable ([String: String]) -> RouteResponse
    ) {
        lock.withLock {
            routes.removeValue(forKey: path)
            dynamicRoutes[path] = handler
        }
    }

    func resetCount(for path: String) {
        lock.withLock { counts[path] = 0 }
    }

    func requestCount(for path: String) -> Int {
        lock.withLock { counts[path] ?? 0 }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let headerSection = req.components(separatedBy: "\r\n\r\n").first ?? req
            let lines = headerSection.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            var reqHeaders: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                reqHeaders[key] = value
            }
            let (dynamicHandler, staticResp):
                (
                    (@Sendable ([String: String]) -> RouteResponse)?, RouteResponse?
                ) = self.lock.withLock {
                    self.counts[path, default: 0] += 1
                    return (self.dynamicRoutes[path], self.routes[path])
                }
            let resp: RouteResponse =
                dynamicHandler?(reqHeaders)
                ?? staticResp
                ?? RouteResponse(status: 404, headers: [:], body: Data("not found".utf8))

            let sendBlock: @Sendable () -> Void = {
                var head = "HTTP/1.1 \(resp.status) \(resp.status == 200 ? "OK" : "Error")\r\n"
                head += "Content-Length: \(resp.body.count)\r\n"
                head += "Connection: close\r\n"
                for (k, v) in resp.headers {
                    head += "\(k): \(v)\r\n"
                }
                head += "\r\n"
                var payload = Data(head.utf8)
                payload.append(resp.body)
                conn.send(
                    content: payload,
                    completion: .contentProcessed { _ in
                        conn.cancel()
                    })
            }

            if resp.delayMs > 0 {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(resp.delayMs), execute: sendBlock)
            } else {
                sendBlock()
            }
        }
    }
}
