import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Observation
import XCTest

@testable import ClashYuerKit

final class ClashYuerCoreTests: XCTestCase {
    private func makeTempStorage() -> AppStorage {
        TestNet.makeTempStorage(for: self, prefix: "clashyuer-core")
    }

    // MARK: - 1. AppStorage Permissions, Corrupt Recovery, Lossy Decode & Inline Cleanup

    func testStorageSavePermissionsCorruptRecoveryAndInlineCleanup() throws {
        let storage = makeTempStorage()
        var state = storage.loadStateWithNotice().data
        XCTAssertFalse(state.settings.controller.secret.isEmpty)

        state.settings.proxy.listeners.mixed.number = 7899
        var sub = Subscription(name: "Test Sub", kind: .local)
        sub.selectedNodes = ["Proxy": "HK-01"]
        sub.inlineOverrideYAML = "mode: direct\n"
        state.subscriptions = [sub]
        state.selectedSubscriptionID = sub.id
        try storage.saveState(state)

        var stateV2 = state
        stateV2.settings.proxy.allowLAN = true
        try storage.saveState(stateV2)

        let statePerms =
            (try FileManager.default.attributesOfItem(atPath: storage.stateFileURL.path)[.posixPermissions]
            as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(statePerms & 0o777, 0o600)

        try storage.writeSubscriptionBody("mode: rule\n", id: sub.id)
        let subPerms =
            (try FileManager.default.attributesOfItem(
                atPath: storage.subscriptionFileURL(id: sub.id).path)[.posixPermissions] as? NSNumber)?
            .intValue ?? 0
        XCTAssertEqual(subPerms & 0o777, 0o600)

        let oid = UUID()
        try storage.writeOverrideBody("mode: rule\n", id: oid)
        let ovPerms =
            (try FileManager.default.attributesOfItem(
                atPath: storage.overrideFileURL(id: oid).path)[.posixPermissions] as? NSNumber)?
            .intValue ?? 0
        XCTAssertEqual(ovPerms & 0o777, 0o600)

        // Corrupt primary state.json -> preserves state.corrupt-*.json, recovers from .bak, and keeps .bak intact
        try Data("{corrupt-json-snapshot".utf8).write(to: storage.stateFileURL)
        let recovered = storage.loadStateWithNotice()
        XCTAssertNotNil(recovered.recoveryNotice)
        XCTAssertEqual(recovered.data.settings.proxy.listeners.mixed.number, 7899)
        try storage.saveState(recovered.data)
        let bakText = try String(
            contentsOf: storage.rootURL.appendingPathComponent("state.json.bak"), encoding: .utf8)
        XCTAssertFalse(bakText.contains("corrupt-json-snapshot"))

        // Async debounced save does not resurrect deleted subscription inline override file
        let inlineURL = storage.inlineOverrideFileURL(subscriptionID: sub.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inlineURL.path))
        storage.saveStateAsync(recovered.data)
        storage.deleteSubscriptionBody(id: sub.id)
        storage.flushPendingSavesSync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: inlineURL.path))

        // Transient POSIX read error latches suppressStateWrites to protect state.json
        if geteuid() != 0 {
            let protectedStorage = makeTempStorage()
            try protectedStorage.ensureDirectories()
            var seeded = PersistedData()
            seeded.subscriptions = [Subscription(name: "ProtectedSub", kind: .local)]
            try protectedStorage.saveState(seeded)
            try protectedStorage.saveState(seeded)
            let bakURL = protectedStorage.rootURL.appendingPathComponent("state.json.bak")
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o000], ofItemAtPath: protectedStorage.stateFileURL.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bakURL.path)
            _ = protectedStorage.loadStateWithNotice()
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: protectedStorage.stateFileURL.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bakURL.path)
            try protectedStorage.saveState(PersistedData())
            let reloaded = AppStorage(rootURL: protectedStorage.rootURL).loadStateWithNotice().data
            XCTAssertEqual(reloaded.subscriptions.map(\.name), ["ProtectedSub"])
        }
    }

    func testLegacyJSONUpgradeAndLossyDecode() throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let subID = UUID()
        let legacyJSON = """
            {
              "schemaVersion": 1,
              "deprecatedTopLevelField": "ignore-me",
              "settings": {
                "general": { "appearance": "future-neon-mode", "language": "en", "launchCoreOnAppOpen": false },
                "tun": { "stack": "mips" },
                "proxy": { "listeners": { "mixed": { "number": 7897, "enabled": true } } }
              },
              "subscriptions": [
                null,
                12345,
                { "id": "\(subID.uuidString)", "name": "Old Sub", "kind": "remote", "url": "https://example.com/sub.yaml", "fixedIntervalEnabled": true, "autoUpdateIntervalMinutes": 120 },
                { "broken": true }
              ],
              "selectedSubscriptionID": "\(subID.uuidString)"
            }
            """
        try Data(legacyJSON.utf8).write(to: storage.stateFileURL)
        let loaded = storage.loadStateWithNotice()
        XCTAssertNil(loaded.recoveryNotice)
        XCTAssertEqual(loaded.data.settings.general.appearance, .system)
        XCTAssertEqual(loaded.data.settings.general.language, .english)
        XCTAssertEqual(loaded.data.settings.tun.stack, .mixed)
        XCTAssertEqual(loaded.data.settings.proxy.listeners.mixed.number, 7897)
        XCTAssertEqual(loaded.data.subscriptions.count, 1)
        XCTAssertEqual(loaded.data.subscriptions.first?.effectiveAutoUpdateIntervalMinutes, 120)

        let cmd = HelperCommand.setSystemProxy(
            HelperProxyFields(
                http: .init(enabled: true, host: "127.0.0.1", port: 7890),
                bypass: ["localhost", "127.0.0.1"]))
        let decoded = try JSONDecoder().decode(HelperCommand.self, from: JSONEncoder().encode(cmd))
        if case .setSystemProxy(let fields) = decoded {
            XCTAssertEqual(fields.http.port, 7890)
        } else {
            XCTFail("Unexpected decoded command")
        }
    }

    // MARK: - 2. AppSettings Validation, Zero-Listener Safeguards & Terminal Commands

    @MainActor
    func testSettingsValidationZeroListenerSafeguardsAndTerminalCommands() async throws {
        XCTAssertNoThrow(try AppSettings().validate())
        XCTAssertEqual(ControllerSettings().allowedOrigins, [])

        var portCollision = AppSettings()
        portCollision.proxy.listeners.mixed = ListenerPort(number: 9090, enabled: true)
        portCollision.controller.port = 9090
        XCTAssertThrowsError(try portCollision.validate())

        var missingSecret = AppSettings()
        missingSecret.controller.allowLAN = true
        missingSecret.controller.secret = ""
        XCTAssertThrowsError(try missingSecret.validate())

        var badIPv6MTU = AppSettings()
        badIPv6MTU.proxy.ipv6 = true
        badIPv6MTU.tun.mtu = 1000
        XCTAssertThrowsError(try badIPv6MTU.validate())

        var badDevice = AppSettings()
        badDevice.tun.device = "utun32768"
        XCTAssertThrowsError(try badDevice.validate())

        var badExclude = AppSettings()
        badExclude.tun.routeExclude = ["not-a-cidr"]
        XCTAssertThrowsError(try badExclude.validate())

        var badBypass = AppSettings()
        badBypass.systemProxy.bypass = (0..<257).map { "host-\($0).local" }
        XCTAssertEqual(badBypass.collectValidationEntries().first?.fieldKey, "systemProxyBypass")

        var badLatency = AppSettings()
        badLatency.general.latencyConcurrency = 0
        XCTAssertThrowsError(try badLatency.validate())
        badLatency.general.latencyConcurrency = 24
        badLatency.general.latencyTestURL = "ftp://bad.example"
        XCTAssertThrowsError(try badLatency.validate())

        // Zero-listener safeguards
        let none = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: false))
        let storage = makeTempStorage()
        let netManager = SystemNetworkManager(storage: storage)
        do {
            try await netManager.applySystemProxy(
                settings: SystemProxySettings(mode: .manual, enabled: true), listeners: none)
            XCTFail("Expected manual system proxy to fail without listeners")
        } catch {}

        let state = AppState(storage: storage)
        state.settings.systemProxy.enabled = true
        state.settings.proxy.listeners = none
        await state.saveSettingsAndSyncCore()
        XCTAssertFalse(state.settings.systemProxy.enabled)

        // Terminal proxy commands & LAN IPv4 detection
        let mixed = ListenerSettings(mixed: .init(number: 7890, enabled: true))
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "127.0.0.1", shell: .fish),
            "set -gx https_proxy http://127.0.0.1:7890; set -gx http_proxy http://127.0.0.1:7890; set -gx all_proxy socks5://127.0.0.1:7890"
        )
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "192.168.1.23", shell: .powerShell),
            "$env:HTTP_PROXY=\"http://192.168.1.23:7890\"; $env:HTTPS_PROXY=\"http://192.168.1.23:7890\"; $env:ALL_PROXY=\"socks5://192.168.1.23:7890\""
        )
        XCTAssertTrue(AppSettings.isLANIPv4("192.168.1.100"))
        XCTAssertFalse(AppSettings.isLANIPv4("198.18.0.1"))
    }

    // MARK: - 3. SourceFetcher Headers, User-Agent, Proxy Dictionary & SSRF Guards

    func testSourceFetcherHeadersUserAgentAndSSRFGuards() {
        let usage = SourceFetcher.parseUsageHeader(
            "upload=1024; download=2048; total=1048576; expire=1893456000")
        XCTAssertEqual(usage?.uploadBytes, 1024)
        XCTAssertEqual(usage?.downloadBytes, 2048)
        XCTAssertNil(
            SourceFetcher.parseUsageHeader("upload=1e30; download=NaN; total=99999999999999999999999"))

        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("12"), 720)
        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("999999999999999999"), 43200)
        XCTAssertNil(SourceFetcher.parseWebsiteHeader("javascript:alert(1)"))
        XCTAssertEqual(
            SourceFetcher.parseSuggestedName(
                "attachment; filename=\"fallback.yaml\"; filename*=UTF-8''%E4%B8%AD%E6%96%87.YAML"),
            "中文")
        XCTAssertEqual(
            SourceFetcher.parseSuggestedName("attachment; filename=\"ClashPro.yaml\"; filename*=UTF-8''"),
            "ClashPro")

        XCTAssertEqual(SourceFetcher.defaultUserAgent(coreVersion: nil), "clash.meta/v1.19 (ClashYuer)")
        XCTAssertEqual(
            SourceFetcher.defaultUserAgent(coreVersion: "v1.19.34"), "clash.meta/v1.19.34 (ClashYuer)")
        XCTAssertEqual(
            SourceFetcher.extractHTTPErrorDetail(from: Data(#"{"detail":"token expired"}"#.utf8)),
            "token expired")
        XCTAssertNil(
            SourceFetcher.extractHTTPErrorDetail(from: Data("<!DOCTYPE html><html></html>".utf8)))

        let socksOnly = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: true))
        let dict = SourceFetcher.resolvedProxyDictionary(
            proxyRoute: .currentCore, runningListeners: socksOnly)
        XCTAssertEqual(dict[kCFNetworkProxiesSOCKSPort as String] as? Int, 7892)

        XCTAssertTrue(SourceFetcher.isStrictLoopbackHost("127.0.0.1"))
        XCTAssertFalse(SourceFetcher.isStrictLoopbackHost("192.168.1.1"))
        for blocked in [
            "localhost.", "127.1", "0177.0.0.1", "192.168.1.1", "198.18.0.2", "2002:7f00:0001::1",
        ] {
            XCTAssertTrue(SourceFetcher.isNonPublicHost(blocked), "Expected SSRF block on \(blocked)")
        }
        XCTAssertFalse(SourceFetcher.isNonPublicHost("example.com"))
    }

    // MARK: - 4. SubscriptionDisplay, L10n, SemVer & Core Helpers

    @MainActor
    func testDisplayFormattingLocalizationSemVerAndCoreHelpers() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let now = cal.date(
            from: DateComponents(year: 2026, month: 11, day: 26, hour: 12, minute: 0, second: 0))!
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-119), english: false, now: now, calendar: cal), "1分钟前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-(5 * 86_400 + 3600)), english: true, now: now, calendar: cal),
            "5d ago")
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 1, downloadBytes: 0, totalBytes: 500_000_000)), 99)
        let extremeUsage = SubscriptionUsage(uploadBytes: .max, downloadBytes: .max, totalBytes: .max)
        XCTAssertEqual(SubscriptionDisplay.clampedUsedBytes(for: extremeUsage), .max)
        XCTAssertEqual(L10n.formatBytes(2 * 1024 * 1024 * 1024 * 1024), "2.00 TB")

        for key in ["ui.noProxyGroups", "core.installFirst", "sources.selectFirst", "toast.dnsCleared"] {
            XCTAssertNotEqual(L10n.text(key, language: .simplifiedChinese), key)
            XCTAssertNotEqual(L10n.text(key, language: .english), key)
        }

        XCTAssertTrue(CoreVersionComparator.isVersion("v1.20.0-alpha.10", newerThan: "v1.20.0-alpha.2"))
        XCTAssertTrue(CoreVersionComparator.isVersion("v1.20.0", newerThan: "v1.20.0-rc.1"))
        XCTAssertFalse(CoreVersionComparator.isVersion("not-a-version", newerThan: "v1.19.0"))

        XCTAssertEqual(CoreManager.decodeWaitStatus(1 << 8), 1)
        XCTAssertEqual(CoreManager.decodeWaitStatus(SIGKILL), -Int32(SIGKILL))

        // CoreOperationCoordinator aborted sync detection
        let coordinator = CoreOperationCoordinator()
        XCTAssertTrue(coordinator.tryAcquire())
        let waiter = Task { @MainActor in
            await coordinator.enqueueAndAwaitSync(
                skipIfUnchanged: true, stopCurrentOnFailure: false, silent: false, showErrorToast: false)
        }
        await Task.yield()
        coordinator.release()
        let waiterErr = await waiter.value
        XCTAssertEqual(waiterErr, CoreOperationCoordinator.abortedSyncError)

        // CoreManager captures fatal error printed to STDOUT on startup exit
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let installID = UUID()
        let fakeCoreURL = storage.coreBinaryURL(engineID: "mihomo", id: installID)
        try Data(
            "#!/bin/sh\nif [ \"$1\" = \"-t\" ]; then exit 0; fi\necho \"FATA[0000] bind: address already in use\"\nexit 1\n"
                .utf8
        ).write(to: fakeCoreURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCoreURL.path)
        let manager = CoreManager(storage: storage)
        var settings = AppSettings()
        settings.controller.port = try TestNet.freeLoopbackPort()
        do {
            _ = try await manager.start(
                installation: CoreInstallation(
                    id: installID, engineID: "mihomo", version: "v1.19.0",
                    binaryPath: fakeCoreURL.path, sha256: "s"),
                subscription: Subscription(name: "StdoutCrash", kind: .local),
                subscriptionYAML: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n",
                overrideYAMLs: [],
                settings: settings)
            XCTFail("Expected startup failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("address already in use"))
        }
    }

    // MARK: - 5. TelemetryStore, Observation Isolation, Preview, Icons & Toast/Editor Helpers

    @MainActor
    func testTelemetryObservationIsolationLivePreviewIconsAndUIHelpers() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let state = AppState(storage: storage)

        // 1. Fine-grained @Observable isolation & idle telemetry deduplication
        final class Flag: @unchecked Sendable { var fired = false }
        let langFlag = Flag()
        _ = withObservationTracking {
            state.language
        } onChange: {
            langFlag.fired = true
        }
        state.subscriptions.append(Subscription(name: "Sub-1", kind: .local))
        XCTAssertFalse(langFlag.fired)

        let coreStateFlag = Flag()
        _ = withObservationTracking {
            state.coreState
        } onChange: {
            coreStateFlag.fired = true
        }
        state.proxySession.groups = [ProxyGroup(name: "Proxy", type: "Selector", nodes: [])]
        state.coreUpgrader.latestRelease = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.20.0", repository: "MetaCubeX/mihomo", assets: [])
        XCTAssertFalse(
            coreStateFlag.fired,
            "ProxySessionStore and CoreUpgradeController mutations must stay isolated from AppState observers"
        )

        for _ in 0..<40 { state.telemetry.ingestTrafficSample(.zero) }
        let idleTraffic = Flag()
        _ = withObservationTracking {
            state.telemetry.traffic
        } onChange: {
            idleTraffic.fired = true
        }
        state.telemetry.ingestTrafficSample(.zero)
        XCTAssertFalse(idleTraffic.fired)

        state.telemetry.ingestMemorySample(MemorySample(inUseBytes: 20 * 1024 * 1024, limitBytes: nil))
        let idleMem = Flag()
        _ = withObservationTracking {
            state.telemetry.memory
        } onChange: {
            idleMem.fired = true
        }
        state.telemetry.ingestMemorySample(MemorySample(inUseBytes: 20 * 1024 * 1024 + 4096, limitBytes: nil))
        XCTAssertFalse(idleMem.fired)

        // 2. LogRingBuffer partial-fill reset safety & TelemetryStore log throttling / clear generation
        var ring = LogRingBuffer<Int>(capacity: 32)
        for v in 1...5 { ring.append(v) }
        ring.removeAll()
        for _ in 0..<40 {
            ring.append(0)
            XCTAssertTrue(ring.allSatisfy { $0 == 0 })
        }
        XCTAssertEqual(ring.count, 32)

        let telemetry = TelemetryStore()
        telemetry.isLogsWindowOpen = true
        for i in 0..<260 { telemetry.appendLog(.info, "entry-\(i)", source: "app", storage: storage) }
        telemetry.isLogsWindowOpen = false
        XCTAssertEqual(telemetry.effectiveLogStreamLevel(configuredLevel: .info, isRunning: true), .warning)
        telemetry.trimLogsWhenWindowClosed(keepCount: 200)
        XCTAssertEqual(telemetry.logs.count, 200)
        telemetry.appendLog(.info, "queued-core-log", source: "core", storage: storage)
        telemetry.clearDisplayedLogs()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(telemetry.logs.isEmpty)

        // 3. Bounded provider read & live unsaved draft ConfigPreviewReader
        let binURL = storage.runtimeDir.appendingPathComponent("sample.bin")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00]).write(to: binURL)
        XCTAssertEqual(
            ConfigPreviewReader.loadBoundedProviderContent(
                url: binURL, format: nil, maxBytes: 1024, english: true)?
                .isMonospaced,
            false)

        state.subscriptions.removeAll()
        try await state.addLocalSubscription(
            name: "PreviewSub",
            yaml: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n")
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        let draftGlobalID = UUID()
        var draftSettings = state.settings
        draftSettings.controller.secret = "draft-secret-999"
        let livePreview = await ConfigPreviewReader.readSubscriptionPreview(
            id: subID,
            state: state,
            context: SubscriptionPreviewContext(
                inlineOverrideYAML: "+rules:\n  - DOMAIN,inline.example,DIRECT\n",
                overrideLibrary: [draftGlobalID: "dns:\n  enable: true\n"],
                globalOverrideIDs: [draftGlobalID],
                settings: draftSettings))
        XCTAssertTrue(livePreview.compiledText.contains("draft-secret-999"))
        XCTAssertTrue(livePreview.compiledText.contains("DOMAIN,inline.example,DIRECT"))

        // 4. GroupIconCache PNG downsampling & SVG rasterization + StatusItem template image cache
        let bigRep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let pngData = try XCTUnwrap(bigRep.representation(using: .png, properties: [:]))
        let (thumb, decodedBytes) = try XCTUnwrap(
            GroupIconCache.decodeDownsampledIcon(pngData, maxPixelSize: 32))
        XCTAssertLessThanOrEqual(thumb.size.width, 32)
        XCTAssertLessThanOrEqual(decodedBytes, 32 * 32 * 8)
        let svgData = Data(
            #"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><circle cx="32" cy="32" r="28"/></svg>"#
                .utf8)
        XCTAssertNotNil(GroupIconCache.decodeDownsampledIcon(svgData, maxPixelSize: 32))

        let t1 = StatusItemContentView.makeTemplateStatusImage(
            style: .iconAndSpeed, spec: ("ClashYuerRunning", 1.0), upText: "1 KB/s", downText: "2 MB/s")
        let t2 = StatusItemContentView.makeTemplateStatusImage(
            style: .iconAndSpeed, spec: ("ClashYuerRunning", 1.0), upText: "1 KB/s", downText: "2 MB/s")
        XCTAssertTrue(t1.isTemplate)
        XCTAssertTrue(t1 === t2)

        // 5. FloatingToastController Notch-safe target frame & reportError toast isolation
        state.reportError(AppError.coreProcessFailed("Settings local error"), showToast: false)
        XCTAssertNil(state.activeToast)
        let screenRect = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let fullScreenFrame = FloatingToastController.targetPanelFrame(
            panelSize: NSSize(width: 260, height: 72),
            screenFrame: screenRect, visibleFrame: screenRect, topSafeInset: 38)
        XCTAssertEqual(
            fullScreenFrame.maxY - FloatingToastMetrics.topShadowPad,
            screenRect.maxY - 38 - FloatingToastMetrics.topMarginBelowMenuBar,
            accuracy: 1.0)

        // 6. CodeEditorTextView programmatic replacement clears UndoManager & respects IME marked text
        let editor = CodeEditorTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        editor.allowsUndo = true
        editor.string = String(repeating: "a", count: 80)
        editor.setSelectedRange(NSRange(location: 6, length: 40))
        NativeYAMLEditor.applyProgrammaticText("hello🔥world", to: editor)
        XCTAssertEqual(editor.selectedRange().location, 5)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
        var escCount = 0
        editor.onEscape = { escCount += 1 }
        editor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.selectedRange())
        editor.cancelOperation(nil)
        XCTAssertEqual(escCount, 0)
        editor.unmarkText()
        editor.cancelOperation(nil)
        XCTAssertEqual(escCount, 1)

        // 7. Scheduler parks on zero auto-update subs, enforces 5m -> 15m -> 60m backoff, & resets on success
        state.startSubscriptionScheduler()
        XCTAssertFalse(state.subscriptionScheduler.isScheduledForTesting)
        let sched = SubscriptionScheduler()
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let dueSub = Subscription(
            name: "Auto", kind: .remote, url: URL(string: "https://example.invalid/s"),
            autoUpdateEnabled: true, autoUpdateIntervalMinutes: 1,
            updatedAt: baseNow.addingTimeInterval(-600))
        XCTAssertNil(sched.nextDueDate(for: Subscription(name: "Manual", kind: .local)))
        sched.recordFailure(id: dueSub.id, now: baseNow)
        XCTAssertEqual(sched.nextDueDate(for: dueSub), baseNow.addingTimeInterval(5 * 60))
        sched.recordFailure(id: dueSub.id, now: baseNow)
        XCTAssertEqual(sched.nextDueDate(for: dueSub), baseNow.addingTimeInterval(15 * 60))
        sched.recordFailure(id: dueSub.id, now: baseNow)
        XCTAssertEqual(sched.nextDueDate(for: dueSub), baseNow.addingTimeInterval(60 * 60))
        sched.recordSuccess(id: dueSub.id)
        XCTAssertEqual(sched.nextDueDate(for: dueSub), dueSub.updatedAt.addingTimeInterval(60))

        // 8. ConfigPreviewReader rejects path-traversal provider paths & handles missing subscription IDs
        try "rule-providers:\n  escape:\n    path: ../../etc/passwd\n".write(
            to: storage.runtimeConfigURL, atomically: true, encoding: .utf8)
        let traversalProvider = ProviderInfo(
            name: "escape", kind: .rule, vehicleType: "File", format: "yaml", count: 1, updatedAt: nil)
        let hasEscaped = await ConfigPreviewReader.hasProviderFile(
            for: traversalProvider, storage: storage, runningInfo: nil)
        XCTAssertFalse(hasEscaped)
        let missingSubPreview = await ConfigPreviewReader.readSubscriptionPreview(id: UUID(), state: state)
        XCTAssertTrue(
            missingSubPreview.compiledText.contains("not found")
                || missingSubPreview.compiledText.contains("未找到"))
    }

    // MARK: - 10. Standalone Native NSAlert & Zero Toast Flash on TUN Conflict

    @MainActor
    func testStandaloneNativeNSAlertLifecycleAndZeroToastFlashOnTunFailure() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-tun-conflict")
        try MockMihomoBinary.write(to: mockBin, options: .init(failTunValidateWithConflict: true))

        let state = AppState(storage: storage)
        state.settings.general.language = .simplifiedChinese
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        state.helperState.testingReadyOverride = true

        let promptCtrl = HelperPromptController(state: state)
        promptCtrl.install()
        defer {
            promptCtrl.shutdown()
            Task { @MainActor in await state.shutdown() }
        }

        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(name: "TunSub", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        state.dismissToast()
        let toastIDBeforeTun = state.activeToast?.id

        await state.setTunEnabled(true)
        XCTAssertEqual(state.activeToast?.id, toastIDBeforeTun)
        XCTAssertFalse(state.settings.tunEnabled)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        for _ in 0..<20 where promptCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        let alert = try XCTUnwrap(promptCtrl.presentedAlertForTesting)
        alert.buttons.first?.performClick(nil)
        XCTAssertNil(promptCtrl.panelWindow)
    }

    // MARK: - 11. Subscription Refresh Zero-Flicker Invariants

    @MainActor
    func testSubscriptionRefreshZeroFlickerInvariants() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let validateLogURL = storage.rootURL.appendingPathComponent("validate-count.log")
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-flicker")
        try MockMihomoBinary.write(to: mockBin, options: .init(validateLogURL: validateLogURL))

        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        let yamlV1 = """
            mode: rule
            proxies:
              - { name: HK-01, type: http, server: 127.0.0.1, port: 1 }
              - { name: JP-02, type: http, server: 127.0.0.1, port: 2 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [HK-01, JP-02] }
            rules:
              - MATCH,Proxy
            """
        server.setRoute(
            "/sub.yaml",
            body: Data(yamlV1.utf8),
            headers: ["Subscription-Userinfo": "upload=100; download=200; total=10000"])

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)
        try await state.addRemoteSubscription(
            name: "ZeroFlickerSub", url: server.url(for: "/sub.yaml"), proxyRoute: .direct)
        let subID = try XCTUnwrap(state.subscriptions.first?.id)

        state.isPopoverVisible = true
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        await state.proxySession.selectProxy(group: "Proxy", proxy: "JP-02")

        try? FileManager.default.removeItem(at: validateLogURL)
        server.setRoute(
            "/sub.yaml",
            body: Data(yamlV1.utf8),
            headers: ["Subscription-Userinfo": "upload=512; download=1024; total=10000"])

        @MainActor
        final class RefreshFlickerProbe {
            let state: AppState
            var active = true
            var busyEverBecameTrue = false
            var sawZeroMemoryDuringRestart = false
            var sawEmptyWaveformDuringRestart = false
            var observedProxySelections: [String] = []
            init(state: AppState) { self.state = state }

            func observeBusy() {
                guard active else { return }
                if state.isCoreLifecycleBusy { busyEverBecameTrue = true }
                withObservationTracking {
                    _ = state.isCoreLifecycleBusy
                } onChange: { [weak self] in
                    Task { @MainActor [weak self] in self?.observeBusy() }
                }
            }

            func observeRestartStability() {
                guard active else { return }
                if state.isCoreVisuallyActive {
                    if state.telemetry.memory.inUseBytes == 0 { sawZeroMemoryDuringRestart = true }
                    if state.telemetry.trafficHistory.isEmpty { sawEmptyWaveformDuringRestart = true }
                }
                if let sel = state.proxySession.groups.first(where: { $0.name == "Proxy" })?.selected {
                    observedProxySelections.append(sel)
                }
                withObservationTracking {
                    _ = state.coreState
                    _ = state.telemetry.memory
                    _ = state.telemetry.trafficHistory
                    _ = state.proxySession.groups
                } onChange: { [weak self] in
                    Task { @MainActor [weak self] in self?.observeRestartStability() }
                }
            }
        }

        let probe = RefreshFlickerProbe(state: state)
        probe.observeBusy()

        let unchangedErr = await state.refreshSubscription(
            subID, notifyError: false, showErrorToast: false, showSuccessToast: false)
        await Task.yield()
        XCTAssertNil(unchangedErr)
        XCTAssertFalse(probe.busyEverBecameTrue)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: validateLogURL.path))

        state.telemetry.memory = MemorySample(inUseBytes: 70_000_000, limitBytes: nil)
        state.telemetry.ingestTrafficSample(TrafficSample(uploadBytesPerSec: 1024, downloadBytesPerSec: 4096))
        probe.observeRestartStability()

        let yamlV2 = """
            mode: rule
            proxies:
              - { name: HK-01, type: http, server: 127.0.0.1, port: 1 }
              - { name: JP-02, type: http, server: 127.0.0.1, port: 2 }
              - { name: SG-03, type: http, server: 127.0.0.1, port: 3 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [HK-01, JP-02, SG-03] }
            rules:
              - MATCH,Proxy
            """
        server.setRoute("/sub.yaml", body: Data(yamlV2.utf8))

        let changedErr = await state.refreshSubscription(
            subID, notifyError: false, showErrorToast: false, showSuccessToast: false)
        await Task.yield()
        probe.active = false
        XCTAssertNil(changedErr)
        XCTAssertNotEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertFalse(probe.sawZeroMemoryDuringRestart)
        XCTAssertFalse(probe.sawEmptyWaveformDuringRestart)
        XCTAssertFalse(probe.observedProxySelections.contains("HK-01"))
        XCTAssertEqual(state.proxySession.groups.first { $0.name == "Proxy" }?.selected, "JP-02")
    }
}
