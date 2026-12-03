import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@testable import ClashYuerKit

final class UIVerificationAndBoundaryTests: XCTestCase {
    private typealias CYStorage = ClashYuerKit.AppStorage

    private func makeTempStorage() -> CYStorage {
        TestNet.makeTempStorage(for: self, prefix: "clashyuer-ui")
    }

    // MARK: - 1. MainMenu Shortcuts, Context Menu, Status Icon Spec & Window Activation Policy

    @MainActor
    func testMainMenuShortcutsContextMenuAndWindowActivationPolicy() async throws {
        let app = NSApplication.shared
        ClashYuerAppRunner.installMainMenu(on: app)
        let mainMenu = try XCTUnwrap(app.mainMenu)
        let keyEquivs = Set(mainMenu.items.flatMap { $0.submenu?.items ?? [] }.map(\.keyEquivalent))
        for key in ["q", "z", "x", "c", "v", "a", "w", "m"] {
            XCTAssertTrue(keyEquivs.contains(key), "Missing standard Cmd+\(key) menu item")
        }

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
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
        let runningNoTun = RunningCoreInfo(
            pid: 9999, engineID: "mihomo", installationID: UUID(), subscriptionID: UUID(),
            compiledSHA256: "abc", hotPatchBaseSHA256: "abc", version: "v1.19.34",
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 9090, secret: "s"),
            listeners: ListenerSettings(), tunEnabled: false, tunDeviceName: nil,
            autoDNSAllowed: false, tunDNSServers: [],
            observedConfig: CoreObservedConfig(
                mode: .rule, tunEnabled: false, allowLAN: false, ipv6: true, logLevel: .info, mixedPort: 7890,
                httpPort: 0, socksPort: 0))
        let runningTun = RunningCoreInfo(
            pid: 9999, engineID: "mihomo", installationID: UUID(), subscriptionID: UUID(),
            compiledSHA256: "abc", hotPatchBaseSHA256: "abc", version: "v1.19.34",
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 9090, secret: "s"),
            listeners: ListenerSettings(), tunEnabled: true, tunDeviceName: "utun1989",
            autoDNSAllowed: true, tunDNSServers: ["198.18.0.2"],
            observedConfig: CoreObservedConfig(
                mode: .rule, tunEnabled: true, allowLAN: false, ipv6: true, logLevel: .info, mixedPort: 7890,
                httpPort: 0, socksPort: 0))
        XCTAssertEqual(
            StatusItemContentView.iconSpec(coreState: .stopped, systemProxyEnabled: false).name,
            "ClashYuerStopped")
        XCTAssertEqual(
            StatusItemContentView.iconSpec(coreState: .running(runningNoTun), systemProxyEnabled: false).name,
            "ClashYuerIdle")
        XCTAssertEqual(
            StatusItemContentView.iconSpec(coreState: .running(runningNoTun), systemProxyEnabled: true).name,
            "ClashYuerRunning")
        XCTAssertEqual(
            StatusItemContentView.iconSpec(coreState: .running(runningTun), systemProxyEnabled: false).name,
            "ClashYuerTun")
        XCTAssertEqual(
            StatusItemContentView.iconSpec(coreState: .running(runningTun), systemProxyEnabled: true).name,
            "ClashYuerTunProxy")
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
        for _ in 0..<20 {
            if let f = controller.statusButtonWindowFrame, f.minY > 100 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        controller.togglePopover()
        XCTAssertTrue(controller.isPopoverShown)
        controller.presentWindowAfterMenuDismiss { $0.show(.subscriptions) }
        XCTAssertFalse(controller.isPopoverShown)
        XCTAssertFalse(controller.isPopoverContentMountedForTesting)
        try await Task.sleep(for: .milliseconds(40))
        func findScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }
        if let subsWin = wm.activeController(for: .subscriptions)?.window,
            let content = subsWin.contentView
        {
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            content.layoutSubtreeIfNeeded()
            let sv = try XCTUnwrap(findScrollView(in: content))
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
        var checkWeakSubsCtrl: (() -> FeatureWindowController?)?
        autoreleasepool {
            MainActor.assumeIsolated {
                weak let ctrl = wm.activeController(for: .subscriptions)
                XCTAssertEqual(ctrl?.window?.isVisible, true)
                checkWeakSubsCtrl = { ctrl }
                ctrl?.window?.close()
            }
        }
        for _ in 0..<15 {
            autoreleasepool { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        }
        XCTAssertNil(checkWeakSubsCtrl?(), "Closing FeatureWindow must deallocate FeatureWindowController")
        XCTAssertEqual(wm.effectiveActivationPolicy, .accessory)
    }

    // MARK: - 2. Built-In Policies Sorted to Bottom of Proxy Group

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

    // MARK: - 3. System Proxy / TUN Preflight Rollback & PAC Pre-Validation

    @MainActor
    func testSystemProxyAndTunPreflightRollbackAndPACPreValidation() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-net")
        try MockMihomoBinary.write(to: mockBin)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)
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
        try await state.savePACScript(customPAC)
        XCTAssertEqual(storage.readPACScript(), customPAC)

        do {
            try await state.savePACScript("function broken( {")
            XCTFail("Expected savePACScript to reject invalid JS BEFORE writing disk")
        } catch {
            XCTAssertEqual(storage.readPACScript(), customPAC)
        }
    }

    // MARK: - 4. Core .gz Download, Dedupe, Upgrade Rollback, Bootstrap & Port Hot Change

    @MainActor
    func testCoreDownloadDedupeUpgradeRollbackBootstrapAndPortHotChange() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()

        let goodBin = storage.rootURL.appendingPathComponent("src-v1")
        let badBin = storage.rootURL.appendingPathComponent("src-v2-bad")
        try MockMihomoBinary.write(to: goodBin, options: .init(version: "v1.19.34-v1"))
        try MockMihomoBinary.write(
            to: badBin, options: .init(version: "v1.19.35-bad", failValidateAlways: true))

        let gzData = try TestNet.gzipData(Data(contentsOf: goodBin))
        let gzSHA = CYStorage.sha256Hex(gzData)
        let badGzData = try TestNet.gzipData(Data(contentsOf: badBin))
        let badGzSHA = CYStorage.sha256Hex(badGzData)
        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        server.setRoute("/mihomo-v1.gz", body: gzData)
        server.setRoute("/mihomo-v2-bad.gz", body: badGzData)

        let (occupiedFD, occupiedPort) = try TestNet.openStalledLoopbackListener()
        var listenerClosed = false
        defer { if !listenerClosed { Darwin.close(occupiedFD) } }

        let state = AppState(storage: storage)
        state.settings.controller.port = occupiedPort
        state.settings.controller.secret = "secret-one"
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.addLocalSubscription(name: "Main", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")

        let asset = CoreReleaseAsset(
            id: "v1", name: "mihomo-v1.gz",
            downloadURL: server.url(for: "/mihomo-v1.gz"),
            expectedSize: Int64(gzData.count),
            expectedSHA256: gzSHA)
        let release = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.34-v1", repository: "MetaCubeX/mihomo", assets: [asset])
        let firstInstallStartErr = await state.coreUpgrader.installRelease(
            release, asset: asset, showErrorToast: false)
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
        await state.coreUpgrader.installRelease(release, asset: asset, showErrorToast: false)
        XCTAssertEqual(state.data.installations.count, 1, "Identical binary must deduplicate by SHA-256")
        XCTAssertTrue(state.coreState.isRunning)
        let pid1 = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // Newly downloaded broken v2 fails `-t`, keeps v1 running, rolls back selection, and cleans candidate
        let badAsset = CoreReleaseAsset(
            id: "v2-bad", name: "mihomo-v2-bad.gz",
            downloadURL: server.url(for: "/mihomo-v2-bad.gz"),
            expectedSize: Int64(badGzData.count),
            expectedSHA256: badGzSHA)
        let badRelease = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.35-bad", repository: "MetaCubeX/mihomo", assets: [badAsset])
        await state.coreUpgrader.installRelease(badRelease, asset: badAsset, showErrorToast: false)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pid1)
        XCTAssertEqual(state.data.selectedInstallationID, v1Install.id)
        XCTAssertEqual(state.data.installations.map(\.id), [v1Install.id])

        // Pre-existing v2 matched by SHA-256 fails `-t`, rolls back selection to v1, without deleting existing v2
        try await state.installTestCoreBinary(url: badBin)
        let v2Install = try XCTUnwrap(state.data.installations.first { $0.version == "v1.19.35-bad" })
        await state.coreUpgrader.installRelease(badRelease, asset: badAsset, showErrorToast: false)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pid1)
        XCTAssertEqual(state.data.selectedInstallationID, v1Install.id)
        XCTAssertTrue(state.data.installations.contains(where: { $0.id == v2Install.id }))

        // Hot-change controller port & secret -> live telemetry reconnects
        let port2 = try TestNet.freeLoopbackPort()
        state.settings.controller.port = port2
        state.settings.controller.secret = CYStorage.generateSecret()
        state.telemetry.traffic = .zero
        await state.saveSettingsAndSyncCore()
        XCTAssertEqual(state.coreState.runningInfo?.endpoint.port, port2)
        for _ in 0..<25 where state.telemetry.traffic.downloadBytesPerSec == 0 {
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertGreaterThan(state.telemetry.traffic.downloadBytesPerSec, 0)
        await state.shutdown()

        // Fresh bootstrap auto-starts persisted core + subscription
        let state2 = AppState(storage: storage)
        defer { Task { @MainActor in await state2.shutdown() } }
        await state2.bootstrap()
        XCTAssertTrue(state2.coreState.isRunning)
        await state2.shutdown()
    }

    // MARK: - 5. Table Hit-Testing, CodeEditor ARC Release & Reorder Controller

    @MainActor
    func testTableHitTestingAndCodeEditorLifecycleRegressions() throws {
        _ = NSApplication.shared

        final class TestRowCell: NSTableCellView {
            let staticLabel = NSTextField(labelWithString: "Connection Row")
            let closeButton = NSButton(frame: NSRect(x: 240, y: 6, width: 24, height: 24))
            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                staticLabel.frame = NSRect(x: 12, y: 8, width: 140, height: 18)
                addSubview(staticLabel)
                addSubview(closeButton)
            }
            required init?(coder: NSCoder) { fatalError() }
        }

        let cell = TestRowCell(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        XCTAssertFalse(ContextMenuTableView.isInteractiveSubcontrol(cell.staticLabel, inside: cell))
        XCTAssertTrue(ContextMenuTableView.isInteractiveSubcontrol(cell.closeButton, inside: cell))

        func findCodeEditor(in root: NSView) -> CodeEditorTextView? {
            if let sv = root as? NSScrollView, let tv = sv.documentView as? CodeEditorTextView {
                return tv
            }
            for sub in root.subviews {
                if let found = findCodeEditor(in: sub) { return found }
            }
            return nil
        }

        weak var weakEditor: CodeEditorTextView?
        weak var weakStorage: NSTextStorage?
        weak var weakUndo: UndoManager?
        autoreleasepool {
            MainActor.assumeIsolated {
                var textBuf = "mode: rule\nrules:\n  - MATCH,DIRECT\n"
                let binding = Binding(get: { textBuf }, set: { textBuf = $0 })
                let host = NSHostingView(
                    rootView: AnyView(NativeYAMLEditor(text: binding, syntax: .yaml, readOnly: false)))
                let hostWin = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                    styleMask: [.titled], backing: .buffered, defer: false)
                hostWin.isReleasedWhenClosed = false
                hostWin.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))

                if let tv = findCodeEditor(in: host) {
                    XCTAssertNil(tv.textLayoutManager, "Editor must initialize directly in TextKit 1")
                    XCTAssertEqual(tv.layoutManager?.allowsNonContiguousLayout, false)
                    tv.undoManager?.registerUndo(withTarget: tv) { $0.string = "undo" }
                    weakUndo = tv.undoManager
                    weakEditor = tv
                    weakStorage = tv.textStorage
                } else {
                    XCTFail("Expected mounted CodeEditorTextView")
                }
                SwiftUIHostLifecycle.tearDownWindowContent(of: hostWin)
                hostWin.close()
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

    // MARK: - 6. Overrides Draft Isolation, Pre-Validation, Atomic Rollback & Stop Convergence

    @MainActor
    func testOverridesDraftIsolationSaveRollbackAndStopConvergence() async throws {
        let draftInline = InlineOverrideDraftModel()
        draftInline.load("dns:\n  enable: true\n")
        XCTAssertFalse(draftInline.isDirty)
        draftInline.updateFromEditor("dns:\n  enable: false\n")
        XCTAssertTrue(draftInline.isDirty)

        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-ov-draft")
        try MockMihomoBinary.write(to: mockBin)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)

        let savedGlobalID = UUID()
        let savedSubRefID = UUID()
        _ = try await OverridesDraftModel.stageCommit(
            into: state,
            library: [
                OverrideDraftItem(id: savedGlobalID, name: "SavedGlobal"),
                OverrideDraftItem(id: savedSubRefID, name: "SavedSubRef"),
            ],
            editedYAMLByID: [
                savedGlobalID: "+rules:\n  - DOMAIN,saved-global.example,DIRECT\n",
                savedSubRefID: "+rules:\n  - DOMAIN,saved-sub.example,DIRECT\n",
            ],
            globalIDs: [savedGlobalID])
        state.coreOps.pendingValidatedCompile = nil

        try await state.addLocalSubscription(
            name: "LocalSub",
            yaml: """
                proxies:
                  - { name: HK-01, type: http, server: 127.0.0.1, port: 8080 }
                proxy-groups:
                  - { name: Proxy, type: select, proxies: [HK-01] }
                rules:
                  - MATCH,Proxy
                """,
            enabledOverrideIDs: [savedSubRefID])
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // 1. Draft edits stay isolated until staged
        let draft = OverridesDraftModel()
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
        state.settings = candidateSettings
        let combinedErr = await state.saveSettingsAndSyncCore(
            forceCoreSync: staged.activeOverridesChanged, showErrorToast: false, showSavedToast: false)
        state.coreOps.pendingValidatedCompile = nil
        XCTAssertNil(combinedErr)
        draft.markSaved(from: state)
        let previewAfterSave = await ConfigPreviewReader.readSubscriptionPreview(
            id: subID, state: state)
        XCTAssertTrue(previewAfterSave.compiledText.contains("committed-v2.example"))

        // 4. Runtime failure after staging rolls back deleted/edited overrides and subscription refs
        draft.deleteFromLibrary(savedSubRefID)
        draft.upsertOverride(
            id: savedGlobalID,
            name: "RuntimeFailGlobal",
            yaml: "runtime-fail-trigger: true\n+rules:\n  - DOMAIN,fail-runtime.example,DIRECT\n")
        let runtimeStaged = try await draft.stage(into: state)
        let runtimeErr = await state.syncRunningCoreIfNeeded(showErrorToast: false)
        state.coreOps.pendingValidatedCompile = nil
        XCTAssertNotNil(runtimeErr)
        await runtimeStaged.rollback()
        XCTAssertEqual(state.overrides.map(\.name), ["SavedGlobalV2", "SavedSubRef"])
        XCTAssertEqual(state.subscriptions.first?.enabledOverrideIDs, [savedSubRefID])
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("committed-v2.example"))

        // 5. Concurrent `stopCore()` during slow post-commit reload preserves pre-validated overrides & subscription YAML
        draft.markSaved(from: state)
        draft.upsertOverride(
            id: savedGlobalID,
            name: "KeepOnStop",
            yaml: "slow-reload-trigger: true\n+rules:\n  - DOMAIN,keep-stop.example,DIRECT\n")
        let stopStaged = try await draft.stage(into: state)
        let syncWhileStopTask = Task { @MainActor in
            await state.syncRunningCoreIfNeeded(showErrorToast: false)
        }
        for _ in 0..<100 where !state.isCoreLifecycleBusy {
            try await Task.sleep(for: .milliseconds(15))
        }
        await state.stopCore()
        let abortedSyncErr = await syncWhileStopTask.value
        if let err = abortedSyncErr, !err.isEmpty, err != CoreOperationCoordinator.abortedSyncError {
            await stopStaged.rollback()
        }
        XCTAssertEqual(state.coreState, .stopped)
        XCTAssertEqual(state.overrides.first { $0.id == savedGlobalID }?.name, "KeepOnStop")
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("keep-stop.example"))
    }

    // MARK: - 7. Connection Process Icons & Standalone Window Controller ARC Release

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
        autoreleasepool {
            wm.show(.subscriptions)
            wm.show(.core)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            if let subsCtrl = wm.activeController(for: .subscriptions),
                let coreCtrl = wm.activeController(for: .core)
            {
                XCTAssertEqual(subsCtrl.window?.title, "订阅管理")
                state.settings.general.language = .english
                wm.updateOpenWindowTitles()
                XCTAssertEqual(subsCtrl.window?.title, "Subscriptions")
                weakSubsController = subsCtrl
                weakCoreController = coreCtrl
                subsCtrl.window?.close()
                coreCtrl.window?.close()
            } else {
                XCTFail("Expected Subscriptions and Core window controllers")
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(weakSubsController)
        XCTAssertNil(weakCoreController)
    }

    // MARK: - 8. Popover Memory Zero-Frame Filter, Stale Traffic Expiry, Mode Rollback & Timeout Merge

    @MainActor
    func testPopoverMemoryWarmupStaleTrafficModeRollbackAndTimeoutMerge() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-popover-stability")
        try MockMihomoBinary.write(
            to: mockBin,
            options: .init(rejectDirectModePatch: true, warmupZeroMemoryFrame: true))

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        let ctrlPort = try TestNet.freeLoopbackPort()
        state.settings.controller.port = ctrlPort
        state.settings.controller.secret = "popover-stability-secret"
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)

        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(
            name: "StabilitySub",
            yaml: """
                mode: rule
                proxies:
                  - { name: HK-01, type: http, server: 127.0.0.1, port: 1 }
                proxy-groups:
                  - { name: Proxy, type: select, proxies: [HK-01] }
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        XCTAssertFalse(state.isPopoverVisible)

        for _ in 0..<30 where state.telemetry.memory.inUseBytes == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(state.telemetry.memory.inUseBytes, 88_290_304)
        for _ in 0..<20 where state.telemetry.isMemoryStreamActiveForTesting {
            try await Task.sleep(for: .milliseconds(50))
        }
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
            url: URL(string: "http://127.0.0.1:\(ctrlPort)/test-set-hk-delay")!)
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

    // MARK: - 9. Popover, Toast & Window Transient Memory Release + Unauthorized WS 401

    @MainActor
    func testPopoverToastAndWindowsReleaseTransientMemoryOnClose() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-release-check")
        try MockMihomoBinary.write(to: mockBin, options: .init(warmupZeroMemoryFrame: true))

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

        state.settings.controller.port = try TestNet.freeLoopbackPort()
        state.settings.controller.secret = "release-check-secret"
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(
            name: "ReleaseSub",
            yaml: """
                mode: rule
                proxies:
                  - { name: HK-01, type: http, server: 127.0.0.1, port: 1 }
                proxy-groups:
                  - { name: Proxy, type: select, proxies: [HK-01] }
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        XCTAssertTrue(state.proxySession.groups.isEmpty)

        for _ in 0..<20 {
            if let f = statusBar.statusButtonWindowFrame, f.minY > 100 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        statusBar.togglePopover()
        XCTAssertTrue(
            statusBar.isPopoverShown,
            "Popover must mount synchronously on the status-button click turn so macOS pins it to the clicked display"
        )
        for _ in 0..<25 where state.proxySession.groups.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(state.proxySession.groups.isEmpty)
        let firstPopoverID = try XCTUnwrap(statusBar.activePopoverIdentifierForTesting)

        statusBar.closePopover()
        XCTAssertFalse(statusBar.isPopoverContentMountedForTesting)
        XCTAssertTrue(state.proxySession.groups.isEmpty)

        // Rapid open -> immediate synchronous close must reset optimistic `isRefreshing` flag
        statusBar.togglePopover()
        XCTAssertTrue(state.proxySession.isRefreshing)
        statusBar.closePopover()
        XCTAssertFalse(
            state.proxySession.isRefreshing,
            "Closing popover before async refresh starts must reset isRefreshing"
        )

        for _ in 0..<4 {
            statusBar.togglePopover()
            XCTAssertTrue(statusBar.isPopoverShown)
            for _ in 0..<25 where state.proxySession.groups.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(statusBar.activePopoverIdentifierForTesting, firstPopoverID)
            statusBar.closePopover()
            XCTAssertTrue(state.proxySession.groups.isEmpty)
        }

        let badAuthSession = MihomoSession(
            endpoint: CoreControllerEndpoint(
                host: "127.0.0.1",
                port: state.settings.controller.port,
                secret: "wrong-secret"))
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
        for _ in 0..<20 where toastCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let toastWin = try XCTUnwrap(toastCtrl.panelWindow)
        XCTAssertFalse(toastWin.canBecomeKey)
        state.dismissToast()
        for _ in 0..<30 where toastCtrl.hasRetainedPanelHierarchyForTesting {
            try await Task.sleep(for: .milliseconds(25))
        }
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
