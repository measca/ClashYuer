import AppKit
import SwiftUI

// MARK: - Window Metrics & Specifications

enum WindowTitleMetrics {
    static let height: CGFloat = 52
    static let firstButtonCenterX: CGFloat = 25
    static let buttonSpacing: CGFloat = 20
    static let contentLeading: CGFloat = 88
}

public enum FeatureWindowKind: String, CaseIterable, Hashable, Sendable {
    case routing
    case connections
    case logs
    case subscriptions
    case core
    case settings
}

public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case tun
    case systemProxy
    case overrides
    case resources
    case controller

    public var id: String { rawValue }
}

public struct NativeWindowSpecification: Sendable {
    public let kind: FeatureWindowKind
    public let width: Double
    public let height: Double
    public let minimumWidth: Double
    public let minimumHeight: Double
    public let resizable: Bool

    public static let routing = NativeWindowSpecification(
        kind: .routing, width: 820, height: 550, minimumWidth: 720, minimumHeight: 380, resizable: true)
    public static let connections = NativeWindowSpecification(
        kind: .connections, width: 960, height: 600, minimumWidth: 800, minimumHeight: 440, resizable: true)
    public static let logs = NativeWindowSpecification(
        kind: .logs, width: 780, height: 550, minimumWidth: 620, minimumHeight: 380, resizable: true)
    public static let subscriptions = NativeWindowSpecification(
        kind: .subscriptions, width: 440, height: 500, minimumWidth: 440, minimumHeight: 500, resizable: false
    )
    public static let core = NativeWindowSpecification(
        kind: .core, width: 470, height: 550, minimumWidth: 470, minimumHeight: 550, resizable: false)
    public static let settings = NativeWindowSpecification(
        kind: .settings, width: 650, height: 550, minimumWidth: 650, minimumHeight: 550, resizable: false)

    public static func forKind(_ kind: FeatureWindowKind) -> NativeWindowSpecification {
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
public final class FeatureWindow: NSWindow {
    public var isPinned: Bool { level == .floating }

    public init(specification: NativeWindowSpecification) {
        NativeTextInputSanitizer.registerProcessDefaults()
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if specification.resizable {
            style.insert(.resizable)
        }
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: specification.width, height: specification.height),
            styleMask: style,
            backing: .buffered,
            defer: true)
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
        center()
    }

    public required init?(coder: NSCoder) { nil }

    public func setPinned(_ pinned: Bool) {
        level = pinned ? .floating : .normal
    }

    @discardableResult
    public override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        NativeTextInputSanitizer.sanitize(responder)
        return super.makeFirstResponder(responder)
    }

    public override func sendEvent(_ event: NSEvent) {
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
            // Never intercept Escape while an IME (e.g. Chinese/Japanese) has active marked text.
            if textView.hasMarkedText() {
                super.sendEvent(event)
                return
            }
            // Let SwiftUI `.onExitCommand` / AppKit `cancelOperation:` run first; only resign if still focused.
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
public final class FeatureWindowActions {
    public private(set) var isPinned = false
    public internal(set) var isWindowVisible = true
    var toggleMaximize: (@MainActor () -> Void)?
    var handleTitlebarDoubleTap: (@MainActor () -> Void)?
    var applyPin: (@MainActor (Bool) -> Void)?
    var shouldClose: (@MainActor (NSWindow) -> Bool)?
    var onClosePromptCancelled: (@MainActor () -> Void)?

    public func setPinned(_ value: Bool) {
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

@MainActor
public final class FeatureWindowController: NSWindowController, NSWindowDelegate {
    public let kind: FeatureWindowKind
    public let headerActions = FeatureWindowActions()
    private let specification: NativeWindowSpecification
    private let languageProvider: @MainActor () -> AppLanguage
    private var lastZoomAt: ContinuousClock.Instant?
    private var onClose: (@MainActor () -> Void)?
    var onDidBecomeKey: (@MainActor () -> Void)?
    var onOcclusionStateChange: (@MainActor (Bool) -> Void)?

    public init(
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
        let toolbar = NSToolbar(identifier: "com.clashyuer.window.\(kind.rawValue)")
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        if !specification.resizable {
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        }
        let host = NSHostingView(
            rootView: AnyView(
                rootView
                    .suppressSystemTextAssistants()
                    .environment(\.featureWindowActions, headerActions)
                    .ignoresSafeArea(.container, edges: .top)
            ))
        host.sizingOptions = []
        window.contentView = host
        window.setFrame(
            NSRect(x: 0, y: 0, width: specification.width, height: specification.height),
            display: false)
        window.center()
        if specification.resizable {
            window.setFrameAutosaveName("ClashYuer.\(kind.rawValue)")
        }
        super.init(window: window)

        headerActions.toggleMaximize = { [weak self] in self?.toggleMaximize() }
        headerActions.handleTitlebarDoubleTap = { [weak self] in self?.handleTitlebarDoubleClick() }
        headerActions.applyPin = { [weak window] in window?.setPinned($0) }
        window.delegate = self
    }

    public required init?(coder: NSCoder) { nil }

    public func present() {
        guard let window, onClose != nil else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !headerActions.isWindowVisible {
            headerActions.isWindowVisible = true
        }
        if !window.isVisible {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    public func updateTitle(_ title: String) {
        guard let window else { return }
        if window.title != title { window.title = title }
    }

    private var isConfirmingSheetDiscard = false

    private static func hasUnsavedAttachedSheet(on window: NSWindow) -> Bool {
        for sheet in window.sheets {
            if sheet.isDocumentEdited || hasUnsavedAttachedSheet(on: sheet) {
                return true
            }
        }
        return false
    }

    private static func deepestSheet(on window: NSWindow) -> NSWindow {
        if let child = window.sheets.last {
            return deepestSheet(on: child)
        }
        return window
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if Self.hasUnsavedAttachedSheet(on: sender) {
            guard !isConfirmingSheetDiscard else { return false }
            isConfirmingSheetDiscard = true
            let en = languageProvider() == .english
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = en ? "Unsaved Changes" : "有未保存的编辑内容"
            alert.informativeText =
                en
                ? "Closing this window will discard unsaved edits in the active sheet."
                : "当前弹窗包含未保存的修改，关闭窗口将丢弃这些改动。"
            alert.addButton(withTitle: en ? "Keep Editing" : "继续编辑")
            alert.addButton(withTitle: en ? "Discard & Close" : "放弃并关闭")
            let hostSheet = Self.deepestSheet(on: sender)
            alert.beginSheetModal(for: hostSheet) { [weak self, weak sender] response in
                Task { @MainActor [weak self, weak sender] in
                    guard let self else { return }
                    self.isConfirmingSheetDiscard = false
                    if response == .alertSecondButtonReturn, let sender {
                        // Dismiss only the attached sheets first, then re-evaluate `performClose` so main
                        // window unsaved draft guards (`SettingsWindowView`) are still consulted (`[2.14a]`).
                        self.cancelSheets(on: sender)
                        if self.windowShouldClose(sender) {
                            sender.close()
                        }
                    } else {
                        self.headerActions.onClosePromptCancelled?()
                    }
                }
            }
            return false
        }
        if let shouldClose = headerActions.shouldClose {
            return shouldClose(sender)
        }
        return true
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        onDidBecomeKey?()
    }

    public func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let visible = window.occlusionState.contains(.visible)
        if headerActions.isWindowVisible != visible {
            headerActions.isWindowVisible = visible
        }
        onOcclusionStateChange?(visible)
    }

    public func windowWillClose(_ notification: Notification) {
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
            window.contentView = nil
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

    public func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        (window.screen ?? NSScreen.main)?.visibleFrame ?? newFrame
    }

    public func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        guard specification.resizable else { return false }
        lastZoomAt = .now
        return true
    }

    public func toggleMaximize() {
        guard specification.resizable, let window else { return }
        // Guard against double-firing when AppKit's native titlebar double-click already triggered zoom.
        if let lastZoomAt, lastZoomAt.duration(to: .now) < .milliseconds(350) { return }
        lastZoomAt = .now
        window.zoom(nil)
    }

    private func handleTitlebarDoubleClick() {
        guard let window else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize":
            window.miniaturize(nil)
        case "None":
            return
        default:
            toggleMaximize()
        }
    }
}

// MARK: - Window Manager

@Observable
@MainActor
public final class SettingsTabBox {
    public var tab: SettingsTab = .general
    public init() {}
}

@MainActor
public final class WindowManager: NSObject {
    private let state: AppState
    private var controllers: [FeatureWindowKind: FeatureWindowController] = [:]
    private var lastFocusedKind: FeatureWindowKind?
    private var suppressActivationPolicySync = false
    private var settingsTabSelection = SettingsTabBox()
    private var sheetFocusMonitor: Any?
    private var pendingTermination = false
    public var onResumePendingTermination: (@MainActor () -> Void)?

    public var hasOpenWindows: Bool {
        !controllers.isEmpty
    }

    public init(state: AppState) {
        self.state = state
        super.init()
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

    public func show(_ kind: FeatureWindowKind) {
        installSheetFocusMonitorIfNeeded()
        let switchedToRegular = NSApp.activationPolicy() != .regular
        if let existing = controllers[kind] {
            lastFocusedKind = kind
            if kind == .logs {
                state.isLogsWindowOpen = true
                state.isLogsWindowVisible = true
            }
            syncActivationPolicy()
            existing.present()
            if switchedToRegular {
                reinforceWindowActivation(for: kind, controller: existing)
            }
            return
        }

        let rootView: AnyView =
            switch kind {
            case .routing:
                AnyView(RoutingWindowView(state: state))
            case .connections:
                AnyView(ConnectionsWindowView(state: state))
            case .logs:
                AnyView(LogsWindowView(state: state))
            case .subscriptions:
                AnyView(SubscriptionsWindowView(state: state))
            case .core:
                AnyView(CoreWindowView(state: state))
            case .settings:
                AnyView(SettingsWindowView(state: state, selection: settingsTabSelection))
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
            self.controllers.removeValue(forKey: kind)
            if kind == .logs {
                self.state.isLogsWindowOpen = false
            }
            if self.lastFocusedKind == kind {
                self.lastFocusedKind = FeatureWindowKind.allCases.first { self.controllers[$0] != nil }
            }
            if self.controllers.isEmpty, let monitor = self.sheetFocusMonitor {
                NSEvent.removeMonitor(monitor)
                self.sheetFocusMonitor = nil
            }
            if !self.suppressActivationPolicySync {
                self.syncActivationPolicy()
            }
            if self.pendingTermination {
                self.continuePendingTerminationAfterWindowClose()
            }
        }
        controller.headerActions.onClosePromptCancelled = { [weak self] in
            self?.pendingTermination = false
        }
        controller.onDidBecomeKey = { [weak self] in
            self?.lastFocusedKind = kind
        }
        if kind == .logs {
            state.isLogsWindowOpen = true
            state.isLogsWindowVisible = true
            controller.onOcclusionStateChange = { [weak self] isVisible in
                self?.state.isLogsWindowVisible = isVisible
            }
        }
        controllers[kind] = controller
        lastFocusedKind = kind
        syncActivationPolicy()
        controller.present()
        if switchedToRegular {
            reinforceWindowActivation(for: kind, controller: controller)
        }
    }

    public func showSettings(tab: SettingsTab) {
        settingsTabSelection.tab = tab
        show(.settings)
    }

    public func updateOpenWindowTitles() {
        for (kind, controller) in controllers {
            controller.updateTitle(title(for: kind))
        }
    }

    public func handleApplicationReopen(hasVisibleWindows: Bool) {
        guard !controllers.isEmpty else {
            // When launched again from Finder/Spotlight with no open windows (e.g. Notch hid menu bar icon),
            // open Settings so the user can always reach ClashYuer (`[2.11]`).
            showSettings(tab: .general)
            return
        }
        syncActivationPolicy()
        if !hasVisibleWindows {
            if let kind = lastFocusedKind, let target = controllers[kind] {
                target.present()
                return
            }
            if let first = FeatureWindowKind.allCases.compactMap({ controllers[$0] }).first {
                first.present()
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            let hasKey = controllers.values.contains { $0.window?.isKeyWindow == true }
            if !hasKey {
                let target =
                    lastFocusedKind.flatMap { controllers[$0] }
                    ?? FeatureWindowKind.allCases.compactMap({ controllers[$0] }).first {
                        $0.window?.isVisible == true && $0.window?.isMiniaturized == false
                    }
                target?.present()
            }
        }
    }

    /// Consults `windowShouldClose` on all open windows before app termination (`[2.11]`, `[2.14a]`).
    public func canCloseAllWindowsForTermination() -> Bool {
        for kind in FeatureWindowKind.allCases {
            guard let controller = controllers[kind], let win = controller.window else { continue }
            if !controller.windowShouldClose(win) {
                pendingTermination = true
                controller.present()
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
                return
            } else {
                controller.present()
                return
            }
        }
        pendingTermination = false
        onResumePendingTermination?()
    }

    public func closeAll(updateActivationPolicy: Bool = true) {
        pendingTermination = false
        suppressActivationPolicySync = true
        for controller in Array(controllers.values) {
            controller.close()
        }
        suppressActivationPolicySync = false
        controllers.removeAll()
        lastFocusedKind = nil
        if let sheetFocusMonitor {
            NSEvent.removeMonitor(sheetFocusMonitor)
            self.sheetFocusMonitor = nil
        }
        if updateActivationPolicy {
            syncActivationPolicy()
        }
    }

    private func syncActivationPolicy(attempt: Int = 0) {
        let desired: NSApplication.ActivationPolicy = controllers.isEmpty ? .accessory : .regular
        guard NSApp.activationPolicy() != desired else { return }
        if !NSApp.setActivationPolicy(desired) {
            guard attempt < 4 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
                self?.syncActivationPolicy(attempt: attempt + 1)
            }
            return
        }
        if desired == .accessory {
            let hasVisibleKeyCapableWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeKey }
            if NSApp.isActive && !hasVisibleKeyCapableWindow {
                NSApp.deactivate()
            }
        }
    }

    private func reinforceWindowActivation(for kind: FeatureWindowKind, controller: FeatureWindowController) {
        DispatchQueue.main.async { [weak self, weak controller] in
            guard let self,
                let controller,
                self.controllers[kind] === controller,
                let window = controller.window,
                window.isVisible
            else { return }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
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

    func activeController(for kind: FeatureWindowKind) -> FeatureWindowController? {
        controllers[kind]
    }

    private func title(for kind: FeatureWindowKind) -> String {
        let en = state.language == .english
        return switch kind {
        case .routing: state.t("window.routing", fallback: en ? "Routing" : "分流")
        case .connections: state.t("window.connections", fallback: en ? "Connections" : "连接")
        case .logs: state.t("window.logs", fallback: en ? "Logs" : "日志")
        case .subscriptions: state.t("window.subscriptions", fallback: en ? "Subscriptions" : "订阅管理")
        case .core: state.t("window.core", fallback: en ? "Core & Maintenance" : "内核与维护")
        case .settings: state.t("window.settings", fallback: en ? "Settings" : "设置")
        }
    }
}

// MARK: - Shared Header, Pin Button & Native Header Material

@MainActor
public struct WindowPinButton: View {
    @Binding public var isPinned: Bool
    public var language: AppLanguage = .simplifiedChinese

    public init(isPinned: Binding<Bool>, language: AppLanguage = .simplifiedChinese) {
        _isPinned = isPinned
        self.language = language
    }

    private var labelText: String {
        if language == .english {
            return isPinned ? "Unpin" : "Pin"
        }
        return isPinned ? "取消置顶" : "置顶"
    }

    public var body: some View {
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
public struct NativeHeaderMaterial: View {
    public init() {}

    public var body: some View {
        ZStack {
            HeaderBlurView()
            Color(nsColor: .textBackgroundColor)
                .mask(fade)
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

// MARK: - Window-Scoped Host Accessor & Non-Blocking Helper Prompt (`[6.3]`)

@MainActor
struct HelperPromptPresentation: Identifiable {
    let id = UUID()
    let alertStyle: NSAlert.Style
    let title: String
    let message: String
    let primaryTitle: String
    let secondaryTitle: String?
    weak var anchorWindow: NSWindow?
    let onPrimary: @MainActor () -> Void

    init(
        alertStyle: NSAlert.Style = .informational,
        title: String,
        message: String,
        primaryTitle: String,
        secondaryTitle: String?,
        anchorWindow: NSWindow? = nil,
        onPrimary: @escaping @MainActor () -> Void
    ) {
        self.alertStyle = alertStyle
        self.title = title
        self.message = message
        self.primaryTitle = primaryTitle
        self.secondaryTitle = secondaryTitle
        self.anchorWindow = anchorWindow
        self.onPrimary = onPrimary
    }
}

@MainActor
final class WeakWindowBox {
    weak var value: NSWindow?
    init(_ value: NSWindow? = nil) {
        self.value = value
    }
}

@MainActor
struct HostWindowReader: NSViewRepresentable {
    let box: WeakWindowBox

    func makeNSView(context: Context) -> HostWindowProbeView {
        let view = HostWindowProbeView()
        let boxRef = box
        view.onWindowChange = { newWindow in boxRef.value = newWindow }
        return view
    }

    func updateNSView(_ nsView: HostWindowProbeView, context: Context) {
        let boxRef = box
        nsView.onWindowChange = { newWindow in boxRef.value = newWindow }
        if boxRef.value !== nsView.window {
            boxRef.value = nsView.window
        }
    }

    static func dismantleNSView(_ nsView: HostWindowProbeView, coordinator: ()) {
        nsView.onWindowChange = nil
    }

    @MainActor
    final class HostWindowProbeView: NSView {
        var onWindowChange: (@MainActor (NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// Observes `state.activeHelperPrompt` and presents either a window-attached native sheet or a standalone
/// non-blocking native `NSAlert` (`_NSAlertPanel`) decoupled from Popover/app deactivation (`[2.13]`, `[6.3]`).
@MainActor
public final class HelperPromptController: NSObject, NSWindowDelegate {
    private let state: AppState
    private var activeAlert: NSAlert?
    private var onPrimaryAction: (@MainActor () -> Void)?
    private var onDismiss: (@MainActor () -> Void)?
    private var escapeKeyMonitor: Any?
    private var presentedHelperPromptID: UUID?
    private var active = false
    private var observeGeneration: UInt64 = 0

    public var panelWindow: NSWindow? {
        guard let win = activeAlert?.window, win.isVisible else { return nil }
        return win
    }

    internal var presentedAlertForTesting: NSAlert? { activeAlert }

    public init(state: AppState) {
        self.state = state
        super.init()
    }

    public func install() {
        guard !active else { return }
        active = true
        observeGeneration &+= 1
        observeHelperPrompt(generation: observeGeneration)
    }

    public func shutdown() {
        active = false
        observeGeneration &+= 1
        presentedHelperPromptID = nil
        closeSilently()
    }

    public static func targetAlertOrigin(alertSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        let margin: CGFloat = 16
        let rawX = round(visibleFrame.midX - alertSize.width / 2)
        let rawY = round(visibleFrame.minY + visibleFrame.height * 0.58 - alertSize.height / 2)
        let maxX = max(visibleFrame.minX + margin, visibleFrame.maxX - alertSize.width - margin)
        let maxY = max(visibleFrame.minY + margin, visibleFrame.maxY - alertSize.height - margin)
        return NSPoint(
            x: min(max(rawX, visibleFrame.minX + margin), maxX),
            y: min(max(rawY, visibleFrame.minY + margin), maxY)
        )
    }

    private func observeHelperPrompt(generation: UInt64) {
        guard active, observeGeneration == generation else { return }
        let prompt = withObservationTracking {
            state.activeHelperPrompt
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeHelperPrompt(generation: generation)
            }
        }
        guard let prompt else {
            if activeAlert != nil {
                closeSilently()
            }
            presentedHelperPromptID = nil
            return
        }
        guard prompt.id != presentedHelperPromptID else { return }
        presentedHelperPromptID = prompt.id

        if let window = prompt.anchorWindow, window.isVisible {
            closeSilently()
            let alert = makeConfiguredAlert(for: prompt)
            alert.beginSheetModal(for: window) { [weak self] response in
                Task { @MainActor [weak self] in
                    self?.presentedHelperPromptID = nil
                    self?.state.dismissActiveHelperPrompt()
                    if response == .alertFirstButtonReturn {
                        prompt.onPrimary()
                    }
                }
            }
        } else {
            presentStandaloneAlert(prompt: prompt)
        }
    }

    private func makeConfiguredAlert(for prompt: HelperPromptPresentation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = prompt.alertStyle
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.addButton(withTitle: prompt.primaryTitle)
        if let secondaryTitle = prompt.secondaryTitle {
            alert.addButton(withTitle: secondaryTitle)
        }
        return alert
    }

    private func presentStandaloneAlert(prompt: HelperPromptPresentation) {
        closeSilently()

        let alert = makeConfiguredAlert(for: prompt)
        for (index, button) in alert.buttons.enumerated() {
            button.tag = index
            button.target = self
            button.action = #selector(handleStandaloneAlertButton(_:))
        }
        if alert.buttons.count >= 2, alert.buttons[1].keyEquivalent.isEmpty {
            alert.buttons[1].keyEquivalent = "\u{1b}"
        }
        alert.layout()

        let alertWindow = alert.window
        alertWindow.hidesOnDeactivate = false
        alertWindow.isReleasedWhenClosed = false
        alertWindow.level = .floating
        alertWindow.appearance = state.resolvedAppearance
        alertWindow.delegate = self

        let targetScreen = FloatingToastController.preferredTargetScreen()
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
        alertWindow.setFrameOrigin(
            Self.targetAlertOrigin(alertSize: alertWindow.frame.size, visibleFrame: visibleFrame))

        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) {
            [weak self] event in
            guard let self,
                event.keyCode == 53,
                let win = self.activeAlert?.window,
                event.window === win
            else {
                return event
            }
            if let buttons = self.activeAlert?.buttons, buttons.count >= 2 {
                buttons[1].performClick(nil)
            } else {
                self.dismissStandaloneAlert(runPrimary: false)
            }
            return nil
        }

        self.activeAlert = alert
        self.onPrimaryAction = prompt.onPrimary
        self.onDismiss = { [weak self] in
            self?.presentedHelperPromptID = nil
            self?.state.dismissActiveHelperPrompt()
        }

        NSRunningApplication.current.activate(options: [])
        alertWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func handleStandaloneAlertButton(_ sender: NSButton) {
        dismissStandaloneAlert(runPrimary: sender.tag == 0)
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closingWin = notification.object as? NSWindow,
            closingWin === activeAlert?.window
        else { return }
        dismissStandaloneAlert(runPrimary: false)
    }

    private func dismissStandaloneAlert(runPrimary: Bool) {
        removeEscapeMonitor()
        let alert = activeAlert
        activeAlert = nil
        let primary = onPrimaryAction
        onPrimaryAction = nil
        let dismiss = onDismiss
        onDismiss = nil
        if let win = alert?.window {
            win.animationBehavior = .none
            win.delegate = nil
            win.orderOut(nil)
        }
        dismiss?()
        if runPrimary {
            primary?()
        }
        deactivateAccessoryIfWindowless()
    }

    private func deactivateAccessoryIfWindowless() {
        DispatchQueue.main.async {
            guard NSApp.activationPolicy() == .accessory, NSApp.isActive else { return }
            let hasVisibleKeyWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeKey }
            if !hasVisibleKeyWindow {
                NSApp.deactivate()
            }
        }
    }

    private func removeEscapeMonitor() {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
    }

    private func closeSilently() {
        removeEscapeMonitor()
        if let win = activeAlert?.window {
            win.animationBehavior = .none
            win.delegate = nil
            win.orderOut(nil)
        }
        activeAlert = nil
        onPrimaryAction = nil
        onDismiss = nil
    }
}
