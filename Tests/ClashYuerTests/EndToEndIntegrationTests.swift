import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@testable import ClashYuerKit

private typealias AppStorage = ClashYuerKit.AppStorage

final class EndToEndIntegrationTests: XCTestCase {
    private func makeTempStorage() -> AppStorage {
        TestNet.makeTempStorage(for: self, prefix: "clashyuer-e2e")
    }

    // MARK: - 1. Real Bundled `age` Decryption Round-Trip

    func testRealAgeCiphertextDecryptionRoundTrip() throws {
        let fixtures = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/AgeRoundTrip", withExtension: nil))
        let ciphertext = try Data(contentsOf: fixtures.appendingPathComponent("ciphertext.age"))
        let identity = try String(
            contentsOf: fixtures.appendingPathComponent("identity.txt"), encoding: .utf8)
        let expectedYAML = try String(
            contentsOf: fixtures.appendingPathComponent("expected.yaml"), encoding: .utf8)
        let expectedSHA = try String(
            contentsOf: fixtures.appendingPathComponent("expected-sha256.txt"), encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        XCTAssertTrue(AgeDecryptor.isEncrypted(ciphertext))
        let decrypted = try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: identity)
        XCTAssertEqual(decrypted, expectedYAML)
        XCTAssertEqual(AppStorage.sha256Hex(Data(decrypted.utf8)), expectedSHA)

        XCTAssertThrowsError(try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: nil)) { error in
            guard case AppError.decryption? = error as? AppError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(
            try AgeDecryptor.decryptIfNeeded(
                ciphertext,
                identityKey: "AGE-SECRET-KEY-1QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ"))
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

        let (getData, getResp) = try await session.data(from: url)
        let getHTTP = try XCTUnwrap(getResp as? HTTPURLResponse)
        XCTAssertEqual(getHTTP.statusCode, 200)
        XCTAssertTrue(
            getHTTP.value(forHTTPHeaderField: "Content-Type")?.contains("x-ns-proxy-autoconfig") == true)
        XCTAssertTrue((String(data: getData, encoding: .utf8) ?? "").contains("127.0.0.1:7893"))

        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await session.data(for: headReq)
        let headHTTP = try XCTUnwrap(headResp as? HTTPURLResponse)
        XCTAssertEqual(headHTTP.statusCode, 200)
        XCTAssertTrue(headData.isEmpty)
        XCTAssertGreaterThan(Int(headHTTP.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0, 0)

        let badURL = url.deletingLastPathComponent().appendingPathComponent("unknown")
        let (_, badResp) = try await session.data(from: badURL)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 404)

        try await server.update(
            template: template,
            listeners: ListenerSettings(mixed: .init(number: 7899, enabled: true)))
        let (updatedData, _) = try await session.data(from: url)
        XCTAssertTrue((String(data: updatedData, encoding: .utf8) ?? "").contains("127.0.0.1:7899"))
    }

    // MARK: - 3. Real CoreManager + Process + HTTP/WebSocket MihomoSession

    func testRealCoreManagerLifecycleRestWebSocketsValidateBeforeStopAndStderr() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try TestNet.freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try MockMihomoBinary.write(to: binaryURL)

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
              - { name: HK-01, type: ss, server: 1.1.1.1, port: 443 }
              - { name: JP-02, type: ss, server: 2.2.2.2, port: 443 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [HK-01, JP-02] }
            rules:
              - DOMAIN-SUFFIX,google.com,Proxy
              - MATCH,DIRECT
            """

        let first = try await manager.start(
            installation: installation,
            subscription: sub,
            subscriptionYAML: validYAML,
            overrideYAMLs: [],
            settings: settings)
        XCTAssertFalse(first.reusedRunning)
        let firstPID = first.info.pid
        XCTAssertEqual(kill(firstPID, 0), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.corePIDURL.path))

        let rawSession = await manager.session()
        let session = try XCTUnwrap(rawSession)
        let ver = try await session.version()
        XCTAssertEqual(ver, "v1.19.34-test")
        let cfg = try await session.config()
        XCTAssertEqual(cfg.mode, .rule)
        XCTAssertEqual(cfg.mixedPort, 17890)

        let groups = try await session.proxyGroups()
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first?.selected, "HK-01")

        try await session.selectProxy(group: "Proxy", proxy: "JP-02")
        let updatedGroups = try await session.proxyGroups()
        XCTAssertEqual(updatedGroups.first?.selected, "JP-02")

        try await session.setMode(.global)
        let cfgGlobal = try await session.config()
        XCTAssertEqual(cfgGlobal.mode, .global)
        try await session.setLogLevel(.debug)
        let cfgDebug = try await session.config()
        XCTAssertEqual(cfgDebug.logLevel, .debug)
        let jpDelay = try await session.testLatency(
            proxy: "JP-02", url: "https://example.com", timeoutMs: 2000)
        XCTAssertEqual(jpDelay, 42)
        let groupDelays = try await session.testGroupLatency(
            group: "Proxy", url: "https://example.com", timeoutMs: 2000)
        XCTAssertEqual(groupDelays["JP-02"], 42)
        let rules = try await session.routingRules()
        XCTAssertEqual(rules.count, 2)
        let providers = try await session.providers()
        XCTAssertEqual(providers.count, 2)
        try await session.closeConnection(id: "conn-1")
        try await session.closeAllConnections()
        try await session.refreshProxyProvider(name: "airport")
        try await session.refreshRuleProvider(name: "direct-rules")
        try await session.refreshGeo()
        try await session.clearFakeIPCache()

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

        let skipped = try await manager.start(
            installation: installation,
            subscription: sub,
            subscriptionYAML: validYAML,
            overrideYAMLs: [],
            settings: settings,
            skipIfUnchanged: true)
        XCTAssertTrue(skipped.reusedRunning)
        XCTAssertEqual(skipped.info.pid, firstPID)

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
            guard case .coreValidationFailed(let msg) = error else {
                return XCTFail("Expected coreValidationFailed, got \(error)")
            }
            XCTAssertTrue(msg.contains("invalid-trigger"))
        }
        XCTAssertEqual(kill(firstPID, 0), 0)
        let aliveVer = try await session.version()
        XCTAssertEqual(aliveVer, "v1.19.34-test")

        await manager.stop()
        XCTAssertNotEqual(kill(firstPID, 0), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.corePIDURL.path))

        do {
            _ = try await manager.start(
                installation: installation,
                subscription: sub,
                subscriptionYAML: validYAML,
                overrideYAMLs: ["crash-on-start: true"],
                settings: settings)
            XCTFail("Expected startup failure")
        } catch let error as AppError {
            guard case .coreProcessFailed(let msg) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(msg.contains("bind: address already in use"))
        }

        let orphanBin = storage.coreBinaryURL(engineID: "mihomo", id: UUID())
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: orphanBin)
        let orphan = Process()
        orphan.executableURL = orphanBin
        orphan.arguments = ["60"]
        orphan.standardOutput = FileHandle.nullDevice
        orphan.standardError = FileHandle.nullDevice
        try orphan.run()
        addTeardownBlock { if orphan.isRunning { orphan.terminate() } }
        let orphanPID = orphan.processIdentifier
        try Data("\(orphanPID)\n".utf8).write(to: storage.corePIDURL, options: .atomic)
        await manager.cleanupOrphanCoreProcess()
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline && kill(orphanPID, 0) == 0 {
            var st: Int32 = 0
            _ = waitpid(orphanPID, &st, WNOHANG)
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotEqual(kill(orphanPID, 0), 0)
    }

    // MARK: - 4. Real @MainActor AppState Flow, Optimistic Rollback & Throttled Logs

    @MainActor
    func testRealAppStateEndToEndFlowNodeReplayProtectionsAndThrottledLogs() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try MockMihomoBinary.write(to: binaryURL)

        let state = AppState(storage: storage)
        state.data.settings.controller.port = try TestNet.freeLoopbackPort()
        state.data.settings.proxy.listeners.mixed = ListenerPort(number: 17891, enabled: true)
        state.data.installations = [
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "e2e-sha")
        ]
        state.data.selectedInstallationID = installID

        try await state.addLocalSubscription(
            name: "Main Sub",
            yaml: """
                proxies:
                  - { name: HK-01, type: ss }
                  - { name: JP-02, type: ss }
                proxy-groups:
                  - { name: Proxy, type: select, proxies: [HK-01, JP-02] }
                rules:
                  - MATCH,Proxy
                """)
        let subID = try XCTUnwrap(state.data.selectedSubscriptionID)

        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertEqual(state.proxySession.groups.first?.selected, "HK-01")

        await state.proxySession.selectProxy(group: "Proxy", proxy: "JP-02")
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "JP-02")
        XCTAssertEqual(state.proxySession.groups.first?.selected, "JP-02")

        await state.saveSettingsAndSyncCore()
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        state.settings.proxy.allowLAN = true
        await state.saveSettingsAndSyncCore()
        let restartedPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(restartedPID, initialPID)
        XCTAssertEqual(state.proxySession.groups.first?.selected, "JP-02")

        state.telemetry.clearDisplayedLogs()
        state.isLogsWindowOpen = true
        await state.updateLogLevel(.debug)
        let logDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < logDeadline {
            if state.telemetry.logs.contains(where: {
                $0.source == "core" && $0.level == .debug && $0.message.contains("debug-stream-ok")
            }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertTrue(state.telemetry.logs.contains { $0.source == "core" && $0.level == .debug })
        state.isLogsWindowOpen = false
        XCTAssertEqual(
            state.telemetry.effectiveLogStreamLevel(configuredLevel: .debug, isRunning: true), .warning)

        try await state.addLocalSubscription(
            name: "Backup Sub",
            yaml: """
                proxies:
                  - { name: SG-01, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: test }
                proxy-groups:
                  - { name: Proxy, type: select, proxies: [SG-01, DIRECT] }
                rules:
                  - MATCH,Proxy
                """)
        let backupSubID = try XCTUnwrap(
            state.data.subscriptions.first(where: { $0.name == "Backup Sub" })?.id)
        await state.deleteSubscription(subID)
        XCTAssertEqual(state.data.selectedSubscriptionID, backupSubID)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, backupSubID)

        await state.deleteSubscription(backupSubID)
        XCTAssertTrue(state.data.subscriptions.isEmpty)
        XCTAssertFalse(state.coreState.isRunning)

        // Optimistic triggerSelectProxy rolls back cleanly if core session is unavailable
        state.proxySession.groups = [
            ProxyGroup(
                name: "Proxy", type: "Selector", selected: "JP-02",
                nodes: [
                    ProxyNode(name: "HK-01", type: "Shadowsocks"),
                    ProxyNode(name: "JP-02", type: "Shadowsocks"),
                ])
        ]
        state.proxySession.triggerSelectProxy(group: "Proxy", proxy: "HK-01")
        XCTAssertEqual(state.proxySession.groups.first?.selected, "HK-01")
        for _ in 0..<25 where state.proxySession.groups.first?.selected == "HK-01" {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(state.proxySession.groups.first?.selected, "JP-02")
        await state.shutdown()
    }

    // MARK: - 5. Official Mihomo Binary End-to-End (`CLASHYUER_REAL_MIHOMO_PATH` or installed core)

    private static func resolveRealMihomoBinaryPath() -> String? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["CLASHYUER_REAL_MIHOMO_PATH"],
            !envPath.isEmpty,
            fm.isExecutableFile(atPath: envPath)
        {
            return envPath
        }
        let coresDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClashYuer/cores", isDirectory: true)
        guard
            let entries = try? fm.contentsOfDirectory(
                at: coresDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])
        else { return nil }
        return
            entries
            .filter { $0.lastPathComponent.hasPrefix("mihomo-") && fm.isExecutableFile(atPath: $0.path) }
            .sorted {
                let d0 =
                    (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                let d1 =
                    (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                return d0 > d1
            }
            .first?.path
    }

    private static func awaitFirstStreamElement<T: Sendable>(
        named name: String,
        timeout: Duration = .seconds(5),
        where predicate: @escaping @Sendable (T) -> Bool = { _ in true },
        from makeStream: @escaping @Sendable () -> AsyncThrowingStream<T, Error>
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                for try await item in makeStream() where predicate(item) {
                    return item
                }
                throw AppError.network("\(name) stream ended without matching frame.")
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw AppError.network("\(name) stream timed out.")
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    func testRealOfficialMihomoBinaryEndToEnd() async throws {
        guard let mihomoPath = Self.resolveRealMihomoBinaryPath() else {
            throw XCTSkip(
                "No real mihomo binary found via CLASHYUER_REAL_MIHOMO_PATH or ~/Library/Application Support/ClashYuer/cores."
            )
        }

        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try TestNet.freeLoopbackPort()
        let mixedPort = try TestNet.freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: mihomoPath), to: binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let driver = MihomoDriver()
        let probedVersion = try await driver.probeVersion(binaryURL: binaryURL)
        XCTAssertFalse(probedVersion.isEmpty)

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
        settings.geo.autoUpdate = false

        let realYAML = """
            proxies:
              - { name: Dummy-Direct, type: http, server: 127.0.0.1, port: 1 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [DIRECT, REJECT, Dummy-Direct] }
            rules:
              - DOMAIN,reject.example.invalid,REJECT
              - MATCH,Proxy
            """

        let outcome = try await manager.start(
            installation: installation, subscription: sub, subscriptionYAML: realYAML,
            overrideYAMLs: [], settings: settings)
        let pid = outcome.info.pid
        XCTAssertEqual(kill(pid, 0), 0)

        let rawSession = await manager.session()
        let session = try XCTUnwrap(rawSession)
        let cfg = try await session.config()
        XCTAssertEqual(cfg.mixedPort, mixedPort)

        let subServer = try await TestLoopbackHTTPServer.start()
        defer { subServer.stop() }
        subServer.setRoute(
            "/via-core.yaml",
            body: Data(realYAML.utf8),
            headers: ["Subscription-Userinfo": "upload=111; download=222; total=999999"])

        async let trafficSample = Self.awaitFirstStreamElement(named: "/traffic") {
            session.streamTraffic()
        }
        async let memorySample = Self.awaitFirstStreamElement(
            named: "/memory", where: { $0.inUseBytes > 0 }
        ) { session.streamMemory() }
        async let connSnapshot = Self.awaitFirstStreamElement(named: "/connections") {
            session.streamConnections()
        }
        async let logEntry = Self.awaitFirstStreamElement(named: "/logs") {
            session.streamLogs(level: .info)
        }

        try await Task.sleep(for: .milliseconds(120))
        let fetchedViaCore = try await SourceFetcher.fetch(
            url: subServer.url(for: "/via-core.yaml"),
            userAgent: "ClashYuer/1.0",
            proxyRoute: .currentCore,
            runningListeners: outcome.info.listeners,
            ageIdentityKey: nil)
        XCTAssertEqual(fetchedViaCore.usage?.uploadBytes, 111)

        let (gotTraffic, gotMemory, gotConns, gotLog) =
            try await (trafficSample, memorySample, connSnapshot, logEntry)
        XCTAssertGreaterThanOrEqual(gotTraffic.downloadBytesPerSec, 0)
        XCTAssertGreaterThan(gotMemory.inUseBytes, 0)
        XCTAssertGreaterThanOrEqual(gotConns.downloadTotal, 0)
        XCTAssertFalse(gotLog.message.isEmpty)

        await manager.stop()
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    // MARK: - 6. Remote Add, `age`, Refresh, Switch, Rollback, Concurrency, Meta UA & Param Refetch

    @MainActor
    func testRealRemoteSubscriptionLifecycleMetaUAAndParamRefetch() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-sub")
        try MockMihomoBinary.write(to: mockBin)

        let subServer = try await TestLoopbackHTTPServer.start()
        defer { subServer.stop() }

        let subAYamlV1 = """
            mode: rule
            proxies:
              - { name: HK-01, type: http, server: 127.0.0.1, port: 1 }
              - { name: JP-02, type: http, server: 127.0.0.1, port: 2 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [HK-01, JP-02] }
            rules:
              - MATCH,Proxy
            """
        let subAYamlV2 = """
            mode: rule
            proxies:
              - { name: HK-01, type: http, server: 127.0.0.1, port: 1 }
              - { name: JP-02, type: http, server: 127.0.0.1, port: 2 }
              - { name: SG-03, type: http, server: 127.0.0.1, port: 3 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [HK-01, JP-02, SG-03] }
            rules:
              - DOMAIN-SUFFIX,example.com,Proxy
              - MATCH,Proxy
            """
        let invalidCoreYAML = "mode: rule\ninvalid-trigger: true\nrules:\n  - MATCH,DIRECT\n"

        subServer.setRoute(
            "/subA",
            body: Data(subAYamlV1.utf8),
            headers: [
                "Content-Disposition": "attachment; filename=\"Airport-A.yaml\"",
                "Subscription-Userinfo": "upload=1024; download=2048; total=10485760; expire=1893456000",
                "Profile-Update-Interval": "6",
            ])

        let fixtureDir = try XCTUnwrap(
            Bundle.module.url(forResource: "AgeRoundTrip", withExtension: nil, subdirectory: "Fixtures"))
        let ageIdentity = try String(
            contentsOf: fixtureDir.appendingPathComponent("identity.txt"), encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let ageCiphertext = try Data(contentsOf: fixtureDir.appendingPathComponent("ciphertext.age"))
        let expectedAgePlain = try String(
            contentsOf: fixtureDir.appendingPathComponent("expected.yaml"), encoding: .utf8)
        subServer.setRoute(
            "/subB-age",
            body: ageCiphertext,
            headers: ["Subscription-Userinfo": "upload=500; download=700; total=5000000"])

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.isPopoverVisible = true
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)

        // 1. Add Remote Sub A (Content-Disposition, Usage, Profile-Update-Interval) & `age` Sub B
        try await state.addRemoteSubscription(name: "", url: subServer.url(for: "/subA"), proxyRoute: .direct)
        let subA = try XCTUnwrap(state.data.subscriptions.first)
        XCTAssertEqual(subA.name, "Airport-A")
        XCTAssertEqual(subA.usage?.uploadBytes, 1024)
        XCTAssertTrue(subA.autoUpdateEnabled)
        XCTAssertEqual(subA.recommendedIntervalMinutes, 360)

        try await state.addRemoteSubscription(
            name: "Encrypted-B",
            url: subServer.url(for: "/subB-age"),
            proxyRoute: .direct,
            ageIdentityKey: ageIdentity)
        let subB = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Encrypted-B" })
        XCTAssertEqual(try storage.readSubscriptionBody(id: subB.id), expectedAgePlain)

        // 2. Start on Sub A, select JP-02, refresh v2 -> restarts & replays JP-02
        await state.startCore()
        let pidA1 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        await state.proxySession.selectProxy(group: "Proxy", proxy: "JP-02")

        subServer.setRoute(
            "/subA",
            body: Data(subAYamlV2.utf8),
            headers: ["Subscription-Userinfo": "upload=5000; download=9000; total=10485760"])
        await state.refreshSubscription(subA.id)
        let pidA2 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidA2, pidA1)
        XCTAssertEqual(state.proxySession.groups.first { $0.name == "Proxy" }?.selected, "JP-02")

        // 3. HTTP 500 & `-t` invalid remote refreshes preserve running core and disk YAML
        subServer.setRoute("/subA", status: 500, body: Data("server error".utf8))
        await state.refreshSubscription(subA.id)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pidA2)
        XCTAssertTrue((try storage.readSubscriptionBody(id: subA.id)).contains("SG-03"))

        subServer.setRoute("/subA", status: 200, body: Data(invalidCoreYAML.utf8))
        await state.refreshSubscription(subA.id)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pidA2)
        XCTAssertTrue((try storage.readSubscriptionBody(id: subA.id)).contains("SG-03"))

        // 4. Switch Sub A -> Broken-C rolls back to Sub A while keeping core alive
        try await state.addLocalSubscription(name: "Broken-C", yaml: invalidCoreYAML)
        let subC = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Broken-C" })
        let switchErr = await state.selectSubscription(subC.id)
        XCTAssertNotNil(switchErr)
        XCTAssertEqual(state.data.selectedSubscriptionID, subA.id)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pidA2)

        // 5. Concurrent double-click refresh dedupe + deleting sibling subscription mid-download
        subServer.setRoute("/subD", body: Data(subAYamlV1.utf8))
        try await state.addRemoteSubscription(
            name: "Slow-D", url: subServer.url(for: "/subD"), proxyRoute: .direct)
        let subD = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Slow-D" })
        subServer.resetCount(for: "/subD")
        subServer.setRoute(
            "/subD",
            body: Data(subAYamlV2.utf8),
            headers: ["Subscription-Userinfo": "upload=777; download=888; total=99999"],
            delayMs: 250)
        async let r1 = state.refreshSubscription(subD.id)
        async let r2 = state.refreshSubscription(subD.id)
        try await Task.sleep(for: .milliseconds(60))
        await state.deleteSubscription(subC.id)
        _ = await (r1, r2)
        XCTAssertEqual(subServer.requestCount(for: "/subD"), 1)
        XCTAssertEqual(state.data.subscriptions.first { $0.id == subD.id }?.usage?.uploadBytes, 777)

        // 6. Meta User-Agent negotiation & HTTP 422 JSON error detail extraction + param edit refetch
        subServer.setDynamicRoute("/v2board-sub") { headers in
            let ua = (headers["user-agent"] ?? "").lowercased()
            guard ua.contains("clash.meta") else {
                return .init(
                    status: 422,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"message":"请使用 Clash.Meta 内核"}"#.utf8))
            }
            guard (headers["authorization"] ?? "Bearer ok") == "Bearer ok" else {
                return .init(status: 401, headers: [:], body: Data("unauthorized".utf8))
            }
            return .init(
                status: 200,
                headers: ["Subscription-Userinfo": "upload=333; download=444; total=9999"],
                body: Data(subAYamlV2.utf8))
        }
        do {
            try await state.addRemoteSubscription(
                name: "LegacyUA", url: subServer.url(for: "/v2board-sub"), userAgent: "ClashYuer/1.0")
            XCTFail("Expected HTTP 422 for non-Meta UA")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTTP 422: 请使用 Clash.Meta 内核"))
        }

        var unauthorizedDraft = try XCTUnwrap(state.subscriptions.first { $0.id == subD.id })
        unauthorizedDraft.url = subServer.url(for: "/v2board-sub")
        unauthorizedDraft.authorization = "Bearer wrong"
        do {
            try await state.updateSubscription(unauthorizedDraft)
            XCTFail("Expected 401 failure on wrong authorization")
        } catch {}
        XCTAssertEqual(state.subscriptions.first { $0.id == subD.id }?.url, subServer.url(for: "/subD"))

        var validDraft = unauthorizedDraft
        validDraft.authorization = "Bearer ok"
        try await state.updateSubscription(validDraft)
        XCTAssertEqual(state.subscriptions.first { $0.id == subD.id }?.usage?.uploadBytes, 333)

        // 7. External edit to `.local` subscription reloads cleanly via `refreshSubscription`
        try await state.addLocalSubscription(name: "ExtLocal", yaml: subAYamlV1)
        let extLocal = try XCTUnwrap(state.subscriptions.first { $0.name == "ExtLocal" })
        _ = await state.selectSubscription(extLocal.id, showErrorToast: false)
        try Data(subAYamlV2.utf8).write(
            to: storage.subscriptionFileURL(id: extLocal.id), options: .atomic)
        let reloadErr = await state.refreshSubscription(
            extLocal.id, notifyError: false, showErrorToast: false, showSuccessToast: false)
        XCTAssertNil(reloadErr)
        XCTAssertTrue(
            state.proxySession.groups.first { $0.name == "Proxy" }?.nodes.map(\.name).contains("SG-03")
                == true)
    }

    // MARK: - 7. Latency Concurrency Pool, Hot Reload Sync & Scoped Connection Closing

    @MainActor
    func testLatencyConcurrencyPoolHotReloadAndScopedConnectionClosing() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let controllerPort = try TestNet.freeLoopbackPort()
        let mixedPort = try TestNet.freeLoopbackPort()

        let installID = UUID()
        let binaryURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try MockMihomoBinary.write(to: binaryURL, options: .init(scopedConnectionsMode: true))

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.isPopoverVisible = true
        state.settings.controller.port = controllerPort
        state.settings.controller.secret = "hr-secret"
        state.settings.proxy.listeners.mixed = ListenerPort(number: mixedPort, enabled: true)
        state.installations = [
            CoreInstallation(
                id: installID, engineID: "mihomo", version: "v1.19.34-test",
                binaryPath: binaryURL.path, sha256: "hr-sha")
        ]
        state.selectedInstallationID = installID

        func fetchStats() async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(controllerPort)/test-stats")!)
            req.setValue("Bearer hr-secret", forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: req)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func postControl(_ payload: [String: Any]) async throws {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(controllerPort)/test-hr-control")!)
            req.httpMethod = "POST"
            req.setValue("Bearer hr-secret", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            _ = try await URLSession.shared.data(for: req)
        }

        let subAYAML = """
            mode: rule
            proxies:
              - { name: Node-1, type: ss }
              - { name: Node-2, type: ss }
              - { name: Node-3, type: ss }
              - { name: Node-4, type: ss }
              - { name: Node-5, type: ss }
              - { name: Node-6, type: ss }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [Node-1, Node-2, Node-3, Node-4, Node-5, Node-6] }
            rules:
              - MATCH,Proxy
            """
        let subBYAML = """
            mode: rule
            proxies:
              - { name: US-01, type: ss }
              - { name: SG-02, type: ss }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [US-01, SG-02] }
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

        // 1. Custom latency URL/timeout/concurrency saves without restarting core; caps concurrency to 2
        state.settings.general.latencyConcurrency = 2
        state.settings.general.latencyTestURL = "http://cp.cloudflare.com/generate_204?holdMs=100"
        state.settings.general.latencyTimeoutMs = 3600
        let saveGeneralErr = await state.saveSettingsAndSyncCore(
            showErrorToast: false, showSavedToast: false)
        XCTAssertNil(saveGeneralErr)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        let groupA = try XCTUnwrap(state.proxySession.groups.first { $0.name == "Proxy" })
        await state.proxySession.testGroupLatency(group: groupA)
        XCTAssertTrue(state.proxySession.testingProxies.isEmpty)
        let cappedStats = try await fetchStats()
        XCTAssertEqual(cappedStats["groupDelayCount"] as? Int, 0)
        XCTAssertEqual(cappedStats["delayCount"] as? Int, 6)
        XCTAssertEqual(cappedStats["peakDelayInFlight"] as? Int, 2)

        // 2. Anti-starvation: 24 parallel 250ms delay checks with 4 active WebSockets run concurrently
        try await postControl(["reset": true])
        let rawActiveSession = await state.coreManager.session()
        let session = try XCTUnwrap(rawActiveSession)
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
        try await Task.sleep(for: .milliseconds(100))

        let parallelStart = ContinuousClock.now
        try await withThrowingTaskGroup(of: Int.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    try await session.testLatency(
                        proxy: "SlowNode-\(idx)",
                        url: "http://cp.cloudflare.com/generate_204?holdMs=250",
                        timeoutMs: 5000)
                }
            }
            for try await delay in group { XCTAssertEqual(delay, 42) }
        }
        XCTAssertLessThan(parallelStart.duration(to: .now), .milliseconds(1600))
        let parallelStats = try await fetchStats()
        XCTAssertGreaterThanOrEqual((parallelStats["peakDelayInFlight"] as? Int) ?? 0, 16)

        // 3. Hot-reload subscription switch (closeConnectionsOnHotReload false vs true) + staged override sync
        try await postControl(["reset": true])
        state.settings.general.hotReloadOnSubscriptionSwitch = true
        state.settings.general.closeConnectionsOnHotReload = false
        _ = await state.saveSettingsAndSyncCore(showErrorToast: false, showSavedToast: false)

        let switchBErr = await state.selectSubscription(subBID, showErrorToast: false)
        XCTAssertNil(switchBErr)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertEqual(state.proxySession.groups.first { $0.name == "Proxy" }?.selected, "SG-02")
        let statsAfterB = try await fetchStats()
        XCTAssertEqual(statsAfterB["reloadCount"] as? Int, 1)
        XCTAssertEqual(statsAfterB["deleteAllCount"] as? Int, 0)

        try await postControl(["reset": true])
        state.settings.general.closeConnectionsOnHotReload = true
        _ = await state.saveSettingsAndSyncCore(showErrorToast: false, showSavedToast: false)
        _ = await state.selectSubscription(subAID, showErrorToast: false)
        let statsAfterA = try await fetchStats()
        XCTAssertEqual(statsAfterA["reloadCount"] as? Int, 1)
        XCTAssertEqual(statsAfterA["deleteAllCount"] as? Int, 1)

        try await postControl(["reset": true])
        let ovID = UUID()
        let staged = try await OverridesDraftModel.stageCommit(
            into: state,
            library: [OverrideDraftItem(id: ovID, name: "IPv6On")],
            editedYAMLByID: [ovID: "ipv6: true\n"],
            globalIDs: [ovID],
            candidateSettings: state.settings)
        XCTAssertTrue(staged.activeOverridesChanged)
        let syncErr = await state.saveSettingsAndSyncCore(
            forceCoreSync: staged.activeOverridesChanged, showErrorToast: false, showSavedToast: false)
        state.coreOps.pendingValidatedCompile = nil
        XCTAssertNil(syncErr)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        let statsAfterOverride = try await fetchStats()
        XCTAssertEqual(statsAfterOverride["reloadCount"] as? Int, 1)
        XCTAssertEqual(statsAfterOverride["deleteAllCount"] as? Int, 0)

        // 4. Scoped connection closing (global vs group-only vs disabled)
        try await postControl(["reset": true])
        state.settings.general.autoCloseConnections = true
        state.settings.general.autoCloseGroupConnectionsOnly = false
        await state.proxySession.selectProxy(group: "Proxy", proxy: "Node-2")
        await state.setMode(.global)
        let statsGlobal = try await fetchStats()
        XCTAssertEqual(statsGlobal["deleteAllCount"] as? Int, 2)

        try await postControl(["reset": true])
        state.settings.general.autoCloseGroupConnectionsOnly = true
        state.proxySession.triggerSelectProxy(group: "Proxy", proxy: "Node-3")
        for _ in 0..<40 {
            let s = try await fetchStats()
            if ((s["deletedIDs"] as? [String])?.count ?? 0) >= 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let statsGroupOnly = try await fetchStats()
        XCTAssertEqual(statsGroupOnly["deleteAllCount"] as? Int, 0)
        XCTAssertEqual(
            Set((statsGroupOnly["deletedIDs"] as? [String]) ?? []),
            Set(["conn-proxy-1", "conn-proxy-2"]))

        // 5. Rejected PUT /configs falls back cleanly to process restart
        try await postControl(["failNextReload": true])
        let fallbackErr = await state.selectSubscription(subBID, showErrorToast: false)
        XCTAssertNil(fallbackErr)
        XCTAssertNotEqual(state.coreState.runningInfo?.pid, initialPID)
    }
}
