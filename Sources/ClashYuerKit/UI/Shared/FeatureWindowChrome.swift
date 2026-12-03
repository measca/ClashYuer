import AppKit
import SwiftUI

// MARK: - Window Metrics & Specifications

enum WindowTitleMetrics {
    static let height: CGFloat = 52
    static let contentLeading: CGFloat = 88
}

enum FeatureWindowKind: String, CaseIterable, Hashable, Sendable {
    case routing, connections, logs, subscriptions, core, settings
}

enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general, tun, systemProxy, overrides, resources, controller
    var id: String { rawValue }
}

struct NativeWindowSpecification: Sendable {
    let kind: FeatureWindowKind
    let width: Double
    let height: Double
    let minimumWidth: Double
    let minimumHeight: Double
    let resizable: Bool

    static let routing = NativeWindowSpecification(
        kind: .routing, width: 820, height: 550, minimumWidth: 720, minimumHeight: 380, resizable: true)
    static let connections = NativeWindowSpecification(
        kind: .connections, width: 960, height: 600, minimumWidth: 800, minimumHeight: 440, resizable: true)
    static let logs = NativeWindowSpecification(
        kind: .logs, width: 780, height: 550, minimumWidth: 620, minimumHeight: 380, resizable: true)
    static let subscriptions = NativeWindowSpecification(
        kind: .subscriptions, width: 496, height: 540, minimumWidth: 496, minimumHeight: 540, resizable: false
    )
    static let core = NativeWindowSpecification(
        kind: .core, width: 470, height: 550, minimumWidth: 470, minimumHeight: 550, resizable: false)
    static let settings = NativeWindowSpecification(
        kind: .settings, width: 650, height: 550, minimumWidth: 650, minimumHeight: 550, resizable: false)

    static func forKind(_ kind: FeatureWindowKind) -> NativeWindowSpecification {
        switch kind {
        case .routing: .routing
        case .connections: .connections
        case .logs: .logs
        case .subscriptions: .subscriptions
        case .core: .core
        case .settings: .settings
        }
    }
}

// MARK: - Frameless Native Feature Window & Controller

@MainActor
final class FeatureWindow: NSWindow {
    var isPinned: Bool { level == .floating }

    init(specification: NativeWindowSpecification) {
        NativeTextInputSanitizer.registerProcessDefaults()
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if specification.resizable { style.insert(.resizable) }
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: specification.width, height: specification.height),
            styleMask: style,
            backing: .buffered,
            defer: false)
        contentMinSize = NSSize(width: specification.minimumWidth, height: specification.minimumHeight)
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        backgroundColor = .textBackgroundColor
        isRestorable = false
        isMovableByWindowBackground = false
        collectionBehavior = [.fullScreenNone]
    }

    required init?(coder: NSCoder) { nil }

    override var canBecomeMain: Bool { true }

    func setPinned(_ pinned: Bool) {
        level = pinned ? .floating : .normal
    }

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        NativeTextInputSanitizer.sanitize(responder)
        return super.makeFirstResponder(responder)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            let priorTextView = firstResponder as? NSTextView
            super.sendEvent(event)
            if let priorTextView, firstResponder === priorTextView {
                Self.resignTextFocusIfClickedOutside(in: self, textView: priorTextView, event: event)
            }
            return
        }
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
            let textView = firstResponder as? NSTextView
        {
            if textView.hasMarkedText() {
                super.sendEvent(event)
                return
            }
            super.sendEvent(event)
            if firstResponder === textView {
                makeFirstResponder(nil)
            }
            return
        }
        super.sendEvent(event)
    }

    static func resignTextFocusIfClickedOutside(
        in window: NSWindow,
        textView: NSTextView? = nil,
        event: NSEvent
    ) {
        guard let targetTextView = textView ?? (window.firstResponder as? NSTextView) else { return }
        let activeView: NSView =
            (targetTextView.delegate as? NSView) ?? targetTextView.enclosingScrollView ?? targetTextView
        let point = activeView.convert(event.locationInWindow, from: nil)
        if !activeView.bounds.contains(point) {
            window.makeFirstResponder(nil)
        }
    }
}

@Observable
@MainActor
final class FeatureWindowActions {
    private(set) var isPinned = false
    var isWindowVisible = true
    @ObservationIgnored var isSavingSheet = false
    var toggleMaximize: (@MainActor () -> Void)?
    var handleTitlebarDoubleTap: (@MainActor () -> Void)?
    var applyPin: (@MainActor (Bool) -> Void)?
    var shouldClose: (@MainActor (NSWindow) -> Bool)?
    var onClosePromptCancelled: (@MainActor () -> Void)?

    func setPinned(_ value: Bool) {
        guard let applyPin else { return }
        applyPin(value)
        isPinned = value
    }
}

private struct FeatureWindowActionsKey: EnvironmentKey {
    static let defaultValue: FeatureWindowActions? = nil
}

extension EnvironmentValues {
    var featureWindowActions: FeatureWindowActions? {
        get { self[FeatureWindowActionsKey.self] }
        set { self[FeatureWindowActionsKey.self] = newValue }
    }
}

private final class FeatureWindowHostingView: NSHostingView<AnyView> {
    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
}

@MainActor
final class FeatureWindowController: NSWindowController, NSWindowDelegate {
    let kind: FeatureWindowKind
    let headerActions = FeatureWindowActions()
    private let specification: NativeWindowSpecification
    private let languageProvider: @MainActor () -> AppLanguage
    private var lastZoomAt: ContinuousClock.Instant?
    private var onClose: (@MainActor () -> Void)?
    var onDidBecomeKey: (@MainActor () -> Void)?
    var onOcclusionStateChange: (@MainActor (Bool) -> Void)?
    private var isConfirmingSheetDiscard = false

    init(
        kind: FeatureWindowKind,
        title: String,
        appearance: NSAppearance? = nil,
        languageProvider: @escaping @MainActor () -> AppLanguage = { .simplifiedChinese },
        rootView: AnyView,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.kind = kind
        self.specification = .forKind(kind)
        self.languageProvider = languageProvider
        self.onClose = onClose
        let window = FeatureWindow(specification: specification)
        window.title = title
        window.appearance = appearance
        window.toolbar = NSToolbar(identifier: "com.clashyuer.window.\(kind.rawValue)")
        window.toolbarStyle = .unified
        if !specification.resizable {
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        }
        let host = FeatureWindowHostingView(
            rootView: AnyView(
                rootView
                    .suppressSystemTextAssistants()
                    .environment(\.featureWindowActions, headerActions)
                    .ignoresSafeArea(.container, edges: .top)
            ))
        host.sizingOptions = []
        window.contentView = host
        let initialSize = NSSize(width: specification.width, height: specification.height)
        if let visibleFrame = FloatingToastController.preferredTargetScreen()?.visibleFrame {
            let origin = NSPoint(
                x: round(visibleFrame.midX - initialSize.width / 2),
                y: round(visibleFrame.midY - initialSize.height / 2))
            window.setFrame(NSRect(origin: origin, size: initialSize), display: false)
        } else {
            window.setFrame(NSRect(origin: .zero, size: initialSize), display: false)
            window.center()
        }
        if specification.resizable {
            window.setFrameAutosaveName("ClashYuer.\(kind.rawValue)")
        }
        super.init(window: window)

        headerActions.toggleMaximize = { [weak self] in self?.toggleMaximize() }
        headerActions.handleTitlebarDoubleTap = { [weak self] in self?.handleTitlebarDoubleClick() }
        headerActions.applyPin = { [weak window] in window?.setPinned($0) }
        window.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func orderFront() -> NSWindow? {
        guard let window, onClose != nil else { return nil }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !headerActions.isWindowVisible { headerActions.isWindowVisible = true }
        if !window.isVisible {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        window.orderFront(nil)
        return window
    }

    func updateTitle(_ title: String) {
        if let window, window.title != title { window.title = title }
    }

    private static func hasUnsavedAttachedSheet(on window: NSWindow) -> Bool {
        window.sheets.contains { $0.isDocumentEdited || hasUnsavedAttachedSheet(on: $0) }
    }

    fileprivate static func deepestSheet(on window: NSWindow) -> NSWindow {
        window.attachedSheet.map(deepestSheet(on:)) ?? window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !headerActions.isSavingSheet else { return false }
        if Self.hasUnsavedAttachedSheet(on: sender) {
            guard !isConfirmingSheetDiscard else { return false }
            isConfirmingSheetDiscard = true
            let lang = languageProvider()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.tr(lang, "有未保存的编辑内容", "Unsaved Changes")
            alert.informativeText = L10n.tr(
                lang,
                "当前弹窗包含未保存的修改，关闭窗口将丢弃这些改动。",
                "Closing this window will discard unsaved edits in the active sheet.")
            alert.addButton(withTitle: L10n.tr(lang, "继续编辑", "Keep Editing"))
            alert.addButton(withTitle: L10n.tr(lang, "放弃并关闭", "Discard & Close"))
            alert.beginSheetModal(for: Self.deepestSheet(on: sender)) { [weak self, weak sender] response in
                Task { @MainActor [weak self, weak sender] in
                    guard let self else { return }
                    self.isConfirmingSheetDiscard = false
                    if response == .alertSecondButtonReturn, let sender {
                        self.cancelSheets(on: sender)
                        if self.windowShouldClose(sender) { sender.close() }
                    } else {
                        self.headerActions.onClosePromptCancelled?()
                    }
                }
            }
            return false
        }
        return headerActions.shouldClose?(sender) ?? true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onDidBecomeKey?()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let visible = window.occlusionState.contains(.visible)
        if headerActions.isWindowVisible != visible { headerActions.isWindowVisible = visible }
        onOcclusionStateChange?(visible)
    }

    func windowWillClose(_ notification: Notification) {
        guard let callback = onClose else { return }
        onClose = nil
        onDidBecomeKey = nil
        onOcclusionStateChange = nil
        headerActions.toggleMaximize = nil
        headerActions.handleTitlebarDoubleTap = nil
        headerActions.applyPin = nil
        headerActions.shouldClose = nil
        headerActions.onClosePromptCancelled = nil
        if let window {
            cancelSheets(on: window)
            window.animationBehavior = .none
            window.orderOut(nil)
            window.delegate = nil
            SwiftUIHostLifecycle.tearDownWindowContent(of: window)
        }
        callback()
    }

    private func cancelSheets(on window: NSWindow) {
        for sheet in window.sheets {
            cancelSheets(on: sheet)
            window.endSheet(sheet, returnCode: .cancel)
            sheet.orderOut(nil)
        }
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        (window.screen ?? NSScreen.main)?.visibleFrame ?? newFrame
    }

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        guard specification.resizable else { return false }
        lastZoomAt = .now
        return true
    }

    func toggleMaximize() {
        guard specification.resizable, let window else { return }
        if let lastZoomAt, lastZoomAt.duration(to: .now) < .milliseconds(350) { return }
        lastZoomAt = .now
        window.zoom(nil)
    }

    private func handleTitlebarDoubleClick() {
        guard let window else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.miniaturize(nil)
        case "None": return
        default: toggleMaximize()
        }
    }
}

// MARK: - Window Manager

@Observable
@MainActor
final class SettingsTabBox {
    var tab: SettingsTab = .general
}

@MainActor
final class WindowManager: NSObject {
    private let state: AppState
    private var controllers: [FeatureWindowKind: FeatureWindowController] = [:]
    private var lastFocusedKind: FeatureWindowKind?
    private var suppressActivationPolicySync = false
    private var settingsTabSelection = SettingsTabBox()
    private var sheetFocusMonitor: Any?
    private weak var pendingFocusWindow: NSWindow?
    private var pendingTermination = false
    private let appliesProcessActivationPolicy =
        !AppState.isRunningUnderXCTest && Bundle.main.bundlePath.hasSuffix(".app")
    private(set) var effectiveActivationPolicy: NSApplication.ActivationPolicy = .accessory
    var onResumePendingTermination: (@MainActor () -> Void)?

    static func activateCurrentApplication() {
        guard !AppState.isRunningUnderXCTest else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    init(state: AppState) {
        self.state = state
        super.init()
        if appliesProcessActivationPolicy {
            effectiveActivationPolicy = NSApp.activationPolicy()
        }
        state.onAppearanceChanged = { [weak self] appearance in
            self?.applyAppearance(appearance)
        }
    }

    private func applyAppearance(_ appearance: NSAppearance?) {
        for controller in controllers.values {
            controller.window?.appearance = appearance
            for sheet in controller.window?.sheets ?? [] {
                sheet.appearance = appearance
            }
        }
    }

    func show(_ kind: FeatureWindowKind) {
        installSheetFocusMonitorIfNeeded()
        if let existing = controllers[kind] {
            if kind == .logs {
                state.isLogsWindowOpen = true
                state.isLogsWindowVisible = true
            }
            present(existing)
            return
        }

        let rootView: AnyView =
            switch kind {
            case .routing: AnyView(RoutingWindowView(state: state))
            case .connections: AnyView(ConnectionsWindowView(state: state))
            case .logs: AnyView(LogsWindowView(state: state))
            case .subscriptions: AnyView(SubscriptionsWindowView(state: state))
            case .core: AnyView(CoreWindowView(state: state))
            case .settings: AnyView(SettingsWindowView(state: state, selection: settingsTabSelection))
            }

        let appState = state
        let controller = FeatureWindowController(
            kind: kind,
            title: title(for: kind),
            appearance: state.resolvedAppearance,
            languageProvider: { [weak appState] in appState?.language ?? .simplifiedChinese },
            rootView: rootView
        ) { [weak self] in
            guard let self else { return }
            if self.pendingFocusWindow === self.controllers[kind]?.window { self.pendingFocusWindow = nil }
            self.controllers.removeValue(forKey: kind)
            if kind == .logs { self.state.isLogsWindowOpen = false }
            if self.lastFocusedKind == kind {
                self.lastFocusedKind = FeatureWindowKind.allCases.first { self.controllers[$0] != nil }
            }
            if self.controllers.isEmpty {
                self.removeSheetFocusMonitor()
            }
            if !self.suppressActivationPolicySync {
                self.syncActivationPolicy()
                MemoryReclamation.shared.notify(.windowClosed(allWindowsClosed: self.controllers.isEmpty))
            }
            if self.pendingTermination { self.continuePendingTerminationAfterWindowClose() }
        }
        controller.headerActions.onClosePromptCancelled = { [weak self] in self?.pendingTermination = false }
        controller.onDidBecomeKey = { [weak self] in self?.lastFocusedKind = kind }
        if kind == .logs {
            state.isLogsWindowOpen = true
            state.isLogsWindowVisible = true
            controller.onOcclusionStateChange = { [weak self] in self?.state.isLogsWindowVisible = $0 }
        }
        controllers[kind] = controller
        present(controller)
    }

    private func present(_ controller: FeatureWindowController) {
        // WindowServer can refuse activation while the app has no windows on screen.
        guard let window = controller.orderFront() else { return }
        lastFocusedKind = controller.kind
        pendingFocusWindow = window
        syncActivationPolicy()
    }

    func takeRequestedFocusWindow() -> NSWindow? {
        defer { pendingFocusWindow = nil }
        guard let window = pendingFocusWindow, window.isVisible, !window.isMiniaturized else { return nil }
        return FeatureWindowController.deepestSheet(on: window)
    }

    func showSettings(tab: SettingsTab) {
        settingsTabSelection.tab = tab
        show(.settings)
    }

    func updateOpenWindowTitles() {
        for (kind, controller) in controllers {
            controller.updateTitle(title(for: kind))
        }
    }

    func handleApplicationReopen(hasVisibleWindows: Bool) {
        guard !controllers.isEmpty else {
            showSettings(tab: .general)
            return
        }
        if let target = preferredTargetController(requireVisible: hasVisibleWindows) {
            present(target)
        } else {
            Self.activateCurrentApplication()
        }
    }

    private func preferredTargetController(requireVisible: Bool) -> FeatureWindowController? {
        if let kind = lastFocusedKind, let ctrl = controllers[kind],
            !requireVisible || (ctrl.window?.isVisible == true && ctrl.window?.isMiniaturized == false)
        {
            return ctrl
        }
        for kind in FeatureWindowKind.allCases {
            guard let ctrl = controllers[kind] else { continue }
            if !requireVisible || (ctrl.window?.isVisible == true && ctrl.window?.isMiniaturized == false) {
                return ctrl
            }
        }
        return nil
    }

    func canCloseAllWindowsForTermination() -> Bool {
        for kind in FeatureWindowKind.allCases {
            guard let controller = controllers[kind], let win = controller.window else { continue }
            if !controller.windowShouldClose(win) {
                pendingTermination = !controller.headerActions.isSavingSheet
                present(controller)
                return false
            }
        }
        pendingTermination = false
        return true
    }

    private func continuePendingTerminationAfterWindowClose() {
        guard pendingTermination else { return }
        for kind in FeatureWindowKind.allCases {
            guard let controller = controllers[kind], let win = controller.window else { continue }
            if controller.windowShouldClose(win) {
                win.close()
            } else {
                if controller.headerActions.isSavingSheet { pendingTermination = false }
                present(controller)
            }
            return
        }
        pendingTermination = false
        onResumePendingTermination?()
    }

    func closeAll(updateActivationPolicy: Bool = true) {
        pendingTermination = false
        pendingFocusWindow = nil
        removeSheetFocusMonitor()
        suppressActivationPolicySync = true
        for controller in Array(controllers.values) { controller.close() }
        suppressActivationPolicySync = false
        controllers.removeAll()
        lastFocusedKind = nil
        if updateActivationPolicy {
            syncActivationPolicy()
            MemoryReclamation.shared.notify(.windowClosed(allWindowsClosed: true))
        }
    }

    private func syncActivationPolicy(attempt: Int = 0) {
        let desired: NSApplication.ActivationPolicy = controllers.isEmpty ? .accessory : .regular
        let changesPolicy = appliesProcessActivationPolicy && NSApp.activationPolicy() != desired
        if changesPolicy && !NSApp.setActivationPolicy(desired) {
            guard attempt < 4 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
                self?.syncActivationPolicy(attempt: attempt + 1)
            }
            return
        }
        effectiveActivationPolicy = desired
        if pendingFocusWindow != nil {
            if NSApp.isActive {
                takeRequestedFocusWindow()?.makeKeyAndOrderFront(nil)
            } else {
                Self.activateCurrentApplication()
            }
        } else if changesPolicy, desired == .accessory,
            NSApp.isActive,
            !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeKey })
        {
            NSApp.deactivate()
        }
    }

    private func installSheetFocusMonitorIfNeeded() {
        guard sheetFocusMonitor == nil else { return }
        sheetFocusMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            if let win = event.window, win.sheetParent is FeatureWindow {
                let prior = win.firstResponder as? NSTextView
                DispatchQueue.main.async { [weak win, weak prior] in
                    guard let win, let prior, win.firstResponder === prior else { return }
                    FeatureWindow.resignTextFocusIfClickedOutside(in: win, textView: prior, event: event)
                }
            }
            return event
        }
    }

    private func removeSheetFocusMonitor() {
        if let sheetFocusMonitor {
            NSEvent.removeMonitor(sheetFocusMonitor)
            self.sheetFocusMonitor = nil
        }
    }

    func activeController(for kind: FeatureWindowKind) -> FeatureWindowController? {
        controllers[kind]
    }

    private func title(for kind: FeatureWindowKind) -> String {
        switch kind {
        case .routing: state.t("window.routing", fallback: state.tr("分流", "Routing"))
        case .connections: state.t("window.connections", fallback: state.tr("连接", "Connections"))
        case .logs: state.t("window.logs", fallback: state.tr("日志", "Logs"))
        case .subscriptions:
            state.t("window.subscriptions", fallback: state.tr("订阅管理", "Subscriptions"))
        case .core: state.t("window.core", fallback: state.tr("内核与维护", "Core & Maintenance"))
        case .settings: state.t("window.settings", fallback: state.tr("设置", "Settings"))
        }
    }
}

// MARK: - Shared Header, Pin Button & Native Header Material

@MainActor
struct WindowPinButton: View {
    @Binding var isPinned: Bool
    var language: AppLanguage = .simplifiedChinese

    var body: some View {
        let labelText = L10n.tr(
            language, isPinned ? "取消置顶" : "置顶", isPinned ? "Unpin" : "Pin")
        Button {
            isPinned.toggle()
        } label: {
            Image(systemName: isPinned ? "pin.fill" : "pin")
        }
        .help(labelText)
        .accessibilityLabel(labelText)
        .accessibilityIdentifier("window.pin")
        .buttonStyle(WindowActionStyle(active: isPinned, minWidth: 28, inset: 0))
    }
}

@MainActor
struct FeatureHeader<Actions: View>: View {
    let title: String
    let language: AppLanguage
    var spacing: CGFloat = 12
    var showsPinButton: Bool = true
    @ViewBuilder let actions: () -> Actions
    @Environment(\.featureWindowActions) private var window

    var body: some View {
        HStack(spacing: spacing) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxHeight: .infinity)
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if let handle = window?.handleTitlebarDoubleTap {
                    handle()
                } else {
                    window?.toggleMaximize?()
                }
            }
            .gesture(WindowDragGesture())
            actions()
            if showsPinButton, let window {
                WindowPinButton(
                    isPinned: Binding(get: { window.isPinned }, set: { window.setPinned($0) }),
                    language: language)
            }
        }
        .padding(.leading, WindowTitleMetrics.contentLeading)
        .padding(.trailing, WindowListLayout.edge)
        .frame(height: WindowTitleMetrics.height)
    }
}

@MainActor
struct NativeHeaderMaterial: View {
    var body: some View {
        ZStack {
            HeaderBlurView()
            Color(nsColor: .textBackgroundColor).mask(fade)
        }
        .mask(fade)
        .allowsHitTesting(false)
    }

    private var fade: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.74),
                .init(color: .black.opacity(0.55), location: 0.88),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom)
    }
}

private struct HeaderBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .headerView
        view.blendingMode = .withinWindow
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
