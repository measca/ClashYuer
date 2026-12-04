import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@testable import ClashYuerKit

private typealias AppStorage = ClashYuerKit.AppStorage

final class EndToEndIntegrationTests: XCTestCase {
    func testRealAgeCiphertextDecryptionRoundTrip() throws {
        let (ciphertext, identity, expectedYAML, expectedSHA) = try ageFixture()
        XCTAssertTrue(AgeDecryptor.isEncrypted(ciphertext))
        let decrypted = try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: identity)
        XCTAssertEqual(decrypted, expectedYAML)
        XCTAssertEqual(AppStorage.sha256Hex(Data(decrypted.utf8)), expectedSHA)

        XCTAssertThrowsError(try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: nil)) { error in
            guard case AppError.decryption? = error as? AppError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        let invalidIdentity = "AGE-SECRET-KEY-1" + String(repeating: "Q", count: 58)
        XCTAssertThrowsError(try AgeDecryptor.decryptIfNeeded(ciphertext, identityKey: invalidIdentity))
    }

    @MainActor
    func testRealCoreManagerLifecycleRestWebSocketsValidateBeforeStopAndStderr() async throws {
        let storage = makeTempStorage()
        let fixture = AppState(storage: storage)
        try await fixture.installMockCoreOnFreePorts(options: .init(warmupProxyListeners: true))
        let installation = try XCTUnwrap(fixture.selectedInstallation)
        XCTAssertEqual(installation.version, "v1.19.34-test")
        let manager = CoreManager(storage: storage)
        defer { Task { await manager.stop() } }
        let sub = Subscription(name: "E2E Profile", kind: .local)
        var settings = fixture.settings
        settings.controller.secret = "e2e-secret-key"
        let validYAML = MockMihomoBinary.subscription(
            nodes: ["HK-01", "JP-02"], rules: ["DOMAIN-SUFFIX,google.com,Proxy", "MATCH,DIRECT"])
        func start(overrides: [String] = [], skipIfUnchanged: Bool = false) async throws -> CoreStartOutcome {
            try await manager.start(
                installation: installation, subscription: sub, subscriptionYAML: validYAML,
                overrideYAMLs: overrides, settings: settings, skipIfUnchanged: skipIfUnchanged,
                preferHotReload: true)
        }
        let cold = try await start()
        settings.proxy.listeners.http = ListenerPort(number: try TestNet.freeLoopbackPort(), enabled: true)
        settings.proxy.listeners.socks = ListenerPort(number: try TestNet.freeLoopbackPort(), enabled: true)
        let first = try await start()
        XCTAssertTrue(first.hotReloaded)
        XCTAssertEqual(first.info.pid, cold.info.pid)
        XCTAssertEqual(first.info.observedConfig.mixedPort, settings.proxy.listeners.mixed.number)
        XCTAssertEqual(first.info.observedConfig.httpPort, settings.proxy.listeners.http.number)
        XCTAssertEqual(first.info.observedConfig.socksPort, settings.proxy.listeners.socks.number)
        let firstPID = first.info.pid
        XCTAssertEqual(kill(firstPID, 0), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.corePIDURL.path))

        let active = await manager.session()
        let session = try XCTUnwrap(active)
        expectEqual(try await session.version(), "v1.19.34-test")
        let cfg = try await session.config()
        XCTAssertEqual(cfg.mode, .rule)
        XCTAssertEqual(cfg.mixedPort, settings.proxy.listeners.mixed.number)

        let groups = try await session.proxyGroups()
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first?.selected, "HK-01")

        try await session.selectProxy(group: "Proxy", proxy: "JP-02")
        expectEqual(try await session.proxyGroups().first?.selected, "JP-02")

        try await session.setMode(.global)
        expectEqual(try await session.config().mode, .global)
        try await session.setLogLevel(.debug)
        expectEqual(try await session.config().logLevel, .debug)
        let testURL = "https://example.com"
        expectEqual(try await session.testLatency(proxy: "JP-02", url: testURL, timeoutMs: 2000), 42)
        expectEqual(
            try await session.testGroupLatency(group: "Proxy", url: testURL, timeoutMs: 2000)["JP-02"], 42)
        expectEqual(try await session.routingRules().count, 2)
        let identity = try XCTUnwrap(CoreRunState.running(first.info).routingIdentity)
        let providers = try await manager.providers(for: identity)
        XCTAssertEqual(providers.count, 2)
        try await session.closeConnection(id: "conn-1")
        try await session.closeAllConnections()
        for provider in providers {
            _ = try await manager.providers(
                for: identity, refreshing: provider, expectedSequence: first.sequence)
        }
        try await session.refreshGeo()
        try await session.clearFakeIPCache()

        expectEqual(
            try await Self.firstFrame(session.streamTraffic()),
            TrafficSample(uploadBytesPerSec: 1234, downloadBytesPerSec: 5678))

        let socket = try LoopbackWebSocketClient(
            endpoint: .init(port: settings.controller.port, secret: settings.controller.secret),
            requestTarget: "/traffic", maxMessageBytes: 1024)
        try await socket.connect(timeoutSeconds: 2)
        _ = try await socket.receiveMessage()
        socket.close()
        do {
            _ = try await socket.receiveMessage()
            XCTFail("Closing a connected WebSocket must cancel subsequent reads")
        } catch let error as AppError {
            XCTAssertEqual(error, .cancelled)
        }

        expectEqual(try await Self.firstFrame(session.streamMemory()).inUseBytes, 16_777_216)

        expectEqual(
            try await Self.firstFrame(session.streamConnections()).connections.map(\.host), ["api.github.com"]
        )

        let gotLog = try await Self.firstFrame(session.streamLogs(level: .debug))
        XCTAssertEqual(gotLog.level, .debug)
        XCTAssertTrue(gotLog.message.contains("debug-stream-ok"))

        let skipped = try await start(skipIfUnchanged: true)
        XCTAssertTrue(skipped.reusedRunning)
        XCTAssertEqual(skipped.info.pid, firstPID)

        do {
            _ = try await start(overrides: ["invalid-trigger: true"], skipIfUnchanged: true)
            XCTFail("Expected validation error for invalid-trigger")
        } catch AppError.coreValidationFailed(let msg) {
            XCTAssertTrue(msg.contains("invalid-trigger"))
        }
        XCTAssertEqual(kill(firstPID, 0), 0)
        expectEqual(try await session.version(), "v1.19.34-test")

        let (replay, _) = try await holdMockRequest("selection", in: storage) {
            try await manager.replaySelections([("Proxy", "HK-01")], expectedSequence: first.sequence)
        }
        let stopRequested = ContinuousClock.now
        await manager.requestPreemptiveStop()
        do {
            _ = try await replay.value
            XCTFail("Preemption must cancel the held replay")
        } catch { XCTAssertEqual(error as? AppError, .cancelled) }
        await manager.stop()
        XCTAssertLessThan(stopRequested.duration(to: .now), .milliseconds(3500))
        XCTAssertNotEqual(kill(firstPID, 0), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.corePIDURL.path))

        do {
            _ = try await start(overrides: ["crash-on-start: true"])
            XCTFail("Expected startup failure")
        } catch AppError.coreProcessFailed(let msg) {
            XCTAssertTrue(msg.contains("bind: address already in use"))
        }

        let (orphan, _, exited) = try startTestCore(in: storage)
        let orphanPID = orphan.processIdentifier
        try Data("\(orphanPID)\n".utf8).write(to: storage.corePIDURL, options: .atomic)
        await manager.cleanupOrphanCoreProcess()
        await fulfillment(of: [exited], timeout: 2)
        XCTAssertNotEqual(kill(orphanPID, 0), 0)
    }

    @MainActor
    func testNetworkBindingFailureStopsSyncAndRetainsConfirmedSelection() async throws {
        let storage = makeTempStorage()
        let preferences = GatedProxyPreferences()
        let state = AppState(storage: storage, proxyPreferences: preferences)
        state.helperState.testingReadyOverride = true
        var failureMessages: [String] = []
        state.onNativeError = { _, message, _ in failureMessages.append(message) }
        try await state.addLocalSubscription(name: "A", yaml: "rules: ['MATCH,DIRECT']")
        try await state.installMockCoreOnFreePorts()
        expectEqual(
            await state.saveSettings(applying: {
                $0.systemProxy.enabled = true
                $0.general.hotReloadOnSubscriptionSwitch = true
            }), nil)
        try await assertCoreActivation(state, state.coreState.isRunning)
        let initial = try XCTUnwrap(state.coreState.runningInfo)
        let applied = await preferences.appliedFields
        XCTAssertEqual(applied?.http.port, initial.listeners.mixed.number)

        try await state.addLocalSubscription(name: "B", yaml: "rules: ['MATCH,DIRECT']")
        var other = try XCTUnwrap(state.subscriptions.last)
        let otherPort = try TestNet.freeLoopbackPort()
        other.inlineOverrideYAML = "mixed-port: \(otherPort)"
        try await state.updateSubscription(other)

        func withRejectedProxyWrite<T: Sendable>(
            committed: Bool = false, _ operation: @escaping @MainActor () async throws -> T
        ) async throws -> T {
            await preferences.holdNextSet(commitBeforeReply: committed)
            let task = Task { try await operation() }
            try await preferences.waitForHeldSet()
            await preferences.releaseSet(failing: true)
            return try await task.value
        }

        for committed in [false, true] {
            let priorPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
            let priorAlertCount = failureMessages.count
            let saved = try await withRejectedProxyWrite(committed: committed) {
                await state.selectSubscription(other.id)
            }
            XCTAssertNil(saved)
            try await assertEventually(failureMessages.count == priorAlertCount + 1, attempts: 500)
            XCTAssertEqual(failureMessages.last, state.lastError)
            let failedSequence = state.coreOps.lastStateSequence
            state.handleSequencedUnexpectedExit(sequence: failedSequence, status: 1, stderrTail: "")
            XCTAssertEqual(failureMessages.count, priorAlertCount + 1)
            XCTAssertEqual(state.selectedSubscriptionID, other.id)
            XCTAssertNotEqual(Darwin.kill(priorPID, 0), 0)
            expectEqual(await state.coreManager.session() == nil, true)
            expectEqual(await preferences.appliedFields, nil)
            expectEqual(await state.selectSubscription(initial.subscriptionID), nil)
            try await assertCoreActivation(state, state.coreState.isRunning)
            state.handleSequencedUnexpectedExit(sequence: failedSequence, status: 1, stderrTail: "")
            XCTAssertTrue(state.coreState.isRunning)
        }

        let reloadingPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        let (reload, waiting) = try await holdMockRequest("configs", in: storage) {
            await state.selectSubscription(other.id)
        }
        await preferences.releaseSet(failNextClear: true)
        expectEqual(await state.stopCore(), nil)
        try FileManager.default.removeItem(at: waiting)
        expectEqual(try await reload.value, nil)
        XCTAssertEqual(state.coreState, .stopped)
        XCTAssertNotEqual(Darwin.kill(reloadingPID, 0), 0)
        expectEqual(await preferences.appliedFields, nil)
        expectEqual(await state.selectSubscription(initial.subscriptionID), nil)
        try await assertCoreActivation(state, state.coreState.isRunning)

        var edit = try XCTUnwrap(state.selectedSubscription)
        edit.inlineOverrideYAML = "mode: global"
        let alertsBeforeEdit = failureMessages.count
        try await withRejectedProxyWrite(committed: true) { try await state.updateSubscription(edit) }
        try await assertEventually(failureMessages.count == alertsBeforeEdit + 1, attempts: 500)
        XCTAssertEqual(state.selectedSubscription?.inlineOverrideYAML, edit.inlineOverrideYAML)
        XCTAssertFalse(state.coreState.isRunning)
        expectEqual(await state.startCore(), nil)

        let hosted = try await TestLoopbackHTTPServer.start()
        defer { hosted.stop() }
        let binary = storage.rootURL.appendingPathComponent("candidate")
        try MockMihomoBinary.write(to: binary, options: .init(version: "v2"))
        let alertsBeforeUpgrade = failureMessages.count
        let savedUpgrade = try await withRejectedProxyWrite {
            try await state.installTestRelease(binary, version: "v2", server: hosted)
        }
        XCTAssertNil(savedUpgrade)
        try await assertEventually(failureMessages.count == alertsBeforeUpgrade + 1, attempts: 500)
        let persisted = storage.loadStateWithNotice().data
        XCTAssertNotEqual(persisted.selectedInstallationID, initial.installationID)
        XCTAssertEqual(persisted.selectedInstallationID, state.selectedInstallationID)
        expectEqual(await preferences.appliedFields, nil)
        expectEqual(await state.startCore(), nil)
        XCTAssertEqual(state.coreState.runningInfo?.installationID, persisted.selectedInstallationID)

        let crashedPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        let beforeCrash = failureMessages.count
        XCTAssertEqual(Darwin.kill(crashedPID, SIGKILL), 0)
        try await assertEventually(!state.coreState.isRunning)
        expectEqual(await state.startCore(), nil)
        XCTAssertEqual(failureMessages.count, beforeCrash + 1)
        XCTAssertNotEqual(state.coreState.runningInfo?.pid, crashedPID)
        let rebound = await preferences.appliedFields
        XCTAssertEqual(rebound?.http.port, state.coreState.runningInfo?.listeners.effectiveHTTPPort)
        await state.shutdown()
    }

    @MainActor
    func testWakeRebindAndConcurrentSubscriptionDeletesRespectStop() async throws {
        let writes = DispatchQueue(label: "test.concurrent-subscription-deletes")
        let preferences = GatedProxyPreferences()
        let state = AppState(storage: makeTempStorage(writes: writes), proxyPreferences: preferences)
        state.helperState.testingReadyOverride = true
        try await state.installMockCoreOnFreePorts()
        for name in ["A", "B"] { try await state.addLocalSubscription(name: name, yaml: "rules: []") }
        let ids = state.subscriptions.map(\.id)
        expectEqual(await state.saveSettings(applying: { $0.systemProxy.enabled = true }), nil)
        try await assertCoreActivation(state, state.coreState.isRunning)
        try await preferences.clearSystemProxy(timeoutSeconds: 1)
        XCTAssertTrue(state.coreOps.tryAcquire())
        let wake = Task { await state.reapplyCurrentNetworkBindings() }
        try? await assertEventually(state.coreOps.hasIdleWaitersForTesting)
        state.coreOps.release()
        await wake.value
        expectEqual(
            await preferences.appliedFields?.http.port,
            state.coreState.runningInfo?.listeners.effectiveHTTPPort)

        func suspendDeletion(_ id: UUID) async -> Task<String?, Never> {
            let generation = state.storage.confirmedSaveGenerationForTesting
            writes.suspend()
            let deletion = Task { await state.deleteSubscription(id) }
            try? await assertEventually(state.storage.confirmedSaveGenerationForTesting > generation)
            return deletion
        }
        XCTAssertTrue(state.coreOps.tryAcquire())
        let stop = Task { await state.stopCore() }
        try? await assertEventually(state.coreOps.stopRequested)
        let duringStop = await suspendDeletion(ids[0])
        state.coreOps.release()
        expectEqual(await stop.value, nil)
        writes.resume()
        expectEqual(await duringStop.value, nil)
        try await assertCoreActivation(state, state.coreState == .stopped)
        XCTAssertEqual(state.storage.loadStateWithNotice().data.selectedSubscriptionID, ids[1])
        expectEqual(await preferences.appliedFields, nil)

        try await state.addLocalSubscription(name: "C", yaml: "rules: []")
        expectEqual(await state.startCore(), nil)
        let lastPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        let lastID = try XCTUnwrap(state.subscriptions.last?.id)
        let first = await suspendDeletion(ids[1])
        let second = Task { await state.deleteSubscription(lastID) }
        try? await assertEventually(state.coreOps.settingsGate.hasWaitersForTesting)
        writes.resume()
        expectEqual(await first.value, nil)
        expectEqual(await second.value, nil)
        XCTAssertTrue(state.storage.loadStateWithNotice().data.subscriptions.isEmpty)
        XCTAssertNil(state.selectedSubscriptionID)
        XCTAssertNotEqual(Darwin.kill(lastPID, 0), 0)
        XCTAssertEqual(state.coreState, .stopped)
        expectEqual(await preferences.appliedFields, nil)
        await state.shutdown()
    }

    @MainActor
    func testRealAppStateEndToEndFlowNodeReplayProtectionsAndThrottledLogs() async throws {
        let state = AppState(storage: makeTempStorage())
        let proxies = state.proxySession
        try await state.installMockCoreOnFreePorts()
        let mixed = MockMihomoBinary.subscription(nodes: ["HK-01", "JP-02"])
            .replacingOccurrences(of: "proxies: [HK-01, JP-02]", with: "proxies: [JP-02], use: [Airport]")
        try await state.addLocalSubscription(
            name: "Main Sub", yaml: mixed + "\nproxy-providers: {Airport: {type: inline, payload: []}}")
        let subID = try XCTUnwrap(state.data.selectedSubscriptionID)

        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        await proxies.selectProxy(group: "Proxy", proxy: "JP-02")
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "JP-02")
        XCTAssertEqual(proxies.groups.first?.selected, "JP-02")

        await state.saveSettings()
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        let newControllerPort = try TestNet.freeLoopbackPort()
        await state.saveSettings(applying: { $0.controller.port = newControllerPort })
        try await assertCoreActivation(
            state, state.coreState.isRunning && state.coreState.runningInfo?.pid != initialPID)
        XCTAssertNotEqual(try XCTUnwrap(state.coreState.runningInfo?.pid), initialPID)
        XCTAssertEqual(proxies.groups.first?.selected, "JP-02")

        let rejection = state.storage.runtimeDir.appendingPathComponent("reject-selection")
        try Data().write(to: rejection)
        state.subscriptions[0].selectedNodes = ["Proxy": "HK-01", "Alternate": "JP-02"]
        await proxies.loadAndReplay(for: subID)
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "HK-01")
        XCTAssertEqual(proxies.groups.first { $0.name == "Alternate" }?.selected, "JP-02")
        try FileManager.default.removeItem(at: rejection)
        let placeholder = state.storage.runtimeDir.appendingPathComponent("placeholder")
        proxies.releaseWhenHidden = true
        for value in ["empty", "nodes", "DIRECT", "COMPATIBLE", "JP-02"] {
            try Data(value.utf8).write(to: placeholder)
            await proxies.loadAndReplay(for: subID)
            XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "HK-01")
        }
        proxies.releaseWhenHidden = false
        try FileManager.default.removeItem(at: placeholder)
        try await assertEventually(proxies.groups.first?.selected == "HK-01", intervalMS: 40)
        XCTAssertNil(state.selectedSubscription?.selectedNodes["Alternate"])
        state.subscriptions[0].selectedNodes["Proxy"] = "JP-02"
        let (replay, held) = try await holdMockRequest("selection", in: state.storage) {
            await proxies.loadAndReplay(for: subID)
        }
        proxies.releaseTransientData()
        let manual = Task { await proxies.selectProxy(group: "Proxy", proxy: "HK-01") }
        try FileManager.default.removeItem(at: held)
        try await replay.value
        await manual.value
        expectEqual(try await state.coreManager.session()?.proxyGroups().first?.selected, "HK-01")
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "HK-01")
        await proxies.selectProxy(group: "Proxy", proxy: "JP-02")
        state.subscriptions[0].selectedNodes.removeAll()
        await proxies.loadAndReplay(for: subID)
        XCTAssertEqual(proxies.groups.first?.nodes.first?.name, "HK-01")
        XCTAssertEqual(proxies.groups.first?.selected, "JP-02")
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "JP-02")

        await state.setMode(.global)
        var overridden = try XCTUnwrap(state.selectedSubscription)
        overridden.inlineOverrideYAML = "mode: rule"
        try await state.updateSubscription(overridden)
        try await assertCoreActivation(state, state.coreState.runningInfo?.observedConfig.mode == .rule)
        expectEqual(try await state.coreManager.session()?.config().mode, .rule)

        state.telemetry.clearDisplayedLogs()
        state.isLogsWindowOpen = true
        let logPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        expectEqual(
            await state.saveSettings(applying: { $0.proxy.logLevel = .debug }, showSavedToast: false), nil)
        try await assertCoreActivation(state, state.coreState.runningInfo?.observedConfig.logLevel == .debug)
        XCTAssertEqual(state.coreState.runningInfo?.pid, logPID)
        try await assertEventually(
            state.telemetry.logs.contains {
                $0.source == "core" && $0.level == .debug && $0.message.contains("debug-stream-ok")
            }, attempts: 40, intervalMS: 80)
        state.isLogsWindowOpen = false
        XCTAssertEqual(
            state.telemetry.effectiveLogStreamLevel(configuredLevel: .debug, isRunning: true), .warning)

        try await state.addLocalSubscription(
            name: "Backup Sub", yaml: MockMihomoBinary.subscription(nodes: ["SG-01"]))
        let backup = try XCTUnwrap(state.subscriptions.firstIndex { $0.name == "Backup Sub" })
        let backupSubID = state.subscriptions[backup].id
        state.settings.general.hotReloadOnSubscriptionSwitch = true
        let (oldRefresh, waiting) = try await holdMockRequest("proxies", in: state.storage) {
            await proxies.refresh()
        }
        let oldSequence = state.coreOps.lastStateSequence
        let identity = try XCTUnwrap(state.coreState.routingIdentity)
        let providers = try await state.coreManager.providers(for: identity)
        let provider = try XCTUnwrap(providers.first)
        try Data("error".utf8).write(to: placeholder)
        expectEqual(await state.selectSubscription(backupSubID), nil)
        try await assertCoreActivation(state, state.coreState.runningInfo?.subscriptionID == backupSubID)
        func expectStale(_ operation: () async throws -> Void) async {
            do {
                try await operation()
                XCTFail("Mutation targeted an obsolete configuration")
            } catch { XCTAssertEqual(error as? AppError, .cancelled) }
        }
        let manager = state.coreManager
        let newIdentity = try XCTUnwrap(state.coreState.routingIdentity)
        for (target, seq) in [(identity, state.coreOps.lastStateSequence), (newIdentity, oldSequence)] {
            await expectStale {
                _ = try await manager.providers(for: target, refreshing: provider, expectedSequence: seq)
            }
        }
        await expectStale { try await state.applyHotPatch(.mode(.direct), expectedSequence: oldSequence) }
        await expectStale { try await manager.closeConnectionsIfCurrent(expectedSequence: oldSequence) }
        await expectStale {
            _ = try await manager.selectProxy(
                group: "Proxy", proxy: "SG-01", expectedSequence: oldSequence,
                closeConnections: true, closeGroupOnly: false)
        }
        try FileManager.default.removeItem(at: waiting)
        try await oldRefresh.value
        XCTAssertTrue(proxies.groups.isEmpty)
        try FileManager.default.removeItem(at: placeholder)
        state.subscriptions[backup].selectedNodes["Proxy"] = "removed"
        await proxies.loadAndReplay(for: backupSubID)
        XCTAssertEqual(state.selectedSubscription?.selectedNodes["Proxy"], "SG-01")
        XCTAssertEqual(proxies.groups.first?.selected, "SG-01")
        await state.deleteSubscription(subID)
        XCTAssertEqual(state.data.selectedSubscriptionID, backupSubID)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, backupSubID)

        await state.deleteSubscription(backupSubID)
        XCTAssertTrue(state.data.subscriptions.isEmpty)
        XCTAssertFalse(state.coreState.isRunning)

        let nodes = ["HK-01", "JP-02"].map { ProxyNode(name: $0, type: "Shadowsocks") }
        proxies.groups = [ProxyGroup(name: "Proxy", type: "Selector", selected: "JP-02", nodes: nodes)]
        proxies.triggerSelectProxy(group: "Proxy", proxy: "HK-01")
        XCTAssertEqual(proxies.groups.first?.selected, "HK-01")
        try await assertEventually(proxies.groups.first?.selected == "JP-02", attempts: 25, intervalMS: 20)
        await state.shutdown()
    }

    private static func resolveRealMihomoBinaryPath() -> String? {
        let fm = FileManager.default
        let override = ProcessInfo.processInfo.environment["CLASHYUER_REAL_MIHOMO_PATH"]
        if let override, fm.isExecutableFile(atPath: override) { return override }
        let entries =
            (try? fm.contentsOfDirectory(
                at: AppStorage().coresDir, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])) ?? []
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
        }
        return entries.filter {
            $0.lastPathComponent.hasPrefix("mihomo-") && fm.isExecutableFile(atPath: $0.path)
        }
        .max { modified($0) < modified($1) }?.path
    }

    private static func firstFrame<T: Sendable>(
        _ stream: AsyncThrowingStream<T, Error>,
        where matches: @escaping @Sendable (T) -> Bool = { _ in true }
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                for try await frame in stream where matches(frame) { return frame }
                throw AppError.network("No matching \(T.self) frame")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw AppError.network("Timed out waiting for \(T.self)")
            }
            return try await group.next()!
        }
    }

    @MainActor
    func testRealOfficialMihomoBinaryEndToEnd() async throws {
        guard let mihomoPath = Self.resolveRealMihomoBinaryPath() else {
            throw XCTSkip("Install Mihomo or set CLASHYUER_REAL_MIHOMO_PATH for the real-core test.")
        }

        let state = AppState(storage: makeTempStorage())
        try await state.installTestCoreBinary(url: URL(fileURLWithPath: mihomoPath))
        XCTAssertFalse(try XCTUnwrap(state.selectedInstallation).version.isEmpty)
        defer { Task { await state.shutdown() } }
        let mixedPort = try TestNet.freeLoopbackPort()
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.proxy.listeners.mixed = ListenerPort(number: mixedPort, enabled: true)
        state.settings.general.hotReloadOnSubscriptionSwitch = true
        state.settings.geo.autoUpdate = false

        let realYAML = """
            profile: {store-selected: false}
            proxies:
              - { name: Dummy-Direct, type: http, server: 127.0.0.1, port: 1 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [DIRECT, REJECT, Dummy-Direct] }
              - { name: Block, type: select, proxies: [REJECT, Dummy-Direct] }
            rules:
              - DOMAIN,reject.example.invalid,REJECT
              - MATCH,Proxy
            """

        try await state.addLocalSubscription(name: "Real Mihomo Test", yaml: realYAML)
        try await assertCoreActivation(state, state.coreState.isRunning, attempts: 1000)
        let initial = try XCTUnwrap(state.coreState.runningInfo)
        let pid = initial.pid
        XCTAssertEqual(kill(pid, 0), 0)
        let active = await state.coreManager.session()
        let session = try XCTUnwrap(active)
        expectEqual(try await session.config().mixedPort, mixedPort)
        let block = try await session.proxyGroups().first { $0.name == "Block" }
        XCTAssertEqual(block?.nodes.first?.name, "Dummy-Direct")
        XCTAssertEqual(block?.selected, "REJECT")
        XCTAssertEqual(state.subscriptions[0].selectedNodes["Block"], "REJECT")

        let subServer = try await TestLoopbackHTTPServer.start()
        defer { subServer.stop() }
        let occupied = try TestNet.openStalledLoopbackListener()
        defer { Darwin.close(occupied.fd) }
        await state.proxySession.selectProxy(group: "Block", proxy: "Dummy-Direct")
        let savedPort = await state.saveSettings(applying: {
            $0.proxy.listeners.mixed.number = occupied.port
        })
        XCTAssertNil(savedPort)
        try await assertEventually(state.lastError?.contains("listeners") == true, attempts: 1000)
        XCTAssertNotEqual(Darwin.kill(pid, 0), 0)
        XCTAssertEqual(
            state.storage.loadStateWithNotice().data.settings.proxy.listeners.mixed.number, occupied.port)
        expectEqual(await state.saveSettings(applying: { $0.proxy.listeners.mixed.number = mixedPort }), nil)
        try await assertCoreActivation(state, state.coreState.isRunning)
        let restartedSession = await state.coreManager.session()
        let resumedSession = try XCTUnwrap(restartedSession)
        expectEqual(try await resumedSession.config().mixedPort, mixedPort)
        expectEqual(
            try await resumedSession.proxyGroups().first { $0.name == "Block" }?.selected, "Dummy-Direct")
        subServer.setRoute(
            "/via-core.yaml",
            body: Data(realYAML.utf8),
            headers: ["Subscription-Userinfo": "upload=111; download=222; total=999999"])

        async let trafficSample = Self.firstFrame(resumedSession.streamTraffic())
        async let memorySample = Self.firstFrame(resumedSession.streamMemory()) { $0.inUseBytes > 0 }
        async let connections = Self.firstFrame(resumedSession.streamConnections())
        async let logEntry = Self.firstFrame(resumedSession.streamLogs(level: .info))

        try await Task.sleep(for: .milliseconds(120))
        let fetchedViaCore = try await SourceFetcher.fetch(
            url: subServer.url(for: "/via-core.yaml"), userAgent: "ClashYuer/1.0", proxyRoute: .currentCore,
            runningListeners: initial.listeners, ageIdentityKey: nil)
        XCTAssertEqual(fetchedViaCore.usage?.uploadBytes, 111)

        let (traffic, memory, snapshot, log) = try await (trafficSample, memorySample, connections, logEntry)
        XCTAssertGreaterThanOrEqual(traffic.downloadBytesPerSec, 0)
        XCTAssertGreaterThan(memory.inUseBytes, 0)
        XCTAssertGreaterThanOrEqual(snapshot.downloadTotal, 0)
        XCTAssertFalse(log.message.isEmpty)

        await state.stopCore()
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    @MainActor
    func testRealRemoteSubscriptionLifecycleMetaUAAndParamRefetch() async throws {
        let storage = makeTempStorage()
        let subServer = try await TestLoopbackHTTPServer.start()
        defer { subServer.stop() }

        let subAYamlV1 = MockMihomoBinary.subscription(nodes: ["HK-01", "JP-02"])
        let subAYamlV2 =
            "hold-refresh-edit: true\n"
            + MockMihomoBinary.subscription(
                nodes: ["HK-01", "JP-02", "SG-03"], rules: ["DOMAIN-SUFFIX,example.com,Proxy", "MATCH,Proxy"])
        let invalidCoreYAML = "mode: rule\ninvalid-trigger: true\nrules:\n  - MATCH,DIRECT\n"

        subServer.setRoute(
            "/subA",
            body: Data(subAYamlV1.utf8),
            headers: [
                "Content-Disposition": "attachment; filename=\"Airport-A.yaml\"",
                "Subscription-Userinfo": "upload=1024; download=2048; total=10485760; expire=1893456000",
                "Profile-Update-Interval": "6",
            ])

        let (ageCiphertext, ageIdentity, expectedAgePlain, _) = try ageFixture()
        subServer.setRoute(
            "/subB-age",
            body: ageCiphertext,
            headers: ["Subscription-Userinfo": "upload=500; download=700; total=5000000"])

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.isPopoverVisible = true
        try await state.installMockCoreOnFreePorts()

        try await state.addRemoteSubscription(name: "", url: subServer.url(for: "/subA"), proxyRoute: .direct)
        let subA = try XCTUnwrap(state.data.subscriptions.first)
        XCTAssertEqual(subA.name, "Airport-A")
        XCTAssertEqual(subA.usage?.uploadBytes, 1024)
        XCTAssertTrue(subA.autoUpdateEnabled)
        XCTAssertEqual(subA.recommendedIntervalMinutes, 360)

        try await state.addRemoteSubscription(
            name: "Encrypted-B", url: subServer.url(for: "/subB-age"), ageIdentityKey: ageIdentity)
        let subB = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Encrypted-B" })
        XCTAssertEqual(try storage.readSubscriptionBody(id: subB.id), expectedAgePlain)

        await state.startCore()
        let pidA1 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        await state.proxySession.selectProxy(group: "Proxy", proxy: "JP-02")

        func refreshWhileEditFails(_ yaml: String) async throws -> SubscriptionRefreshOutcome {
            let gate = storage.runtimeDir.appendingPathComponent("refresh-edit.gate")
            try Data().write(to: gate)
            defer { try? FileManager.default.removeItem(at: gate) }
            subServer.setRoute(
                "/subA", body: Data(yaml.utf8),
                headers: ["Subscription-Userinfo": "upload=5000; download=9000; total=10485760"])
            let refresh = Task { await state.refreshSubscription(subA.id) }
            try await assertEventually(
                (try? String(contentsOf: gate, encoding: .utf8)) == "ready", attempts: 500, intervalMS: 10)
            var invalid = subA
            invalid.url = subServer.url(for: "/missing-edit")
            do {
                try await state.updateSubscription(invalid)
                XCTFail("Expected URL edit to fail")
            } catch { XCTAssertTrue(error.localizedDescription.contains("404")) }
            XCTAssertEqual(state.selectedSubscription?.url, subA.url)
            return await refresh.value
        }
        expectEqual(try await refreshWhileEditFails(subAYamlV2), .updated)
        try await assertCoreActivation(state, state.coreState.isRunning)
        XCTAssertEqual(try storage.readSubscriptionBody(id: subA.id), subAYamlV2)
        let pidA2 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidA2, pidA1)
        XCTAssertEqual(state.proxySession.groups.first { $0.name == "Proxy" }?.selected, "JP-02")

        for (status, payload) in [(500, "server error"), (200, invalidCoreYAML)] {
            subServer.setRoute("/subA", status: status, body: Data(payload.utf8))
            expectEqual(await state.refreshSubscription(subA.id).error != nil, true)
            XCTAssertEqual(state.coreState.runningInfo?.pid, pidA2)
            XCTAssertEqual(try storage.readSubscriptionBody(id: subA.id), subAYamlV2)
        }

        try await state.addLocalSubscription(name: "Broken-C", yaml: invalidCoreYAML)
        let subC = try XCTUnwrap(state.data.subscriptions.first { $0.name == "Broken-C" })
        expectEqual(await state.selectSubscription(subC.id), nil)
        try await assertCoreActivation(state, state.lastError?.contains("invalid-trigger") == true)
        XCTAssertEqual(state.data.selectedSubscriptionID, subC.id)
        XCTAssertNotEqual(Darwin.kill(pidA2, 0), 0)
        let firstFailure = state.coreOps.lastPresentedFailureSequence
        expectEqual(await state.startCore() != nil, true)
        XCTAssertNotEqual(state.coreOps.lastPresentedFailureSequence, firstFailure)
        expectEqual(await state.selectSubscription(subA.id), nil)
        try await assertCoreActivation(state, state.coreState.runningInfo?.subscriptionID == subA.id)

        let failedCandidate = subAYamlV2 + "\nruntime-fail-trigger: true\n"
        expectEqual(try await refreshWhileEditFails(failedCandidate), .updated)
        try await assertCoreActivation(state, state.lastError?.contains("runtime bind failed") == true)
        XCTAssertEqual(try storage.readSubscriptionBody(id: subA.id), failedCandidate)

        try Data(subAYamlV2.utf8).write(to: storage.subscriptionFileURL(id: subA.id), options: .atomic)
        expectEqual(await state.startCore(), nil)
        let stoppedCandidate = subAYamlV2 + "\nslow-reload-trigger: true\n"
        subServer.setRoute("/subA", body: Data(stoppedCandidate.utf8))
        let interrupted = Task { await state.refreshSubscription(subA.id) }
        try await assertEventually(state.isCoreLifecycleBusy, attempts: 300, intervalMS: 10)
        expectEqual(await interrupted.value, .updated)
        await state.stopCore()
        XCTAssertFalse(state.coreState.isRunning)
        XCTAssertEqual(try storage.readSubscriptionBody(id: subA.id), stoppedCandidate)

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
        let scheduled = try await state.subscriptionScheduler.withSubscriptionLock(subD.id) {
            let idx = try XCTUnwrap(state.subscriptions.firstIndex { $0.id == subD.id })
            state.subscriptions[idx].autoUpdateEnabled = true
            state.subscriptions[idx].autoUpdateIntervalMinutes = 1
            state.subscriptions[idx].updatedAt = .distantPast
            let task = Task { await state.refreshSubscription(subD.id, trigger: .scheduled) }
            try await assertEventually(
                state.subscriptionScheduler.hasQueuedTransactionForTesting(subD.id), attempts: 200,
                intervalMS: 5)
            state.subscriptions[idx].autoUpdateEnabled = false
            return task
        }
        _ = await scheduled.value
        XCTAssertEqual(subServer.requestCount(for: "/subD"), 1)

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

        try await state.addLocalSubscription(name: "ExtLocal", yaml: subAYamlV1)
        let extLocal = try XCTUnwrap(state.subscriptions.first { $0.name == "ExtLocal" })
        _ = await state.selectSubscription(extLocal.id, showErrorToast: false)
        try await assertCoreActivation(state, state.coreState.runningInfo?.subscriptionID == extLocal.id)
        try Data(subAYamlV2.utf8).write(
            to: storage.subscriptionFileURL(id: extLocal.id), options: .atomic)
        expectEqual(await state.refreshSubscription(extLocal.id), .updated)
        try await assertCoreActivation(
            state,
            state.proxySession.groups.first { $0.name == "Proxy" }?
                .nodes.contains { $0.name == "SG-03" } == true)

        let localPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        try Data("rules: [".utf8).write(
            to: storage.subscriptionFileURL(id: extLocal.id), options: .atomic)
        expectEqual(await state.refreshSubscription(extLocal.id), .updated)
        try await assertCoreActivation(state, state.coreState.failureMessage != nil)
        XCTAssertNotEqual(Darwin.kill(localPID, 0), 0)
        expectEqual(await state.coreManager.session() == nil, true)
    }

    @MainActor
    func testLatencyConcurrencyPoolHotReloadAndScopedConnectionClosing() async throws {
        let state = AppState(storage: makeTempStorage())
        defer { Task { @MainActor in await state.shutdown() } }
        state.isPopoverVisible = true
        state.settings.controller.secret = "hr-secret"
        try await state.installMockCoreOnFreePorts(options: .init(scopedConnectionsMode: true))
        let controllerPort = state.settings.controller.port

        @discardableResult
        func mockAPI(_ control: [String: Any]? = nil) async throws -> [String: Any] {
            let path = control == nil ? "test-stats" : "test-hr-control"
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(controllerPort)/\(path)")!)
            req.setValue("Bearer hr-secret", forHTTPHeaderField: "Authorization")
            if let control {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: control)
            }
            let (data, _) = try await URLSession.shared.data(for: req)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func expectHotReload(closeConnections: Int) async throws {
            let stats = try await mockAPI()
            XCTAssertEqual(stats["reloadCount"] as? Int, 1)
            XCTAssertEqual(stats["deleteAllCount"] as? Int, closeConnections)
        }

        let subAYAML = MockMihomoBinary.subscription(nodes: (1...6).map { "Node-\($0)" })
        let subBYAML = MockMihomoBinary.subscription(nodes: ["US-01", "SG-02"])

        try await state.addLocalSubscription(name: "Sub-A", yaml: subAYAML)
        let subAID = try XCTUnwrap(state.subscriptions.first?.id)
        try await state.addLocalSubscription(name: "Sub-B", yaml: subBYAML)
        let bIdx = try XCTUnwrap(state.subscriptions.firstIndex { $0.name == "Sub-B" })
        let subBID = state.subscriptions[bIdx].id
        state.subscriptions[bIdx].selectedNodes["Proxy"] = "SG-02"
        state.selectedSubscriptionID = subAID
        state.saveData()

        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        state.settings.general.latencyConcurrency = 2
        state.settings.general.latencyTestURL = "http://cp.cloudflare.com/generate_204?holdMs=100"
        state.settings.general.latencyTimeoutMs = 3600
        expectEqual(await state.saveSettings(showErrorToast: false, showSavedToast: false), nil)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        let groupA = try XCTUnwrap(state.proxySession.groups.first { $0.name == "Proxy" })
        await state.proxySession.testGroupLatency(group: groupA)
        XCTAssertTrue(state.proxySession.testingProxies.isEmpty)
        let cappedStats = try await mockAPI()
        XCTAssertEqual(cappedStats["groupDelayCount"] as? Int, 0)
        XCTAssertEqual(cappedStats["delayCount"] as? Int, 6)
        XCTAssertEqual(cappedStats["peakDelayInFlight"] as? Int, 2)

        try await mockAPI(["reset": true])
        let active = await state.coreManager.session()
        let session = try XCTUnwrap(active)
        let wsTasks = [
            Task { for try await _ in session.streamTraffic() {} },
            Task { for try await _ in session.streamMemory() {} },
            Task { for try await _ in session.streamConnections() {} },
            Task { for try await _ in session.streamLogs(level: .warning) {} },
        ]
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
        let parallelStats = try await mockAPI()
        XCTAssertGreaterThanOrEqual((parallelStats["peakDelayInFlight"] as? Int) ?? 0, 16)

        state.settings.general.hotReloadOnSubscriptionSwitch = true
        for (target, close) in [(subBID, false), (subAID, true)] {
            try await mockAPI(["reset": true])
            state.settings.general.closeConnectionsOnHotReload = close
            expectEqual(
                await state.saveSettings(showErrorToast: false, showSavedToast: false), nil)
            expectEqual(await state.selectSubscription(target, showErrorToast: false), nil)
            try await assertCoreActivation(state, state.coreState.runningInfo?.subscriptionID == target)
            XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
            if target == subBID {
                XCTAssertEqual(state.proxySession.groups.first { $0.name == "Proxy" }?.selected, "SG-02")
            }
            try await expectHotReload(closeConnections: close ? 1 : 0)
        }

        try await mockAPI(["reset": true])
        let ovID = UUID()
        let (measurement, held) = try await holdMockRequest("delay", in: state.storage) {
            await state.proxySession.testLatency(proxy: "Node-1")
        }
        let staged = try await OverridesDraftModel.stageCommit(
            into: state, library: [OverrideDraftItem(id: ovID, name: "IPv6On")],
            editedYAMLByID: [ovID: "ipv6: true\n"], globalIDs: [ovID], candidateSettings: state.settings)
        XCTAssertTrue(staged.activeOverridesChanged)
        let syncErr = await state.saveSettings(
            forceCoreSync: staged.activeOverridesChanged, showErrorToast: false, showSavedToast: false)
        XCTAssertNil(syncErr)
        try await assertCoreActivation(state, state.coreState.runningInfo?.observedConfig.ipv6 == true)
        try FileManager.default.removeItem(at: held)
        try await measurement.value
        XCTAssertEqual(state.proxySession.groups.flatMap(\.nodes).first { $0.name == "Node-1" }?.delayMs, 38)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        try await expectHotReload(closeConnections: 0)

        try await mockAPI(["reset": true])
        state.settings.general.autoCloseConnections = true
        state.settings.general.autoCloseGroupConnectionsOnly = false
        await state.proxySession.selectProxy(group: "Proxy", proxy: "Node-2")
        await state.setMode(.global)
        expectEqual(try await mockAPI()["deleteAllCount"] as? Int, 2)

        try await mockAPI(["reset": true])
        state.settings.general.autoCloseGroupConnectionsOnly = true
        state.proxySession.triggerSelectProxy(group: "Proxy", proxy: "Node-3")
        for _ in 0..<40 {
            let s = try await mockAPI()
            if ((s["deletedIDs"] as? [String])?.count ?? 0) >= 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let statsGroupOnly = try await mockAPI()
        XCTAssertEqual(statsGroupOnly["deleteAllCount"] as? Int, 0)
        XCTAssertEqual(
            Set((statsGroupOnly["deletedIDs"] as? [String]) ?? []),
            Set(["conn-proxy-1", "conn-proxy-2"]))

        try await mockAPI(["failNextReload": true])
        expectEqual(await state.selectSubscription(subBID, showErrorToast: false), nil)
        try await assertCoreActivation(state, state.coreState.failureMessage != nil)
        XCTAssertEqual(state.selectedSubscriptionID, subBID)
        XCTAssertNotEqual(Darwin.kill(initialPID, 0), 0)
        expectEqual(await state.coreManager.session() == nil, true)
    }
}
