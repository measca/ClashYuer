import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@testable import ClashYuerKit

final class UIVerificationAndBoundaryTests: XCTestCase {
    private typealias CYStorage = ClashYuerKit.AppStorage

    @MainActor
    private func firstView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = firstView(type, in: child) { return match }
        }
        return nil
    }

    @MainActor
    func testMainMenuShortcutsContextMenuAndWindowActivationPolicy() async throws {
        let app = NSApplication.shared
        ClashYuerAppRunner.installMainMenu(on: app)
        let mainMenu = try XCTUnwrap(app.mainMenu)
        let keyEquivs = Set(mainMenu.items.flatMap { $0.submenu?.items ?? [] }.map(\.keyEquivalent))
        for key in ["q", "z", "x", "c", "v", "a", "w", "m"] {
            XCTAssertTrue(keyEquivs.contains(key), "Missing standard Cmd+\(key) menu item")
        }

        let state = AppState(storage: makeTempStorage())
        XCTAssertEqual(state.settings.tun.routeExclude, TunSettings.defaultRouteExclude)
        state.settings.general.language = .simplifiedChinese
        try await state.addLocalSubscription(name: "本地订阅 A", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        state.data.subscriptions.append(
            Subscription(name: "机场订阅 B", kind: .remote, url: URL(string: "https://example.com/sub.yaml")))
        state.saveData()

        let wm = WindowManager(state: state)
        let controller = StatusBarController(state: state, windows: wm, onQuit: {})
        defer { controller.shutdown() }

        let menuNoCoreZh = controller.buildContextMenu()
        XCTAssertEqual(
            menuNoCoreZh.items.filter { !$0.isSeparatorItem }.map(\.title),
            ["分流", "连接", "日志", "订阅", "设置", "复制终端代理命令", "清理缓存", "内核", "未安装内核", "退出"])
        XCTAssertEqual(menuNoCoreZh.items.first { $0.title == "未安装内核" }?.isEnabled, false)

        let mockCoreID = UUID()
        state.data.installations = [
            CoreInstallation(
                id: mockCoreID, engineID: ProductInfo.defaultEngineID, version: "v1.19.34",
                binaryPath: "/usr/bin/true", sha256: "00")
        ]
        state.data.selectedInstallationID = mockCoreID

        let menuStopped = controller.buildContextMenu()
        XCTAssertEqual(menuStopped.items.first { $0.title == "启动内核" }?.isEnabled, true)
        XCTAssertEqual(menuStopped.items.first { $0.title == "清理缓存" }?.isEnabled, false)

        state.settings.general.language = .english
        let menuEN = controller.buildContextMenu()
        XCTAssertEqual(
            menuEN.items.filter { !$0.isSeparatorItem }.map(\.title),
            [
                "Routing", "Connections", "Logs", "Subscriptions", "Settings", "Copy Terminal Proxy Command",
                "Clear Cache", "Core", "Start Core", "Quit",
            ])
        state.settings.general.language = .simplifiedChinese

        // 5-state monochrome icon spec + steady 1.0 alpha during `.starting`
        func running(tun: Bool) -> CoreRunState {
            .running(
                RunningCoreInfo(
                    pid: 9999, engineID: "mihomo", installationID: UUID(), subscriptionID: UUID(),
                    compiledSHA256: "abc", hotPatchBaseSHA256: "abc", version: "v1.19.34",
                    endpoint: .init(host: "127.0.0.1", port: 9090, secret: "s"),
                    listeners: ListenerSettings(), tunEnabled: tun, tunDeviceName: tun ? "utun1989" : nil,
                    autoDNSAllowed: tun, tunDNSServers: tun ? ["198.18.0.2"] : [],
                    observedConfig: .init(
                        mode: .rule, tunEnabled: tun, allowLAN: false, ipv6: true,
                        logLevel: .info, mixedPort: 7890, httpPort: 0, socksPort: 0)))
        }
        let iconCases: [(CoreRunState, Bool, String)] = [
            (.stopped, false, "ClashYuerStopped"),
            (running(tun: false), false, "ClashYuerIdle"),
            (running(tun: false), true, "ClashYuerRunning"),
            (running(tun: true), false, "ClashYuerTun"),
            (running(tun: true), true, "ClashYuerTunProxy"),
        ]
        for (core, proxy, name) in iconCases {
            XCTAssertEqual(
                StatusItemContentView.iconSpec(coreState: core, systemProxyEnabled: proxy).name, name)
        }
        let startingBoth = StatusItemContentView.iconSpec(
            coreState: .starting, systemProxyEnabled: true, tunEnabledFallback: true)
        XCTAssertEqual(startingBoth.name, "ClashYuerTunProxy")
        XCTAssertEqual(startingBoth.alpha, 1.0)

        let subMenu = SubscriptionMenuController().buildMenu(state: state)
        XCTAssertEqual(subMenu.items.count, 2)
        XCTAssertNotNil(subMenu.items.first?.view as? SubscriptionMenuItemView)

        // WindowManager activation policy safety (.accessory under xctest, .regular target while open)
        app.setActivationPolicy(.accessory)
        func requestedWindow() -> NSWindow? {
            app.isActive ? app.keyWindow : wm.takeRequestedFocusWindow()
        }
        wm.show(.settings)
        let settingsWin = try XCTUnwrap(wm.activeController(for: .settings)?.window)
        XCTAssertEqual(wm.effectiveActivationPolicy, .regular)
        XCTAssertEqual(app.activationPolicy(), .accessory)
        XCTAssertFalse(settingsWin.styleMask.contains(.resizable))
        XCTAssertIdentical(requestedWindow(), settingsWin)
        XCTAssertNil(wm.takeRequestedFocusWindow())

        wm.show(.routing)
        let routingCtrl = try XCTUnwrap(wm.activeController(for: .routing))
        XCTAssertIdentical(requestedWindow(), try XCTUnwrap(routingCtrl.window))
        routingCtrl.headerActions.setPinned(true)
        XCTAssertEqual(routingCtrl.window?.level, .floating)
        wm.show(.settings)
        XCTAssertIdentical(requestedWindow(), settingsWin)
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        settingsWin.beginSheet(sheet, completionHandler: nil)
        wm.show(.settings)
        XCTAssertIdentical(requestedWindow(), sheet)
        settingsWin.endSheet(sheet)
        settingsWin.close()
        XCTAssertEqual(wm.effectiveActivationPolicy, .regular)
        wm.show(.routing)
        routingCtrl.window?.close()
        XCTAssertNil(wm.takeRequestedFocusWindow())
        XCTAssertEqual(wm.effectiveActivationPolicy, .accessory)

        controller.install()
        XCTAssertEqual(controller.statusButtonAccessibilityLabelForTesting?.contains("ClashYuer"), true)
        for idx in 1...8 {
            try await state.addLocalSubscription(
                name: "Sub-\(idx)", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        }
        try await waitUntil(
            (controller.statusButtonWindowFrame?.minY ?? 0) > 100, attempts: 20, intervalMS: 40)
        controller.togglePopover()
        XCTAssertTrue(controller.isPopoverShown)
        controller.presentWindowAfterMenuDismiss { $0.show(.subscriptions) }
        XCTAssertFalse(controller.isPopoverShown)
        XCTAssertFalse(controller.isPopoverContentMountedForTesting)
        try await Task.sleep(for: .milliseconds(40))
        if let subsWin = wm.activeController(for: .subscriptions)?.window,
            let content = subsWin.contentView
        {
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            content.layoutSubtreeIfNeeded()
            let sv = try XCTUnwrap(firstView(NSScrollView.self, in: content))
            let svInWindow = sv.convert(sv.bounds, to: nil)
            XCTAssertLessThanOrEqual(
                svInWindow.maxY,
                subsWin.contentLayoutRect.height > 0
                    ? subsWin.frame.height - WindowTitleMetrics.height + 0.5
                    : 488.5,
                "Subscriptions ScrollView must stay strictly below the 52pt FeatureHeader to prevent top overflow"
            )
            XCTAssertGreaterThan(sv.documentView?.frame.height ?? 0, sv.contentSize.height)
        }
        weak var closedController: FeatureWindowController?
        autoreleasepool {
            closedController = wm.activeController(for: .subscriptions)
            XCTAssertEqual(closedController?.window?.isVisible, true)
            closedController?.window?.close()
        }
        for _ in 0..<15 {
            autoreleasepool { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        }
        XCTAssertNil(closedController, "Closing FeatureWindow must deallocate FeatureWindowController")
        XCTAssertEqual(wm.effectiveActivationPolicy, .accessory)
    }

    @MainActor
    func testBuiltInPoliciesSortedToBottomOfProxyGroup() async throws {
        let rawNodes: [ProxyNode] = [
            ProxyNode(name: "Yue.to | 悦通", type: "Selector"),
            ProxyNode(name: "DIRECT", type: "Direct"),
            ProxyNode(name: "REJECT", type: "Reject"),
            ProxyNode(name: "悦 · 🇭🇰 香港 2", type: "Vless", delayMs: 131),
            ProxyNode(name: "REJECT-DROP", type: "RejectDrop"),
            ProxyNode(name: "PASS", type: "Pass"),
        ]
        XCTAssertEqual(
            ProxyNode.placingBuiltInPoliciesAtBottom(rawNodes).map(\.name),
            ["Yue.to | 悦通", "悦 · 🇭🇰 香港 2", "DIRECT", "REJECT", "REJECT-DROP", "PASS"])

        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        let proxiesJSON = """
            {
              "proxies": {
                "GLOBAL": { "name": "GLOBAL", "type": "Selector", "now": "Telegram", "all": ["Telegram"] },
                "Telegram": { "name": "Telegram", "type": "Selector", "now": "HK-2", "all": ["DIRECT", "HK-2", "REJECT"] },
                "DIRECT": { "name": "DIRECT", "type": "Direct", "alive": true },
                "REJECT": { "name": "REJECT", "type": "Reject", "alive": true },
                "HK-2": { "name": "HK-2", "type": "Vless", "alive": true }
              }
            }
            """
        server.setRoute(
            "/proxies", body: Data(proxiesJSON.utf8), headers: ["Content-Type": "application/json"])
        let session = MihomoSession(
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: Int(server.port), secret: ""))
        defer { session.close() }
        let groups = try await session.proxyGroups()
        let telegram = try XCTUnwrap(groups.first { $0.name == "Telegram" })
        XCTAssertEqual(telegram.nodes.map(\.name), ["HK-2", "DIRECT", "REJECT"])
    }

    @MainActor
    func testSystemProxyAndTunPreflightRollbackAndPACPreValidation() async throws {
        let storage = makeTempStorage()
        let preferences = ClashYuerHelperTests.MockSCNetwork()
        let state = AppState(storage: storage, proxyPreferences: preferences)
        defer { Task { @MainActor in await state.shutdown() } }
        try await state.installMockCoreOnFreePorts()
        try await state.addLocalSubscription(name: "Base", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        await state.setSystemProxyEnabled(true)
        XCTAssertFalse(state.settings.systemProxy.enabled)
        XCTAssertNotNil(state.helperState.lastPrompt)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        state.helperState.lastPrompt = nil
        await state.setTunEnabled(true)
        XCTAssertFalse(state.settings.tunEnabled)
        XCTAssertNotNil(state.helperState.lastPrompt)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        let customPAC = """
            function FindProxyForURL(url, host) {
                if (isPlainHostName(host)) return "DIRECT";
                return "PROXY %proxy-host%:%mixed-port%";
            }
            """
        let pacDraft = PACScriptDraftModel()
        pacDraft.loadIfNeeded(from: storage)
        pacDraft.updateFromEditor(customPAC)
        let submittedPAC = pacDraft.currentScript
        let writePAC = Task { try await state.savePACScript(submittedPAC) }
        pacDraft.updateFromEditor(customPAC + "\n// newer draft")
        try await writePAC.value
        pacDraft.markSaved(submittedPAC)
        XCTAssertTrue(pacDraft.isDirty)
        XCTAssertTrue(pacDraft.currentScript.hasSuffix("// newer draft"))
        XCTAssertEqual(try storage.readPACScript(), customPAC)

        do {
            try await state.savePACScript("function broken( {")
            XCTFail("Expected savePACScript to reject invalid JS BEFORE writing disk")
        } catch {
            XCTAssertEqual(try storage.readPACScript(), customPAC)
        }
        var pac = state.settings
        pac.systemProxy.mode = .pac
        pac.systemProxy.enabled = true
        let saved = await state.saveSettingsAndSyncCore(applying: { $0 = pac })
        XCTAssertNil(saved)
        let previousURL = try XCTUnwrap(preferences.lastProxyFields?.pacURL)
        preferences.failSet = true
        var candidate = pac
        candidate.systemProxy.mode = .manual
        for port in [pac.proxy.listeners.mixed.number, try TestNet.freeLoopbackPort()] {
            candidate.proxy.listeners.mixed.number = port
            var staged: OverridesDraftModel.StagedCommit?
            if port != pac.proxy.listeners.mixed.number {
                let id = UUID()
                staged = try await OverridesDraftModel.stageCommit(
                    into: state,
                    library: [.init(id: id, name: "Port")],
                    editedYAMLByID: [id: "mixed-port: \(try TestNet.freeLoopbackPort())"],
                    globalIDs: [id], candidateSettings: candidate)
            }
            let error = await state.saveSettingsAndSyncCore(
                applying: { $0 = candidate }, forceCoreSync: staged != nil,
                pacScript: staged == nil ? nil : "function FindProxyForURL(url, host) { return 'DIRECT'; }"
            ) {
                do {
                    try await staged?.rollback()
                    return (nil, "login item rollback failed")
                } catch { return (error.localizedDescription, nil) }
            }
            XCTAssertTrue(error?.contains("login item rollback failed") == true)
            XCTAssertEqual(try storage.readPACScript(), customPAC)
            XCTAssertTrue(state.overrides.isEmpty)
            XCTAssertEqual(state.settings, pac)
            XCTAssertEqual(state.coreState.runningInfo?.listeners, pac.proxy.listeners)
            if port == pac.proxy.listeners.mixed.number {
                XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
            }
            let (script, _) = try await URLSession.shared.data(from: previousURL)
            XCTAssertTrue(
                String(decoding: script, as: UTF8.self).contains(
                    "127.0.0.1:\(pac.proxy.listeners.mixed.number)"))
            XCTAssertEqual(preferences.lastProxyFields?.pacURL, previousURL)
        }
        let runningPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        let original = try XCTUnwrap(state.selectedSubscription)
        let oldBody = try storage.readSubscriptionBody(id: original.id)
        let newBody = oldBody + "\nrules-for-stop-test: true\n"
        var edited = original
        edited.name = "Edited during stop"
        XCTAssertTrue(state.coreOps.tryAcquire())
        let edit = Task { try await state.updateSubscription(edited, localYAML: newBody) }
        try await waitUntil(state.selectedSubscription?.name == edited.name, attempts: 300, intervalMS: 10)
        XCTAssertEqual(state.selectedSubscription?.name, edited.name)
        preferences.failClearAttemptsRemaining = 1
        let stop = Task { await state.stopCore() }
        try await waitUntil(state.coreOps.stopRequested, attempts: 300, intervalMS: 10)
        state.coreOps.release()
        let failedStop = await stop.value
        do {
            try await edit.value
            XCTFail("Interrupted edit was not rolled back")
        } catch is CancellationError {}
        XCTAssertEqual(state.selectedSubscription, original)
        XCTAssertEqual(try storage.readSubscriptionBody(id: original.id), oldBody)
        let unconfirmed = state.tr("系统代理恢复待确认", "System proxy restoration is unconfirmed")
        XCTAssertTrue(try XCTUnwrap(failedStop).contains(unconfirmed))
        XCTAssertEqual(state.coreState.runningInfo?.pid, runningPID)
        XCTAssertEqual(Darwin.kill(runningPID, 0), 0)
        let (_, response) = try await URLSession.shared.data(from: previousURL)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        // A menu toggle queued behind a failed settings save must only commit its own change.
        XCTAssertTrue(state.coreOps.tryAcquire())
        let windowSave = Task {
            await state.saveSettingsAndSyncCore(
                applying: { $0.proxy.ipv6.toggle() }, fromSettingsWindow: true)
        }
        try await waitUntil(state.coreOps.settingsForBackgroundSaves != nil, attempts: 300, intervalMS: 10)
        XCTAssertNotEqual(state.settings.proxy.ipv6, pac.proxy.ipv6)
        let menuToggle = Task { await state.setSystemProxyEnabled(false) }
        let mode = Task { await state.setMode(.global) }
        try await waitUntil(state.coreOps.isSystemProxyInFlight, attempts: 300, intervalMS: 10)
        XCTAssertTrue(state.coreOps.isSystemProxyInFlight)
        state.coreOps.release()
        let failedWindowSave = await windowSave.value
        await menuToggle.value
        await mode.value
        XCTAssertNotNil(failedWindowSave)
        var expected = pac
        expected.systemProxy.enabled = false
        expected.mode = .global
        XCTAssertEqual(state.settings, expected)
        let live = try await state.coreManager.session()?.config()
        XCTAssertEqual(live?.mode, .global)
        XCTAssertEqual(storage.loadStateWithNotice().data.settings, expected)
        let stopped = await state.stopCore()
        XCTAssertNil(stopped)
        XCTAssertFalse(state.coreState.isRunning)
        XCTAssertFalse(preferences.hasProxyBackup)
    }

    @MainActor
    func testRejectedSettingsWritePreservesDraftAndMenuIntentUntilSuccessfulRetry() async throws {
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        let initial = await state.saveSettingsAndSyncCore(applying: { $0.tunEnabled = true })
        XCTAssertNil(initial)
        let draft = OverridesDraftModel()
        draft.loadIfNeeded(from: state)
        let id = UUID()
        draft.upsertOverride(id: id, name: "Inactive", yaml: "mode: direct")
        let staged = try await draft.stage(into: state)
        XCTAssertFalse(staged.activeOverridesChanged)
        let before = try Data(contentsOf: storage.stateFileURL)
        XCTAssertEqual(chflags(storage.stateFileURL.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(storage.stateFileURL.path, 0) }
        var menu: Task<Void, Never>?
        let failure = await state.saveSettingsAndSyncCore(
            applying: { _ in
                menu = Task { await state.setTunEnabled(false) }
            }, fromSettingsWindow: true
        ) {
            XCTAssertTrue(state.settings.tunEnabled)
            XCTAssertEqual(try? Data(contentsOf: storage.stateFileURL), before)
            XCTAssertEqual(chflags(storage.stateFileURL.path, 0), 0)
            do {
                try await staged.rollback()
                return (nil, nil)
            } catch { return (error.localizedDescription, nil) }
        }
        await menu?.value
        XCTAssertNotNil(failure)
        XCTAssertTrue(draft.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.overrideFileURL(id: id).path))
        let saved = storage.loadStateWithNotice().data
        XCTAssertTrue(saved.overrides.isEmpty)
        XCTAssertFalse(saved.settings.tunEnabled)

        try await state.installMockCoreOnFreePorts()
        try await state.addLocalSubscription(name: "Retry", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT")
        await state.startCore()
        defer { Task { @MainActor in await state.shutdown() } }
        let oldPort = try XCTUnwrap(state.coreState.runningInfo?.listeners.mixed.number)
        let newPort = try TestNet.freeLoopbackPort()
        var candidate = state.settings
        candidate.proxy.listeners.mixed.number = newPort
        draft.setGlobalIDs([id])
        for reject in [true, false] {
            XCTAssertEqual(chflags(storage.stateFileURL.path, reject ? UInt32(UF_IMMUTABLE) : 0), 0)
            let active = try await draft.stage(into: state, candidateSettings: candidate)
            let result = await state.saveSettingsAndSyncCore(
                applying: { $0 = candidate }, forceCoreSync: active.activeOverridesChanged,
                fromSettingsWindow: true
            ) {
                do {
                    try await active.rollback()
                    return (nil, nil)
                } catch { return (error.localizedDescription, nil) }
            }
            if reject {
                XCTAssertTrue(result?.contains("state.json") == true)
            } else {
                XCTAssertNil(result)
                draft.markSaved(active.editedYAML, from: state)
            }
            XCTAssertEqual(draft.isDirty, reject)
            let persisted = CYStorage(rootURL: storage.rootURL).loadStateWithNotice().data
            XCTAssertEqual(persisted.globalOverrideIDs, reject ? [] : [id])
            XCTAssertEqual(persisted.settings.proxy.listeners.mixed.number, reject ? oldPort : newPort)
            let observed = try await state.coreManager.session()?.config()
            XCTAssertEqual(observed?.mixedPort, persisted.settings.proxy.listeners.mixed.number)
            XCTAssertEqual(try? storage.readRequiredOverrideBody(id: id), reject ? nil : "mode: direct")
        }
    }

    @MainActor
    func testCoreDownloadDedupeUpgradeRollbackBootstrapAndPortHotChange() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()

        let goodBin = storage.rootURL.appendingPathComponent("src-v1")
        let badBin = storage.rootURL.appendingPathComponent("src-v2-bad")
        try MockMihomoBinary.write(to: goodBin, options: .init(version: "v1.19.34-v1"))
        try MockMihomoBinary.write(
            to: badBin, options: .init(version: "v1.19.35-bad", failValidateAlways: true))

        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        let state = AppState(storage: storage)
        @discardableResult
        func install(_ binary: URL, version: String) async throws -> String? {
            let data = try TestNet.gzipData(Data(contentsOf: binary))
            let name = "mihomo-\(version).gz"
            server.setRoute("/" + name, body: data)
            let asset = CoreReleaseAsset(
                id: version, name: name, downloadURL: server.url(for: "/" + name),
                expectedSize: Int64(data.count), expectedSHA256: CYStorage.sha256Hex(data))
            let release = CoreReleaseInfo(
                engineID: "mihomo", version: version, repository: "MetaCubeX/mihomo", assets: [asset])
            return await state.coreUpgrader.installRelease(release, asset: asset, showErrorToast: false)
        }

        let (occupiedFD, occupiedPort) = try TestNet.openStalledLoopbackListener()
        var listenerClosed = false
        defer { if !listenerClosed { Darwin.close(occupiedFD) } }

        state.settings.controller.port = occupiedPort
        state.settings.controller.secret = "secret-one"
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.addLocalSubscription(name: "Main", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")

        let firstInstallStartErr = try await install(goodBin, version: "v1.19.34-v1")
        XCTAssertNotNil(firstInstallStartErr, "Occupied controller port must fail auto-start")
        XCTAssertEqual(
            state.data.installations.count, 1,
            "First-time install must retain verified binary even when initial startCore fails")
        let v1Install = try XCTUnwrap(state.data.installations.first)
        XCTAssertEqual(state.data.selectedInstallationID, v1Install.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1Install.binaryPath))

        Darwin.close(occupiedFD)
        listenerClosed = true
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        try await install(goodBin, version: "v1.19.34-v1")
        XCTAssertEqual(state.data.installations.count, 1, "Identical binary must deduplicate by SHA-256")
        XCTAssertTrue(state.coreState.isRunning)
        let pid1 = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // Newly downloaded broken v2 fails `-t`, keeps v1 running, rolls back selection, and cleans candidate
        try await install(badBin, version: "v1.19.35-bad")
        XCTAssertEqual(state.coreState.runningInfo?.pid, pid1)
        XCTAssertEqual(state.data.selectedInstallationID, v1Install.id)
        XCTAssertEqual(state.data.installations.map(\.id), [v1Install.id])

        // Pre-existing v2 matched by SHA-256 fails `-t`, rolls back selection to v1, without deleting existing v2
        try await state.installTestCoreBinary(url: badBin)
        let v2Install = try XCTUnwrap(state.data.installations.first { $0.version == "v1.19.35-bad" })
        try await install(badBin, version: "v1.19.35-bad")
        XCTAssertEqual(state.coreState.runningInfo?.pid, pid1)
        XCTAssertEqual(state.data.selectedInstallationID, v1Install.id)
        XCTAssertTrue(state.data.installations.contains(where: { $0.id == v2Install.id }))

        try MockMihomoBinary.write(to: badBin, options: .init(version: "v3", failOnStart: true))
        let error = try await install(badBin, version: "v3")
        XCTAssertNotNil(error)
        XCTAssertEqual(state.coreState.runningInfo?.installationID, v1Install.id)
        let liveVersion = try await state.coreManager.session()?.version()
        XCTAssertEqual(liveVersion, "v1.19.34-v1")

        // Hot-change controller port & secret -> live telemetry reconnects
        let port2 = try TestNet.freeLoopbackPort()
        state.settings.controller.port = port2
        state.settings.controller.secret = CYStorage.generateSecret()
        state.telemetry.traffic = .zero
        await state.saveSettingsAndSyncCore()
        XCTAssertEqual(state.coreState.runningInfo?.endpoint.port, port2)
        try await waitUntil(state.telemetry.traffic.downloadBytesPerSec != 0, attempts: 25, intervalMS: 80)
        XCTAssertGreaterThan(state.telemetry.traffic.downloadBytesPerSec, 0)
        await state.shutdown()

        // Fresh bootstrap auto-starts persisted core + subscription
        let state2 = AppState(storage: storage)
        defer { Task { @MainActor in await state2.shutdown() } }
        await state2.bootstrap()
        XCTAssertTrue(state2.coreState.isRunning)
        await state2.shutdown()
    }

    @MainActor
    func testTableHitTestingAndCodeEditorLifecycleRegressions() throws {
        _ = NSApplication.shared

        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        let staticLabel = NSTextField(labelWithString: "Connection Row")
        staticLabel.frame = NSRect(x: 12, y: 8, width: 140, height: 18)
        let closeButton = NSButton(frame: NSRect(x: 240, y: 6, width: 24, height: 24))
        cell.addSubview(staticLabel)
        cell.addSubview(closeButton)
        XCTAssertFalse(ContextMenuTableView.isInteractiveSubcontrol(staticLabel, inside: cell))
        XCTAssertTrue(ContextMenuTableView.isInteractiveSubcontrol(closeButton, inside: cell))

        weak var weakEditor: CodeEditorTextView?
        weak var weakStorage: NSTextStorage?
        weak var weakUndo: UndoManager?
        try autoreleasepool {
            var textBuf = "mode: rule\nrules:\n  - MATCH,DIRECT\n"
            let binding = Binding(get: { textBuf }, set: { textBuf = $0 })
            let editor = NativeYAMLEditor(text: binding)
            let host = NSHostingView(rootView: AnyView(editor.disabled(false)))
            let hostWin = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                styleMask: [.titled], backing: .buffered, defer: false)
            hostWin.isReleasedWhenClosed = false
            hostWin.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))

            let tv = try XCTUnwrap(firstView(CodeEditorTextView.self, in: host))
            XCTAssertNil(tv.textLayoutManager, "Editor must initialize directly in TextKit 1")
            XCTAssertEqual(tv.layoutManager?.allowsNonContiguousLayout, false)
            tv.undoManager?.registerUndo(withTarget: tv) { $0.string = "undo" }
            weakUndo = tv.undoManager
            weakEditor = tv
            weakStorage = tv.textStorage
            for disabled in [true, false] {
                host.rootView = AnyView(editor.disabled(disabled))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(tv.isEditable, !disabled)
            }
        }
        for _ in 0..<24 where weakEditor != nil || weakStorage != nil || weakUndo != nil {
            autoreleasepool {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            }
        }
        XCTAssertNil(weakUndo)
        XCTAssertNil(weakStorage)
        XCTAssertNil(weakEditor)

        let reorder = LiveListReorderController<String>()
        reorder.updateDrag(id: "A", translationY: 72, rowPitch: 38, baseOrder: { ["A", "B", "C", "D"] })
        XCTAssertEqual(reorder.renderOrder(fallback: ["A", "B", "C", "D"]), ["A", "B", "C", "D"])
        var appliedOrder: [String]?
        reorder.endDrag(rowPitch: 38) { appliedOrder = $0 }
        reorder.finalizeSettleImmediately()
        XCTAssertEqual(appliedOrder, ["B", "C", "A", "D"])
    }

    @MainActor
    func testOverridesDraftIsolationSaveRollbackAndStopConvergence() async throws {
        let draftInline = InlineOverrideDraftModel()
        draftInline.load("dns:\n  enable: true\n")
        XCTAssertFalse(draftInline.isDirty)
        draftInline.updateFromEditor("dns:\n  enable: false\n")
        XCTAssertTrue(draftInline.isDirty)

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        try await state.installMockCoreOnFreePorts()

        let savedGlobalID = UUID()
        let savedSubRefID = UUID()
        let addedID = UUID()
        _ = try await OverridesDraftModel.stageCommit(
            into: state,
            library: [
                OverrideDraftItem(id: savedGlobalID, name: "SavedGlobal"),
                OverrideDraftItem(id: savedSubRefID, name: "SavedSubRef"),
                OverrideDraftItem(id: addedID, name: "Added"),
            ],
            editedYAMLByID: [
                savedGlobalID: "+rules:\n  - DOMAIN,saved-global.example,DIRECT\n",
                savedSubRefID: "+rules:\n  - DOMAIN,saved-sub.example,DIRECT\n",
                addedID: "+rules:\n  - DOMAIN,added.example,DIRECT\n",
            ],
            globalIDs: [savedGlobalID])
        state.coreOps.pendingValidatedCompile = nil

        try await state.addLocalSubscription(
            name: "LocalSub", yaml: MockMihomoBinary.subscription(nodes: ["HK-01"]),
            enabledOverrideIDs: [savedSubRefID])
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // 1. Draft edits stay isolated until staged
        let draft = OverridesDraftModel()
            SwiftUIHostLifecycle.tearDownWindowContent(of: hostWin)
            hostWin.close()
        draft.loadIfNeeded(from: state)
        XCTAssertFalse(draft.isDirty)
        let originalGlobalYAML = draft.yamlForEditing(id: savedGlobalID, storage: storage)
        draft.upsertOverride(
            id: savedGlobalID, name: "Edited", yaml: "+rules:\n  - DOMAIN,draft-only.example,DIRECT\n")
        XCTAssertTrue(draft.isDirty)
        let previewBeforeSave = await ConfigPreviewReader.readSubscriptionPreview(
            id: subID, state: state)
        XCTAssertTrue(previewBeforeSave.compiledText.contains("saved-global.example"))
        XCTAssertFalse(previewBeforeSave.compiledText.contains("draft-only.example"))
        draft.upsertOverride(id: savedGlobalID, name: "SavedGlobal", yaml: originalGlobalYAML)
        XCTAssertFalse(draft.isDirty)

        // 2. Pre-validation failure (`-t`) rejects BEFORE touching disk or restarting running core
        draft.upsertOverride(
            id: savedGlobalID,
            name: "BrokenGlobal",
            yaml: "invalid-trigger: true\n+rules:\n  - DOMAIN,broken.example,DIRECT\n")
        do {
            _ = try await draft.stage(into: state)
            XCTFail("Expected coreValidationFailed before touching disk")
        } catch let err as AppError {
            guard case .coreValidationFailed = err else {
                return XCTFail("Expected coreValidationFailed, got \(err)")
            }
        }
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("saved-global.example"))
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        // 3. Combined Settings + Override commit reloads core atomically
        draft.upsertOverride(
            id: savedGlobalID,
            name: "SavedGlobalV2",
            yaml: "+rules:\n  - DOMAIN,committed-v2.example,DIRECT\n")
        var candidateSettings = state.settings
        candidateSettings.general.appearance = .dark
        let staged = try await draft.stage(into: state, candidateSettings: candidateSettings)
        draft.upsertOverride(id: savedGlobalID, name: "SavedGlobal", yaml: originalGlobalYAML)
        state.settings = candidateSettings
        let combinedErr = await state.saveSettingsAndSyncCore(
            forceCoreSync: staged.activeOverridesChanged, showErrorToast: false, showSavedToast: false)
        state.coreOps.pendingValidatedCompile = nil
        XCTAssertNil(combinedErr)
        draft.markSaved(staged.editedYAML, from: state)
        XCTAssertTrue(draft.isDirty)
        XCTAssertEqual(draft.yamlForEditing(id: savedGlobalID, storage: storage), originalGlobalYAML)
        XCTAssertEqual(draft.library.first?.name, "SavedGlobal")
        draft.upsertOverride(
            id: savedGlobalID, name: "SavedGlobalV2", yaml: try XCTUnwrap(staged.editedYAML[savedGlobalID]))
        XCTAssertFalse(draft.isDirty)
        let previewAfterSave = await ConfigPreviewReader.readSubscriptionPreview(
            id: subID, state: state)
        XCTAssertTrue(previewAfterSave.compiledText.contains("committed-v2.example"))

        // 4. Runtime failure after staging rolls back deleted/edited overrides and subscription refs
        draft.deleteFromLibrary(savedSubRefID)
        draft.upsertOverride(
            id: savedGlobalID,
            name: "RuntimeFailGlobal",
            yaml: "runtime-fail-trigger: true\n+rules:\n  - DOMAIN,fail-runtime.example,DIRECT\n")
        let recovery = CoreRecoveryPoint(state: state)
        let runtimeStaged = try await draft.stage(into: state)
        let editorBase = try XCTUnwrap(state.selectedSubscription).enabledOverrideIDs
        let runtimeErr = await state.syncRunningCoreIfNeeded(showErrorToast: false)
        state.coreOps.pendingValidatedCompile = nil
        let originalError = try XCTUnwrap(runtimeErr)
        try await runtimeStaged.rollback()
        let reportedError = await recovery.recover(after: originalError, in: state)
        XCTAssertEqual(reportedError, originalError)
        XCTAssertEqual(state.coreState.runningInfo?.subscriptionID, subID)
        let restoredConfig = try await state.coreManager.session()?.config()
        XCTAssertEqual(restoredConfig?.mixedPort, state.settings.proxy.listeners.mixed.number)
        XCTAssertEqual(state.overrides.map(\.name), ["SavedGlobalV2", "SavedSubRef", "Added"])
        let preview = await ConfigPreviewReader.readSubscriptionPreview(
            id: subID, state: state,
            context: .init(bindingEdits: .init(original: editorBase, edited: [addedID])))
        XCTAssertTrue(preview.compiledText.contains("saved-sub.example"))
        XCTAssertTrue(preview.compiledText.contains("added.example"))
        XCTAssertEqual(state.subscriptions.first?.enabledOverrideIDs, [savedSubRefID])
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("committed-v2.example"))

        // 5. Concurrent `stopCore()` during slow post-commit reload preserves pre-validated overrides & subscription YAML
        draft.reset(from: state)
        draft.upsertOverride(
            id: savedGlobalID,
            name: "KeepOnStop",
            yaml: "slow-reload-trigger: true\n+rules:\n  - DOMAIN,keep-stop.example,DIRECT\n")
        let stopStaged = try await draft.stage(into: state)
        let syncWhileStopTask = Task { @MainActor in
            await state.syncRunningCoreIfNeeded(showErrorToast: false)
        }
        try await waitUntil(state.isCoreLifecycleBusy, attempts: 100, intervalMS: 15)
        await state.stopCore()
        let abortedSyncErr = await syncWhileStopTask.value
        if let err = abortedSyncErr, !err.isEmpty, err != CoreOperationCoordinator.abortedSyncError {
            try await stopStaged.rollback()
        }
        _ = await recovery.recover(after: originalError, in: state)
        XCTAssertEqual(state.coreState, .stopped)
        XCTAssertEqual(state.overrides.first { $0.id == savedGlobalID }?.name, "KeepOnStop")
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("keep-stop.example"))
    }

    @MainActor
    func testConnectionProcessIconsDecodingAndWindowRelease() async throws {
        _ = NSApplication.shared
        XCTAssertEqual(
            ConnectionProcessIconCache.enclosingAppBundlePath(
                for:
                    "/Applications/Google Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
            "/Applications/Google Chrome.app")
        XCTAssertNil(ConnectionProcessIconCache.enclosingAppBundlePath(for: "/usr/bin/curl"))
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(process: "curl", processPath: "/usr/bin/curl"),
            "terminal")

        let cache = ConnectionProcessIconCache()
        weak var weakIcon: NSImage?
        autoreleasepool {
            let v1 = cache.resolve(
                process: "Finder",
                processPath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")
            let v2 = cache.resolve(
                process: "FinderHelper",
                processPath:
                    "/System/Library/CoreServices/Finder.app/Contents/Helpers/FinderHelper.app/Contents/MacOS/FinderHelper"
            )
            if case .appIcon(let img1) = v1, case .appIcon(let img2) = v2 {
                XCTAssertTrue(img1 === img2)
                weakIcon = img1
            } else {
                XCTFail("Expected Finder.app icon")
            }
            cache.removeAll()
        }
        XCTAssertNil(weakIcon)

        let state = AppState(storage: makeTempStorage())
        let wm = WindowManager(state: state)
        weak var weakSubsController: FeatureWindowController?
        weak var weakCoreController: FeatureWindowController?
        try autoreleasepool {
            wm.show(.subscriptions)
            wm.show(.core)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            let subsCtrl = try XCTUnwrap(wm.activeController(for: .subscriptions))
            let coreCtrl = try XCTUnwrap(wm.activeController(for: .core))
            XCTAssertEqual(subsCtrl.window?.title, "订阅管理")
            state.settings.general.language = .english
            wm.updateOpenWindowTitles()
            XCTAssertEqual(subsCtrl.window?.title, "Subscriptions")
            weakSubsController = subsCtrl
            weakCoreController = coreCtrl
            subsCtrl.window?.close()
            coreCtrl.window?.close()
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(weakSubsController)
        XCTAssertNil(weakCoreController)
    }

    @MainActor
    func testPopoverMemoryWarmupStaleTrafficModeRollbackAndTimeoutMerge() async throws {
        let state = AppState(storage: makeTempStorage())
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.secret = "popover-stability-secret"

        try await state.installMockCoreOnFreePorts(
            options: .init(rejectDirectModePatch: true, warmupZeroMemoryFrame: true))
        try await state.addLocalSubscription(
            name: "StabilitySub",
            yaml: MockMihomoBinary.subscription(nodes: ["HK-01"]))
        await state.startCore()
        XCTAssertFalse(state.isPopoverVisible)

        try await waitUntil(state.telemetry.memory.inUseBytes != 0, attempts: 30, intervalMS: 50)
        XCTAssertEqual(state.telemetry.memory.inUseBytes, 88_290_304)
        try await waitUntil(!state.telemetry.isMemoryStreamActiveForTesting, attempts: 20, intervalMS: 50)
        XCTAssertFalse(state.telemetry.isMemoryStreamActiveForTesting)

        state.isPopoverVisible = true
        for _ in 0..<25 {
            XCTAssertGreaterThan(state.telemetry.memory.inUseBytes, 0)
            if state.telemetry.memory.inUseBytes == 89_128_960 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(state.telemetry.memory.inUseBytes, 89_128_960)
        state.isPopoverVisible = false

        state.settings.general.menuDisplay = .iconOnly
        let peakSample = TrafficSample(uploadBytesPerSec: 2_097_152, downloadBytesPerSec: 16_777_216)
        state.telemetry.ingestTrafficSample(peakSample)
        state.telemetry.markTrafficStreamPausedForTesting(at: .now - .seconds(5))
        state.isPopoverVisible = true
        XCTAssertEqual(state.telemetry.traffic, .zero)
        XCTAssertTrue(state.telemetry.trafficHistory.isEmpty)
        state.isPopoverVisible = false

        await state.setMode(.global)
        XCTAssertEqual(state.activeMode, .global)
        await state.setMode(.direct)
        XCTAssertEqual(state.activeMode, .global, "Failed mode patch must roll back activeMode")

        state.proxySession.patchNodeLatenciesBatch(["HK-01": nil])
        await state.proxySession.refresh()
        XCTAssertEqual(
            state.proxySession.groups.first { $0.name == "Proxy" }?.nodes.first { $0.name == "HK-01" }?
                .timedOut,
            true)

        var markAliveReq = URLRequest(
            url: URL(string: "http://127.0.0.1:\(state.settings.controller.port)/test-set-hk-delay")!)
        markAliveReq.httpMethod = "POST"
        markAliveReq.setValue("Bearer popover-stability-secret", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: markAliveReq)
        await state.proxySession.refresh()
        let refreshedHK = try XCTUnwrap(
            state.proxySession.groups.first { $0.name == "Proxy" }?.nodes.first { $0.name == "HK-01" })
        XCTAssertEqual(refreshedHK.delayMs, 48)
        XCTAssertFalse(refreshedHK.timedOut)

        await state.stopCore()
        XCTAssertFalse(state.proxySession.hasSessionTimedOutNodesForTesting)
    }

    @MainActor
    func testPopoverToastAndWindowsReleaseTransientMemoryOnClose() async throws {
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        let wm = WindowManager(state: state)
        let toastCtrl = FloatingToastController(state: state)
        let statusBar = StatusBarController(state: state, windows: wm, onQuit: {})
        toastCtrl.install()
        statusBar.install()
        defer {
            toastCtrl.shutdown()
            wm.closeAll(updateActivationPolicy: false)
            statusBar.shutdown()
        }

        state.settings.controller.secret = "release-check-secret"
        try await state.installMockCoreOnFreePorts(options: .init(warmupZeroMemoryFrame: true))
        try await state.addLocalSubscription(
            name: "ReleaseSub",
            yaml: MockMihomoBinary.subscription(nodes: ["HK-01"]))
        await state.startCore()
        XCTAssertTrue(state.proxySession.groups.isEmpty)

        try await waitUntil(
            (statusBar.statusButtonWindowFrame?.minY ?? 0) > 100, attempts: 20, intervalMS: 40)
        statusBar.togglePopover()
        XCTAssertTrue(
            statusBar.isPopoverShown,
            "Popover must mount synchronously on the status-button click turn so macOS pins it to the clicked display"
        )
        try await waitUntil(!state.proxySession.groups.isEmpty, attempts: 25, intervalMS: 20)
        XCTAssertFalse(state.proxySession.groups.isEmpty)
        let firstPopoverID = try XCTUnwrap(statusBar.activePopoverIdentifierForTesting)

        statusBar.closePopover()
        XCTAssertFalse(statusBar.isPopoverContentMountedForTesting)
        XCTAssertTrue(state.proxySession.groups.isEmpty)
        XCTAssertIdentical(statusBar.localPopoverEventHandler(escape), escape)
        statusBar.togglePopover()
        XCTAssertTrue(state.proxySession.isRefreshing)
        let escape = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53))
        XCTAssertNil(statusBar.localPopoverEventHandler(escape))
        XCTAssertFalse(state.proxySession.isRefreshing)

        for _ in 0..<4 {
            statusBar.togglePopover()
            XCTAssertTrue(statusBar.isPopoverShown)
            try await waitUntil(!state.proxySession.groups.isEmpty, attempts: 25, intervalMS: 20)
            XCTAssertEqual(statusBar.activePopoverIdentifierForTesting, firstPopoverID)
            statusBar.closePopover()
            XCTAssertTrue(state.proxySession.groups.isEmpty)
        }

        let badAuthSession = MihomoSession(
            endpoint: .init(host: "127.0.0.1", port: state.settings.controller.port, secret: "wrong-secret"))
        defer { badAuthSession.close() }
        do {
            for try await _ in badAuthSession.streamTraffic() {
                XCTFail("Unauthorized WebSocket handshake must not yield frames")
            }
            XCTFail("Expected HTTP 401 error from unauthorized WebSocket handshake")
        } catch {
            XCTAssertEqual((error as? AppError)?.httpStatusCode, 401)
        }

        state.showToast("Memory test toast", duration: .seconds(5))
        try await waitUntil(toastCtrl.panelWindow != nil, attempts: 20, intervalMS: 20)
        let toastWin = try XCTUnwrap(toastCtrl.panelWindow)
        XCTAssertFalse(toastWin.canBecomeKey)
        state.dismissToast()
        try await waitUntil(!toastCtrl.hasRetainedPanelHierarchyForTesting, attempts: 30, intervalMS: 25)
        XCTAssertFalse(toastCtrl.hasRetainedPanelHierarchyForTesting)

        ConfigPreviewReader.seedCachedProviderPathsForTesting(
            key: "stopped-test", paths: ["rule-providers|demo": storage.rootURL])
        wm.show(.core)
        try await Task.sleep(for: .milliseconds(40))
        wm.activeController(for: .core)?.close()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(ConfigPreviewReader.cachedProviderPathsCountForTesting, 0)

        await state.shutdown()
    }

}
