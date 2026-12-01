import AppKit
import Darwin
import Foundation
import Network
import SwiftUI
import XCTest

@testable import ClashYuerKit

final class UIVerificationAndBoundaryTests: XCTestCase {
    private typealias CYStorage = ClashYuerKit.AppStorage

    private func makeTempStorage() -> CYStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-ui-e2e-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return CYStorage(rootURL: dir)
    }

    private func freeLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AppError.network("socket failed") }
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
        guard rc == 0 else { throw AppError.network("bind failed") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    // MARK: - 1. MainMenu Shortcuts (Cmd+C/V/X/A/Z/W/Q) & Right-Click Context Menu

    @MainActor
    func testMainMenuShortcutsAndRightClickContextMenu() async throws {
        let app = NSApplication.shared
        ClashYuerAppRunner.installMainMenu(on: app)
        let mainMenu = try XCTUnwrap(app.mainMenu)
        XCTAssertGreaterThanOrEqual(mainMenu.items.count, 3)

        let allItems = mainMenu.items.flatMap { $0.submenu?.items ?? [] }
        let keyEquivs = Set(allItems.map(\.keyEquivalent))
        for key in ["q", "z", "x", "c", "v", "a", "w", "m"] {
            XCTAssertTrue(keyEquivs.contains(key), "Missing standard Cmd+\(key) menu item")
        }

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        XCTAssertEqual(
            state.tunSettings.routeExclude,
            TunSettings.defaultRouteExclude,
            "Fresh state without state.json must populate TUN excluded route presets by default"
        )
        state.settings.general.language = .simplifiedChinese
        try await state.addLocalSubscription(name: "本地订阅 A", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        let subA = try XCTUnwrap(state.data.subscriptions.first)

        let subRemote = Subscription(
            name: "机场订阅 B",
            kind: .remote,
            url: URL(string: "https://example.com/sub.yaml"))
        state.data.subscriptions.append(subRemote)
        state.saveData()

        let wm = WindowManager(state: state)
        let controller = StatusBarController(state: state, windows: wm, onQuit: {})

        // No-core state -> status item shows "未安装内核" / "No Core Installed" (disabled)
        let menuNoCoreZh = controller.buildContextMenu()
        XCTAssertFalse(menuNoCoreZh.autoenablesItems)
        XCTAssertEqual(
            menuNoCoreZh.items.filter { !$0.isSeparatorItem }.map(\.title),
            ["分流", "连接", "日志", "订阅", "设置", "复制终端代理命令", "清理缓存", "内核", "未安装内核", "退出"])
        let noCoreItemZh = try XCTUnwrap(menuNoCoreZh.items.first { $0.title == "未安装内核" })
        XCTAssertFalse(noCoreItemZh.isEnabled)
        state.settings.general.language = .english
        let menuNoCoreEn = controller.buildContextMenu()
        XCTAssertEqual(
            menuNoCoreEn.items.filter { !$0.isSeparatorItem }.map(\.title),
            [
                "Routing", "Connections", "Logs", "Subscriptions", "Settings", "Copy Terminal Proxy Command",
                "Clear Cache", "Core", "No Core Installed", "Quit",
            ])
        state.settings.general.language = .simplifiedChinese

        // Stage an installed core -> stopped state shows "启动内核" / "Start Core" (enabled)
        let mockCoreID = UUID()
        state.data.installations = [
            CoreInstallation(
                id: mockCoreID, engineID: ProductInfo.defaultEngineID, version: "v1.19.34",
                binaryPath: "/usr/bin/true", sha256: "00")
        ]
        state.data.selectedInstallationID = mockCoreID

        let menuStopped = controller.buildContextMenu()
        XCTAssertFalse(menuStopped.autoenablesItems)
        let titles = menuStopped.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(
            titles,
            ["分流", "连接", "日志", "订阅", "设置", "复制终端代理命令", "清理缓存", "内核", "启动内核", "退出"])
        let startItemZh = try XCTUnwrap(menuStopped.items.first { $0.title == "启动内核" })
        XCTAssertTrue(startItemZh.isEnabled)
        for item in menuStopped.items where !item.isSeparatorItem {
            XCTAssertNotNil(item.image, "Menu item '\(item.title)' should have SF Symbol icon")
        }

        // Terminal proxy submenu lists 127.0.0.1 (macOS shells) + any LAN IPs (macOS + Windows shells)
        let copyItem = try XCTUnwrap(menuStopped.items.first { $0.title == "复制终端代理命令" })
        XCTAssertTrue(copyItem.isEnabled)
        let hostSub = try XCTUnwrap(copyItem.submenu)
        XCTAssertEqual(hostSub.items.first?.title, "127.0.0.1")
        for hostItem in hostSub.items {
            let shellSub = try XCTUnwrap(hostItem.submenu)
            let expected =
                hostItem.title == "127.0.0.1"
                ? ["Bash / Zsh", "Fish"]
                : ["Bash / Zsh", "Fish", "CMD", "PowerShell"]
            XCTAssertEqual(shellSub.items.map(\.title), expected)
            XCTAssertTrue(shellSub.items.allSatisfy(\.isEnabled))
        }

        // Cache submenu has DNS & FakeIP, both disabled while core is stopped (and parent item disabled too)
        let cacheItem = try XCTUnwrap(menuStopped.items.first { $0.title == "清理缓存" })
        XCTAssertFalse(cacheItem.isEnabled, "Clear Cache parent item must be disabled when core is stopped")
        let cacheSub = try XCTUnwrap(cacheItem.submenu)
        XCTAssertEqual(cacheSub.items.map(\.title), ["清理 DNS 缓存", "清理 FakeIP 缓存"])
        XCTAssertTrue(
            cacheSub.items.allSatisfy { !$0.isEnabled }, "Cache clear must be disabled when core is stopped")

        // All ports disabled -> Copy Terminal Proxy Command disabled
        state.settings.proxy.listeners = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: false))
        let menuNoPort = controller.buildContextMenu()
        let copyCmd = try XCTUnwrap(menuNoPort.items.first { $0.title == "复制终端代理命令" })
        XCTAssertFalse(copyCmd.isEnabled)

        // Switch to English and confirm labels flip
        state.settings.general.language = .english
        let menuEN = controller.buildContextMenu()
        XCTAssertEqual(
            menuEN.items.filter { !$0.isSeparatorItem }.map(\.title),
            [
                "Routing", "Connections", "Logs", "Subscriptions", "Settings", "Copy Terminal Proxy Command",
                "Clear Cache", "Core", "Start Core", "Quit",
            ])

        // Verify real NSStatusItem + NSPopover anchor geometry (no vertical gap / horizontal drift!)
        controller.install()
        for _ in 0..<20 {
            if let f = controller.statusButtonWindowFrame, f.minY > 100 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(100))
        controller.togglePopover()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(controller.isPopoverShown, "First click must open popover immediately")
        if let btnFrame = controller.statusButtonWindowFrame,
            let popFrame = controller.activePopoverWindowFrame,
            btnFrame.minY > 100, popFrame.minY > 0
        {
            let verticalGap = btnFrame.minY - popFrame.maxY
            print("StatusItem screen frame: \(btnFrame)")
            print("Popover screen frame:    \(popFrame)")
            print(
                "Popover verticalGap=\(verticalGap), btnMidX=\(btnFrame.midX), popX=\(popFrame.minX)...\(popFrame.maxX)"
            )
            XCTAssertLessThanOrEqual(
                abs(verticalGap), 8, "Popover must hug menu bar without gap (got \(verticalGap))")
        }

        // Second click closes popover; third click reopens; resigning active closes automatically
        controller.togglePopover()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(controller.isPopoverShown, "Second click must close popover")

        controller.togglePopover()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(controller.isPopoverShown, "Third click must reopen popover immediately")

        // Secondary-click (right-click / Control+click) inside the popover must NOT hijack the event or pop up a context menu
        if let popWin = controller.activePopoverWindow {
            if let rightClick = NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: NSPoint(x: 40, y: 40),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: popWin.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0)
            {
                XCTAssertTrue(
                    controller.handleLocalPopoverEvent(rightClick) === rightClick,
                    "Right-clicking inside popover must pass through without popping up a context menu")
                XCTAssertTrue(controller.isPopoverShown)
            }
            if let ctrlClick = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 40, y: 40),
                modifierFlags: [.control],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: popWin.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1.0)
            {
                XCTAssertTrue(
                    controller.handleLocalPopoverEvent(ctrlClick) === ctrlClick,
                    "Control+clicking inside popover must pass through without popping up a context menu")
                XCTAssertTrue(controller.isPopoverShown)
            }
        }

        // Verify native NSMenu subscription dropdown lists ONLY subscriptions with native subtitles
        // (no footer actions like Refresh All / Manage Subscriptions).
        state.settings.general.language = .simplifiedChinese
        let subMenu = controller.sidePanelController.buildSubscriptionMenu(state: state)
        XCTAssertEqual(subMenu.items.count, state.data.subscriptions.count)
        XCTAssertFalse(subMenu.items.contains { $0.isSeparatorItem })
        XCTAssertEqual(
            subMenu.items.first(where: { $0.state == .on })?.title, state.selectedSubscription?.name)
        XCTAssertEqual(subMenu.items.first(where: { $0.title == subA.name })?.subtitle, "本地配置")
        XCTAssertNotNil(
            subMenu.items.first?.view as? SubscriptionMenuItemView,
            "Subscription menu must attach spacious SubscriptionMenuItemView rows")
        XCTAssertGreaterThanOrEqual(SubscriptionMenuMetrics.checkmarkToTextSpacing, 10)
        XCTAssertGreaterThanOrEqual(SubscriptionMenuMetrics.outerVerticalInset * 2, 6)
        let remoteItem = try XCTUnwrap(subMenu.items.first(where: { $0.title == subRemote.name }))
        XCTAssertFalse(remoteItem.subtitle?.isEmpty ?? true)
        XCTAssertTrue(controller.isPopoverShown, "Building subscription menu must keep main popover open")

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(controller.isPopoverShown, "Popover must dismiss on resignActive")

        // Verify FeatureWindowController specs (settings fixed 650x550, routing resizable + pinnable)
        // and dynamic Dock icon activation policy (.accessory when closed / popover-only, .regular while windows are open).
        app.setActivationPolicy(.accessory)
        XCTAssertEqual(app.activationPolicy(), .accessory)

        controller.togglePopover()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(controller.isPopoverShown)
        XCTAssertEqual(
            app.activationPolicy(), .accessory, "Status bar popover alone must NOT show a Dock icon")
        controller.closePopover()

        wm.show(.settings)
        let settingsWin = try XCTUnwrap(wm.activeController(for: .settings)?.window)
        XCTAssertEqual(
            app.activationPolicy(), .regular, "Opening a standalone window must show the Dock icon (.regular)"
        )
        XCTAssertTrue(wm.hasOpenWindows)
        XCTAssertEqual(settingsWin.frame.width, 650, accuracy: 1)
        XCTAssertEqual(settingsWin.frame.height, 550, accuracy: 1)
        XCTAssertFalse(settingsWin.styleMask.contains(.resizable), "Settings window must be fixed 650x550")

        wm.show(.routing)
        let routingCtrl = try XCTUnwrap(wm.activeController(for: .routing))
        routingCtrl.headerActions.setPinned(true)
        XCTAssertEqual(routingCtrl.window?.level, .floating)
        XCTAssertEqual(app.activationPolicy(), .regular)

        // Closing one of two open windows keeps the Dock icon visible
        settingsWin.close()
        XCTAssertNil(wm.activeController(for: .settings))
        XCTAssertNotNil(wm.activeController(for: .routing))
        XCTAssertEqual(
            app.activationPolicy(), .regular,
            "Dock icon must stay visible while another feature window remains open")

        // Closing the last open window hides the Dock icon again (.accessory)
        routingCtrl.window?.close()
        XCTAssertFalse(wm.hasOpenWindows)
        XCTAssertEqual(
            app.activationPolicy(), .accessory,
            "Closing the last standalone window must hide the Dock icon (.accessory)")

        // Reopen when minimized restores the window, and closeAll() returns to .accessory
        wm.show(.logs)
        XCTAssertEqual(app.activationPolicy(), .regular)
        wm.handleApplicationReopen(hasVisibleWindows: false)
        XCTAssertEqual(wm.activeController(for: .logs)?.window?.isVisible, true)
        wm.closeAll()
        XCTAssertEqual(app.activationPolicy(), .accessory)

        controller.shutdown()
        _ = subA
        _ = subRemote
    }

    @MainActor
    func testBuiltInPoliciesSortedToBottomOfProxyGroup() async throws {
        let rawNodes: [ProxyNode] = [
            ProxyNode(name: "Yue.to | 悦通", type: "Selector"),
            ProxyNode(name: "悦 · 🇭🇰 香港聚合", type: "Selector"),
            ProxyNode(name: "DIRECT", type: "Direct"),
            ProxyNode(name: "REJECT", type: "Reject"),
            ProxyNode(name: "悦 · 🇭🇰 香港 2", type: "Vless", delayMs: 131),
            ProxyNode(name: "REJECT-DROP", type: "RejectDrop"),
            ProxyNode(name: "悦 · 🇯🇵 日本 2", type: "Vless", delayMs: 315),
            ProxyNode(name: "PASS", type: "Pass"),
        ]
        let sorted = ProxyNode.placingBuiltInPoliciesAtBottom(rawNodes)
        XCTAssertEqual(
            sorted.map(\.name),
            [
                "Yue.to | 悦通",
                "悦 · 🇭🇰 香港聚合",
                "悦 · 🇭🇰 香港 2",
                "悦 · 🇯🇵 日本 2",
                "DIRECT",
                "REJECT",
                "REJECT-DROP",
                "PASS",
            ])

        // Verify MihomoSession.proxyGroups() also normalizes /proxies member order with built-ins at the bottom
        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        let proxiesJSON = """
            {
              "proxies": {
                "GLOBAL": { "name": "GLOBAL", "type": "Selector", "now": "Telegram", "all": ["Telegram"] },
                "Telegram": {
                  "name": "Telegram",
                  "type": "Selector",
                  "now": "Yue.to | 悦通",
                  "all": ["Yue.to | 悦通", "悦 · 🇭🇰 香港聚合", "DIRECT", "悦 · 🇭🇰 香港 2", "悦 · 🇹🇼 台湾 2", "REJECT"]
                },
                "Yue.to | 悦通": { "name": "Yue.to | 悦通", "type": "Selector", "now": "悦 · 🇭🇰 香港 2", "all": ["悦 · 🇭🇰 香港 2"] },
                "悦 · 🇭🇰 香港聚合": { "name": "悦 · 🇭🇰 香港聚合", "type": "Selector", "now": "悦 · 🇭🇰 香港 2", "all": ["悦 · 🇭🇰 香港 2"] },
                "DIRECT": { "name": "DIRECT", "type": "Direct", "alive": true },
                "REJECT": { "name": "REJECT", "type": "Reject", "alive": true },
                "悦 · 🇭🇰 香港 2": { "name": "悦 · 🇭🇰 香港 2", "type": "Vless", "alive": true },
                "悦 · 🇹🇼 台湾 2": { "name": "悦 · 🇹🇼 台湾 2", "type": "Vless", "alive": true }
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
        XCTAssertEqual(
            telegram.nodes.map(\.name),
            ["Yue.to | 悦通", "悦 · 🇭🇰 香港聚合", "悦 · 🇭🇰 香港 2", "悦 · 🇹🇼 台湾 2", "DIRECT", "REJECT"])
    }

    // MARK: - 2. System Proxy / TUN Failure Rollback & PAC Reload

    @MainActor
    func testSystemProxyRollbackOverridePreValidationAndPACReload() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-ov")
        try Self.writeMockCore(to: mockBin)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.port = try freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)

        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(
            name: "Base",
            yaml: """
                mode: rule
                proxies:
                  - name: HK-01
                    type: http
                    server: 127.0.0.1
                    port: 1
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [HK-01]
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // 1. Enabling System Proxy or TUN without signed Helper MUST preflight-reject cleanly,
        //    keep toggles OFF, record native Helper prompt, AND NEVER stop the running core!
        await state.setSystemProxyEnabled(true)
        XCTAssertFalse(state.settings.systemProxy.enabled, "Failed system proxy toggle must stay false")
        XCTAssertNotNil(state.lastError)
        XCTAssertNotNil(state.lastHelperPrompt, "Blocked system proxy toggle must trigger Helper prompt")
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        state.lastHelperPrompt = nil
        await state.setTunEnabled(true)
        XCTAssertFalse(state.settings.tunEnabled, "Blocked TUN toggle must stay false")
        XCTAssertNotNil(state.lastHelperPrompt, "Blocked TUN toggle must trigger Helper prompt")
        XCTAssertEqual(
            state.coreState.runningInfo?.pid, initialPID,
            "Blocked TUN toggle must NEVER kill the running core")
        state.lastHelperPrompt = nil

        // 2. Inline PAC save pre-validates BEFORE writing disk; PAC reload rejects syntax errors cleanly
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
            // Disk MUST still keep the previous valid PAC script
            XCTAssertEqual(storage.readPACScript(), customPAC)
        }

        state.lastError = nil
        await state.reloadPACScript()
        XCTAssertNil(state.lastError)
        XCTAssertNotNil(state.statusToast)

        try storage.writePACScript("function broken( {")
        await state.reloadPACScript()
        XCTAssertNotNil(state.lastError, "Broken PAC script must report syntax error")
        try storage.writePACScript(CYStorage.defaultPACScript())

        // 3. Override pre-validation: valid override applies, broken override is rejected BEFORE touching disk
        try await state.addOverride(
            name: "Good-Override", yaml: "rules:\n  - DOMAIN,good.example,DIRECT\n", enabledGlobally: true)
        let ov = try XCTUnwrap(state.data.overrides.first)
        let pidAfterGood = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pidAfterGood, initialPID)

        do {
            try await state.updateOverride(ov, yaml: "invalid-trigger: true\nrules:\n  - MATCH,DIRECT\n")
            XCTFail("Expected updateOverride to reject invalid core config BEFORE writing disk")
        } catch let err as AppError {
            if case .coreValidationFailed = err {
            } else {
                XCTFail("Expected coreValidationFailed, got \(err)")
            }
        }
        // Disk MUST still have the previous good override body & core PID MUST remain alive
        XCTAssertTrue(storage.readOverrideBody(id: ov.id).contains("good.example"))
        XCTAssertEqual(state.coreState.runningInfo?.pid, pidAfterGood)

        // Delete override -> cleans up and restarts cleanly
        await state.deleteOverride(ov.id)
        XCTAssertTrue(state.data.overrides.isEmpty)
        XCTAssertTrue(state.coreState.isRunning)

        await state.shutdown()
    }

    // MARK: - 3. Core .gz Download, SHA-256 Dedupe, Upgrade Rollback & Port/Secret Hot Change

    @MainActor
    func testCoreDownloadDedupeUpgradeRollbackAndControllerPortSecretHotChange() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()

        let goodBin = storage.rootURL.appendingPathComponent("src-v1")
        let badBin = storage.rootURL.appendingPathComponent("src-v2-bad")
        try Self.writeMockCore(to: goodBin, version: "v1.19.34-v1", failValidateAlways: false)
        try Self.writeMockCore(to: badBin, version: "v1.19.35-bad", failValidateAlways: true)

        // Compress goodBin using /usr/bin/gzip -c and serve over local HTTP server
        let gzData = try Self.gzipData(Data(contentsOf: goodBin))
        let gzSHA = CYStorage.sha256Hex(gzData)
        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        server.setRoute("/mihomo-v1.gz", body: gzData)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        let port1 = try freeLoopbackPort()
        let mixed1 = try freeLoopbackPort()
        state.settings.controller.port = port1
        state.settings.controller.secret = "secret-one"
        state.settings.proxy.listeners.mixed = .init(number: mixed1, enabled: true)

        // 1. Download & extract .gz with SHA-256 verification
        let asset = CoreReleaseAsset(
            id: "v1", name: "mihomo-v1.gz",
            downloadURL: server.url(for: "/mihomo-v1.gz"),
            expectedSize: Int64(gzData.count),
            expectedSHA256: gzSHA)
        let release = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.34-v1", repository: "MetaCubeX/mihomo", assets: [asset])
        await state.installCoreRelease(release, asset: asset)
        XCTAssertEqual(state.data.installations.count, 1)
        let v1Install = try XCTUnwrap(state.data.installations.first)
        XCTAssertEqual(v1Install.version, "v1.19.34-v1")

        // 2. Downloading identical binary again must deduplicate by SHA-256
        await state.installCoreRelease(release, asset: asset)
        XCTAssertEqual(state.data.installations.count, 1, "Identical binary must be deduplicated")

        // 3. Start core on v1
        try await state.addLocalSubscription(name: "Main", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        await state.startCore()
        let pid1 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertEqual(state.coreState.runningInfo?.installationID, v1Install.id)

        // 4. Import broken v2 binary and attempt upgrade -> must fail -t, keep v1 running, revert selection!
        try await state.installTestCoreBinary(url: badBin)
        let v2Install = try XCTUnwrap(state.data.installations.first { $0.version == "v1.19.35-bad" })
        await state.selectInstallation(v2Install.id)
        XCTAssertEqual(state.coreState.runningInfo?.pid, pid1, "Failed upgrade must keep v1 running")
        XCTAssertEqual(state.coreState.runningInfo?.installationID, v1Install.id)
        XCTAssertEqual(
            state.data.selectedInstallationID, v1Install.id, "Installation selection must roll back to v1")

        // 5. Hot-change controller port, secret, and mixed port -> WebSocket telemetry reconnects on new endpoint!
        let port2 = try freeLoopbackPort()
        let mixed2 = try freeLoopbackPort()
        state.settings.controller.port = port2
        state.settings.controller.secret = CYStorage.generateSecret()
        state.settings.proxy.listeners.mixed = .init(number: mixed2, enabled: true)
        state.traffic = .zero
        await state.saveSettingsAndSyncCore()

        let pid2 = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(pid2, pid1)
        XCTAssertEqual(state.coreState.runningInfo?.endpoint.port, port2)
        // Wait up to 2s for live WebSocket telemetry to arrive from the NEW controller port + secret
        for _ in 0..<20 where state.traffic.downloadBytesPerSec == 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(
            state.traffic.downloadBytesPerSec, 0,
            "Telemetry WebSocket must reconnect after controller port/secret change")

        await state.shutdown()
    }

    @MainActor
    func testAutoStartOnCoreDownloadUpgradeFirstSubscriptionAndBootstrap() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()

        let binV1 = storage.rootURL.appendingPathComponent("src-auto-v1")
        let binV2 = storage.rootURL.appendingPathComponent("src-auto-v2")
        try Self.writeMockCore(to: binV1, version: "v1.19.34-auto1", failValidateAlways: false)
        try Self.writeMockCore(to: binV2, version: "v1.19.35-auto2", failValidateAlways: false)

        let gz1 = try Self.gzipData(Data(contentsOf: binV1))
        let gz2 = try Self.gzipData(Data(contentsOf: binV2))
        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        server.setRoute("/v1.gz", body: gz1)
        server.setRoute("/v2.gz", body: gz2)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.port = try freeLoopbackPort()
        state.settings.controller.secret = "auto-start-secret"
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)

        // 1. Download core first (no subscription yet) -> installs cleanly, stays stopped without error
        let asset1 = CoreReleaseAsset(
            id: "auto-v1", name: "v1.gz",
            downloadURL: server.url(for: "/v1.gz"),
            expectedSize: Int64(gz1.count),
            expectedSHA256: CYStorage.sha256Hex(gz1))
        let rel1 = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.34-auto1", repository: "MetaCubeX/mihomo", assets: [asset1])
        await state.installCoreRelease(rel1, asset: asset1)
        XCTAssertFalse(state.coreState.isRunning)
        XCTAssertNil(state.lastError)
        let v1 = try XCTUnwrap(state.selectedInstallation)

        // 2. Add first subscription -> auto-selects and automatically starts the installed core
        try await state.addLocalSubscription(name: "AutoMain", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        XCTAssertTrue(
            state.coreState.isRunning, "Adding first subscription when core is installed must auto-start core"
        )
        XCTAssertEqual(state.coreState.runningInfo?.installationID, v1.id)

        // 3. Stop core, then download v2 update -> automatically switches to v2, starts core, and cleans up v1
        await state.stopCore()
        XCTAssertFalse(state.coreState.isRunning)
        let asset2 = CoreReleaseAsset(
            id: "auto-v2", name: "v2.gz",
            downloadURL: server.url(for: "/v2.gz"),
            expectedSize: Int64(gz2.count),
            expectedSHA256: CYStorage.sha256Hex(gz2))
        let rel2 = CoreReleaseInfo(
            engineID: "mihomo", version: "v1.19.35-auto2", repository: "MetaCubeX/mihomo", assets: [asset2])
        await state.installCoreRelease(rel2, asset: asset2)
        XCTAssertTrue(
            state.coreState.isRunning,
            "Downloading core update while stopped must switch and auto-start new core")
        let v2 = try XCTUnwrap(state.selectedInstallation)
        XCTAssertEqual(v2.version, "v1.19.35-auto2")
        XCTAssertEqual(state.coreState.runningInfo?.installationID, v2.id)
        XCTAssertEqual(state.data.installations.count, 1, "Superseded v1 installation must be removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1.binaryPath))

        await state.shutdown()

        // 4. Fresh AppState.bootstrap() with persisted core + subscription must auto-start core automatically
        let state2 = AppState(storage: storage)
        defer { Task { @MainActor in await state2.shutdown() } }
        await state2.bootstrap()
        XCTAssertTrue(
            state2.coreState.isRunning,
            "App bootstrap must auto-start core when installation and subscription exist")
        XCTAssertEqual(state2.coreState.runningInfo?.installationID, v2.id)
        await state2.shutdown()
    }

    // MARK: - 4. Real Official Mihomo Complex Production Config (120 Emoji Nodes, 15,000 Rules, .currentCore Refresh, Close Conns)

    @MainActor
    func testRealOfficialMihomoComplexProductionConfigAndProxyRefresh() async throws {
        guard let binPath = ProcessInfo.processInfo.environment["CLASHYUER_REAL_MIHOMO_PATH"],
            FileManager.default.isExecutableFile(atPath: binPath)
        else {
            throw XCTSkip("Set CLASHYUER_REAL_MIHOMO_PATH to run production-scale tests against real Mihomo.")
        }

        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }

        let controllerPort = try freeLoopbackPort()
        let mixedPort = try freeLoopbackPort()
        state.settings.controller.port = controllerPort
        state.settings.controller.secret = "complex-real-secret"
        state.settings.proxy.listeners.mixed = .init(number: mixedPort, enabled: true)
        state.settings.proxy.logLevel = .info

        try await state.installTestCoreBinary(url: URL(fileURLWithPath: binPath))
        XCTAssertEqual(state.data.installations.count, 1)

        // Generate production-scale YAML: 120 Emoji/Chinese proxies + 4 groups + 15,000 rules
        let targetNode = "🇭🇰 香港 IPLC 01 | 1.5x (50%)"
        var lines: [String] = [
            "mode: rule",
            "log-level: info",
            "proxies:",
        ]
        var nodeNames: [String] = []
        for i in 1...120 {
            let name: String
            if i == 1 {
                name = targetNode
            } else if i % 3 == 0 {
                name = "🇯🇵 东京 BGP \(String(format: "%02d", i)) | 解锁"
            } else if i % 3 == 1 {
                name = "🇺🇸 美国直连 \(String(format: "%02d", i)) · 2x"
            } else {
                name = "🇸🇬 新加坡 \(String(format: "%02d", i)) / LowLatency"
            }
            nodeNames.append(name)
            lines.append("  - name: \"\(name)\"")
            lines.append("    type: http")
            lines.append("    server: 127.0.0.1")
            lines.append("    port: 1")
        }
        lines.append("proxy-groups:")
        lines.append("  - name: \"🚀 节点选择\"")
        lines.append("    type: select")
        lines.append("    proxies:")
        lines.append("      - \"DIRECT\"")
        lines.append("      - \"♻️ 自动选择\"")
        for n in nodeNames { lines.append("      - \"\(n)\"") }
        lines.append("  - name: \"♻️ 自动选择\"")
        lines.append("    type: url-test")
        lines.append("    url: http://www.gstatic.com/generate_204")
        lines.append("    interval: 300")
        lines.append("    proxies:")
        for n in nodeNames.prefix(20) { lines.append("      - \"\(n)\"") }
        lines.append("  - name: \"🍎 Apple 服务\"")
        lines.append("    type: select")
        lines.append("    proxies: [\"DIRECT\", \"🚀 节点选择\"]")
        lines.append("  - name: \"🐟 漏网之鱼\"")
        lines.append("    type: select")
        lines.append("    proxies: [\"DIRECT\", \"🚀 节点选择\"]")
        lines.append("rules:")
        for i in 1...15000 {
            lines.append("  - DOMAIN-SUFFIX,site-\(String(format: "%05d", i)).example.invalid,🚀 节点选择")
        }
        lines.append("  - MATCH,🐟 漏网之鱼")
        let bigYAML = lines.joined(separator: "\n") + "\n"

        // Serve bigYAML over local HTTP, then add + start + refresh THROUGH real Mihomo (.currentCore)!
        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        server.setRoute(
            "/big.yaml", body: Data(bigYAML.utf8),
            headers: [
                "Subscription-Userinfo": "upload=104857600; download=524288000; total=107374182400"
            ])

        try await state.addRemoteSubscription(
            name: "大型生产订阅", url: server.url(for: "/big.yaml"), proxyRoute: .direct)
        let sub = try XCTUnwrap(state.data.subscriptions.first)

        let t0 = ContinuousClock.now
        await state.startCore()
        let startElapsed = t0.duration(to: .now)
        XCTAssertTrue(
            state.coreState.isRunning,
            "Real Mihomo failed to start on 120-node / 15k-rule config: \(state.lastError ?? "nil")")
        print("Real Mihomo 120-node / 15k-rule start time: \(startElapsed)")

        // Verify all 120 Emoji/Chinese nodes and 4 groups loaded
        let selectGroup = try XCTUnwrap(state.proxyGroups.first { $0.name == "🚀 节点选择" })
        XCTAssertGreaterThanOrEqual(selectGroup.nodes.count, 122)

        // Select Emoji + Chinese + spaces + % + | node on REAL Mihomo REST API!
        await state.selectProxy(group: "🚀 节点选择", proxy: targetNode)
        XCTAssertEqual(state.proxyGroups.first { $0.name == "🚀 节点选择" }?.selected, targetNode)

        // Verify 15,000+ rules loaded cleanly from real Mihomo /rules
        let rawSession = await state.currentSession()
        let session = try XCTUnwrap(rawSession)
        let rules = try await session.routingRules()
        XCTAssertGreaterThanOrEqual(rules.count, 15001)

        // Test remote subscription refresh THROUGH running real Mihomo mixed-port (.currentCore)!
        var viaCoreSub = sub
        viaCoreSub.proxyRoute = .currentCore
        try await state.updateSubscription(viaCoreSub)
        server.setRoute(
            "/big.yaml", body: Data(bigYAML.utf8),
            headers: [
                "Subscription-Userinfo": "upload=209715200; download=838860800; total=107374182400"
            ])
        await state.refreshSubscription(sub.id)
        XCTAssertNil(state.data.subscriptions.first { $0.id == sub.id }?.lastError)
        XCTAssertEqual(state.data.subscriptions.first { $0.id == sub.id }?.usage?.uploadBytes, 209_715_200)

        // Restart real Mihomo and confirm Emoji/Chinese node selection replays!
        await state.restartCore()
        XCTAssertEqual(state.proxyGroups.first { $0.name == "🚀 节点选择" }?.selected, targetNode)

        // Regression test: using the old invalidated session after restart must throw cleanly, NOT crash with NSGenericException!
        do {
            _ = try await session.version()
            XCTFail("Expected old closed session to throw AppError.cancelled")
        } catch let err as AppError {
            if case .cancelled = err {} else { XCTFail("Expected .cancelled, got \(err)") }
        }

        // Test latency + closeAllConnections on fresh real Mihomo session
        let rawFresh = await state.currentSession()
        let freshSession = try XCTUnwrap(rawFresh)
        let directDelay = try? await freshSession.testLatency(
            proxy: "DIRECT", url: server.url(for: "/big.yaml").absoluteString, timeoutMs: 3000)
        XCTAssertNotNil(directDelay)
        try await freshSession.closeAllConnections()

        // Test port conflict error handling: occupy a port and try starting with that controller port
        let blocker = socket(AF_INET, SOCK_STREAM, 0)
        defer { if blocker >= 0 { close(blocker) } }
        var bAddr = sockaddr_in()
        bAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bAddr.sin_family = sa_family_t(AF_INET)
        bAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
        bAddr.sin_port = 0
        _ = withUnsafePointer(to: &bAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(blocker, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        Darwin.listen(blocker, 1)
        var boundB = sockaddr_in()
        var bLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundB) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(blocker, $0, &bLen)
            }
        }
        let occupiedPort = Int(UInt16(bigEndian: boundB.sin_port))
        await state.stopCore()
        state.settings.controller.port = occupiedPort
        await state.startCore()
        XCTAssertFalse(state.coreState.isRunning, "Starting on occupied port must fail cleanly")
        XCTAssertNotNil(state.lastError)

        await state.shutdown()
    }

    // MARK: - 5. Offscreen Real AppKit/SwiftUI Rendering & Visual Snapshot Export

    @MainActor
    func testOffscreenUIRenderingSnapshots() async throws {
        _ = NSApplication.shared
        let outDir: URL? = ProcessInfo.processInfo.environment["CLASHYUER_RENDER_UI_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        if let outDir {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        state.settings.general.language = .simplifiedChinese
        // 12.3 MB/s & 98.7 MB/s
        state.traffic = TrafficSample(uploadBytesPerSec: 12_939_427, downloadBytesPerSec: 103_494_451)
        state.trafficHistory = [
            TrafficSample(uploadBytesPerSec: 1_200_000, downloadBytesPerSec: 8_400_000),
            TrafficSample(uploadBytesPerSec: 1_800_000, downloadBytesPerSec: 14_200_000),
            TrafficSample(uploadBytesPerSec: 3_400_000, downloadBytesPerSec: 28_500_000),
            TrafficSample(uploadBytesPerSec: 2_600_000, downloadBytesPerSec: 21_000_000),
            TrafficSample(uploadBytesPerSec: 5_100_000, downloadBytesPerSec: 46_000_000),
            TrafficSample(uploadBytesPerSec: 9_800_000, downloadBytesPerSec: 78_000_000),
            TrafficSample(uploadBytesPerSec: 7_200_000, downloadBytesPerSec: 61_500_000),
            TrafficSample(uploadBytesPerSec: 4_500_000, downloadBytesPerSec: 38_000_000),
            TrafficSample(uploadBytesPerSec: 8_900_000, downloadBytesPerSec: 69_000_000),
            TrafficSample(uploadBytesPerSec: 15_200_000, downloadBytesPerSec: 112_000_000),
            TrafficSample(uploadBytesPerSec: 11_000_000, downloadBytesPerSec: 86_000_000),
            TrafficSample(uploadBytesPerSec: 6_400_000, downloadBytesPerSec: 54_000_000),
            TrafficSample(uploadBytesPerSec: 8_200_000, downloadBytesPerSec: 74_000_000),
            TrafficSample(uploadBytesPerSec: 12_939_427, downloadBytesPerSec: 103_494_451),
        ]
        state.memory = MemorySample(inUseBytes: 42 * 1024 * 1024, limitBytes: nil)
        state.coreState = .running(
            RunningCoreInfo(
                pid: 9999,
                engineID: "mihomo",
                installationID: UUID(),
                subscriptionID: UUID(),
                compiledSHA256: "abc",
                version: "v1.19.34",
                endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 9090, secret: "s"),
                listeners: ListenerSettings(),
                tunEnabled: true,
                tunDeviceName: "utun1989",
                autoDNSAllowed: true,
                tunDNSServers: ["198.18.0.2"],
                observedConfig: CoreObservedConfig(
                    mode: .rule, tunEnabled: true, allowLAN: false, ipv6: true,
                    logLevel: .info, mixedPort: 7890, httpPort: 0, socksPort: 0)))

        let nodes = (1...24).map { i in
            ProxyNode(
                name: i == 1
                    ? "🇭🇰 香港 IPLC 01 | 解锁 Netflix 1.5x" : "🇯🇵 东京 BGP \(String(format: "%02d", i)) | 延迟测试",
                type: "Shadowsocks",
                alive: true,
                delayMs: i * 18)
        }
        let rejectNode = ProxyNode(name: "REJECT", type: "Reject", alive: false, delayMs: nil, timedOut: true)
        let directNode = ProxyNode(name: "DIRECT", type: "Direct", alive: true, delayMs: 92)
        state.proxyGroups = [
            ProxyGroup(name: "广告拦截", type: "Selector", selected: "REJECT", nodes: [rejectNode, directNode]),
            ProxyGroup(name: "苹果服务", type: "Selector", selected: "DIRECT", nodes: [directNode, nodes[0]]),
            ProxyGroup(name: "🚀 节点选择", type: "Selector", selected: nodes[0].name, nodes: nodes),
            ProxyGroup(
                name: "♻️ 自动选择", type: "URLTest", selected: nodes[1].name, nodes: Array(nodes.prefix(6))),
            ProxyGroup(
                name: "🇺🇸 美国节点", type: "Selector", selected: nodes[18].name, nodes: Array(nodes.suffix(8))),
            ProxyGroup(name: "GLOBAL", type: "Selector", selected: nodes[0].name, nodes: nodes),
        ]
        state.data.subscriptions = [
            Subscription(
                name: "主力机场订阅",
                kind: .remote,
                url: URL(
                    string:
                        "https://sso.example.com/api/v2/avatar/be3820d632dc5687bbcb7d6fb6913a0e9f8c7d6e5f4"),
                updatedAt: Date().addingTimeInterval(-15 * 60),
                usage: SubscriptionUsage(
                    uploadBytes: 12_000_000_000,
                    downloadBytes: 85_000_000_000,
                    totalBytes: 200_000_000_000,
                    expireAt: Date().addingTimeInterval(45 * 86_400))),
            Subscription(
                name: "高速专线（即将到期）",
                kind: .remote,
                url: URL(string: "https://backup.example.com/sub"),
                usage: SubscriptionUsage(
                    uploadBytes: 18_000_000_000,
                    downloadBytes: 152_000_000_000,
                    totalBytes: 200_000_000_000,
                    expireAt: Date().addingTimeInterval(3 * 86_400))),
            Subscription(name: "备用本地配置", kind: .local),
        ]
        state.data.selectedSubscriptionID = state.data.subscriptions[0].id
        state.data.installations = [
            CoreInstallation(
                engineID: "mihomo", version: "v1.19.34",
                binaryPath: "/Users/cat/Library/Application Support/ClashYuer/cores/mihomo-1",
                sha256: "deadbeef")
        ]
        state.data.selectedInstallationID = state.data.installations[0].id
        let ovCore = OverrideItem(name: "core", enabledGlobally: true)
        let ovCN = OverrideItem(name: "cn", enabledGlobally: true)
        let ovPrivate = OverrideItem(name: "private", enabledGlobally: true)
        let ovDirect = OverrideItem(name: "direct", enabledGlobally: false)
        state.data.overrides = [ovCore, ovCN, ovPrivate, ovDirect]
        state.data.globalOverrideIDs = [ovCore.id, ovCN.id, ovPrivate.id]
        state.data.subscriptions[0].inlineOverrideYAML = "proxy-groups:\n"
        state.data.subscriptions[0].enabledOverrideIDs = [ovCore.id]
        state.lastError = "示例报错：特权服务需要 Developer ID 正式签名构建才能启用。"
        state.statusToast = "已刷新「主力机场订阅」"
        state.logs = [
            LogEntry(level: .info, source: "app", message: "ClashYuer initialized."),
            LogEntry(
                level: .warning, source: "core",
                message:
                    "[TCP] 127.0.0.1:51234 --> api.github.com:443 match DOMAIN-SUFFIX(github.com) using 🚀 节点选择"
            ),
            LogEntry(level: .error, source: "core", message: "dial 🇯🇵 东京 BGP 05 error: i/o timeout"),
        ]

        // 1. Status bar speed + 5-state Curly Cocoa monochrome icon (Stopped, Idle, Proxy, TUN, Both)
        let statusView = StatusItemContentView()
        let runningNoTun = RunningCoreInfo(
            pid: 9999, engineID: "mihomo", installationID: UUID(), subscriptionID: UUID(),
            compiledSHA256: "abc", version: "v1.19.34",
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: 9090, secret: "s"),
            listeners: ListenerSettings(), tunEnabled: false, tunDeviceName: nil,
            autoDNSAllowed: false, tunDNSServers: [],
            observedConfig: CoreObservedConfig(
                mode: .rule, tunEnabled: false, allowLAN: false, ipv6: true, logLevel: .info, mixedPort: 7890,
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
            StatusItemContentView.iconSpec(coreState: state.coreState, systemProxyEnabled: false).name,
            "ClashYuerTun")
        XCTAssertEqual(
            StatusItemContentView.iconSpec(coreState: state.coreState, systemProxyEnabled: true).name,
            "ClashYuerTunProxy")
        // Steady 1.0-alpha active icon across `.starting` hot subscription switches (never drops to 0.50 `ClashYuerStopped`).
        let startingIdle = StatusItemContentView.iconSpec(
            coreState: .starting, systemProxyEnabled: false, tunEnabledFallback: false)
        XCTAssertEqual(startingIdle.name, "ClashYuerIdle")
        XCTAssertEqual(startingIdle.alpha, 1.0)
        let startingProxy = StatusItemContentView.iconSpec(
            coreState: .starting, systemProxyEnabled: true, tunEnabledFallback: false)
        XCTAssertEqual(startingProxy.name, "ClashYuerRunning")
        XCTAssertEqual(startingProxy.alpha, 1.0)
        let startingTun = StatusItemContentView.iconSpec(
            coreState: .starting, systemProxyEnabled: false, tunEnabledFallback: true)
        XCTAssertEqual(startingTun.name, "ClashYuerTun")
        XCTAssertEqual(startingTun.alpha, 1.0)
        let startingBoth = StatusItemContentView.iconSpec(
            coreState: .starting, systemProxyEnabled: true, tunEnabledFallback: true)
        XCTAssertEqual(startingBoth.name, "ClashYuerTunProxy")
        XCTAssertEqual(startingBoth.alpha, 1.0)
        let stoppingSpec = StatusItemContentView.iconSpec(
            coreState: .stopping, systemProxyEnabled: true, tunEnabledFallback: true)
        XCTAssertEqual(stoppingSpec.name, "ClashYuerStopped")
        XCTAssertEqual(stoppingSpec.alpha, 0.50)

        statusView.update(
            style: .iconAndSpeed, coreState: .stopped, systemProxyEnabled: false, traffic: .zero)
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("statusbar_stopped_dark.png"))
        statusView.update(
            style: .iconAndSpeed, coreState: .running(runningNoTun), systemProxyEnabled: false, traffic: .zero
        )
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("statusbar_idle_dark.png"))
        statusView.update(
            style: .iconAndSpeed, coreState: .running(runningNoTun), systemProxyEnabled: true,
            traffic: state.traffic)
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("statusbar_proxy_dark.png"))
        statusView.update(
            style: .iconAndSpeed, coreState: state.coreState, systemProxyEnabled: false,
            traffic: state.traffic)
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("statusbar_tun_dark.png"))
        statusView.update(
            style: .iconAndSpeed, coreState: state.coreState, systemProxyEnabled: true, traffic: state.traffic
        )
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("statusbar_both_dark.png"))
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .aqua,
            to: outDir?.appendingPathComponent("statusbar_both_light.png"))
        statusView.update(
            style: .iconOnly, coreState: state.coreState, systemProxyEnabled: true, traffic: .zero)
        try renderView(
            statusView, size: statusView.intrinsicContentSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("statusbar_icononly_dark.png"))

        // 2. Left-click Popover (360pt) + Side-Attached Proxy Panel (276pt)
        let inst = CoreInstallation(
            engineID: "mihomo", version: "v1.19.34", binaryPath: "/tmp/mihomo", sha256: "abcdef0123456789")
        state.data.installations = [inst]
        state.data.selectedInstallationID = inst.id
        let popoverView = NodesPanelView(state: state, openWindow: { _ in })
        let popHost = NSHostingView(rootView: popoverView)
        let popSize = NSSize(width: 356, height: max(320, ceil(popHost.fittingSize.height)))
        try renderSwiftUI(
            popoverView, size: popSize, appearance: .aqua,
            to: outDir?.appendingPathComponent("popover_zh_light.png"))
        try renderSwiftUI(
            popoverView, size: popSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("popover_zh_dark.png"))

        // Idle 0 B/s snapshot (Light & Dark) to visually verify standby Aurora horizon
        let savedTraffic = state.traffic
        let savedHistory = state.trafficHistory
        state.traffic = .zero
        state.trafficHistory = []
        try renderSwiftUI(
            popoverView, size: popSize, appearance: .aqua,
            to: outDir?.appendingPathComponent("popover_zh_light_idle.png"))
        try renderSwiftUI(
            popoverView, size: popSize, appearance: .darkAqua,
            to: outDir?.appendingPathComponent("popover_zh_dark_idle.png"))
        state.traffic = savedTraffic
        state.trafficHistory = savedHistory

        // Global & Direct mode popover snapshots
        if let info = state.coreState.runningInfo {
            state.coreState = .running(
                RunningCoreInfo(
                    pid: info.pid, engineID: info.engineID, installationID: info.installationID,
                    subscriptionID: info.subscriptionID, compiledSHA256: info.compiledSHA256,
                    version: info.version, endpoint: info.endpoint, listeners: info.listeners,
                    tunEnabled: info.tunEnabled, tunDeviceName: info.tunDeviceName,
                    autoDNSAllowed: info.autoDNSAllowed, tunDNSServers: info.tunDNSServers,
                    observedConfig: CoreObservedConfig(
                        mode: .global, tunEnabled: false, allowLAN: false, ipv6: false, logLevel: .info,
                        mixedPort: 7890, httpPort: 0, socksPort: 0)))
            let savedGroups = state.proxyGroups
            state.proxyGroups = [
                ProxyGroup(
                    name: "GLOBAL",
                    type: "Selector",
                    selected: "DIRECT",
                    nodes: [
                        ProxyNode(name: "DIRECT", type: "Direct", alive: true),
                        ProxyNode(name: "REJECT", type: "Reject", alive: true),
                    ]
                )
            ]
            let globalSidePanel = ProxyGroupSidePanelController()
            let globalOuterPopover = NodesPanelView(
                state: state, sidePanel: globalSidePanel, openWindow: { _ in })
            let outerGlobalHeight = ceil(NSHostingView(rootView: globalOuterPopover).fittingSize.height)
            try renderSwiftUI(
                globalOuterPopover, size: NSSize(width: 356, height: outerGlobalHeight),
                appearance: .aqua, to: outDir?.appendingPathComponent("popover_global_zh.png"))

            globalSidePanel.toggleGroup("GLOBAL")
            let innerGlobalHeight = ceil(NSHostingView(rootView: globalOuterPopover).fittingSize.height)
            XCTAssertEqual(
                innerGlobalHeight - outerGlobalHeight,
                27,
                accuracy: 4,
                "2-node drilled-in GLOBAL list must grow by exactly 1 row (~27pt), without extra bottom blank space"
            )
            try renderSwiftUI(
                globalOuterPopover, size: NSSize(width: 356, height: innerGlobalHeight),
                appearance: .aqua, to: outDir?.appendingPathComponent("popover_global_drilled_zh_light.png"))
            globalSidePanel.toggleGroup("GLOBAL")
            try renderSwiftUI(
                globalOuterPopover, size: NSSize(width: 356, height: innerGlobalHeight),
                appearance: .darkAqua,
                to: outDir?.appendingPathComponent("popover_global_drilled_zh_dark.png"))
            state.proxyGroups = savedGroups

            state.coreState = .running(
                RunningCoreInfo(
                    pid: info.pid, engineID: info.engineID, installationID: info.installationID,
                    subscriptionID: info.subscriptionID, compiledSHA256: info.compiledSHA256,
                    version: info.version, endpoint: info.endpoint, listeners: info.listeners,
                    tunEnabled: info.tunEnabled, tunDeviceName: info.tunDeviceName,
                    autoDNSAllowed: info.autoDNSAllowed, tunDNSServers: info.tunDNSServers,
                    observedConfig: CoreObservedConfig(
                        mode: .direct, tunEnabled: false, allowLAN: false, ipv6: false, logLevel: .info,
                        mixedPort: 7890, httpPort: 0, socksPort: 0)))
            let directHost = NSHostingView(rootView: popoverView)
            try renderSwiftUI(
                popoverView, size: NSSize(width: 356, height: ceil(directHost.fittingSize.height)),
                appearance: .aqua, to: outDir?.appendingPathComponent("popover_direct_zh.png"))

            state.coreState = .running(info)

            // No-core Popover state (dark + light)
            let savedInsts = state.data.installations
            let savedSelectedInst = state.data.selectedInstallationID
            state.data.installations = []
            state.data.selectedInstallationID = nil
            state.coreState = .stopped
            let noCoreHost = NSHostingView(rootView: popoverView)
            let noCoreHeight = ceil(noCoreHost.fittingSize.height)
            try renderSwiftUI(
                popoverView, size: NSSize(width: 356, height: noCoreHeight),
                appearance: .darkAqua, to: outDir?.appendingPathComponent("popover_nocore_dark.png"))
            try renderSwiftUI(
                popoverView, size: NSSize(width: 356, height: noCoreHeight),
                appearance: .aqua, to: outDir?.appendingPathComponent("popover_nocore_light.png"))
            state.data.installations = savedInsts
            state.data.selectedInstallationID = savedSelectedInst
            state.coreState = .running(info)
        }

        let sidePanelView = ProxyGroupSidePanelContent(
            state: state, groupName: "🚀 节点选择", maxListHeight: 320, onDismiss: {})
        try renderSwiftUI(
            sidePanelView, size: NSSize(width: 340, height: 356), appearance: .aqua,
            to: outDir?.appendingPathComponent("popover_sidepanel_zh_light.png"))
        try renderSwiftUI(
            sidePanelView, size: NSSize(width: 340, height: 356), appearance: .darkAqua,
            to: outDir?.appendingPathComponent("popover_sidepanel_zh_dark.png"))

        state.settings.general.language = .english
        try renderSwiftUI(
            popoverView, size: popSize, appearance: .aqua,
            to: outDir?.appendingPathComponent("popover_en_light.png"))
        state.settings.general.language = .simplifiedChinese

        // 3. Routing (820x550), Connections (960x600), Logs (780x550), Subscriptions (660x520), Core (560x580) windows
        try renderSwiftUI(
            RoutingWindowView(state: state), size: NSSize(width: 820, height: 550), appearance: .aqua,
            to: outDir?.appendingPathComponent("routing_zh.png"))
        try renderSwiftUI(
            ConnectionsWindowView(state: state), size: NSSize(width: 960, height: 600), appearance: .aqua,
            to: outDir?.appendingPathComponent("connections_zh.png"))
        try renderSwiftUI(
            LogsWindowView(state: state), size: NSSize(width: 780, height: 550), appearance: .aqua,
            to: outDir?.appendingPathComponent("logs_zh.png"))
        try renderSwiftUI(
            SubscriptionsWindowView(state: state), size: NSSize(width: 440, height: 500), appearance: .aqua,
            to: outDir?.appendingPathComponent("subscriptions_zh_light.png"))
        try renderSwiftUI(
            SubscriptionsWindowView(state: state), size: NSSize(width: 440, height: 500),
            appearance: .darkAqua,
            to: outDir?.appendingPathComponent("subscriptions_zh_dark.png"))
        let savedSubsForEmpty = state.data.subscriptions
        let savedSelectedSubID = state.data.selectedSubscriptionID
        state.data.subscriptions = []
        state.data.selectedSubscriptionID = nil
        try renderSwiftUI(
            SubscriptionsWindowView(state: state), size: NSSize(width: 440, height: 500), appearance: .aqua,
            to: outDir?.appendingPathComponent("subscriptions_empty_light.png"))
        try renderSwiftUI(
            SubscriptionsWindowView(state: state), size: NSSize(width: 440, height: 500),
            appearance: .darkAqua,
            to: outDir?.appendingPathComponent("subscriptions_empty_dark.png"))
        state.data.subscriptions = savedSubsForEmpty
        state.data.selectedSubscriptionID = savedSelectedSubID
        try renderSwiftUI(
            CoreWindowView(state: state), size: NSSize(width: 470, height: 550), appearance: .aqua,
            to: outDir?.appendingPathComponent("core_zh_light.png"))
        try renderSwiftUI(
            CoreWindowView(state: state), size: NSSize(width: 470, height: 550), appearance: .darkAqua,
            to: outDir?.appendingPathComponent("core_zh_dark.png"))

        // 4. Settings Window ALL 6 Configuration Tabs (exact 650x550 fixed spec, light + dark sample)
        XCTAssertEqual(
            SettingsTab.allCases,
            [.general, .tun, .systemProxy, .overrides, .resources, .controller])
        let tabBox = SettingsTabBox()
        for tab in SettingsTab.allCases {
            tabBox.tab = tab
            let settingsView = SettingsWindowView(state: state, selection: tabBox)
            try renderSwiftUI(
                settingsView,
                size: NSSize(width: 650, height: 550),
                appearance: .aqua,
                to: outDir?.appendingPathComponent("settings_\(tab.rawValue)_zh.png"))
        }
        tabBox.tab = .systemProxy
        state.settings.systemProxy.mode = .pac
        try renderSwiftUI(
            SettingsWindowView(state: state, selection: tabBox),
            size: NSSize(width: 650, height: 550),
            appearance: .aqua,
            to: outDir?.appendingPathComponent("settings_systemProxy_pac_zh.png"))
        state.settings.systemProxy.mode = .manual
        tabBox.tab = .general
        try renderSwiftUI(
            SettingsWindowView(state: state, selection: tabBox),
            size: NSSize(width: 650, height: 550),
            appearance: .darkAqua,
            to: outDir?.appendingPathComponent("settings_general_dark.png"))

        // Verify grouped Forms hide scroll content backgrounds in both Light and Dark appearances
        // so macOS 15 (Sequoia) and macOS 26 (Tahoe) render identical seamless window canvases.
        func collectScrollViews(in root: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            if let sv = root as? NSScrollView {
                found.append(sv)
            }
            for child in root.subviews {
                found.append(contentsOf: collectScrollViews(in: child))
            }
            return found
        }
        func assertTransparentFormScrollViews<V: View>(
            _ view: V, size: NSSize, label: String
        ) {
            for mode: NSAppearance.Name in [.aqua, .darkAqua] {
                let win = NSWindow(
                    contentRect: NSRect(origin: .zero, size: size),
                    styleMask: [.titled, .fullSizeContentView],
                    backing: .buffered,
                    defer: false)
                win.isReleasedWhenClosed = false
                win.appearance = NSAppearance(named: mode)
                let host = NSHostingView(
                    rootView: view.environment(\.colorScheme, mode == .darkAqua ? .dark : .light))
                win.contentView = host
                host.layoutSubtreeIfNeeded()
                win.displayIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
                let scrollViews = collectScrollViews(in: host)
                XCTAssertFalse(
                    scrollViews.isEmpty, "Expected mounted NSScrollView in \(label) (\(mode.rawValue))")
                for sv in scrollViews {
                    XCTAssertFalse(
                        sv.drawsBackground,
                        "NSScrollView in \(label) (\(mode.rawValue)) must keep drawsBackground == false")
                }
                win.contentView = nil
                win.close()
            }
        }
        assertTransparentFormScrollViews(
            CoreWindowView(state: state), size: NSSize(width: 470, height: 550), label: "CoreWindowView")
        assertTransparentFormScrollViews(
            NetworkRecoverySheet(state: state), size: NSSize(width: 480, height: 350),
            label: "NetworkRecoverySheet")
        for tab in SettingsTab.allCases {
            tabBox.tab = tab
            assertTransparentFormScrollViews(
                SettingsWindowView(state: state, selection: tabBox),
                size: NSSize(width: 650, height: 550),
                label: "SettingsWindowView.\(tab.rawValue)")
        }
        tabBox.tab = .general

        if let remoteSub = state.data.subscriptions.first(where: { $0.kind == .remote }) {
            try renderSwiftUI(
                SourceEditorSheet(state: state, subscription: remoteSub),
                size: NSSize(width: 500, height: 520),
                appearance: .aqua,
                to: outDir?.appendingPathComponent("sheet_source_editor_remote_zh.png"))
        }
        if let localSub = state.data.subscriptions.first(where: { $0.kind == .local }) {
            try renderSwiftUI(
                SourceEditorSheet(state: state, subscription: localSub),
                size: NSSize(width: 500, height: 520),
                appearance: .aqua,
                to: outDir?.appendingPathComponent("sheet_source_editor_local_zh.png"))
        }

        let sampleProvider = ProviderInfo(
            name: "cn-ip",
            kind: .rule,
            vehicleType: "HTTP",
            format: "YamlRule",
            count: 9735,
            updatedAt: Date()
        )
        try renderSwiftUI(
            ProviderInformationSheet(state: state, provider: sampleProvider, onRefreshed: {}),
            size: NSSize(width: 540, height: 420),
            appearance: .aqua,
            to: outDir?.appendingPathComponent("sheet_provider_info_light.png"))
        try renderSwiftUI(
            ProviderInformationSheet(state: state, provider: sampleProvider, onRefreshed: {}),
            size: NSSize(width: 540, height: 420),
            appearance: .darkAqua,
            to: outDir?.appendingPathComponent("sheet_provider_info_dark.png"))

        // 5. Window-Independent Floating Toast HUD Snapshots & Windowless Lifecycle Verification
        let toastCtrl = FloatingToastController(state: state)
        toastCtrl.install()
        defer { toastCtrl.shutdown() }

        state.showToast("已复制终端代理命令", style: .success, duration: .seconds(10))
        try await Task.sleep(for: .milliseconds(40))
        let toastWin = try XCTUnwrap(
            toastCtrl.panelWindow,
            "FloatingToastController must present its HUD panel with zero open FeatureWindows or Popover"
        )
        XCTAssertFalse(toastWin.canBecomeKey, "Floating toast panel must never steal key window focus")
        XCTAssertFalse(toastWin.canBecomeMain, "Floating toast panel must never become main window")
        XCTAssertTrue(
            toastWin.styleMask.contains(.nonactivatingPanel),
            "Floating toast panel must use .nonactivatingPanel"
        )
        if let panel = toastWin as? NSPanel {
            XCTAssertFalse(
                panel.hidesOnDeactivate,
                "hidesOnDeactivate must be false so background .accessory menu actions still show Toast"
            )
        }
        if let contentView = toastWin.contentView {
            // Transparent shadow margin must pass clicks through (hitTest == nil)
            XCTAssertNil(contentView.hitTest(NSPoint(x: 4, y: 4)))
            // Center of the pill must accept clicks (hitTest != nil) and support first-mouse dismissal
            let centerPoint = NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
            XCTAssertNotNil(contentView.hitTest(centerPoint))
            XCTAssertTrue(contentView.acceptsFirstMouse(for: nil))
            XCTAssertTrue(contentView.accessibilityPerformPress())
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(state.statusToast, "Pressing toast pill must dismiss statusToast")
        XCTAssertNil(toastCtrl.panelWindow, "Dismissed toast must detach active panelWindow")

        let successToast = ZStack {
            Color(white: 0.95)
            FloatingToastBanner(message: "已复制终端代理命令", style: .success)
        }
        let successToastDark = ZStack {
            Color(white: 0.08)
            FloatingToastBanner(message: "已复制终端代理命令", style: .success)
        }
        try renderSwiftUI(
            successToast,
            size: NSSize(width: 320, height: 84),
            appearance: .aqua,
            to: outDir?.appendingPathComponent("toast_hud_success_light.png"))
        try renderSwiftUI(
            successToastDark,
            size: NSSize(width: 320, height: 84),
            appearance: .darkAqua,
            to: outDir?.appendingPathComponent("toast_hud_success_dark.png"))

        let errorToast = ZStack {
            Color(white: 0.95)
            FloatingToastBanner(
                message: "无法切换节点：核心管理接口响应超时，请检查内核运行状态",
                style: .error
            )
        }
        let errorToastDark = ZStack {
            Color(white: 0.08)
            FloatingToastBanner(
                message: "无法切换节点：核心管理接口响应超时，请检查内核运行状态",
                style: .error
            )
        }
        try renderSwiftUI(
            errorToast,
            size: NSSize(width: 464, height: 104),
            appearance: .aqua,
            to: outDir?.appendingPathComponent("toast_hud_error_light.png"))
        try renderSwiftUI(
            errorToastDark,
            size: NSSize(width: 464, height: 104),
            appearance: .darkAqua,
            to: outDir?.appendingPathComponent("toast_hud_error_dark.png"))
        state.dismissToast()

        // 6. Subscription Switcher Dropdown Menu Row Stack Snapshots (Light + Dark)
        let menuController = ProxyGroupSidePanelController()
        let builtMenu = menuController.buildSubscriptionMenu(state: state)
        let rowViews = builtMenu.items.compactMap { $0.view as? SubscriptionMenuItemView }
        if !rowViews.isEmpty {
            let menuW = rowViews[0].bounds.width
            let totalH = rowViews.reduce(CGFloat(10)) { $0 + $1.bounds.height }
            for (name, appMode, bg) in [
                ("subscription_menu_zh_light.png", NSAppearance.Name.aqua, NSColor(white: 0.98, alpha: 1)),
                ("subscription_menu_zh_dark.png", NSAppearance.Name.darkAqua, NSColor(white: 0.16, alpha: 1)),
            ] {
                let hostBox = NSView(frame: NSRect(x: 0, y: 0, width: menuW, height: totalH))
                hostBox.wantsLayer = true
                hostBox.layer?.backgroundColor = bg.cgColor
                hostBox.layer?.cornerRadius = 11
                var cursorY = totalH - 5
                for sub in state.subscriptions {
                    let trimmedErr = sub.lastError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let itemSubtitle = builtMenu.items.first(where: { $0.title == sub.name })?.subtitle ?? ""
                    let rv = SubscriptionMenuItemView(
                        title: sub.name,
                        subtitle: itemSubtitle,
                        hasError: !trimmedErr.isEmpty,
                        isSelected: sub.id == state.selectedSubscriptionID,
                        isEnabled: true,
                        width: menuW
                    )
                    rv.appearance = NSAppearance(named: appMode)
                    cursorY -= rv.bounds.height
                    rv.frame.origin = NSPoint(x: 0, y: cursorY)
                    hostBox.addSubview(rv)
                }
                try renderView(
                    hostBox,
                    size: NSSize(width: menuW, height: totalH),
                    appearance: appMode,
                    to: outDir?.appendingPathComponent(name)
                )
            }
        }
    }

    @MainActor
    func testTableHitTestingAndCodeEditorLifecycleRegressions() throws {
        _ = NSApplication.shared

        // 1. ContextMenuTableView hit-testing: static labels/chevrons trigger row click;
        //    interactive buttons and Ctrl+Click do NOT trigger row click.
        final class TestRowCell: NSTableCellView {
            let staticLabel = NSTextField(labelWithString: "Connection Row")
            let chevronImage = NSImageView()
            let closeButton = NSButton(frame: NSRect(x: 240, y: 6, width: 24, height: 24))

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                staticLabel.frame = NSRect(x: 12, y: 8, width: 140, height: 18)
                chevronImage.frame = NSRect(x: 160, y: 8, width: 16, height: 16)
                addSubview(staticLabel)
                addSubview(chevronImage)
                addSubview(closeButton)
            }
            required init?(coder: NSCoder) { fatalError() }
        }

        let cell = TestRowCell(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        XCTAssertFalse(
            ContextMenuTableView.isInteractiveSubcontrol(cell.staticLabel, inside: cell),
            "Static NSTextField label must not swallow row click")
        XCTAssertFalse(
            ContextMenuTableView.isInteractiveSubcontrol(cell.chevronImage, inside: cell),
            "Decorative NSImageView chevron must not swallow row click")
        XCTAssertTrue(
            ContextMenuTableView.isInteractiveSubcontrol(cell.closeButton, inside: cell),
            "Interactive NSButton inside cell must bypass row click")

        var clickedRows: [Int] = []
        let tableHost = NSHostingView(
            rootView: RecycledTableView(
                items: ["row-0"],
                reloadToken: 1,
                fixedRowHeight: 36,
                cellIdentifier: { _ in NSUserInterfaceItemIdentifier("TestRow") },
                makeCell: { _ in TestRowCell(frame: NSRect(x: 0, y: 0, width: 300, height: 36)) },
                configureCell: { _, _, _ in },
                onRowClick: { _, idx in clickedRows.append(idx) }
            )
        )
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        win.contentView = tableHost
        tableHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))

        func findTable(in root: NSView) -> ContextMenuTableView? {
            if let tv = root as? ContextMenuTableView { return tv }
            for sub in root.subviews {
                if let found = findTable(in: sub) { return found }
            }
            return nil
        }

        let tableView = try XCTUnwrap(findTable(in: tableHost))
        tableView.layoutSubtreeIfNeeded()
        let mountedCell = try XCTUnwrap(
            tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? TestRowCell)

        // Primary click on static label -> invokes onRowClick(0)
        let labelPtInWin = mountedCell.staticLabel.convert(NSPoint(x: 20, y: 8), to: nil)
        if let clickOnLabel = NSEvent.mouseEvent(
            with: .leftMouseDown, location: labelPtInWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0)
        {
            tableView.mouseDown(with: clickOnLabel)
        }
        XCTAssertEqual(clickedRows, [0], "Clicking static text label in row must fire onRowClick")

        // Ctrl+Click on static label -> context menu gesture, must NOT fire onRowClick
        if let ctrlClick = NSEvent.mouseEvent(
            with: .leftMouseDown, location: labelPtInWin, modifierFlags: [.control],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 1.0)
        {
            tableView.mouseDown(with: ctrlClick)
        }
        XCTAssertEqual(clickedRows, [0], "Ctrl+Click must not trigger primary row action")
        win.contentView = nil

        // 2. NativeYAMLEditor builds explicit TextKit 1 stack, keeps NSTextStorage alive while mounted,
        //    and frees CodeEditorTextView + NSTextStorage cleanly on SwiftUI unmount after UndoManager use.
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
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false)
                hostWin.isReleasedWhenClosed = false
                hostWin.contentView = host
                autoreleasepool {
                    MainActor.assumeIsolated {
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                    }
                }

                if let tv = findCodeEditor(in: host) {
                    XCTAssertNil(tv.textLayoutManager, "Editor must initialize directly in TextKit 1")
                    XCTAssertNotNil(tv.textStorage)
                    XCTAssertEqual(
                        tv.layoutManager?.allowsNonContiguousLayout,
                        false,
                        "Contiguous layout prevents word-wrapped YAML lines from drifting or jittering during scroll"
                    )
                    let um = tv.undoManager
                    XCTAssertNotNil(um)
                    um?.registerUndo(withTarget: tv) { target in
                        target.string = "undo"
                    }
                    weakUndo = um
                    weakEditor = tv
                    weakStorage = tv.textStorage
                } else {
                    XCTFail("Expected mounted CodeEditorTextView")
                }
                // Unmount NativeYAMLEditor via SwiftUI so real dismantleNSView runs
                host.rootView = AnyView(EmptyView())
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
                hostWin.makeFirstResponder(nil)
                hostWin.contentView = nil
                hostWin.close()
            }
        }
        // macOS 26 AppKit schedules a ~500ms internal teardown timer on NSTextView instances.
        for _ in 0..<24 where weakEditor != nil || weakStorage != nil || weakUndo != nil {
            autoreleasepool {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
        XCTAssertNil(weakUndo, "Editor UndoManager must deallocate on dismantleNSView")
        XCTAssertNil(weakStorage, "TextKit 1 NSTextStorage must deallocate on dismantleNSView")
        XCTAssertNil(
            weakEditor, "CodeEditorTextView must deallocate cleanly after dismantleNSView clears UndoManager")

        // 3. Large (>100 KB) word-wrapped YAML preview scroll stability:
        //    Scrolling across wrapped `nameserver-policy` / rule lines must never mutate document height
        //    or shift `clipView.bounds.origin.y` via `NSTextStorage` layout invalidation.
        var largeLines: [String] = ["dns:", "  enable: true", "  nameserver-policy:"]
        let wrappedPolicyKey =
            "    ? \"+.airtable.com,+.airtableusercontent.com,+.asana.com,+.atlassian.com,+.atlassian.net,+.calendar.google.com,+.canva.com,+.docs.google.com,+.drive.google.com,+.github.com\""
        for idx in 0..<450 {
            largeLines.append(wrappedPolicyKey)
            largeLines.append("    : https://dns.google/dns-query#PROXY-\(idx)")
            largeLines.append("  - DOMAIN-SUFFIX,example-\(idx).com,DIRECT")
        }
        let largeYAML = largeLines.joined(separator: "\n")
        XCTAssertGreaterThan(largeYAML.utf16.count, 100_000)

        let previewHost = NSHostingView(
            rootView: NativeYAMLEditor(text: .constant(largeYAML), syntax: .yaml, readOnly: true)
        )
        let previewWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        previewWin.isReleasedWhenClosed = false
        previewWin.contentView = previewHost
        previewHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        if let tv = findCodeEditor(in: previewHost),
            let lm = tv.layoutManager,
            let tc = tv.textContainer,
            let clipView = tv.enclosingScrollView?.contentView
        {
            lm.ensureLayout(for: tc)
            tv.layoutSubtreeIfNeeded()
            let initialDocHeight = lm.usedRect(for: tc).height
            XCTAssertGreaterThan(initialDocHeight, 2000)

            for targetY in [CGFloat(480), 1650, 3800, 1200, 0] {
                clipView.scroll(to: NSPoint(x: 0, y: targetY))
                tv.enclosingScrollView?.reflectScrolledClipView(clipView)
                NotificationCenter.default.post(
                    name: NSView.boundsDidChangeNotification,
                    object: clipView
                )
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                XCTAssertEqual(
                    clipView.bounds.origin.y,
                    targetY,
                    accuracy: 0.01,
                    "ClipView scroll Y must never drift or jump during scrolling"
                )
                XCTAssertEqual(
                    lm.usedRect(for: tc).height,
                    initialDocHeight,
                    accuracy: 0.01,
                    "Document layout height must stay 100% constant across scroll positions"
                )
            }
        } else {
            XCTFail("Expected mounted read-only CodeEditorTextView")
        }
        previewWin.contentView = nil
        previewWin.close()
    }

    @MainActor
    func testFinalConvergenceStopShutdownSyncAndInlineDraftZeroLag() async throws {
        // 1. InlineOverrideDraftModel updates currentText & isDirty synchronously with zero debounce lag
        //    while firing @Observable invalidation only on clean <-> dirty transitions.
        let draft = InlineOverrideDraftModel()
        draft.load("dns:\n  enable: true\n")
        XCTAssertFalse(draft.isDirty)
        XCTAssertEqual(draft.currentText, "dns:\n  enable: true\n")

        final class Flag: @unchecked Sendable { var count = 0 }
        let dirtyObserver = Flag()
        _ = withObservationTracking {
            draft.isDirty
        } onChange: {
            dirtyObserver.count += 1
        }
        draft.updateFromEditor("dns:\n  enable: false\n")
        XCTAssertTrue(draft.isDirty, "First edit must mark draft dirty synchronously (0ms lag)")
        XCTAssertEqual(draft.currentText, "dns:\n  enable: false\n")
        XCTAssertEqual(dirtyObserver.count, 1)

        let repeatObserver = Flag()
        _ = withObservationTracking {
            draft.isDirty
        } onChange: {
            repeatObserver.count += 1
        }
        draft.updateFromEditor("dns:\n  enable: false\n# trailing paste\n")
        XCTAssertEqual(
            draft.currentText, "dns:\n  enable: false\n# trailing paste\n",
            "Subsequent edits must be readable synchronously on immediate Save/Preview")
        XCTAssertEqual(
            repeatObserver.count, 0, "Subsequent edits while already dirty must not re-fire isDirty")

        // 2. Concurrent stopCore() and shutdown() during post-save sync must NEVER roll back or delete persisted files
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-conv")
        try Self.writeMockCore(to: mockBin)

        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        let baseRemoteYAML = """
            mode: rule
            proxies:
              - name: HK-01
                type: http
                server: 127.0.0.1
                port: 1
            proxy-groups:
              - name: Proxy
                type: select
                proxies: [HK-01]
            rules:
              - MATCH,Proxy
            """
        server.setRoute("/conv.yaml", body: Data(baseRemoteYAML.utf8))

        let state = AppState(storage: storage)
        state.settings.controller.port = try freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)
        try await state.addRemoteSubscription(
            name: "ConvSub", url: server.url(for: "/conv.yaml"), proxyRoute: .direct)
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        await state.startCore()
        XCTAssertTrue(state.coreState.isRunning)

        // 2a. Add global override -> wait until core sync is actively reloading -> stopCore()
        let addStopTask = Task { @MainActor in
            try await state.addOverride(
                name: "KeepOnStop",
                yaml: "slow-reload-trigger: true\n+rules:\n  - DOMAIN,keep-stop.example,DIRECT\n",
                enabledGlobally: true,
                showErrorToast: false)
        }
        for _ in 0..<200
        where !(state.overrides.contains { $0.name == "KeepOnStop" } && state.isCoreLifecycleBusy) {
            try await Task.sleep(for: .milliseconds(15))
        }
        await state.stopCore()
        do {
            try await addStopTask.value
        } catch {
            XCTFail("2a addStopTask threw: \(error)")
            return
        }

        XCTAssertEqual(state.coreState, .stopped)
        guard let keepStopOv = state.overrides.first(where: { $0.name == "KeepOnStop" }) else {
            XCTFail("2a missing KeepOnStop in \(state.overrides)")
            return
        }
        XCTAssertTrue(
            storage.readOverrideBody(id: keepStopOv.id).contains("keep-stop.example"),
            "Stopping core during post-save sync must not delete the newly saved override")

        // 2b. Refresh active remote subscription -> wait until post-write core sync is reloading -> stopCore()
        _ = await state.deleteOverride(keepStopOv.id, showErrorToast: false)
        await state.startCore()
        XCTAssertTrue(state.coreState.isRunning)

        let updatedRemoteYAML =
            "slow-reload-trigger: true\n"
            + baseRemoteYAML.replacingOccurrences(of: "HK-01", with: "SG-02")
        server.setRoute(
            "/conv.yaml",
            body: Data(updatedRemoteYAML.utf8),
            headers: ["Subscription-Userinfo": "upload=4096; download=8192; total=1048576"])
        let refreshStopTask = Task { @MainActor in
            await state.refreshSubscription(
                subID, notifyError: true, showErrorToast: false, showSuccessToast: false)
        }
        for _ in 0..<200
        where
            !(state.subscriptions.first { $0.id == subID }?.usage?.uploadBytes == 4096
            && state.isCoreLifecycleBusy)
        {
            try await Task.sleep(for: .milliseconds(15))
        }
        await state.stopCore()
        let refreshErr = await refreshStopTask.value
        XCTAssertNil(refreshErr, "Stopping core during post-refresh sync must not fail subscription refresh")
        XCTAssertNil(state.subscriptions.first { $0.id == subID }?.lastError)
        XCTAssertTrue(
            (try storage.readSubscriptionBody(id: subID)).contains("SG-02"),
            "Freshly validated subscription body must not be rolled back when user stops core")

        // 2c. Add global override -> wait until core sync is actively reloading -> shutdown()
        server.setRoute("/conv.yaml", body: Data(baseRemoteYAML.utf8))
        _ = await state.refreshSubscription(
            subID, notifyError: false, showErrorToast: false, showSuccessToast: false)
        await state.startCore()
        XCTAssertTrue(state.coreState.isRunning)

        let addShutdownTask = Task { @MainActor in
            try await state.addOverride(
                name: "KeepOnShutdown",
                yaml: "slow-reload-trigger: true\n+rules:\n  - DOMAIN,keep-quit.example,DIRECT\n",
                enabledGlobally: true,
                showErrorToast: false)
        }
        for _ in 0..<200
        where !(state.overrides.contains { $0.name == "KeepOnShutdown" } && state.isCoreLifecycleBusy) {
            try await Task.sleep(for: .milliseconds(15))
        }
        await state.shutdown()
        do {
            try await addShutdownTask.value
        } catch {
            XCTFail("2c addShutdownTask threw: \(error)")
            return
        }

        let reloaded = CYStorage(rootURL: storage.rootURL).loadState()
        guard let persistedOv = reloaded.overrides.first(where: { $0.name == "KeepOnShutdown" }) else {
            XCTFail("2c missing KeepOnShutdown in reloaded \(reloaded.overrides.map(\.name))")
            return
        }
        XCTAssertTrue(
            storage.readOverrideBody(id: persistedOv.id).contains("keep-quit.example"),
            "App shutdown during post-save sync must keep state.json and override YAML consistent on disk")
    }

    @MainActor
    func testOverridesDraftIsolationWindowSaveAndAtomicRollback() async throws {
        XCTAssertTrue(
            SettingsTab.overrides.hasHeaderSaveButton,
            "Overrides tab must display the header Save button like other form-based settings modules")

        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-ov-draft")
        try Self.writeMockCore(to: mockBin)

        let state = AppState(storage: storage)
        state.settings.controller.port = try freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)

        try await state.addOverride(
            name: "SavedGlobal",
            yaml: "+rules:\n  - DOMAIN,saved-global.example,DIRECT\n",
            enabledGlobally: true,
            showErrorToast: false)
        try await state.addOverride(
            name: "SavedSubRef",
            yaml: "+rules:\n  - DOMAIN,saved-sub.example,DIRECT\n",
            enabledGlobally: false,
            showErrorToast: false)
        let savedGlobalID = try XCTUnwrap(state.overrides.first { $0.name == "SavedGlobal" }?.id)
        let savedSubRefID = try XCTUnwrap(state.overrides.first { $0.name == "SavedSubRef" }?.id)

        let baseSubYAML = """
            proxies:
              - { name: HK-01, type: http, server: 127.0.0.1, port: 8080 }
            proxy-groups:
              - { name: Proxy, type: select, proxies: [HK-01] }
            rules:
              - MATCH,Proxy
            """
        try await state.addLocalSubscription(
            name: "LocalSub",
            yaml: baseSubYAML,
            enabledOverrideIDs: [savedSubRefID])
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        // Render Settings window on Overrides tab (light & dark) to verify layout & Save chrome.
        let tabBox = SettingsTabBox()
        tabBox.tab = .overrides
        try renderSwiftUI(
            SettingsWindowView(state: state, selection: tabBox),
            size: NSSize(width: 650, height: 550),
            appearance: .aqua,
            to: nil)
        try renderSwiftUI(
            SettingsWindowView(state: state, selection: tabBox),
            size: NSSize(width: 650, height: 550),
            appearance: .darkAqua,
            to: nil)

        // 1. Draft edits must NOT mutate saved state, disk files, running core PID, or Subscription preview before Save.
        let draft = OverridesDraftModel()
        draft.loadIfNeeded(from: state)
        XCTAssertFalse(draft.isDirty)
        XCTAssertEqual(draft.library.map(\.id), [savedGlobalID, savedSubRefID])
        XCTAssertEqual(draft.globalIDs, [savedGlobalID])

        let originalGlobalYAML = draft.yamlForEditing(id: savedGlobalID, storage: storage)
        draft.upsertOverride(
            id: savedGlobalID,
            name: "SavedGlobalEdited",
            yaml: "+rules:\n  - DOMAIN,draft-only.example,DIRECT\n")
        draft.upsertOverride(
            id: nil,
            name: "UnsavedNew",
            yaml: "+rules:\n  - DOMAIN,unsaved-new.example,DIRECT\n")
        let unsavedNewID = try XCTUnwrap(draft.library.first { $0.name == "UnsavedNew" }?.id)
        draft.setGlobalIDs([unsavedNewID, savedGlobalID])
        XCTAssertTrue(draft.isDirty)

        // Subscriptions module continues reading ONLY saved override library prior to clicking Save.
        XCTAssertEqual(state.overrides.map(\.name), ["SavedGlobal", "SavedSubRef"])
        XCTAssertEqual(state.resolvedGlobalOverrideIDs, [savedGlobalID])
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        let previewBeforeSave = try state.previewCompiledConfig(for: subID)
        XCTAssertTrue(previewBeforeSave.contains("saved-global.example"))
        XCTAssertFalse(previewBeforeSave.contains("draft-only.example"))
        XCTAssertFalse(previewBeforeSave.contains("unsaved-new.example"))

        // Reversing draft changes restores clean state (`isDirty == false`).
        draft.deleteFromLibrary(unsavedNewID)
        draft.upsertOverride(id: savedGlobalID, name: "SavedGlobal", yaml: originalGlobalYAML)
        draft.setGlobalIDs([savedGlobalID])
        XCTAssertFalse(draft.isDirty)

        // 2. Pre-validation failure (`-t`) rejects BEFORE touching disk or restarting running core.
        draft.upsertOverride(
            id: savedGlobalID,
            name: "BrokenGlobal",
            yaml: "invalid-trigger: true\n+rules:\n  - DOMAIN,broken.example,DIRECT\n")
        XCTAssertTrue(draft.isDirty)
        do {
            _ = try await state.applyOverridesDraft(
                library: draft.library,
                editedYAMLByID: draft.editedYAMLByID,
                globalIDs: draft.globalIDs,
                showErrorToast: false)
            XCTFail("Expected coreValidationFailed before touching disk")
        } catch let err as AppError {
            if case .coreValidationFailed = err {
            } else {
                XCTFail("Expected coreValidationFailed, got \(err)")
            }
        }
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("saved-global.example"))
        XCTAssertEqual(state.overrides.map(\.name), ["SavedGlobal", "SavedSubRef"])
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        // 3. Combined Settings (Appearance only -> coreSettingsUnchanged) + Override commit reloads core atomically.
        draft.upsertOverride(
            id: savedGlobalID,
            name: "SavedGlobalV2",
            yaml: "+rules:\n  - DOMAIN,committed-v2.example,DIRECT\n")
        var candidateSettings = state.settings
        candidateSettings.general.appearance = .dark
        let staged = try await state.stageOverridesDraft(
            library: draft.library,
            editedYAMLByID: draft.editedYAMLByID,
            globalIDs: draft.globalIDs,
            candidateSettings: candidateSettings)
        XCTAssertTrue(staged.activeOverridesChanged)
        state.settings = candidateSettings
        let combinedErr = await state.saveSettingsAndSyncCore(
            forceCoreSync: staged.activeOverridesChanged,
            showErrorToast: false,
            showSavedToast: false)
        state.pendingValidatedCompile = nil
        XCTAssertNil(combinedErr)
        draft.markSaved(from: state)
        XCTAssertFalse(draft.isDirty)

        let pidAfterSave = try XCTUnwrap(state.coreState.runningInfo?.pid)
        XCTAssertNotEqual(
            pidAfterSave, initialPID, "Core must reload when active override changes alongside appearance")
        let previewAfterSave = try state.previewCompiledConfig(for: subID)
        XCTAssertTrue(previewAfterSave.contains("committed-v2.example"))

        // 4. Runtime core sync failure after staging rolls back deleted/edited overrides and subscription refs.
        draft.deleteFromLibrary(savedSubRefID)
        draft.upsertOverride(
            id: savedGlobalID,
            name: "RuntimeFailGlobal",
            yaml: "runtime-fail-trigger: true\n+rules:\n  - DOMAIN,fail-runtime.example,DIRECT\n")
        draft.upsertOverride(
            id: nil,
            name: "RollbackNew",
            yaml: "+rules:\n  - DOMAIN,rollback-new.example,DIRECT\n")
        let rollbackNewID = try XCTUnwrap(draft.library.first { $0.name == "RollbackNew" }?.id)

        let runtimeErr = try await state.applyOverridesDraft(
            library: draft.library,
            editedYAMLByID: draft.editedYAMLByID,
            globalIDs: draft.globalIDs,
            showErrorToast: false)
        XCTAssertNotNil(runtimeErr, "Expected runtime core start failure")
        XCTAssertEqual(state.overrides.map(\.name), ["SavedGlobalV2", "SavedSubRef"])
        XCTAssertEqual(state.subscriptions.first?.enabledOverrideIDs, [savedSubRefID])
        XCTAssertTrue(storage.readOverrideBody(id: savedGlobalID).contains("committed-v2.example"))
        XCTAssertTrue(storage.readOverrideBody(id: savedSubRefID).contains("saved-sub.example"))
        XCTAssertEqual(storage.readOverrideBody(id: rollbackNewID), "")

        await state.shutdown()
    }

    @MainActor
    private func renderSwiftUI<V: View>(
        _ view: V, size: NSSize, appearance: NSAppearance.Name, to fileURL: URL?
    ) throws {
        let host = NSHostingView(rootView: view)
        try renderView(host, size: size, appearance: appearance, to: fileURL)
    }

    @MainActor
    private func renderView(_ view: NSView, size: NSSize, appearance: NSAppearance.Name, to fileURL: URL?)
        throws
    {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.appearance = NSAppearance(named: appearance)
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.wantsLayer = true
        container.layer?.backgroundColor =
            (appearance == .darkAqua ? NSColor(white: 0.14, alpha: 1) : NSColor.windowBackgroundColor).cgColor
        view.frame = NSRect(origin: .zero, size: size)
        container.addSubview(view)
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))

        guard let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) else {
            XCTFail("Failed to allocate bitmap rep for \(view)")
            return
        }
        container.cacheDisplay(in: container.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 200)
        if let fileURL {
            try png.write(to: fileURL, options: .atomic)
        }
        window.contentView = nil
    }

    // MARK: - Helpers

    private static func gzipData(_ raw: Data) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-c"]
        let inP = Pipe()
        let outP = Pipe()
        p.standardInput = inP
        p.standardOutput = outP
        try p.run()
        DispatchQueue.global().async {
            try? inP.fileHandleForWriting.write(contentsOf: raw)
            try? inP.fileHandleForWriting.close()
        }
        let out = outP.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw AppError.coreProcessFailed("gzip failed") }
        return out
    }

    private static func writeMockCore(
        to url: URL,
        version: String = "v1.19.34-mock",
        failValidateAlways: Bool = false,
        failTunValidateWithConflict: Bool = false
    ) throws {
        let script = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, sys, time
            from http.server import HTTPServer, BaseHTTPRequestHandler
            from socketserver import ThreadingMixIn
            from urllib.parse import urlparse

            if "-v" in sys.argv:
                print("Mihomo Meta \(version) darwin arm64")
                sys.exit(0)

            cfg_path = None
            for i, a in enumerate(sys.argv):
                if a == "-f" and i + 1 < len(sys.argv):
                    cfg_path = sys.argv[i + 1]
            text = open(cfg_path, "r", encoding="utf-8").read() if cfg_path else ""

            if "-t" in sys.argv:
                if \(failValidateAlways ? "True" : "False") or "invalid-trigger" in text:
                    sys.stderr.write("FATA[0000] configuration validation failed\\n")
                    sys.exit(1)
                if \(failTunValidateWithConflict ? "True" : "False") and re.search(r'(?ms)^tun:\\s*\\n(?:  .*\\n)*?  enable:\\s*true', text):
                    sys.stderr.write("FATA[0000] configure tun interface: route ip+net: already present\\n")
                    sys.exit(1)
                sys.exit(0)

            def extract(pattern, default):
                m = re.search(pattern, text, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            ec = extract(r'^external-controller:\\s*(.+)$', '127.0.0.1:9090')
            port = int(ec.split(':')[-1])
            secret = extract(r'^secret:\\s*(.+)$', '')
            mixed_port = int(extract(r'^mixed-port:\\s*(\\d+)', '7890'))

            state = {"mode": "rule", "log-level": "info", "allow-lan": False, "ipv6": False, "mixed-port": mixed_port, "port": 0, "socks-port": 0, "tun": {"enable": False}}

            def ws_send(sock, payload):
                d = payload.encode("utf-8")
                sock.sendall(bytes([0x81, len(d)]) + d)

            class Server(ThreadingMixIn, HTTPServer):
                daemon_threads = True
                allow_reuse_address = True
                def server_bind(self):
                    super(HTTPServer, self).server_bind()
                    self.server_name = "127.0.0.1"
                    self.server_port = self.server_address[1]

            class H(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *args): pass
                def ok_auth(self):
                    if secret and self.headers.get("Authorization") != f"Bearer {secret}":
                        self.send_json(401, {"message": "unauthorized"})
                        return False
                    return True
                def send_json(self, code, obj):
                    b = json.dumps(obj).encode()
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(b)))
                    self.end_headers()
                    self.wfile.write(b)
                def do_GET(self):
                    if not self.ok_auth(): return
                    p = urlparse(self.path).path
                    if self.headers.get("Upgrade", "").lower() == "websocket":
                        key = self.headers.get("Sec-WebSocket-Key", "")
                        acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                        self.connection.sendall(f"HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: {acc}\\r\\n\\r\\n".encode())
                        try:
                            for _ in range(5):
                                if p == "/traffic": ws_send(self.connection, json.dumps({"up": 4096, "down": 8192}))
                                elif p == "/memory": ws_send(self.connection, json.dumps({"inuse": 8388608, "oslimit": 0}))
                                elif p == "/logs": ws_send(self.connection, json.dumps({"type": "info", "payload": "ok"}))
                                time.sleep(0.05)
                        except Exception:
                            pass
                        finally:
                            self.close_connection = True
                        return
                    if p == "/version": self.send_json(200, {"version": "\(version)"})
                    elif p == "/configs": self.send_json(200, state)
                    elif p == "/proxies": self.send_json(200, {"proxies": {"Proxy": {"name": "Proxy", "type": "Selector", "now": "HK-01", "all": ["HK-01"]}, "HK-01": {"name": "HK-01", "type": "HTTP", "alive": True}}})
                    else: self.send_json(200, {})

            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            if "runtime-fail-trigger" in text:
                sys.stderr.write("FATA[0000] runtime bind failed\\n")
                sys.exit(1)
            if "slow-reload-trigger" in text:
                time.sleep(0.35)

            srv = Server(("127.0.0.1", port), H)
            srv.serve_forever()
            """
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @MainActor
    func testConnectionProcessIconsDecodingAndWindowRelease() async throws {
        _ = NSApplication.shared

        // 1. Outermost .app bundle extraction (handles nested Helpers, Cryptex paths, and non-app paths)
        XCTAssertEqual(
            ConnectionProcessIconCache.enclosingAppBundlePath(
                for:
                    "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
            "/Applications/Google Chrome.app")
        XCTAssertEqual(
            ConnectionProcessIconCache.enclosingAppBundlePath(
                for:
                    "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari"
            ),
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app")
        XCTAssertNil(ConnectionProcessIconCache.enclosingAppBundlePath(for: "/usr/bin/curl"))
        XCTAssertNil(
            ConnectionProcessIconCache.enclosingAppBundlePath(for: "/Applications/My.App.Viewer/bin"))
        XCTAssertNil(ConnectionProcessIconCache.enclosingAppBundlePath(for: ""))

        // 2. Semantic fallback symbols for CLI tools, system daemons, and unknown processes
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(process: "curl", processPath: "/usr/bin/curl"),
            "terminal")
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(
                process: "custom-cli", processPath: "/opt/homebrew/bin/custom-cli"),
            "terminal")
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(process: "cloudd", processPath: ""),
            "icloud")
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(
                process: "mDNSResponder", processPath: "/usr/sbin/mDNSResponder"),
            "network")
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(process: "trustd", processPath: "/usr/libexec/trustd"),
            "checkmark.shield")
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(process: "", processPath: ""),
            "globe")

        // 3.Mihomo /connections decoding of processPath, displayProcess fallback, and search query matching
        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        let connectionsJSON = """
            {
              "downloadTotal": 2048,
              "uploadTotal": 1024,
              "connections": [
                {
                  "id": "c-1",
                  "metadata": {
                    "network": "tcp",
                    "type": "TUN",
                    "sourceIP": "198.18.0.1",
                    "destinationIP": "142.250.189.174",
                    "sourcePort": "52001",
                    "destinationPort": "443",
                    "host": "www.google.com",
                    "process": "Google Chrome Helper",
                    "processPath": "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
                  },
                  "upload": 512,
                  "download": 1024,
                  "start": "2026-11-29T05:30:00.000Z",
                  "chains": ["HK-01", "Proxy"],
                  "rule": "DOMAIN-SUFFIX",
                  "rulePayload": "google.com"
                },
                {
                  "id": "c-2",
                  "metadata": {
                    "network": "tcp",
                    "type": "HTTP",
                    "sourceIP": "127.0.0.1",
                    "destinationIP": "140.82.112.4",
                    "sourcePort": "52002",
                    "destinationPort": "443",
                    "host": "github.com",
                    "process": "",
                    "processPath": "/usr/bin/git-remote-https"
                  },
                  "upload": 512,
                  "download": 1024,
                  "start": "2026-11-29T05:30:01.000Z",
                  "chains": ["DIRECT"],
                  "rule": "MATCH",
                  "rulePayload": ""
                }
              ]
            }
            """
        server.setRoute(
            "/connections",
            body: Data(connectionsJSON.utf8),
            headers: ["Content-Type": "application/json"])

        let session = MihomoSession(
            endpoint: CoreControllerEndpoint(host: "127.0.0.1", port: Int(server.port), secret: ""))
        defer { session.close() }
        let snap = try await session.connections()
        XCTAssertEqual(snap.connections.count, 2)
        XCTAssertEqual(
            snap.connections[0].processPath,
            "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        )
        XCTAssertTrue(snap.connections[0].matchesQuery("Google Chrome.app"))
        XCTAssertEqual(snap.connections[1].displayProcess, "git-remote-https")

        // 4. Downsampled thumbnail sharing across main app & helper paths + deterministic release on clear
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
                XCTAssertTrue(
                    img1 === img2, "Main app and nested helper must share a single cached thumbnail")
                XCTAssertEqual(img1.size, NSSize(width: 32, height: 32))
                weakIcon = img1
            } else {
                XCTFail("Expected Finder.app to resolve to a real .app thumbnail")
            }
            XCTAssertGreaterThan(cache.cachedEntryCount, 0)
            cache.removeAll()
        }
        XCTAssertEqual(cache.cachedEntryCount, 0)
        XCTAssertNil(weakIcon, "Cached NSImage thumbnail must be deallocated once cache is cleared")

        // 5. Closing the Connections window tears down controller and releases view hierarchy
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cy-conn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = AppStorage(rootURL: dir)
        let state = AppState(storage: storage)
        let wm = WindowManager(state: state)
        weak var weakController: FeatureWindowController?
        autoreleasepool {
            wm.show(.connections)
            if let ctrl = wm.activeController(for: .connections) {
                weakController = ctrl
                ctrl.window?.close()
            } else {
                XCTFail("Expected Connections window controller to be created")
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(wm.activeController(for: .connections))
        XCTAssertFalse(wm.hasOpenWindows)
        XCTAssertNil(weakController, "FeatureWindowController for Connections must deallocate after close")

        // 6. Standalone Subscriptions & Core windows open, localize titles, and deallocate cleanly on close
        weak var weakSubsController: FeatureWindowController?
        weak var weakCoreController: FeatureWindowController?
        autoreleasepool {
            state.data.subscriptions = [
                Subscription(
                    name: "RemoteSub", kind: .remote, url: URL(string: "https://example.com/sub.yaml"))
            ]
            wm.show(.subscriptions)
            wm.show(.core)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            if let subsCtrl = wm.activeController(for: .subscriptions),
                let coreCtrl = wm.activeController(for: .core)
            {
                if let win = subsCtrl.window, let hostView = win.contentView, let root = hostView.superview {
                    hostView.layoutSubtreeIfNeeded()
                    let ptAdd = NSPoint(x: win.frame.width - 42, y: win.frame.height - 26)
                    let ptRefresh = NSPoint(x: win.frame.width - 130, y: win.frame.height - 26)
                    let hitAdd = root.hitTest(ptAdd)
                    let hitRefresh = root.hitTest(ptRefresh)
                    XCTAssertTrue(
                        hitAdd === hostView || (hitAdd?.isDescendant(of: hostView) == true),
                        "Add button in Subscriptions header must not be occluded by titlebar/scroll pocket (got \(String(describing: hitAdd)))"
                    )
                    XCTAssertTrue(
                        hitRefresh === hostView || (hitRefresh?.isDescendant(of: hostView) == true),
                        "Refresh All button in Subscriptions header must not be occluded by titlebar/scroll pocket (got \(String(describing: hitRefresh)))"
                    )
                }
                XCTAssertEqual(subsCtrl.window?.title, "订阅管理")
                XCTAssertEqual(coreCtrl.window?.title, "内核与维护")
                state.settings.general.language = .english
                wm.updateOpenWindowTitles()
                XCTAssertEqual(subsCtrl.window?.title, "Subscriptions")
                XCTAssertEqual(coreCtrl.window?.title, "Core & Maintenance")
                state.settings.general.language = .simplifiedChinese
                weakSubsController = subsCtrl
                weakCoreController = coreCtrl
                subsCtrl.window?.close()
                coreCtrl.window?.close()
            } else {
                XCTFail("Expected Subscriptions and Core window controllers to be created")
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(wm.activeController(for: .subscriptions))
        XCTAssertNil(wm.activeController(for: .core))
        XCTAssertFalse(wm.hasOpenWindows)
        XCTAssertNil(weakSubsController, "Subscriptions window controller must deallocate after close")
        XCTAssertNil(weakCoreController, "Core window controller must deallocate after close")

        // 7. LiveListReorderController locks 1:1 to cursor without mid-drag slot swaps or post-drop 1-frame flashback
        let reorder = LiveListReorderController<String>()
        let persistedOrder = ["A", "B", "C", "D"]
        reorder.updateDrag(id: "A", translationY: 72, rowPitch: 38, baseOrder: { persistedOrder })
        XCTAssertEqual(
            reorder.renderOrder(fallback: persistedOrder), ["A", "B", "C", "D"],
            "ForEach renderOrder must stay stationary during drag so dragged row never jumps")
        XCTAssertEqual(reorder.dragTranslationY, 72)
        XCTAssertEqual(reorder.targetIndex, 2)
        XCTAssertEqual(reorder.offsetY(forIndex: 0, id: "A", rowPitch: 38), 72)
        XCTAssertEqual(reorder.offsetY(forIndex: 1, id: "B", rowPitch: 38), -38)
        XCTAssertEqual(reorder.offsetY(forIndex: 2, id: "C", rowPitch: 38), -38)
        XCTAssertEqual(reorder.offsetY(forIndex: 3, id: "D", rowPitch: 38), 0)

        var appliedOrder: [String]?
        reorder.endDrag(rowPitch: 38) { appliedOrder = $0 }
        XCTAssertTrue(reorder.isSettling)
        reorder.finalizeSettleImmediately()
        XCTAssertEqual(appliedOrder, ["B", "C", "A", "D"])
        // Simulate the 1-frame gap before parent @Binding updates `persistedOrder`:
        XCTAssertEqual(
            reorder.renderOrder(fallback: ["A", "B", "C", "D"]), ["B", "C", "A", "D"],
            "renderOrder must bridge the 1-frame @Binding propagation gap without flashing back to old order")
    }

    @MainActor
    func testPopoverMemoryZeroFrameFilterWarmupStaleTrafficModeRollbackAndTimeoutMerge() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-popover-stability")
        try Self.writePopoverStabilityMockCore(to: mockBin)

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        let ctrlPort = try freeLoopbackPort()
        state.settings.controller.port = ctrlPort
        state.settings.controller.secret = "popover-stability-secret"
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)

        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(
            name: "StabilitySub",
            yaml: """
                mode: rule
                proxies:
                  - name: HK-01
                    type: http
                    server: 127.0.0.1
                    port: 1
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [HK-01]
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        XCTAssertTrue(state.coreState.isRunning)
        XCTAssertFalse(state.isPopoverVisible)

        // 1. One-shot background warmup skips Mihomo's first `inuse: 0` frame, captures real memory,
        //    and disconnects the `/memory` WebSocket automatically while the popover remains closed.
        for _ in 0..<30 where state.memory.inUseBytes == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(state.memory.inUseBytes, 88_290_304)
        for _ in 0..<20 where state.telemetry.isMemoryStreamActiveForTesting {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(
            state.telemetry.isMemoryStreamActiveForTesting,
            "One-shot warmup must close `/memory` WebSocket once real memory is captured while closed")

        // Reopening popover connects a fresh `/memory` WebSocket whose first frame is again `inuse: 0`,
        // followed by `89_128_960`; `state.memory` must NEVER dip to `0` at any point.
        state.isPopoverVisible = true
        for _ in 0..<25 {
            XCTAssertGreaterThan(
                state.memory.inUseBytes, 0, "Opening popover must never reset memory to 0 B")
            if state.memory.inUseBytes == 89_128_960 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(state.memory.inUseBytes, 89_128_960)
        state.isPopoverVisible = false

        // 2. `iconOnly` mode preserves very recent traffic on quick reopen (< 2.5s),
        //    but expires stale speed & waveform when reopened after pause threshold.
        state.settings.general.menuDisplay = .iconOnly
        let peakSample = TrafficSample(uploadBytesPerSec: 2_097_152, downloadBytesPerSec: 16_777_216)
        state.ingestTrafficSample(peakSample)
        state.isPopoverVisible = true
        XCTAssertEqual(state.traffic, peakSample)
        XCTAssertFalse(state.trafficHistory.isEmpty)

        // Closing in `iconOnly` pauses `/traffic`; quick reopen keeps recent sample.
        state.isPopoverVisible = false
        state.ingestTrafficSample(peakSample)
        state.telemetry.markTrafficStreamPausedForTesting(at: .now - .milliseconds(500))
        state.isPopoverVisible = true
        XCTAssertEqual(state.traffic, peakSample)
        XCTAssertFalse(state.trafficHistory.isEmpty)

        // Stale pause (>= 2.5s) clears outdated rate and ghost waveform synchronously on reopen.
        state.isPopoverVisible = false
        state.telemetry.markTrafficStreamPausedForTesting(at: .now - .seconds(5))
        state.isPopoverVisible = true
        XCTAssertEqual(state.traffic, .zero, "Stale paused traffic must clear before first frame")
        XCTAssertTrue(state.trafficHistory.isEmpty, "Stale paused waveform must clear before first frame")
        state.isPopoverVisible = false

        // 3. Optimistic `setMode` updates immediately on success and rolls back cleanly on HTTP error.
        await state.setMode(.global)
        XCTAssertEqual(state.activeMode, .global)
        XCTAssertEqual(state.modePreference, .global)

        // Mock server rejects `mode: direct` with HTTP 500 -> must roll back to `.global`.
        await state.setMode(.direct)
        XCTAssertEqual(state.activeMode, .global, "Failed mode patch must roll back activeMode")
        XCTAssertEqual(state.modePreference, .global, "Failed mode patch must roll back modePreference")

        // Verify `displayTunEnabled` and `isCoreVisuallyActive` transition helpers.
        XCTAssertTrue(state.isCoreVisuallyActive)
        XCTAssertFalse(state.displayTunEnabled)
        state.tunEnabledPreference = true
        state.isCoreLifecycleBusy = true
        XCTAssertTrue(
            state.displayTunEnabled, "TUN pill must reflect target preference immediately while busy")
        state.isCoreLifecycleBusy = false
        state.tunEnabledPreference = false
        XCTAssertFalse(state.displayTunEnabled)

        // 4. Session-scoped timeout state survives `refreshProxyGroups()` when `/proxies` has empty history,
        //    updates cleanly when a fresh positive delay arrives, and clears on core stop.
        state.patchNodeLatenciesBatch(["HK-01": nil])
        let afterTimeout = try XCTUnwrap(
            state.proxyGroups.first { $0.name == "Proxy" }?.nodes.first { $0.name == "HK-01" })
        XCTAssertTrue(afterTimeout.timedOut)
        XCTAssertFalse(afterTimeout.alive)

        await state.refreshProxyGroups()
        let afterReopenRefresh = try XCTUnwrap(
            state.proxyGroups.first { $0.name == "Proxy" }?.nodes.first { $0.name == "HK-01" })
        XCTAssertTrue(
            afterReopenRefresh.timedOut,
            "Reopening popover (`refreshProxyGroups`) must preserve measured timeout instead of resetting to untested"
        )
        XCTAssertNil(afterReopenRefresh.delayMs)

        // Simulate Mihomo recording a fresh delay (48ms) on `/proxies` -> must supersede cached timeout.
        var markAliveReq = URLRequest(
            url: URL(string: "http://127.0.0.1:\(ctrlPort)/test-set-hk-delay")!)
        markAliveReq.httpMethod = "POST"
        markAliveReq.setValue("Bearer popover-stability-secret", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: markAliveReq)

        await state.refreshProxyGroups()
        let afterFreshDelay = try XCTUnwrap(
            state.proxyGroups.first { $0.name == "Proxy" }?.nodes.first { $0.name == "HK-01" })
        XCTAssertEqual(afterFreshDelay.delayMs, 48)
        XCTAssertFalse(afterFreshDelay.timedOut)
        XCTAssertTrue(afterFreshDelay.alive)

        await state.stopCore()
        XCTAssertFalse(state.isCoreVisuallyActive)
        XCTAssertTrue(state.sessionTimedOutNodes.isEmpty)
        await state.shutdown()
    }

    private static func writePopoverStabilityMockCore(to url: URL) throws {
        let script = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, sys, threading, time
            from http.server import HTTPServer, BaseHTTPRequestHandler
            from socketserver import ThreadingMixIn
            from urllib.parse import urlparse

            if "-v" in sys.argv:
                print("Mihomo Meta v1.19.34-stability darwin arm64")
                sys.exit(0)
            if "-t" in sys.argv:
                sys.exit(0)

            cfg_path = None
            for i, a in enumerate(sys.argv):
                if a == "-f" and i + 1 < len(sys.argv):
                    cfg_path = sys.argv[i + 1]
            text = open(cfg_path, "r", encoding="utf-8").read() if cfg_path else ""

            def extract(pattern, default):
                m = re.search(pattern, text, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            ec = extract(r'^external-controller:\\s*(.+)$', '127.0.0.1:9090')
            port = int(ec.split(':')[-1])
            secret = extract(r'^secret:\\s*(.+)$', '')
            mixed_port = int(extract(r'^mixed-port:\\s*(\\d+)', '7890'))

            lock = threading.Lock()
            state = {
                "mode": "rule",
                "log-level": "info",
                "allow-lan": False,
                "ipv6": False,
                "mixed-port": mixed_port,
                "port": 0,
                "socks-port": 0,
                "tun": {"enable": False},
                "mem_connects": 0,
                "hk_delay": None,
            }

            def ws_send(sock, payload):
                d = payload.encode("utf-8")
                sock.sendall(bytes([0x81, len(d)]) + d)

            class Server(ThreadingMixIn, HTTPServer):
                daemon_threads = True
                allow_reuse_address = True
                def server_bind(self):
                    super(HTTPServer, self).server_bind()
                    self.server_name = "127.0.0.1"
                    self.server_port = self.server_address[1]

            class H(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *args): pass
                def ok_auth(self):
                    if secret and self.headers.get("Authorization") != f"Bearer {secret}":
                        self.send_json(401, {"message": "unauthorized"})
                        return False
                    return True
                def send_json(self, code, obj):
                    b = json.dumps(obj).encode()
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(b.__len__()))
                    self.end_headers()
                    self.wfile.write(b)
                def do_PATCH(self):
                    if not self.ok_auth(): return
                    n = int(self.headers.get("Content-Length", "0"))
                    body = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
                    if urlparse(self.path).path == "/configs":
                        if body.get("mode") == "direct":
                            self.send_json(500, {"message": "simulated patch error"})
                            return
                        with lock:
                            if "mode" in body: state["mode"] = body["mode"]
                        self.send_response(204)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    self.send_json(404, {})
                def do_POST(self):
                    if not self.ok_auth(): return
                    if urlparse(self.path).path == "/test-set-hk-delay":
                        with lock:
                            state["hk_delay"] = 48
                        self.send_json(200, {"ok": True})
                        return
                    self.send_json(200, {})
                def do_DELETE(self):
                    if not self.ok_auth(): return
                    self.send_response(204)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                def do_GET(self):
                    if not self.ok_auth(): return
                    p = urlparse(self.path).path
                    if self.headers.get("Upgrade", "").lower() == "websocket":
                        key = self.headers.get("Sec-WebSocket-Key", "")
                        acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                        self.connection.sendall(f"HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: {acc}\\r\\n\\r\\n".encode())
                        try:
                            if p == "/memory":
                                with lock:
                                    state["mem_connects"] += 1
                                    conn_idx = state["mem_connects"]
                                target_mem = 88290304 if conn_idx == 1 else 89128960
                                for idx in range(6):
                                    val = 0 if idx == 0 else target_mem
                                    ws_send(self.connection, json.dumps({"inuse": val, "oslimit": 0}))
                                    time.sleep(0.06)
                            elif p == "/traffic":
                                for _ in range(4):
                                    ws_send(self.connection, json.dumps({"up": 0, "down": 0}))
                                    time.sleep(0.25)
                            elif p == "/logs":
                                time.sleep(0.5)
                        except Exception:
                            pass
                        finally:
                            self.close_connection = True
                        return
                    if p == "/version": self.send_json(200, {"version": "v1.19.34-stability"})
                    elif p == "/configs":
                        with lock:
                            snap = dict(state)
                        self.send_json(200, snap)
                    elif p == "/proxies":
                        with lock:
                            d = state["hk_delay"]
                        hk = {"name": "HK-01", "type": "HTTP", "alive": True}
                        if d is not None:
                            hk["history"] = [{"delay": d}]
                        self.send_json(200, {"proxies": {"Proxy": {"name": "Proxy", "type": "Selector", "now": "HK-01", "all": ["HK-01"]}, "HK-01": hk}})
                    else: self.send_json(200, {})

            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            srv = Server(("127.0.0.1", port), H)
            srv.serve_forever()
            """
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @MainActor
    func testInputFocusSuppressesAutoFillPopupWindow() async throws {
        let storage = makeTempStorage()
        let state = AppState(storage: storage)

        var autoFillWindowEvents = 0
        let observer = NotificationCenter.default.addObserver(forName: nil, object: nil, queue: .main) {
            note in
            if let obj = note.object, "\(type(of: obj))".contains("SPRoundedWindow") {
                MainActor.assumeIsolated {
                    autoFillWindowEvents += 1
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let window = FeatureWindow(specification: .subscriptions)
        window.alphaValue = 0
        let host = NSHostingView(
            rootView: SourceCreationSheet(state: state, mode: .remote)
                .suppressSystemTextAssistants()
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        func editableTextFields(in view: NSView) -> [NSTextField] {
            var collected: [NSTextField] = []
            if let tf = view as? NSTextField, tf.isEditable {
                collected.append(tf)
            }
            for sub in view.subviews {
                collected.append(contentsOf: editableTextFields(in: sub))
            }
            return collected
        }

        let fields = editableTextFields(in: host)
        XCTAssertGreaterThanOrEqual(fields.count, 4, "Expected remote import TextFields and SecureFields")

        for field in fields {
            XCTAssertEqual(field.contentType, NSTextContentType.inertConfigurationInput)
            _ = window.makeFirstResponder(field)
            XCTAssertFalse(field.isAutomaticTextCompletionEnabled)
            if #available(macOS 15.2, *) {
                XCTAssertFalse(field.allowsWritingTools)
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(
            autoFillWindowEvents, 0,
            "Focusing TextFields and SecureFields must never spawn a transient blank SPRoundedWindow")
    }

    @MainActor
    func testPopoverToastAndWindowsReleaseTransientMemoryOnClose() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-release-check")
        try Self.writePopoverStabilityMockCore(to: mockBin)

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

        state.settings.controller.port = try freeLoopbackPort()
        state.settings.controller.secret = "release-check-secret"
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(
            name: "ReleaseSub",
            yaml: """
                mode: rule
                proxies:
                  - name: HK-01
                    type: http
                    server: 127.0.0.1
                    port: 1
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [HK-01]
                rules:
                  - MATCH,Proxy
                """)
        await state.startCore()
        XCTAssertTrue(state.coreState.isRunning)

        // 1. Cold start while popover is closed drops proxyGroups immediately after selection replay.
        XCTAssertTrue(
            state.proxyGroups.isEmpty,
            "Cold start with closed popover must not retain proxyGroups in RAM")

        // 2. Opening popover fetches proxyGroups on demand; closing popover releases them immediately.
        for _ in 0..<20 {
            if let f = statusBar.statusButtonWindowFrame, f.minY > 100 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        statusBar.togglePopover()
        for _ in 0..<25 where !statusBar.isPopoverShown {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(statusBar.isPopoverShown)
        XCTAssertTrue(statusBar.isPopoverContentMountedForTesting)
        XCTAssertFalse(state.proxyGroups.isEmpty, "Opening popover must populate proxyGroups on demand")
        let firstPopoverID = try XCTUnwrap(statusBar.activePopoverIdentifierForTesting)

        statusBar.closePopover()
        XCTAssertFalse(statusBar.isPopoverShown)
        XCTAssertFalse(
            statusBar.isPopoverContentMountedForTesting,
            "Closing popover must unmount NodesPanelView while preserving the NSPopover shell")
        XCTAssertTrue(state.proxyGroups.isEmpty, "Closing popover must release proxyGroups immediately")

        // Repeatedly re-opening reuses the exact same NSPopover instance (preventing macOS 26 NSGlassView /
        // RenderBox IOSurface leaks) while still reloading & releasing proxyGroups on every cycle.
        for _ in 0..<10 {
            statusBar.togglePopover()
            for _ in 0..<25 where !statusBar.isPopoverShown {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(statusBar.isPopoverShown)
            XCTAssertTrue(statusBar.isPopoverContentMountedForTesting)
            XCTAssertEqual(
                statusBar.activePopoverIdentifierForTesting,
                firstPopoverID,
                "StatusBarController must reuse a single NSPopover shell across open/close cycles")
            XCTAssertFalse(state.proxyGroups.isEmpty)
            statusBar.closePopover()
            XCTAssertFalse(statusBar.isPopoverShown)
            XCTAssertFalse(statusBar.isPopoverContentMountedForTesting)
            XCTAssertTrue(state.proxyGroups.isEmpty)
        }

        // 2b. Rapid WebSocket stream open/cancel cycles release cleanly and preserve HTTP 401 mapping.
        let currentSess = await state.currentSession()
        let activeSession = try XCTUnwrap(currentSess)
        for _ in 0..<20 {
            var gotFrame = false
            for try await _ in activeSession.streamMemory() {
                gotFrame = true
                break
            }
            XCTAssertTrue(gotFrame)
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

        // 3. FloatingToastController destroys its NSPanel & NSHostingController after dismiss exit animation.
        XCTAssertFalse(toastCtrl.hasRetainedPanelHierarchyForTesting)
        state.showToast("Memory test toast", duration: .seconds(5))
        for _ in 0..<20 where toastCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(toastCtrl.hasRetainedPanelHierarchyForTesting)
        state.dismissToast()
        for _ in 0..<30 where toastCtrl.hasRetainedPanelHierarchyForTesting {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(
            toastCtrl.hasRetainedPanelHierarchyForTesting,
            "Dismissed toast must tear down NSPanel and NSHostingController completely")

        // 4. CoreWindowView clears cachedProviderPaths on close.
        state.cachedProviderPathsKey = "stopped-test"
        state.cachedProviderPaths = ["rule-providers|demo": storage.rootURL]
        wm.show(.core)
        try await Task.sleep(for: .milliseconds(60))
        wm.activeController(for: .core)?.close()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(state.cachedProviderPaths.isEmpty)
        XCTAssertNil(state.cachedProviderPathsKey)

        await state.shutdown()
    }

    @MainActor
    func testStandaloneNativeNSAlertLifecycleAndZeroToastFlashOnTunFailure() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-tun-conflict")
        try Self.writeMockCore(to: mockBin, failTunValidateWithConflict: true)

        let state = AppState(storage: storage)
        state.settings.general.language = .simplifiedChinese
        state.settings.controller.port = try freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)
        state.helperReadyOverrideForTesting = true
        state.helperPromptPresenter = { [weak state] presentation in
            state?.activeHelperPrompt = presentation
        }

        let promptCtrl = HelperPromptController(state: state)
        promptCtrl.install()
        defer {
            promptCtrl.shutdown()
            Task { @MainActor in await state.shutdown() }
        }

        // 1. Multi-display optical centering places standalone NSAlert squarely on secondary monitor.
        let externalFrame = NSRect(x: -1920, y: 0, width: 1920, height: 1055)
        let origin = HelperPromptController.targetAlertOrigin(
            alertSize: NSSize(width: 260, height: 235),
            visibleFrame: externalFrame)
        XCTAssertEqual(origin.x, -1090)
        XCTAssertTrue(
            externalFrame.contains(NSRect(origin: origin, size: NSSize(width: 260, height: 235))),
            "Standalone NSAlert must center within the active external monitor's visibleFrame")

        // 2. Start normal proxy, then attempt to enable TUN with simulated TUN conflict:
        //    - Zero error Toast may flash (statusToastID must remain completely unchanged!)
        //    - Core stays running in normal proxy mode and tunEnabled rolls back to false
        //    - HelperPromptController presents genuine native NSAlert (no traffic lights, hidesOnDeactivate == false)
        try await state.installTestCoreBinary(url: mockBin)
        try await state.addLocalSubscription(name: "TunSub", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        state.dismissToast()
        let toastIDBeforeTun = state.statusToastID

        await state.setTunEnabled(true)

        XCTAssertEqual(
            state.statusToastID, toastIDBeforeTun,
            "Failed TUN toggle must NEVER flash a transient top error Toast before showing NSAlert")
        XCTAssertNil(state.statusToast)
        XCTAssertFalse(state.settings.tunEnabled)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertEqual(
            state.lastHelperPrompt,
            .error(
                title: "无法启用 TUN",
                message: "检测到其他代理或 VPN 的 TUN 虚拟网卡正在运行，请先关闭后再启用。已自动恢复常规代理运行。"))

        for _ in 0..<20 where promptCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        let alertWin = try XCTUnwrap(promptCtrl.panelWindow)
        let alert = try XCTUnwrap(promptCtrl.presentedAlertForTesting)
        XCTAssertFalse(
            alertWin.styleMask.contains(.closable),
            "Genuine native NSAlert must not show red/yellow/green window traffic lights")
        XCTAssertFalse(
            alertWin.hidesOnDeactivate,
            "Standalone NSAlert must not vanish when Popover closes or app deactivates")

        // Simulating app deactivation / Popover close must NOT hide the alert window.
        NSApp.deactivate()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(alertWin.isVisible, "NSAlert must stay visible after Popover/app deactivation")
        XCTAssertNotNil(promptCtrl.panelWindow)

        // Clicking "好" dismisses the alert cleanly and clears activeHelperPrompt.
        alert.buttons.first?.performClick(nil)
        XCTAssertNil(promptCtrl.panelWindow)
        XCTAssertNil(state.activeHelperPrompt)

        // 3. Two-button standalone NSAlert wires Return (\r) to primary and Escape (\u{1b}) to secondary.
        var primaryInvocations = 0
        state.activeHelperPrompt = HelperPromptPresentation(
            alertStyle: .informational,
            title: "需要允许后台特权服务",
            message: "请在系统设置中允许 ClashYuer。",
            primaryTitle: "打开系统设置",
            secondaryTitle: "取消",
            onPrimary: { primaryInvocations += 1 })
        for _ in 0..<20 where promptCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        let twoBtnAlert = try XCTUnwrap(promptCtrl.presentedAlertForTesting)
        XCTAssertEqual(twoBtnAlert.buttons.count, 2)
        XCTAssertEqual(twoBtnAlert.buttons[0].keyEquivalent, "\r")
        XCTAssertEqual(twoBtnAlert.buttons[1].keyEquivalent, "\u{1b}")

        twoBtnAlert.buttons[1].performClick(nil)
        XCTAssertEqual(primaryInvocations, 0, "Secondary Cancel button must not run onPrimary")
        XCTAssertNil(promptCtrl.panelWindow)
        XCTAssertNil(state.activeHelperPrompt)

        state.activeHelperPrompt = HelperPromptPresentation(
            alertStyle: .informational,
            title: "需要允许后台特权服务",
            message: "请在系统设置中允许 ClashYuer。",
            primaryTitle: "打开系统设置",
            secondaryTitle: "取消",
            onPrimary: { primaryInvocations += 1 })
        for _ in 0..<20 where promptCtrl.panelWindow == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        let twoBtnAlertPrimary = try XCTUnwrap(promptCtrl.presentedAlertForTesting)
        twoBtnAlertPrimary.buttons[0].performClick(nil)
        XCTAssertEqual(primaryInvocations, 1, "Primary button must run onPrimary once and dismiss")
        XCTAssertNil(promptCtrl.panelWindow)
        XCTAssertNil(state.activeHelperPrompt)

        await state.shutdown()
    }

    @MainActor
    func testSubscriptionRefreshZeroFlickerInvariants() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let validateLogURL = storage.rootURL.appendingPathComponent("validate-count.log")
        let mockBin = storage.rootURL.appendingPathComponent("mock-mihomo-flicker")

        let mockScript = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, sys, time
            from http.server import HTTPServer, BaseHTTPRequestHandler
            from socketserver import ThreadingMixIn
            from urllib.parse import urlparse, unquote

            if "-v" in sys.argv:
                print("Mihomo Meta v1.19.34-flicker darwin arm64")
                sys.exit(0)

            cfg_path = None
            for i, a in enumerate(sys.argv):
                if a == "-f" and i + 1 < len(sys.argv):
                    cfg_path = sys.argv[i + 1]
            text = open(cfg_path, "r", encoding="utf-8").read() if cfg_path else ""

            if "-t" in sys.argv:
                with open(\( String(reflecting: validateLogURL.path) ), "a", encoding="utf-8") as f:
                    f.write("1\\n")
                sys.exit(0)

            def extract(pattern, default):
                m = re.search(pattern, text, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            ec = extract(r'^external-controller:\\s*(.+)$', '127.0.0.1:9090')
            port = int(ec.split(':')[-1])
            secret = extract(r'^secret:\\s*(.+)$', '')
            mixed_port = int(extract(r'^mixed-port:\\s*(\\d+)', '7890'))

            nodes = ["HK-01", "JP-02"] + (["SG-03"] if "SG-03" in text else [])
            selected = {"Proxy": nodes[0]}
            cfg_state = {"mode": "rule", "log-level": "info", "allow-lan": False, "ipv6": False, "mixed-port": mixed_port, "port": 0, "socks-port": 0, "tun": {"enable": False}}

            def ws_send(sock, payload):
                d = payload.encode("utf-8")
                sock.sendall(bytes([0x81, len(d)]) + d)

            class Server(ThreadingMixIn, HTTPServer):
                daemon_threads = True
                allow_reuse_address = True
                def server_bind(self):
                    super(HTTPServer, self).server_bind()
                    self.server_name = "127.0.0.1"
                    self.server_port = self.server_address[1]

            class H(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *args): pass
                def ok_auth(self):
                    if secret and self.headers.get("Authorization") != f"Bearer {secret}":
                        self.send_json(401, {"message": "unauthorized"})
                        return False
                    return True
                def send_json(self, code, obj):
                    b = json.dumps(obj).encode()
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(b)))
                    self.end_headers()
                    self.wfile.write(b)
                def do_GET(self):
                    if not self.ok_auth(): return
                    p = urlparse(self.path).path
                    if self.headers.get("Upgrade", "").lower() == "websocket":
                        key = self.headers.get("Sec-WebSocket-Key", "")
                        acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                        self.connection.sendall(f"HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: {acc}\\r\\n\\r\\n".encode())
                        try:
                            if p == "/memory":
                                ws_send(self.connection, json.dumps({"inuse": 0, "oslimit": 0}))
                                time.sleep(0.05)
                                ws_send(self.connection, json.dumps({"inuse": 73400320, "oslimit": 0}))
                            elif p == "/traffic":
                                ws_send(self.connection, json.dumps({"up": 2048, "down": 6144}))
                            time.sleep(0.2)
                        except Exception:
                            pass
                        finally:
                            self.close_connection = True
                        return
                    if p == "/version": self.send_json(200, {"version": "v1.19.34-flicker"})
                    elif p == "/configs": self.send_json(200, cfg_state)
                    elif p == "/proxies":
                        proxies = {"Proxy": {"name": "Proxy", "type": "Selector", "now": selected["Proxy"], "all": nodes}}
                        for n in nodes:
                            proxies[n] = {"name": n, "type": "HTTP", "alive": True}
                        self.send_json(200, {"proxies": proxies})
                    else:
                        self.send_json(200, {})
                def do_PUT(self):
                    if not self.ok_auth(): return
                    length = int(self.headers.get("Content-Length", "0"))
                    body = json.loads(self.rfile.read(length).decode() or "{}")
                    p = urlparse(self.path).path
                    if p.startswith("/proxies/"):
                        grp = unquote(p[len("/proxies/"):])
                        if grp == "Proxy" and body.get("name") in nodes:
                            selected["Proxy"] = body["name"]
                            self.send_response(204)
                            self.end_headers()
                            return
                    self.send_json(200, {})

            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            srv = Server(("127.0.0.1", port), H)
            srv.serve_forever()
            """
        try Data(mockScript.utf8).write(to: mockBin, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockBin.path)

        let server = try await TestLocalHTTPServer.start()
        defer { server.stop() }
        let yamlV1 = """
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
        server.setRoute(
            "/sub.yaml",
            body: Data(yamlV1.utf8),
            headers: ["Subscription-Userinfo": "upload=100; download=200; total=10000"])

        let state = AppState(storage: storage)
        state.settings.controller.port = try freeLoopbackPort()
        state.settings.proxy.listeners.mixed = .init(number: try freeLoopbackPort(), enabled: true)
        try await state.installTestCoreBinary(url: mockBin)
        try await state.addRemoteSubscription(
            name: "ZeroFlickerSub", url: server.url(for: "/sub.yaml"), proxyRoute: .direct)
        let subID = try XCTUnwrap(state.subscriptions.first?.id)

        state.isPopoverVisible = true
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        await state.selectProxy(group: "Proxy", proxy: "JP-02")
        XCTAssertEqual(state.proxyGroups.first { $0.name == "Proxy" }?.selected, "JP-02")

        // 1. Unchanged YAML refresh must NEVER flip `isCoreLifecycleBusy` to `true` or spawn `mihomo -t`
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

            init(state: AppState) {
                self.state = state
            }

            func observeBusy() {
                guard active else { return }
                if state.isCoreLifecycleBusy {
                    busyEverBecameTrue = true
                }
                withObservationTracking {
                    _ = state.isCoreLifecycleBusy
                } onChange: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.observeBusy()
                    }
                }
            }

            func observeRestartStability() {
                guard active else { return }
                if state.isCoreVisuallyActive {
                    if state.memory.inUseBytes == 0 { sawZeroMemoryDuringRestart = true }
                    if state.trafficHistory.isEmpty { sawEmptyWaveformDuringRestart = true }
                }
                if let sel = state.proxyGroups.first(where: { $0.name == "Proxy" })?.selected {
                    observedProxySelections.append(sel)
                }
                withObservationTracking {
                    _ = state.coreState
                    _ = state.memory
                    _ = state.trafficHistory
                    _ = state.proxyGroups
                } onChange: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.observeRestartStability()
                    }
                }
            }
        }

        let probe = RefreshFlickerProbe(state: state)
        probe.observeBusy()

        let unchangedErr = await state.refreshSubscription(
            subID, notifyError: false, showErrorToast: false, showSuccessToast: false)
        await Task.yield()
        XCTAssertNil(unchangedErr)
        XCTAssertFalse(
            probe.busyEverBecameTrue,
            "Refreshing an unchanged active subscription must never flip isCoreLifecycleBusy to true")
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertEqual(state.subscriptions.first { $0.id == subID }?.usage?.uploadBytes, 512)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: validateLogURL.path),
            "Unchanged active subscription refresh must skip spawning redundant mihomo -t child process")

        // 2. Changed YAML cold restart must preserve live memory & waveform across `.starting`
        //    and must NEVER publish un-replayed default node `HK-01` before `JP-02` is replayed!
        state.memory = MemorySample(inUseBytes: 70_000_000, limitBytes: nil)
        state.trafficHistory = [
            TrafficSample(uploadBytesPerSec: 1024, downloadBytesPerSec: 4096),
            TrafficSample(uploadBytesPerSec: 2048, downloadBytesPerSec: 8192),
        ]

        probe.observeRestartStability()

        let yamlV2 = """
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
              - MATCH,Proxy
            """
        server.setRoute("/sub.yaml", body: Data(yamlV2.utf8))

        let changedErr = await state.refreshSubscription(
            subID, notifyError: false, showErrorToast: false, showSuccessToast: false)
        await Task.yield()
        probe.active = false
        XCTAssertNil(changedErr)
        XCTAssertNotEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertFalse(
            probe.sawZeroMemoryDuringRestart,
            "Core restart (.starting) must preserve previous non-zero memory reading without flashing '—'")
        XCTAssertFalse(
            probe.sawEmptyWaveformDuringRestart,
            "Core restart (.starting) must preserve waveform history without collapsing to a flat line")
        XCTAssertFalse(
            probe.observedProxySelections.contains("HK-01"),
            "Proxy group replay must never flash default first node HK-01 before saved selection JP-02: \(probe.observedProxySelections)"
        )
        XCTAssertEqual(state.proxyGroups.first { $0.name == "Proxy" }?.selected, "JP-02")

        // 3. Explicit stopCore() must still reset live metrics to zero cleanly
        await state.stopCore()
        XCTAssertEqual(state.memory.inUseBytes, 0)
        XCTAssertTrue(state.trafficHistory.isEmpty)

        await state.shutdown()
    }

    @MainActor
    func testHelpToggleRowAndPopoverLayoutInvariants() async throws {
        _ = NSApplication.shared

        // 1. HelpInfoPopoverContent must measure exact 284pt width (260 + 12*2) and >= 40pt height
        //    so macOS 15 / 26 NSPopover never collapses into a single-character column or clips text.
        let zhHelp =
            "启用后切换订阅、刷新当前订阅或保存覆写时优先通过 API 热重载配置而无需重启内核；若 TUN 网络参数发生变化将自动回退为安全重启。"
        let enHelp =
            "Applies subscription switches, subscription refreshes, and override saves via the core API without restarting the process; automatically falls back to a clean restart if TUN parameters change."

        for sample in [zhHelp, enHelp] {
            let popContentHost = NSHostingView(rootView: HelpInfoPopoverContent(text: sample))
            popContentHost.layoutSubtreeIfNeeded()
            let fit = popContentHost.fittingSize
            XCTAssertEqual(
                fit.width, 284, accuracy: 0.5,
                "HelpInfoPopoverContent width must equal 260 + 12*2 = 284pt")
            XCTAssertGreaterThanOrEqual(
                fit.height, 40,
                "Multi-line help popover content must wrap vertically without collapsing or clipping")
        }

        // 2. HelpToggleRow with `disabled: true` vs `disabled: false`:
        //    underlying `NSSwitch.isEnabled` must reflect `disabled`, while the `?` help button
        //    remains enabled and clickable even when the switch is disabled.
        func findSwitches(in view: NSView) -> [NSSwitch] {
            var out: [NSSwitch] = []
            if let sw = view as? NSSwitch {
                out.append(sw)
            }
            for sub in view.subviews {
                out.append(contentsOf: findSwitches(in: sub))
            }
            return out
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.alphaValue = 0
        defer {
            for child in window.childWindows ?? [] {
                child.orderOut(nil)
            }
            window.orderOut(nil)
            window.contentView = nil
        }

        var disabledVal = false
        var enabledVal = true
        var plainVal = true
        let rowsStack = VStack(spacing: 8) {
            HelpToggleRow(
                title: "热重载切换订阅时关闭连接",
                isOn: Binding(get: { disabledVal }, set: { disabledVal = $0 }),
                disabled: true,
                helpText: "仅在启用「切换订阅时热重载配置」后生效，热重载切换订阅成功后关闭所有现有连接。",
                en: false
            )
            HelpToggleRow(
                title: "切换订阅时热重载配置",
                isOn: Binding(get: { enabledVal }, set: { enabledVal = $0 }),
                disabled: false,
                helpText: zhHelp,
                en: false
            )
            HelpToggleRow(
                title: "切换代理/模式时关闭连接",
                isOn: Binding(get: { plainVal }, set: { plainVal = $0 }),
                en: false
            )
        }
        .padding(16)
        .frame(width: 500)

        let rowHost = NSHostingView(rootView: rowsStack)
        window.contentView = rowHost
        rowHost.layoutSubtreeIfNeeded()
        let fitted = NSSize(width: 500, height: ceil(rowHost.fittingSize.height))
        window.setContentSize(fitted)
        rowHost.frame = NSRect(origin: .zero, size: fitted)
        rowHost.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(30))
        rowHost.layoutSubtreeIfNeeded()

        let switches = findSwitches(in: rowHost).sorted {
            let y0 = $0.convert($0.bounds.origin, to: nil).y
            let y1 = $1.convert($1.bounds.origin, to: nil).y
            return y0 > y1
        }
        XCTAssertEqual(switches.count, 3, "Expected 3 NSSwitch controls across the 3 HelpToggleRow instances")
        XCTAssertFalse(switches[0].isEnabled, "Disabled HelpToggleRow must set NSSwitch.isEnabled = false")
        XCTAssertTrue(switches[1].isEnabled, "Enabled HelpToggleRow must set NSSwitch.isEnabled = true")
        XCTAssertTrue(switches[2].isEnabled, "Unconditional HelpToggleRow must set NSSwitch.isEnabled = true")

        // Verify right-edge alignment across all switches (with and without `?` button)
        let maxXs = switches.map { $0.convert(NSPoint(x: $0.bounds.maxX, y: 0), to: rowHost).x }
        XCTAssertEqual(maxXs[0], maxXs[1], accuracy: 1.0)
        XCTAssertEqual(maxXs[1], maxXs[2], accuracy: 1.0)

        // Click the `?` button on the disabled top row via real NSEvent and verify NSPopover opens
        let topRowMidY = switches[0].convert(NSPoint(x: 0, y: switches[0].bounds.midY), to: nil).y
        let titleWidth = ("热重载切换订阅时关闭连接" as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
        ]).width
        let helpButtonPoint = NSPoint(x: 16 + titleWidth + 14, y: topRowMidY)
        let childWindowsBefore = window.childWindows?.count ?? 0

        let downEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: helpButtonPoint,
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
                location: helpButtonPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0.0))
        window.sendEvent(downEvent)
        window.sendEvent(upEvent)

        for _ in 0..<25 where (window.childWindows?.count ?? 0) <= childWindowsBefore {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(
            window.childWindows?.count ?? 0,
            childWindowsBefore,
            "Clicking '?' on a disabled HelpToggleRow must still present its NSPopover child window")
        XCTAssertFalse(disabledVal, "Clicking '?' must not mutate the disabled switch binding")
    }
}

private final class TestLocalHTTPServer: @unchecked Sendable {
    private struct Entry: Sendable {
        let body: Data
        let headers: [String: String]
    }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TestLocalHTTPServer")
    private let lock = NSLock()
    private var routes: [String: Entry] = [:]
    var port: UInt16 = 0

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> TestLocalHTTPServer {
        let listener = try NWListener(using: .tcp)
        let server = TestLocalHTTPServer(listener: listener)
        listener.newConnectionHandler = { [weak server] conn in server?.handle(conn) }

        final class Once: @unchecked Sendable {
            let lock = NSLock()
            var fired = false
            func take() -> Bool {
                lock.withLock {
                    guard !fired else { return false }
                    fired = true
                    return true
                }
            }
        }
        let bound: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue, once.take() { cont.resume(returning: p) }
                case .failed(let e):
                    if once.take() { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "TestLocalHTTPServer.l"))
        }
        server.port = bound
        return server
    }

    func setRoute(_ path: String, body: Data, headers: [String: String] = [:]) {
        lock.withLock { routes[path] = Entry(body: body, headers: headers) }
    }

    func url(for path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
    func stop() { listener.cancel() }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let path =
                req.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ").dropFirst().first.map(
                    String.init) ?? "/"
            let entry = self.lock.withLock { self.routes[path] }
            let payload: Data
            if let entry {
                var head = "HTTP/1.1 200 OK\r\nContent-Length: \(entry.body.count)\r\nConnection: close\r\n"
                for (k, v) in entry.headers { head += "\(k): \(v)\r\n" }
                head += "\r\n"
                var d = Data(head.utf8)
                d.append(entry.body)
                payload = d
            } else {
                payload = Data(
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}

extension AppState {
    /// Test-only helper to stage a mock or local binary into storage without hitting GitHub.
    func installTestCoreBinary(url: URL, engineID: String = ProductInfo.defaultEngineID) async throws {
        guard engineID == ProductInfo.defaultEngineID else {
            throw AppError.invalidInput("Unknown engine: \(engineID)")
        }
        let driver = MihomoDriver()
        let id = UUID()
        let dest = storage.coreBinaryURL(engineID: engineID, id: id)
        try storage.ensureDirectories()
        let bytes = try Data(contentsOf: url)
        let sha = AppStorage.sha256Hex(bytes)
        try bytes.write(to: dest, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
        let version = try await driver.probeVersion(binaryURL: dest)
        let record = CoreInstallation(
            id: id, engineID: engineID, version: version,
            binaryPath: dest.path, sha256: sha)
        data.installations.append(record)
        if data.selectedInstallationID == nil { data.selectedInstallationID = record.id }
        saveData()
    }
}
