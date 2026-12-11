import AppKit
import Observation
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let state: AppState
    private let windows: WindowManager
    private let auxiliaryWindowsProvider: (@MainActor () -> [NSWindow])?
    private let onQuit: @MainActor () -> Void

    private var statusItem: NSStatusItem?
    private let contentView = StatusItemContentView()
    private let popoverShell = ReusablePopoverHostShell<NodesPanelView>()
    private let sidePanel = ProxyGroupSidePanelController()
    private var popoverOpenedAt: ContinuousClock.Instant?
    private var globalDismissMonitor: Any?
    private var localDismissMonitor: Any?
    private(set) lazy var localPopoverEventHandler: (NSEvent) -> NSEvent? = { [weak self] event in
        guard let self else { return event }
        return self.handleLocalPopoverEvent(event)
    }
    private var resignActiveObserver: NSObjectProtocol?
    private var resignRecheckTask: Task<Void, Never>?
    private var openPopoverTask: Task<Void, Never>?
    private var openGeneration: UInt64 = 0
    private var isTrackingContextMenu = false
    private var pendingMenuWindowAction: (@MainActor (WindowManager) -> Void)?
    private var active = false
    private var chromeObserveGeneration: UInt64 = 0
    private var lastObservedMenuDisplay: MenuDisplayMode?
    private var lastObservedAppearance: AppearanceMode?

    init(
        state: AppState,
        windows: WindowManager,
        auxiliaryWindowsProvider: (@MainActor () -> [NSWindow])? = nil,
        onQuit: @escaping @MainActor () -> Void
    ) {
        self.state = state
        self.windows = windows
        self.auxiliaryWindowsProvider = auxiliaryWindowsProvider
        self.onQuit = onQuit
        super.init()
    }

    func install() {
        guard statusItem == nil else { return }
        if NSApp.activationPolicy() == .prohibited {
            _ = NSApp.setActivationPolicy(.accessory)
        }
        contentView.update(
            style: state.settings.general.menuDisplay,
            coreState: state.coreState,
            systemProxyEnabled: state.settings.systemProxy.enabled,
            tunEnabledFallback: state.settings.tunEnabled,
            traffic: state.telemetry.traffic)
        let item = NSStatusBar.system.statusItem(withLength: contentView.intrinsicContentSize.width)
        if let button = item.button {
            contentView.attachToStatusBarButton(button)
            button.target = self
            button.action = #selector(handleStatusBarButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        active = true
        state.proxySession.releaseWhenHidden = true
        MemoryReclamation.shared.register(id: "StatusItemContentView") { trigger in
            switch trigger {
            case .coreStopped: StatusItemContentView.trimTransientCaches()
            case .shutdown: StatusItemContentView.purgeCaches()
            case .popoverClosed, .windowClosed: break
            }
        }
        chromeObserveGeneration &+= 1
        state.telemetry.onTrafficChanged = { [weak self] sample in
            guard let self, self.active else { return }
            if self.state.settings.general.menuDisplay != .iconOnly {
                self.contentView.updateTraffic(sample)
            }
        }
        observeChromeState(generation: chromeObserveGeneration)
    }

    func shutdown() {
        active = false
        pendingMenuWindowAction = nil
        state.proxySession.releaseWhenHidden = false
        chromeObserveGeneration &+= 1
        state.telemetry.onTrafficChanged = nil
        if let button = statusItem?.button {
            button.target = nil
            button.action = nil
        }
        contentView.detachFromStatusBarButton()
        MemoryReclamation.shared.unregister(id: "StatusItemContentView")
        StatusItemContentView.purgeCaches()
        closePopover()
        state.proxySession.releaseTransientData()
        popoverShell.destroy()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    func closePopover() {
        popoverShell.performCloseIfShown()
        resetPopoverState()
    }

    func popoverDidClose(_ notification: Notification) {
        resetPopoverState()
    }

    private func resetPopoverState() {
        openGeneration &+= 1
        openPopoverTask?.cancel()
        openPopoverTask = nil
        sidePanel.close()
        removeDismissMonitors()
        popoverOpenedAt = nil
        let wasVisible = state.isPopoverVisible
        state.isPopoverVisible = false
        statusItem?.button?.highlight(false)
        popoverShell.unmountContent()
        if wasVisible || !state.proxySession.groups.isEmpty {
            state.proxySession.releaseTransientData()
            MemoryReclamation.shared.notify(.popoverClosed)
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]) { [weak self] _ in
            let mouseLoc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.isPopoverShown, !self.sidePanel.isTrackingNativeMenu else { return }
                if let btnFrame = self.statusItem?.button?.window?.frame, btnFrame.contains(mouseLoc) {
                    return
                }
                if let popFrame = self.popoverShell.activePopoverWindowFrame, popFrame.contains(mouseLoc) {
                    return
                }
                let auxWins = self.auxiliaryWindowsProvider?() ?? []
                if auxWins.contains(where: { win in
                    win.frame.contains(mouseLoc)
                        && win.contentView?.hitTest(win.convertPoint(fromScreen: mouseLoc)) != nil
                }) {
                    return
                }
                self.closePopover()
            }
        }

        localDismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown,
            ], handler: localPopoverEventHandler)

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleResignSignal() }
        }
    }

    private func handleResignSignal() {
        guard !sidePanel.isTrackingNativeMenu, let openedAt = popoverOpenedAt else { return }
        if (auxiliaryWindowsProvider?() ?? []).contains(where: { $0.isVisible && $0.isKeyWindow }) {
            return
        }
        if openedAt.duration(to: .now) >= .milliseconds(200) {
            closePopover()
        } else {
            resignRecheckTask?.cancel()
            resignRecheckTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self, self.isPopoverShown, !self.sidePanel.isTrackingNativeMenu
                else { return }
                if (self.auxiliaryWindowsProvider?() ?? []).contains(where: { $0.isVisible && $0.isKeyWindow }
                ) {
                    return
                }
                if !NSApp.isActive || self.popoverShell.activePopoverWindow?.isKeyWindow == false {
                    self.closePopover()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        resignRecheckTask?.cancel()
        resignRecheckTask = nil
        if let globalDismissMonitor {
            NSEvent.removeMonitor(globalDismissMonitor)
            self.globalDismissMonitor = nil
        }
        if let localDismissMonitor {
            NSEvent.removeMonitor(localDismissMonitor)
            self.localDismissMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    private func statusBarTooltip(
        language: AppLanguage,
        coreState: CoreRunState,
        hasCoreInstallation: Bool,
        mode: CoreMode,
        proxyOn: Bool,
        tunEnabledFallback: Bool
    ) -> String {
        let tunOn: Bool
        switch coreState {
        case .running(let info): tunOn = info.tunEnabled
        case .starting: tunOn = tunEnabledFallback
        case .stopUnconfirmed:
            return L10n.tr(language, "ClashYuer · 停止未确认", "ClashYuer · Stop Unconfirmed")
        case .stopped, .stopping, .failed:
            return hasCoreInstallation
                ? L10n.tr(language, "ClashYuer · 未运行", "ClashYuer · Stopped")
                : L10n.tr(language, "ClashYuer · 未安装内核", "ClashYuer · No Core Installed")
        }
        let modeText =
            switch mode {
            case .rule: L10n.tr(language, "规则", "Rule")
            case .global: L10n.tr(language, "全局", "Global")
            case .direct: L10n.tr(language, "直连", "Direct")
            }
        let takeover =
            switch (proxyOn, tunOn) {
            case (true, true): L10n.tr(language, "系统代理 + TUN", "System Proxy + TUN")
            case (false, true): "TUN"
            case (true, false): L10n.tr(language, "系统代理", "System Proxy")
            case (false, false): L10n.tr(language, "待机（未接管）", "Standby")
            }
        return "ClashYuer · \(modeText) · \(takeover)"
    }

    private func observeChromeState(generation: UInt64) {
        guard active, chromeObserveGeneration == generation else { return }
        let observed = withObservationTracking {
            let s = state.settings
            let general = s.general
            return (
                general.menuDisplay, general.language, general.appearance, state.coreState,
                s.systemProxy.enabled, state.activeMode, s.tunEnabled,
                state.selectedInstallation != nil
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeChromeState(generation: generation) }
        }
        contentView.update(
            style: observed.0, coreState: observed.3, systemProxyEnabled: observed.4,
            tunEnabledFallback: observed.6,
            traffic: observed.0 == .iconOnly ? .zero : state.telemetry.traffic)

        let tip = statusBarTooltip(
            language: observed.1, coreState: observed.3, hasCoreInstallation: observed.7,
            mode: observed.5, proxyOn: observed.4, tunEnabledFallback: observed.6)
        if statusItem?.button?.toolTip != tip {
            statusItem?.button?.toolTip = tip
            statusItem?.button?.setAccessibilityLabel(tip)
        }
        if lastObservedMenuDisplay != observed.0 {
            lastObservedMenuDisplay = observed.0
            statusItem?.length = contentView.intrinsicContentSize.width
        }
        if lastObservedAppearance != observed.2 {
            lastObservedAppearance = observed.2
            popoverShell.syncAppearance(state.resolvedAppearance)
        }
    }

    var activePopoverWindowFrame: NSRect? { popoverShell.activePopoverWindowFrame }
    var activePopoverWindow: NSWindow? { popoverShell.activePopoverWindow }
    var statusButtonWindowFrame: NSRect? { statusItem?.button?.window?.frame }
    var statusButtonAccessibilityLabelForTesting: String? { statusItem?.button?.accessibilityLabel() }
    var isPopoverShown: Bool { popoverShell.isShown }
    var sidePanelController: ProxyGroupSidePanelController { sidePanel }
    var activePopoverIdentifierForTesting: ObjectIdentifier? { popoverShell.activePopoverIdentifier }
    var isPopoverContentMountedForTesting: Bool { popoverShell.isContentMounted }
    var activePopoverHostedViewForTesting: NSView? { popoverShell.activeHostedViewForTesting }

    private func handleLocalPopoverEvent(_ event: NSEvent) -> NSEvent? {
        guard popoverShell.isShown else { return event }
        let auxWins = auxiliaryWindowsProvider?() ?? []
        if let win = event.window, auxWins.contains(where: { $0 === win }) { return event }
        if event.type == .keyDown {
            guard event.keyCode == 53 else { return event }
            if let textView = event.window?.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }
            if sidePanel.isTrackingNativeMenu { return event }
            if sidePanel.isPresented { sidePanel.close() } else { closePopover() }
            return nil
        }
        if !sidePanel.isTrackingNativeMenu,
            let win = event.window,
            win !== popoverShell.activePopoverWindow,
            win !== statusItem?.button?.window,
            win.level != .popUpMenu
        {
            closePopover()
        }
        return event
    }

    @objc private func handleStatusBarButtonClick(_ sender: NSStatusBarButton) {
        guard !isTrackingContextMenu else { return }
        if let event = NSApp.currentEvent,
            event.type == .rightMouseDown || event.type == .rightMouseUp
                || event.modifierFlags.contains(.control)
        {
            guard let window = sender.window, let screen = window.screen else { return }
            let visibleFrame = screen.visibleFrame
            let center = NSPoint(x: contentView.menuCenterX(in: sender), y: sender.bounds.midY)
            let screenCenter = window.convertPoint(toScreen: sender.convert(center, to: nil))
            let anchor = NSPoint(x: screenCenter.x, y: min(window.frame.minY, visibleFrame.maxY))
            // Finish tracking the status button before the menu starts its own event loop.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated { self?.showContextMenu(below: anchor, within: visibleFrame) }
            }
        } else {
            togglePopover()
        }
    }

    func togglePopover() {
        guard !isTrackingContextMenu else { return }
        if popoverShell.isShown {
            let previousScreen = popoverShell.activePopoverWindow?.screen
            let currentScreen = statusItem?.button?.window?.screen
            closePopover()
            if let previousScreen, let currentScreen, previousScreen !== currentScreen {
                openPopover()
            }
        } else {
            openPopover()
        }
    }

    private func openPopover() {
        guard let button = statusItem?.button, !popoverShell.isShown else { return }
        let clickScreen = button.window?.screen ?? FloatingToastController.preferredTargetScreen()
        let visibleHeight = clickScreen?.visibleFrame.height ?? 860
        let adaptiveGroupsHeight = max(240, visibleHeight - 250)

        openGeneration &+= 1
        let gen = openGeneration
        popoverOpenedAt = .now
        state.isPopoverVisible = true

        let session = state.proxySession
        let shouldRefreshGroups =
            state.coreState.isRunning && !session.isTestingAllGroups && session.testingProxies.isEmpty
        if shouldRefreshGroups && session.groups.isEmpty {
            session.markRefreshingForOpen()
        }

        let rootView = NodesPanelView(
            state: state,
            sidePanel: sidePanel,
            maxGroupsHeight: adaptiveGroupsHeight,
            openWindow: { [weak self] kind in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active else { return }
                    self.closePopover()
                    self.windows.show(kind)
                }
            })

        sidePanel.onDismissOutsidePopover = { [weak self] in
            guard let self else { return }
            if let btnFrame = self.statusButtonWindowFrame, btnFrame.contains(NSEvent.mouseLocation) {
                return
            }
            self.closePopover()
        }

        // Present within the native click, while the status button is on the clicked display.
        popoverShell.present(
            content: rootView,
            width: 356,
            minHeight: 180,
            maxMeasureHeight: adaptiveGroupsHeight + 280,
            appearance: state.resolvedAppearance,
            delegate: self,
            relativeTo: button.bounds,
            of: button,
            preferredEdge: button.isFlipped ? .maxY : .minY)
        if !AppState.isRunningUnderXCTest {
            // Reactivating a regular app can move the status button and its popover across displays.
            if NSApp.activationPolicy() == .accessory {
                WindowManager.activateCurrentApplication()
            }
            popoverShell.activePopoverWindow?.makeKey()
        }
        button.highlight(true)
        installDismissMonitors()

        if shouldRefreshGroups {
            openPopoverTask = Task { @MainActor [weak self] in
                guard let self, self.active, self.openGeneration == gen else { return }
                await self.state.proxySession.refresh()
                guard self.active, self.openGeneration == gen, self.popoverShell.isShown else { return }
                self.popoverShell.refreshContentSize()
                self.openPopoverTask = nil
            }
        }
    }

    // MARK: - Status Icon Right-Click Context Menu

    private func makeItem(
        _ title: String, symbol: String, action: Selector? = nil, key: String = "", enabled: Bool = true
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if action != nil { item.target = self }
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = enabled
        return item
    }

    func buildContextMenu() -> NSMenu {
        let resolvedAppearance = state.resolvedAppearance
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = resolvedAppearance
        let running = state.coreState.isRunning
        let busy = state.isCoreLifecycleBusy || state.helperState.isRecoveryBusy

        for (key, zh, enStr, symbol, sel) in [
            ("window.routing", "分流", "Routing", "arrow.triangle.branch", #selector(menuOpenRouting)),
            (
                "window.connections", "连接", "Connections", "point.3.connected.trianglepath.dotted",
                #selector(menuOpenConnections)
            ),
            ("window.logs", "日志", "Logs", "doc.text", #selector(menuOpenLogs)),
        ] {
            menu.addItem(makeItem(state.t(key, fallback: state.tr(zh, enStr)), symbol: symbol, action: sel))
        }

        menu.addItem(.separator())
        menu.addItem(
            makeItem(
                state.t("menu.subscriptions", fallback: state.tr("订阅", "Subscriptions")),
                symbol: "doc.on.doc", action: #selector(menuOpenSubscriptions)))
        menu.addItem(
            makeItem(
                state.t("window.settings", fallback: state.tr("设置", "Settings")),
                symbol: "gearshape", action: #selector(menuOpenSettings)))
        menu.addItem(.separator())

        let listeners = state.coreState.runningInfo?.listeners ?? state.settings.proxy.listeners
        let hasProxyPort = !AppSettings.terminalProxyCommand(for: listeners).isEmpty
        let copyEnv = makeItem(
            state.t(
                "ui.copyTerminalProxy",
                fallback: state.tr("复制终端代理命令", "Copy Terminal Proxy Command")),
            symbol: "terminal", enabled: hasProxyPort)
        if hasProxyPort {
            let allowLAN =
                state.coreState.runningInfo?.observedConfig.allowLAN ?? state.settings.proxy.allowLAN
            let hostSubmenu = NSMenu()
            hostSubmenu.autoenablesItems = false
            hostSubmenu.appearance = resolvedAppearance
            for host in allowLAN ? AppSettings.localProxyHosts() : ["127.0.0.1"] {
                let hostItem = makeItem(host, symbol: host == "127.0.0.1" ? "laptopcomputer" : "network")
                let shellSubmenu = NSMenu()
                shellSubmenu.autoenablesItems = false
                shellSubmenu.appearance = resolvedAppearance
                for shell in TerminalProxyShell.shells(forHost: host) {
                    let shellItem = NSMenuItem(
                        title: shell.displayTitle, action: #selector(menuCopyTerminalProxy(_:)),
                        keyEquivalent: "")
                    shellItem.target = self
                    shellItem.representedObject = TerminalProxyMenuChoice(host: host, shell: shell)
                    shellSubmenu.addItem(shellItem)
                }
                hostItem.submenu = shellSubmenu
                hostSubmenu.addItem(hostItem)
            }
            copyEnv.submenu = hostSubmenu
        }
        menu.addItem(copyEnv)

        let cacheItem = makeItem(state.tr("清理缓存", "Clear Cache"), symbol: "trash", enabled: running && !busy)
        let cacheSubmenu = NSMenu()
        cacheSubmenu.autoenablesItems = false
        cacheSubmenu.appearance = resolvedAppearance
        cacheSubmenu.addItem(
            makeItem(
                state.tr("清理 DNS 缓存", "Clear DNS Cache"), symbol: "network",
                action: #selector(menuClearDNSCache), enabled: running && !busy))
        cacheSubmenu.addItem(
            makeItem(
                state.tr("清理 FakeIP 缓存", "Clear FakeIP Cache"),
                symbol: "arrow.triangle.2.circlepath",
                action: #selector(menuClearFakeIPCache), enabled: running && !busy))
        cacheItem.submenu = cacheSubmenu
        menu.addItem(cacheItem)

        menu.addItem(.separator())
        menu.addItem(
            makeItem(
                state.t("menu.core", fallback: state.tr("内核", "Core")),
                symbol: "cpu", action: #selector(menuOpenCore)))

        let hasCore = state.selectedInstallation != nil
        let stopUnconfirmed = state.coreState.isStopUnconfirmed
        let (restartTitle, restartSymbol): (String, String) =
            if stopUnconfirmed {
                (state.tr("重试停止内核", "Retry Stopping Core"), "stop")
            } else if !hasCore {
                state.coreUpgrader.isDownloading
                    ? (state.tr("正在下载内核…", "Downloading Core…"), "arrow.down.circle")
                    : (state.tr("未安装内核", "No Core Installed"), "exclamationmark.circle")
            } else if running {
                (state.tr("重启内核", "Restart Core"), "arrow.clockwise")
            } else {
                (state.tr("启动内核", "Start Core"), "play")
            }
        menu.addItem(
            makeItem(
                restartTitle, symbol: restartSymbol, action: #selector(menuRestartCore),
                enabled: (stopUnconfirmed || (hasCore && state.selectedSubscription != nil)) && !busy))

        menu.addItem(.separator())
        menu.addItem(
            makeItem(
                state.t("action.quit", fallback: state.tr("退出", "Quit")),
                symbol: "power", action: #selector(menuQuit), key: "q"))
        return menu
    }

    static func contextMenuLocation(below anchor: NSPoint, within visibleFrame: NSRect, menuWidth: CGFloat)
        -> NSPoint
    {
        let edgeInset: CGFloat = 6
        let minX = visibleFrame.minX + edgeInset
        let maxX = max(minX, visibleFrame.maxX - menuWidth - edgeInset)
        let centeredX = anchor.x - menuWidth / 2
        let gapBelowMenuBar: CGFloat = 3
        // AppKit aligns the content, about 5 points below the top of the displayed menu.
        let contentTopInset: CGFloat = 5
        return NSPoint(x: min(max(centeredX, minX), maxX), y: anchor.y - gapBelowMenuBar - contentTopInset)
    }

    private func showContextMenu(below anchor: NSPoint, within visibleFrame: NSRect) {
        guard !isTrackingContextMenu else { return }
        closePopover()
        guard let button = statusItem?.button else { return }

        pendingMenuWindowAction = nil
        isTrackingContextMenu = true
        let menu = buildContextMenu()
        button.highlight(true)
        let location = Self.contextMenuLocation(
            below: anchor, within: visibleFrame, menuWidth: menu.size.width)
        // NSMenu consumes an outside click, so NSApp.currentEvent can still be the preceding mouse move.
        let leftClicks = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        let selected = menu.popUp(positioning: nil, at: location, in: nil)
        button.highlight(false)
        isTrackingContextMenu = false

        if let pendingAction = pendingMenuWindowAction {
            pendingMenuWindowAction = nil
            if active { pendingAction(windows) }
            return
        }

        if !selected,
            CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown) != leftClicks,
            !NSEvent.modifierFlags.contains(.control),
            let btnFrame = button.window?.frame,
            btnFrame.contains(NSEvent.mouseLocation)
        {
            openPopover()
        }
    }

    @objc private func menuCopyTerminalProxy(_ sender: NSMenuItem) {
        if let choice = sender.representedObject as? TerminalProxyMenuChoice {
            state.copyTerminalProxyCommand(host: choice.host, shell: choice.shell)
        } else {
            state.copyTerminalProxyCommand()
        }
    }
    @objc private func menuClearDNSCache() { Task { await state.clearDNSCache() } }
    @objc private func menuClearFakeIPCache() { Task { await state.clearFakeIPCache() } }
    @objc private func menuRestartCore() {
        presentWindowAfterMenuDismiss { [weak self] _ in
            guard let self else { return }
            Task {
                await NativeErrorContext.$window.withValue(WeakWindowBox()) {
                    if self.state.coreState.isStopUnconfirmed {
                        if let error = await self.state.stopCore(showErrorToast: false),
                            error != CoreOperationCoordinator.abortedSyncError,
                            !self.state.isPresentedCoreFailure(error)
                        {
                            self.state.presentNativeError(error)
                        }
                    } else {
                        await self.state.restartCore()
                    }
                }
            }
        }
    }
    @objc private func menuOpenRouting() { presentWindowAfterMenuDismiss { $0.show(.routing) } }
    @objc private func menuOpenConnections() { presentWindowAfterMenuDismiss { $0.show(.connections) } }
    @objc private func menuOpenLogs() { presentWindowAfterMenuDismiss { $0.show(.logs) } }
    @objc private func menuOpenSubscriptions() { presentWindowAfterMenuDismiss { $0.show(.subscriptions) } }
    @objc private func menuOpenCore() { presentWindowAfterMenuDismiss { $0.show(.core) } }
    @objc private func menuOpenSettings() {
        presentWindowAfterMenuDismiss { $0.showSettings(tab: .general) }
    }

    func presentWindowAfterMenuDismiss(_ open: @escaping @MainActor (WindowManager) -> Void) {
        if isTrackingContextMenu {
            pendingMenuWindowAction = open
            return
        }
        closePopover()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            open(self.windows)
        }
    }

    @objc private func menuQuit() {
        closePopover()
        DispatchQueue.main.async { [weak self] in self?.onQuit() }
    }
}

private final class TerminalProxyMenuChoice: NSObject {
    let host: String
    let shell: TerminalProxyShell
    init(host: String, shell: TerminalProxyShell) {
        self.host = host
        self.shell = shell
    }
}
