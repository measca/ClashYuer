import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@testable import ClashYuerKit

@MainActor
final class UIVerificationAndBoundaryTests: XCTestCase {
    private typealias CYStorage = ClashYuerKit.AppStorage

    private func firstView<T: NSView>(_ type: T.Type, in view: NSView, matching: (T) -> Bool = { _ in true })
        -> T?
    {
        if let match = view as? T, matching(match) { return match }
        for child in view.subviews {
            if let match = firstView(type, in: child, matching: matching) { return match }
        }
        return nil
    }

    private func startMockCore(_ state: AppState, options: MockMihomoBinary.Options = .init()) async throws {
        try await state.installMockCoreOnFreePorts(options: options)
        try await state.addLocalSubscription(
            name: "Main", yaml: MockMihomoBinary.subscription(nodes: ["HK-01"]))
        try await assertCoreActivation(state, state.coreState.isRunning)
    }

    func testMainMenuShortcutsContextMenuAndWindowActivationPolicy() async throws {
        let app = NSApplication.shared
        ClashYuerAppRunner.installMainMenu(on: app)
        let mainMenu = try XCTUnwrap(app.mainMenu)
        let keyEquivs = Set(mainMenu.items.flatMap { $0.submenu?.items ?? [] }.map(\.keyEquivalent))
        XCTAssertTrue(keyEquivs.isSuperset(of: ["q", "z", "x", "c", "v", "a", "w", "m"]))

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        XCTAssertEqual(state.settings.tun.routeExclude, TunSettings.defaultRouteExclude)
        state.settings.general.language = .simplifiedChinese
        let yaml = "mode: rule\nrules:\n  - MATCH,DIRECT\n"
        try await state.addLocalSubscription(name: "本地订阅 A", yaml: yaml)
        let savedSub = try XCTUnwrap(state.selectedSubscription)
        state.selectedSubscriptionID = nil
        try storage.saveState(state.persistableData)
        XCTAssertEqual(chflags(storage.stateFileURL.path, UInt32(UF_IMMUTABLE)), 0)
        do {
            defer { _ = chflags(storage.stateFileURL.path, 0) }
            try await state.addLocalSubscription(name: "Rejected", yaml: yaml)
            XCTFail("Import must surface metadata persistence failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("state.json")) }
        XCTAssertEqual(state.subscriptions, [savedSub])
        XCTAssertNil(state.selectedSubscriptionID)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: storage.subscriptionsDir.path).count, 1)
        state.selectedSubscriptionID = savedSub.id
        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        server.setRoute("/sub", body: Data(yaml.utf8), headers: ["Subscription-Userinfo": "expire=0"])
        try await state.addRemoteSubscription(
            name: "机场订阅 B", url: server.url(for: "/sub"), proxyRoute: .direct)

        let wm = WindowManager(state: state)
        let controller = StatusBarController(state: state, windows: wm, onQuit: {})
        defer { controller.shutdown() }
        let menuNoCoreZh = controller.buildContextMenu()
        XCTAssertEqual(
            menuNoCoreZh.items.filter { !$0.isSeparatorItem }.map(\.title),
            ["分流", "连接", "日志", "订阅", "设置", "复制终端代理命令", "清理缓存", "内核", "未安装内核", "退出"])
        XCTAssertEqual(menuNoCoreZh.items.first { $0.title == "未安装内核" }?.isEnabled, false)

        let mockCore = CoreInstallation(version: "v1.19.34", binaryPath: "/usr/bin/true", sha256: "00")
        state.data.installations = [mockCore]
        state.data.selectedInstallationID = mockCore.id
        let menuStopped = controller.buildContextMenu()
        XCTAssertEqual(menuStopped.items.first { $0.title == "启动内核" }?.isEnabled, true)
        XCTAssertEqual(menuStopped.items.first { $0.title == "清理缓存" }?.isEnabled, false)
        let display = NSRect(x: -1920, y: 89, width: 1920, height: 1050)
        let menuPoints = [-1910.0, -490, -30].map { x in
            StatusBarController.contextMenuLocation(
                below: NSPoint(x: x, y: display.maxY), within: display, menuWidth: 204)
        }
        XCTAssertEqual(menuPoints, [-1914.0, -592, -210].map { NSPoint(x: $0, y: 1131) })
        state.coreState = .stopUnconfirmed("The core process still owns its PID.")
        let retry = try XCTUnwrap(controller.buildContextMenu().items.first { $0.title == "重试停止内核" })
        XCTAssertTrue(retry.isEnabled)
        XCTAssertTrue(app.sendAction(try XCTUnwrap(retry.action), to: retry.target, from: retry))
        try await assertEventually(state.coreState == .stopped)

        state.settings.general.language = .english
        XCTAssertEqual(
            controller.buildContextMenu().items.filter { !$0.isSeparatorItem }.map(\.title),
            [
                "Routing", "Connections", "Logs", "Subscriptions", "Settings", "Copy Terminal Proxy Command",
                "Clear Cache", "Core", "Start Core", "Quit",
            ])
        state.settings.general.language = .simplifiedChinese

        let iconCases: [(CoreRunState, Bool, String)] = [
            (.stopped, false, "ClashYuerStopped"),
            (.running(.testFixture()), false, "ClashYuerIdle"),
            (.running(.testFixture()), true, "ClashYuerRunning"),
            (.running(.testFixture(tunEnabled: true)), false, "ClashYuerTun"),
            (.running(.testFixture(tunEnabled: true)), true, "ClashYuerTunProxy"),
        ]
        for (core, proxy, name) in iconCases {
            XCTAssertEqual(
                StatusItemContentView.iconSpec(coreState: core, systemProxyEnabled: proxy).name, name)
        }
        let startingBoth = StatusItemContentView.iconSpec(
            coreState: .starting, systemProxyEnabled: true, tunEnabledFallback: true)
        XCTAssertEqual(startingBoth.name, "ClashYuerTunProxy")
        XCTAssertEqual(startingBoth.alpha, 1.0)

        server.setRoute("/sub", body: Data(yaml.utf8), headers: ["Subscription-Userinfo": "upload=512"])
        weak var refreshIndicator: NSProgressIndicator?
        try autoreleasepool {
            let menuController = SubscriptionMenuController()
            let menu = menuController.buildMenu(state: state, popoverWidth: 356, leadingInset: 6)
            XCTAssertEqual([menu.size.width] + menu.items.map { $0.view?.frame.width ?? 0 }, [344, 344, 344])
            XCTAssertEqual(
                menu.items.compactMap { $0.view?.accessibilityLabel() },
                ["本地订阅 A, 本地配置", "机场订阅 B, 长期有效, 已用 0 B"])
            XCTAssertEqual(menu.items.compactMap { $0.view?.subviews.count }, [0, 1])
            let row = try XCTUnwrap(menu.items.last?.view)
            try XCTUnwrap(firstView(NSButton.self, in: row)).performClick(nil)
            refreshIndicator = try XCTUnwrap(firstView(NSProgressIndicator.self, in: row))
        }
        try await assertEventually(state.subscriptions.last?.usage?.uploadBytes == 512)
        XCTAssertEqual(state.selectedSubscriptionID, savedSub.id)

        app.setActivationPolicy(.accessory)
        let requestedWindow = { app.isActive ? app.keyWindow : wm.takeRequestedFocusWindow() }
        wm.show(.settings)
        let settingsController = try XCTUnwrap(wm.activeController(for: .settings))
        let settingsWin = try XCTUnwrap(settingsController.window)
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
        let actions = settingsController.headerActions
        let creationSheet = SourceCreationSheet(state: state, mode: .yaml)
        let host = NSHostingView(rootView: creationSheet.environment(\.featureWindowActions, actions))
        sheet.contentView = host
        settingsWin.beginSheet(sheet, completionHandler: nil)
        host.layoutSubtreeIfNeeded()
        let create = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: sheet.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        try await state.coreOps.settingsGate.withLock {
            try await Task.sleep(for: .milliseconds(80))
            _ = sheet.performKeyEquivalent(with: create)
            try await assertEventually(actions.isSavingSheet)
            XCTAssertEqual(settingsWin.delegate?.windowShouldClose?(settingsWin), false)
            XCTAssertFalse(wm.canCloseAllWindowsForTermination())
            XCTAssertNil(sheet.attachedSheet)
        }
        try await assertEventually(!actions.isSavingSheet)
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
        for idx in 1...8 { try await state.addLocalSubscription(name: "Sub-\(idx)", yaml: yaml) }
        try await assertEventually((controller.statusButtonWindowFrame?.minY ?? 0) > 100)
        weak var popoverView: NSView?
        try autoreleasepool {
            controller.togglePopover()
            popoverView = try XCTUnwrap(controller.activePopoverHostedViewForTesting)
            controller.presentWindowAfterMenuDismiss { $0.show(.subscriptions) }
        }
        try await assertEventually(popoverView == nil && wm.activeController(for: .subscriptions) != nil)
        let subsWin = try XCTUnwrap(wm.activeController(for: .subscriptions)?.window)
        let subsContent = try XCTUnwrap(subsWin.contentView)
        subsContent.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        subsContent.layoutSubtreeIfNeeded()
        let sv = try XCTUnwrap(firstView(NSScrollView.self, in: subsContent))
        let headerBottom = subsWin.frame.height - WindowTitleMetrics.height + 0.5
        XCTAssertLessThanOrEqual(
            sv.convert(sv.bounds, to: nil).maxY, subsWin.contentLayoutRect.height > 0 ? headerBottom : 488.5)
        XCTAssertGreaterThan(sv.documentView?.frame.height ?? 0, sv.contentSize.height)
        weak var closedController: FeatureWindowController?
        autoreleasepool {
            closedController = wm.activeController(for: .subscriptions)
            XCTAssertEqual(closedController?.window?.title, "订阅管理")
            state.settings.general.language = .english
            wm.updateOpenWindowTitles()
            XCTAssertEqual(closedController?.window?.title, "Subscriptions")
            XCTAssertEqual(closedController?.window?.isVisible, true)
            closedController?.window?.close()
        }
        drainMainRunLoop(iterations: 15, sliceSeconds: 0.02)
        XCTAssertNil(refreshIndicator)
        XCTAssertNil(closedController, "Closing FeatureWindow must deallocate FeatureWindowController")
        XCTAssertEqual(wm.effectiveActivationPolicy, .accessory)

        wm.show(.logs)
        let window = try XCTUnwrap(wm.activeController(for: .logs)?.window)
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let appEntry = LogEntry(id: 11, level: .info, source: "app", message: "other")
        let delayed = [10, 12].map { LogEntry(id: $0, level: .info, message: "needle") }
        state.telemetry.logs = [appEntry]
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(firstView(NSTableView.self, in: content))
        try await assertEventually(table.numberOfRows == 1)
        let field = try XCTUnwrap(firstView(NSTextField.self, in: content) { $0.isEditable })
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("needle", replacementRange: editor.selectedRange())
        try await assertEventually(table.numberOfRows == 0)
        state.telemetry.logs = [appEntry] + delayed
        try await assertEventually(table.numberOfRows == 2)
    }

    func testBuiltInPoliciesSortedToBottomOfProxyGroup() async throws {
        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        let names = ["悦通", "DIRECT", "REJECT", "HK-2", "REJECT-DROP", "PASS"]
        let selector: [String: Any] = ["name": "Telegram", "type": "Selector", "now": "HK-2", "all": names]
        let body = try JSONSerialization.data(withJSONObject: ["proxies": ["Telegram": selector]])
        server.setRoute("/proxies", body: body)
        let session = MihomoSession(endpoint: .init(host: "127.0.0.1", port: Int(server.port), secret: ""))
        defer { session.close() }
        let groups = try await session.proxyGroups()
        let telegram = try XCTUnwrap(groups.first { $0.name == "Telegram" })
        XCTAssertEqual(telegram.nodes.map(\.name), ["悦通", "HK-2", "DIRECT", "REJECT", "REJECT-DROP", "PASS"])
    }

    func testSystemProxyAndTunPreflightAndSettingsTransactionFailures() async throws {
        let storage = makeTempStorage()
        let preferences = ClashYuerHelperTests.MockSCNetwork()
        let state = AppState(storage: storage, proxyPreferences: preferences)
        defer { Task { @MainActor in await state.shutdown() } }
        let validationLog = storage.rootURL.appendingPathComponent("validation-count")
        try await startMockCore(state, options: .init(validateLogURL: validationLog))
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        @MainActor final class AuthorizationProbe {
            var status: HelperAuthorizationStatus = .notInstalled
            var attempts = 0
            var openedSettings = 0
            var holdNextCheck = false
            var resumeCheck: CheckedContinuation<Void, Never>?

            func pauseIfRequested() async {
                guard holdNextCheck else { return }
                holdNextCheck = false
                await withCheckedContinuation { resumeCheck = $0 }
            }

            func resume() {
                resumeCheck?.resume()
                resumeCheck = nil
            }
        }
        let authorization = AuthorizationProbe()
        state.helperState.authorizationActions = .init(
            snapshot: {
                await authorization.pauseIfRequested()
                return .init(status: authorization.status, hasLegacyLocal: false, hasInstalledLocal: false)
            },
            authorize: { _, _ in
                authorization.attempts += 1
                return (.notInstalled, true)
            }, openSettings: { authorization.openedSettings += 1 },
            checkConnection: { await authorization.pauseIfRequested() })
        defer { authorization.resume() }
        state.onHelperPrompt = { _, _ in XCTFail("Unexpected in-app Helper prompt") }
        await state.setTunEnabled(true)
        XCTAssertFalse(state.settings.tunEnabled)
        XCTAssertEqual(authorization.attempts, 1)
        XCTAssertEqual(state.activeToast?.style, .info)
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        authorization.status = .needsApproval
        let enableProxy = Task { await state.setSystemProxyEnabled(true) }
        defer { enableProxy.cancel() }
        try await assertEventually(authorization.openedSettings == 1)
        XCTAssertFalse(state.settings.systemProxy.enabled)
        authorization.holdNextCheck = true
        let passive = Task { await state.recheckHelperApprovalOnActivation() }
        try await assertEventually(authorization.resumeCheck != nil)
        Task {
            await Task.yield()
            authorization.resume()
        }
        await state.authorizeHelperInteractive()
        await passive.value
        XCTAssertEqual(authorization.openedSettings, 2)
        authorization.status = .enabled
        await state.recheckHelperApprovalOnActivation()
        await enableProxy.value
        if !state.settings.systemProxy.enabled { await state.setSystemProxyEnabled(true) }
        try await assertCoreActivation(state, preferences.hasProxyBackup)
        try FileManager.default.removeItem(at: validationLog)
        var coreFailures: [String] = []
        state.onNativeError = { _, message, _ in coreFailures.append(message) }
        let port = try TestNet.freeLoopbackPort()
        let controllerPort = state.settings.controller.port
        let occupied = try TestNet.openStalledLoopbackListener()
        defer { Darwin.close(occupied.fd) }
        authorization.holdNextCheck = true
        expectEqual(await state.saveSettings(applying: { $0.proxy.ipv6.toggle() }), nil)
        try await assertEventually(authorization.resumeCheck != nil)
        expectEqual(
            await state.saveSettings(applying: {
                $0.proxy.listeners.mixed.number = port
                $0.controller.port = occupied.port
            }), nil)
        authorization.resume()
        try await assertCoreActivation(state, coreFailures.count == 1, attempts: 1000)
        XCTAssertEqual(try String(contentsOf: validationLog, encoding: .utf8), "1\n")
        let saved = storage.loadStateWithNotice().data.settings
        XCTAssertEqual(saved.controller.port, occupied.port)
        XCTAssertTrue(saved.systemProxy.enabled)
        XCTAssertNotEqual(Darwin.kill(initialPID, 0), 0)
        XCTAssertFalse(preferences.hasProxyBackup)
        expectEqual(await state.saveSettings(applying: { $0.controller.port = controllerPort }), nil)
        try await assertCoreActivation(state, state.coreState.isRunning)
        let originalProxy = try XCTUnwrap(preferences.lastProxyFields)
        XCTAssertEqual(originalProxy.http.port, port)
        let runningPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        let original = try XCTUnwrap(state.selectedSubscription)
        let newBody = try storage.readSubscriptionBody(id: original.id) + "\nrules-for-stop-test: true\n"
        var edited = original
        edited.name = "Edited during stop"
        XCTAssertTrue(state.coreOps.tryAcquire())
        let edit = Task { try await state.updateSubscription(edited, localYAML: newBody) }
        try await assertEventually(state.selectedSubscription?.name == edited.name, attempts: 300)
        preferences.failClearAttemptsRemaining = 1
        let stop = Task { await state.stopCore() }
        try await waitUntil(state.coreOps.stopRequested, attempts: 300, intervalMS: 10)
        state.coreOps.release()
        let failedStop = await stop.value
        try await edit.value
        XCTAssertEqual(try storage.readSubscriptionBody(id: original.id), newBody)
        XCTAssertEqual(storage.loadStateWithNotice().data.subscriptions.first?.name, edited.name)
        let unconfirmed = state.tr("系统代理恢复待确认", "System proxy restoration is unconfirmed")
        XCTAssertTrue(try XCTUnwrap(failedStop).contains(unconfirmed))
        XCTAssertEqual(state.coreState.runningInfo?.pid, runningPID)
        XCTAssertEqual(Darwin.kill(runningPID, 0), 0)
        XCTAssertTrue(preferences.hasProxyBackup)
        XCTAssertEqual(preferences.lastProxyFields, originalProxy)
        expectEqual(await state.stopCore(), nil)
        XCTAssertFalse(state.coreState.isRunning)
        XCTAssertFalse(preferences.hasProxyBackup)
    }

    func testRejectedSettingsWritePreservesDraftAndMenuIntentUntilSuccessfulRetry() async throws {
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        expectEqual(await state.saveSettings(applying: { $0.tunEnabled = true }), nil)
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
        let failure = await state.saveSettings(
            applying: { _ in
                menu = Task { await state.setTunEnabled(false) }
            }, fromSettingsWindow: true,
            rollbackStagedChanges: {
                XCTAssertTrue(state.settings.tunEnabled)
                XCTAssertEqual(try? Data(contentsOf: storage.stateFileURL), before)
                XCTAssertEqual(chflags(storage.stateFileURL.path, 0), 0)
                do {
                    try await staged.rollback()
                    return (nil, nil)
                } catch { return (error.localizedDescription, nil) }
            })
        await menu?.value
        XCTAssertNotNil(failure)
        XCTAssertTrue(draft.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.overrideFileURL(id: id).path))
        let saved = storage.loadStateWithNotice().data
        XCTAssertTrue(saved.overrides.isEmpty)
        XCTAssertFalse(saved.settings.tunEnabled)

        try await startMockCore(state)
        defer { Task { @MainActor in await state.shutdown() } }
        let oldPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        let oldPort = try XCTUnwrap(state.coreState.runningInfo?.listeners.mixed.number)
        let newPort = try TestNet.freeLoopbackPort()
        var candidate = state.settings
        candidate.proxy.listeners.mixed.number = newPort
        draft.setGlobalIDs([id])
        for reject in [true, false] {
            XCTAssertEqual(chflags(storage.stateFileURL.path, reject ? UInt32(UF_IMMUTABLE) : 0), 0)
            let active = try await draft.stage(into: state, candidateSettings: candidate)
            let result = await state.saveSettings(
                applying: { $0 = candidate }, forceCoreSync: active.activeOverridesChanged,
                fromSettingsWindow: true,
                rollbackStagedChanges: {
                    do {
                        try await active.rollback()
                        return (nil, nil)
                    } catch { return (error.localizedDescription, nil) }
                })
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
            XCTAssertEqual(try? storage.readRequiredOverrideBody(id: id), reject ? nil : "mode: direct")
            if reject {
                XCTAssertEqual(state.coreState.runningInfo?.pid, oldPID)
            } else {
                try await assertCoreActivation(
                    state, state.coreState.runningInfo?.listeners.mixed.number == newPort)
            }
            let observed = try await state.coreManager.session()?.config()
            XCTAssertEqual(observed?.mixedPort, persisted.settings.proxy.listeners.mixed.number)
        }
    }

    func testCoreDownloadDedupeAndFailedUpgradeRetainConfirmedInstallations() async throws {
        let writes = DispatchQueue(label: "test.install-confirmation")
        let storage = makeTempStorage(writes: writes)
        try storage.ensureDirectories()

        let goodBin = storage.rootURL.appendingPathComponent("src-v1")
        let badBin = storage.rootURL.appendingPathComponent("src-v2-bad")
        try MockMihomoBinary.write(to: goodBin, options: .init(version: "v1.19.34-v1"))
        try MockMihomoBinary.write(
            to: badBin, options: .init(version: "v1.19.35-bad", failValidateAlways: true))

        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        let state = AppState(storage: storage)
        func install(_ binary: URL, version: String, into receiver: AppState? = nil) async throws -> String? {
            try await (receiver ?? state).installTestRelease(binary, version: version, server: server)
        }

        // Fail only the install snapshot's inline-file write. The queued metadata save can still succeed.
        let blocked = Subscription(name: "Blocked", kind: .local, inlineOverrideYAML: "mode: rule")
        state.subscriptions = [blocked]
        try FileManager.default.createDirectory(
            at: storage.inlineOverrideFileURL(subscriptionID: blocked.id), withIntermediateDirectories: false)
        let generation = storage.confirmedSaveGenerationForTesting
        writes.suspend()
        let installFailure = Task { try await install(goodBin, version: "v1.19.34-v1") }
        try? await assertEventually(storage.confirmedSaveGenerationForTesting != generation, attempts: 500)
        state.subscriptions = []
        state.settings.controller.secret = "queued-during-install"
        state.saveData()
        writes.resume()
        let initialError = try await installFailure.value
        XCTAssertNotNil(initialError)
        let recovered = storage.loadStateWithNotice().data
        XCTAssertTrue(recovered.installations.isEmpty)
        XCTAssertEqual(recovered.settings.controller.secret, "queued-during-install")

        let quitting = AppState(storage: makeTempStorage(writes: writes))
        _ = try await quitDuringCommit(quitting, writes: writes) {
            try await install(goodBin, version: "v1", into: quitting)
        }
        let verified = try XCTUnwrap(quitting.storage.loadStateWithNotice().data.installations.first)
        XCTAssertEqual(quitting.installations.map(\.id), [verified.id])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: verified.binaryPath))

        let (occupiedFD, occupiedPort) = try TestNet.openStalledLoopbackListener()
        var listenerClosed = false
        defer { if !listenerClosed { Darwin.close(occupiedFD) } }

        state.settings.controller.port = occupiedPort
        state.settings.controller.secret = "secret-one"
        state.settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await state.addLocalSubscription(name: "Main", yaml: "rules: ['MATCH,DIRECT']")

        expectEqual(try await install(goodBin, version: "v1.19.34-v1"), nil)
        try await assertCoreActivation(state, state.coreState.failureMessage != nil, attempts: 1000)
        let v1Install = try XCTUnwrap(state.installations.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1Install.binaryPath))

        let blockedBootstrap = AppState(storage: storage)
        await blockedBootstrap.bootstrap()
        try await assertCoreActivation(
            blockedBootstrap, blockedBootstrap.coreState.failureMessage != nil, attempts: 1000)
        XCTAssertEqual(blockedBootstrap.selectedInstallationID, v1Install.id)
        await blockedBootstrap.shutdown()

        Darwin.close(occupiedFD)
        listenerClosed = true
        state.settings.controller.port = try TestNet.freeLoopbackPort()
        let local = URL(fileURLWithPath: v1Install.binaryPath)
        for missing in [true, false] {
            if missing {
                try FileManager.default.removeItem(at: local)
            } else {
                try Data("damaged".utf8).write(to: local)
            }
            _ = try await install(goodBin, version: "v1.19.34-v1")
            XCTAssertEqual(try Data(contentsOf: local), try Data(contentsOf: goodBin))
            XCTAssertEqual(state.installations.map(\.id), [v1Install.id])
            try await assertCoreActivation(state, state.coreState.isRunning)
        }
        for alreadyInstalled in [false, true] {
            if alreadyInstalled { try await state.installTestCoreBinary(url: badBin) }
            let priorPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
            expectEqual(try await install(badBin, version: "v1.19.35-bad"), nil)
            try await assertEventually(
                state.lastError?.contains("configuration validation failed") == true, attempts: 500)
            XCTAssertNotEqual(Darwin.kill(priorPID, 0), 0)
            let selection = try XCTUnwrap(state.selectedInstallation)
            XCTAssertEqual(selection.version, "v1.19.35-bad")
            XCTAssertEqual(storage.loadStateWithNotice().data.selectedInstallationID, selection.id)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: selection.binaryPath))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: v1Install.binaryPath))
            expectEqual(try await install(goodBin, version: "v1.19.34-v1"), nil)
            try await assertCoreActivation(state, state.coreState.runningInfo?.installationID == v1Install.id)
        }

        let priorPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        try MockMihomoBinary.write(to: badBin, options: .init(version: "v3", failOnStart: true))
        expectEqual(try await install(badBin, version: "v3"), nil)
        try await assertEventually(
            state.lastError?.contains("bind: address already in use") == true, attempts: 500)
        XCTAssertNotEqual(Darwin.kill(priorPID, 0), 0)
        XCTAssertEqual(state.selectedInstallation?.version, "v3")
        expectEqual(try await install(goodBin, version: "v1.19.34-v1"), nil)
        try await assertCoreActivation(state, state.coreState.runningInfo?.installationID == v1Install.id)

        try await state.addLocalSubscription(name: "New target", yaml: "rules: ['MATCH,REJECT']")
        let target = try XCTUnwrap(state.subscriptions.last?.id)
        try MockMihomoBinary.write(to: badBin, options: .init(version: "v4"))
        let beforeUpgrade = storage.confirmedSaveGenerationForTesting
        writes.suspend()
        let upgrade = Task { try await install(badBin, version: "v4") }
        try? await assertEventually(storage.confirmedSaveGenerationForTesting > beforeUpgrade, attempts: 500)
        let switchSubscription = Task { await state.selectSubscription(target) }
        XCTAssertEqual(state.coreState.runningInfo?.installationID, v1Install.id)
        upgrade.cancel()
        writes.resume()
        expectEqual(try await upgrade.value, nil)
        expectEqual(await switchSubscription.value, nil)
        try await assertCoreActivation(
            state,
            state.coreState.runningInfo?.version == "v4"
                && state.coreState.runningInfo?.subscriptionID == target)
        XCTAssertEqual(state.coreState.runningInfo?.installationID, state.selectedInstallationID)

        let controllerPort = try TestNet.freeLoopbackPort()
        await state.saveSettings(applying: { $0.controller.port = controllerPort })
        try await assertCoreActivation(state, state.coreState.runningInfo?.endpoint.port == controllerPort)
        await state.shutdown()

        let state2 = AppState(storage: storage)
        await state2.bootstrap()
        try await assertCoreActivation(state2, state2.coreState.isRunning)
        await state2.shutdown()
    }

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
            SwiftUIHostLifecycle.tearDownWindowContent(of: hostWin)
            hostWin.close()
        }
        for _ in 0..<24 where weakEditor != nil || weakStorage != nil || weakUndo != nil {
            drainMainRunLoop(iterations: 1, sliceSeconds: 0.03)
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

    func testOverridesDraftIsolationAndSettingsCommitBeforeActivation() async throws {
        let draftInline = InlineOverrideDraftModel()
        draftInline.load("dns:\n  enable: true\n")
        XCTAssertFalse(draftInline.isDirty)
        draftInline.updateFromEditor("dns:\n  enable: false\n")
        XCTAssertTrue(draftInline.isDirty)

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        try await state.installMockCoreOnFreePorts()

        let library = ["SavedGlobal", "SavedSubRef", "Added"].map { OverrideDraftItem(id: UUID(), name: $0) }
        let (savedGlobalID, savedSubRefID) = (library[0].id, library[1].id)
        let bodies = zip(library, ["saved-global", "saved-sub", "added"]).map { item, host in
            (item.id, "+rules:\n  - DOMAIN,\(host).example,DIRECT\n")
        }
        _ = try await OverridesDraftModel.stageCommit(
            into: state, library: library, editedYAMLByID: Dictionary(uniqueKeysWithValues: bodies),
            globalIDs: [savedGlobalID])

        try await state.addLocalSubscription(
            name: "LocalSub", yaml: MockMihomoBinary.subscription(nodes: ["HK-01"]),
            enabledOverrideIDs: [savedSubRefID])
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        try await assertCoreActivation(state, state.coreState.isRunning)
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)

        let draft = OverridesDraftModel()
        draft.loadIfNeeded(from: state)
        func editGlobal(_ name: String, _ yaml: String) {
            draft.upsertOverride(id: savedGlobalID, name: name, yaml: yaml)
        }
        let originalGlobalYAML = try draft.yamlForEditing(id: savedGlobalID, storage: storage)
        try FileManager.default.removeItem(at: storage.overrideFileURL(id: savedGlobalID))
        let missing = await ConfigPreviewReader.readSubscriptionPreview(id: subID, state: state)
        XCTAssertTrue(missing.rawText.contains("HK-01"))
        XCTAssertTrue(missing.compiledText.contains(savedGlobalID.uuidString))
        try storage.writeOverrideBody(originalGlobalYAML, id: savedGlobalID)
        editGlobal("Edited", "+rules:\n  - DOMAIN,draft-only.example,DIRECT\n")
        XCTAssertTrue(draft.isDirty)
        let previewBeforeSave = await ConfigPreviewReader.readSubscriptionPreview(id: subID, state: state)
        XCTAssertTrue(previewBeforeSave.compiledText.contains("saved-global.example"))
        XCTAssertFalse(previewBeforeSave.compiledText.contains("draft-only.example"))
        editGlobal("SavedGlobal", originalGlobalYAML)
        XCTAssertFalse(draft.isDirty)

        editGlobal("BrokenGlobal", "invalid-trigger: true\n+rules:\n  - DOMAIN,broken.example,DIRECT\n")
        do {
            _ = try await draft.stage(into: state)
            XCTFail("Expected coreValidationFailed before touching disk")
        } catch AppError.coreValidationFailed {}
        XCTAssertTrue(
            try storage.readRequiredOverrideBody(id: savedGlobalID).contains("saved-global.example"))
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)

        editGlobal("SavedGlobalV2", "+rules:\n  - DOMAIN,committed-v2.example,DIRECT\n")
        var candidateSettings = state.settings
        candidateSettings.general.appearance = .dark
        let staged = try await draft.stage(into: state, candidateSettings: candidateSettings)
        editGlobal("SavedGlobal", originalGlobalYAML)
        let combinedErr = await state.saveSettings(
            applying: { $0 = candidateSettings },
            forceCoreSync: staged.activeOverridesChanged, showErrorToast: false, showSavedToast: false)
        XCTAssertNil(combinedErr)
        try await assertCoreActivation(state, state.coreState.isRunning)
        draft.markSaved(staged.editedYAML, from: state)
        XCTAssertTrue(draft.isDirty)
        XCTAssertEqual(try draft.yamlForEditing(id: savedGlobalID, storage: storage), originalGlobalYAML)
        XCTAssertEqual(draft.library.first?.name, "SavedGlobal")
        editGlobal("SavedGlobalV2", try XCTUnwrap(staged.editedYAML[savedGlobalID]))
        XCTAssertFalse(draft.isDirty)
        let previewAfterSave = await ConfigPreviewReader.readSubscriptionPreview(id: subID, state: state)
        XCTAssertTrue(previewAfterSave.compiledText.contains("committed-v2.example"))

        expectEqual(await state.stopCore(), nil)
        let gate = storage.runtimeDir.appendingPathComponent("refresh-edit.gate")
        try Data().write(to: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        var errors: [String] = []
        state.onNativeError = { _, message, _ in errors.append(message) }
        draft.deleteFromLibrary(savedSubRefID)
        editGlobal("RuntimeFailGlobal", "hold-refresh-edit: true\nruntime-fail-trigger: true\n")
        let runtimeStaged = try await draft.stage(into: state)
        var didSave = false
        let save = Task {
            let result = await state.saveSettings(forceCoreSync: runtimeStaged.activeOverridesChanged)
            didSave = true
            return result
        }
        try await assertEventually((try? String(contentsOf: gate, encoding: .utf8)) == "ready", attempts: 300)
        try await assertEventually(didSave)
        let savedWhileStarting = CYStorage(rootURL: storage.rootURL).loadStateWithNotice().data
        XCTAssertEqual(savedWhileStarting.overrides.first?.name, "RuntimeFailGlobal")
        let pidText = try String(contentsOf: storage.corePIDURL, encoding: .utf8)
        let startingPID = try XCTUnwrap(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(Darwin.kill(startingPID, 0), 0)
        expectEqual(await state.saveSettings(applying: { $0.general.appearance = .light }), nil)
        XCTAssertEqual(Darwin.kill(startingPID, 0), 0)
        XCTAssertTrue(errors.isEmpty)
        try FileManager.default.removeItem(at: gate)
        expectEqual(await save.value, nil)
        try await assertEventually(errors.count == 1, attempts: 500)
        XCTAssertEqual(state.coreState, .failed(try XCTUnwrap(errors.first)))
        XCTAssertNotEqual(Darwin.kill(startingPID, 0), 0)
        let persisted = storage.loadStateWithNotice().data
        XCTAssertEqual(persisted.overrides.map(\.name), ["RuntimeFailGlobal", "Added"])
        XCTAssertEqual(persisted.settings.general.appearance, .light)
        XCTAssertEqual(persisted.subscriptions.first?.enabledOverrideIDs, [])

        draft.reset(from: state)
        try Data().write(to: gate)
        editGlobal("KeepOnStop", "hold-refresh-edit: true\n+rules:\n  - DOMAIN,keep-stop.example,DIRECT\n")
        let stopStaged = try await draft.stage(into: state)
        expectEqual(await state.saveSettings(forceCoreSync: stopStaged.activeOverridesChanged), nil)
        try await assertEventually((try? String(contentsOf: gate, encoding: .utf8)) == "ready", attempts: 300)
        expectEqual(await state.stopCore(), nil)
        XCTAssertEqual(state.coreState, .stopped)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(storage.loadStateWithNotice().data.overrides.first?.name, "KeepOnStop")
        XCTAssertTrue(try storage.readRequiredOverrideBody(id: savedGlobalID).contains("keep-stop.example"))
    }

    func testConnectionProcessIconsDecodingAndRelease() {
        _ = NSApplication.shared
        let chrome = "/Applications/Google Chrome.app"
        let nested = chrome + "/Contents/Helpers/Google Chrome Helper.app/Contents/MacOS/Helper"
        XCTAssertEqual(ConnectionProcessIconCache.enclosingAppBundlePath(for: nested), chrome)
        XCTAssertNil(ConnectionProcessIconCache.enclosingAppBundlePath(for: "/usr/bin/curl"))
        XCTAssertEqual(
            ConnectionProcessIconCache.fallbackSymbol(process: "curl", processPath: "/usr/bin/curl"),
            "terminal")

        let cache = ConnectionProcessIconCache()
        weak var weakIcon: NSImage?
        autoreleasepool {
            let bundle = "/System/Library/CoreServices/Finder.app/Contents"
            let v1 = cache.resolve(process: "Finder", processPath: bundle + "/MacOS/Finder")
            let v2 = cache.resolve(
                process: "FinderHelper",
                processPath: bundle + "/Helpers/FinderHelper.app/Contents/MacOS/FinderHelper")
            if case .appIcon(let img1) = v1, case .appIcon(let img2) = v2 {
                XCTAssertTrue(img1 === img2)
                weakIcon = img1
            } else {
                XCTFail("Expected Finder.app icon")
            }
            cache.removeAll()
        }
        XCTAssertNil(weakIcon)
    }

    func testPopoverMemoryWarmupStaleTrafficModeFailureAndTimeoutMerge() async throws {
        let state = AppState(storage: makeTempStorage())
        defer { Task { @MainActor in await state.shutdown() } }
        state.settings.controller.secret = "popover-stability-secret"

        try await startMockCore(
            state, options: .init(rejectDirectModePatch: true, warmupZeroMemoryFrame: true))
        XCTAssertFalse(state.isPopoverVisible)

        try await waitUntil(state.telemetry.memory.inUseBytes != 0, attempts: 30, intervalMS: 50)
        XCTAssertEqual(state.telemetry.memory.inUseBytes, 88_290_304)
        try await assertEventually(
            !state.telemetry.isMemoryStreamActiveForTesting, attempts: 20, intervalMS: 50)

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
        XCTAssertFalse(state.coreState.isRunning)
        XCTAssertEqual(state.settings.mode, .global)
        expectEqual(await state.startCore(showErrorToast: false), nil)

        state.proxySession.patchNodeLatenciesBatch(["HK-01": nil])
        await state.proxySession.refresh()
        var hk: ProxyNode? {
            state.proxySession.groups.first { $0.name == "Proxy" }?.nodes.first { $0.name == "HK-01" }
        }
        XCTAssertEqual(hk?.timedOut, true)

        var markAliveReq = URLRequest(
            url: URL(string: "http://127.0.0.1:\(state.settings.controller.port)/test-set-hk-delay")!)
        markAliveReq.httpMethod = "POST"
        markAliveReq.setValue("Bearer popover-stability-secret", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: markAliveReq)
        await state.proxySession.refresh()
        let refreshedHK = try XCTUnwrap(hk)
        XCTAssertEqual(refreshedHK.delayMs, 48)
        XCTAssertFalse(refreshedHK.timedOut)

        let identity = try XCTUnwrap(state.coreState.routingIdentity)
        let providers = try await state.coreManager.session()?.providers() ?? []
        XCTAssertFalse(providers.isEmpty)
        var list = ProviderListState()
        list.reset(for: identity)
        let old = list.beginLoad()
        let latest = list.beginLoad()
        let ids = Set(providers.map(\.id))
        list.publish(providers, resolvable: ids, request: latest, liveSession: identity)
        list.publish([], resolvable: [], request: old, liveSession: identity)
        XCTAssertEqual(list.providers, providers)
        XCTAssertEqual(list.resolvableIDs, ids)
        list.reset(for: nil)
        list.publish(providers, resolvable: ids, request: latest, liveSession: identity)
        XCTAssertTrue(list.providers.isEmpty && list.resolvableIDs.isEmpty)

        let wm = WindowManager(state: state)
        wm.show(.routing)
        defer { wm.closeAll() }
        let content = try XCTUnwrap(wm.activeController(for: .routing)?.window?.contentView)
        try await assertEventually(firstView(NSTableView.self, in: content) != nil)
        let (change, _) = try await holdMockRequest("rules", in: state.storage) { await state.setMode(.rule) }
        try await change.value
        XCTAssertNil(firstView(NSTableView.self, in: content))
        XCTAssertNotNil(firstView(NSProgressIndicator.self, in: content))
        await state.stopCore()
        try await assertEventually(firstView(NSProgressIndicator.self, in: content) == nil)
        XCTAssertFalse(state.proxySession.hasSessionTimedOutNodesForTesting)
    }

    func testPopoverToastAndWindowsReleaseTransientMemoryOnClose() async throws {
        _ = NSApplication.shared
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
        try await startMockCore(state, options: .init(warmupZeroMemoryFrame: true))
        XCTAssertTrue(state.proxySession.groups.isEmpty)

        try await waitUntil(
            (statusBar.statusButtonWindowFrame?.minY ?? 0) > 100, attempts: 20, intervalMS: 40)
        statusBar.togglePopover()
        XCTAssertTrue(statusBar.isPopoverShown)
        try await assertEventually(!state.proxySession.groups.isEmpty, attempts: 25, intervalMS: 20)
        let firstPopoverID = try XCTUnwrap(statusBar.activePopoverIdentifierForTesting)

        let escape = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53))
        XCTAssertNil(statusBar.localPopoverEventHandler(escape))
        XCTAssertFalse(statusBar.isPopoverContentMountedForTesting)
        XCTAssertTrue(state.proxySession.groups.isEmpty)
        XCTAssertIdentical(statusBar.localPopoverEventHandler(escape), escape)
        statusBar.togglePopover()
        XCTAssertTrue(state.proxySession.isRefreshing)
        statusBar.closePopover()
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
            for try await _ in badAuthSession.streamTraffic() { XCTFail("Unauthorized traffic frame") }
            XCTFail("Expected HTTP 401 error from unauthorized WebSocket handshake")
        } catch {
            XCTAssertEqual((error as? AppError)?.httpStatusCode, 401)
        }

        state.showToast("Memory test toast", duration: .seconds(5))
        try await waitUntil(toastCtrl.panelWindow != nil, attempts: 20, intervalMS: 20)
        let toastWin = try XCTUnwrap(toastCtrl.panelWindow)
        weak var toastContent: NSView? = try XCTUnwrap(toastWin.contentView)
        XCTAssertFalse(toastWin.canBecomeKey)
        state.dismissToast()
        try await assertEventually(
            !toastCtrl.hasRetainedPanelHierarchyForTesting, attempts: 30, intervalMS: 25)
        XCTAssertNil(toastContent)

        for kind in [FeatureWindowKind.core, .settings] {
            wm.show(kind)
            try await Task.sleep(for: .milliseconds(40))
            weak let controller: FeatureWindowController? = try XCTUnwrap(wm.activeController(for: kind))
            weak let host: NSView? = try XCTUnwrap(controller?.window?.contentView)
            autoreleasepool { controller?.close() }
            try await assertEventually(controller == nil && host == nil, attempts: 30, intervalMS: 25)
        }

        await state.shutdown()
    }

}
