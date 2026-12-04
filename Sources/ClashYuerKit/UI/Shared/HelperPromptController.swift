import AppKit
import SwiftUI

// MARK: - Window-Scoped Host Accessor & Non-Blocking Helper Prompt

enum HelperPrompt: Equatable, Sendable {
    case needsApproval(featureName: String)
    case unsignedBuild(featureName: String)
    case error(title: String, message: String)

    static func notReadyFailure(
        status: HelperAuthorizationStatus,
        featureName: String,
        language: AppLanguage
    ) -> (errorMessage: String, prompt: HelperPrompt)? {
        func tr(_ zh: String, _ en: String) -> String { L10n.tr(language, zh, en) }
        switch status {
        case .enabled:
            return nil
        case .notInstalled:
            return (
                tr("后台特权服务尚未安装。", "Privileged Helper is not installed."),
                .error(
                    title: tr("特权服务未完成授权", "Authorization Incomplete"),
                    message: tr(
                        "未能完成后台特权服务安装，无法启用\(featureName)。",
                        "Could not install the Privileged Helper to enable \(featureName)."))
            )
        case .needsApproval:
            return (
                tr(
                    "请在「系统设置 → 通用 → 登录项与扩展」中允许 ClashYuer 后再启用\(featureName)。",
                    "Allow ClashYuer in System Settings → Login Items & Extensions to enable \(featureName)."),
                .needsApproval(featureName: featureName)
            )
        case .notConfigured:
            return (
                tr("当前运行环境缺少内置特权助手组件。", "Privileged Helper binary is unavailable in this build."),
                .unsignedBuild(featureName: featureName)
            )
        case .error(let detail):
            return (
                detail,
                .error(title: tr("特权服务授权失败", "Helper Authorization Failed"), message: detail)
            )
        }
    }

}

struct HelperInstallState: Equatable, Sendable {
    var status: HelperAuthorizationStatus = .notConfigured
    var hasLegacyLocal = false
    var hasInstalledLocal = false
    var isBusy = false
    var isRecoveryBusy = false
    var lastPrompt: HelperPrompt?
    var testingReadyOverride: Bool?

    mutating func applySnapshot(
        _ snap: (status: HelperAuthorizationStatus, hasLegacyLocal: Bool, hasInstalledLocal: Bool)
    ) {
        status = snap.status
        hasLegacyLocal = snap.hasLegacyLocal
        hasInstalledLocal = snap.hasInstalledLocal
    }

    mutating func applyUpdatedStatus(_ updated: HelperAuthorizationStatus) {
        status = updated
        hasLegacyLocal = SystemServices.hasLegacyLocalHelperDaemonForSignedBuild()
        hasInstalledLocal = SystemServices.hasInstalledLocalHelperFiles()
    }
}

@MainActor
struct HelperPromptPresentation: Identifiable {
    let id = UUID()
    var alertStyle: NSAlert.Style = .informational
    let title: String
    let message: String
    let primaryTitle: String
    let secondaryTitle: String?
    weak var anchorWindow: NSWindow?
    let onPrimary: @MainActor () -> Void
    var copyMessage = false

    static func make(
        for prompt: HelperPrompt,
        language: AppLanguage,
        anchorWindow: NSWindow? = nil
    ) -> HelperPromptPresentation {
        func tr(_ zh: String, _ en: String) -> String { L10n.tr(language, zh, en) }
        switch prompt {
        case .needsApproval(let featureName):
            return HelperPromptPresentation(
                alertStyle: .informational,
                title: tr("需要允许后台特权服务", "Background Service Approval Required"),
                message: tr(
                    "请在「系统设置 → 通用 → 登录项与扩展」中允许 ClashYuer，完成后即可启用\(featureName)。",
                    "Allow ClashYuer in System Settings → General → Login Items & Extensions to enable \(featureName)."
                ),
                primaryTitle: tr("打开系统设置", "Open System Settings"),
                secondaryTitle: tr("取消", "Cancel"),
                anchorWindow: anchorWindow,
                onPrimary: { SystemServices.openLoginItemsSettings() })
        case .unsignedBuild(let featureName):
            return HelperPromptPresentation(
                alertStyle: .informational,
                title: tr("无法启用\(featureName)", "Cannot Enable \(featureName)"),
                message: tr(
                    "当前运行包缺少内置特权助手组件（ClashYuerHelper）。请运行完整打包后的 ClashYuer.app 以启用\(featureName)。",
                    "The bundled Privileged Helper binary is missing from this application bundle. Please run the packaged ClashYuer.app to enable \(featureName)."
                ),
                primaryTitle: tr("好", "OK"),
                secondaryTitle: nil,
                anchorWindow: anchorWindow,
                onPrimary: {})
        case .error(let errTitle, let errMessage):
            return HelperPromptPresentation(
                alertStyle: .warning,
                title: errTitle,
                message: errMessage,
                primaryTitle: tr("确认", "OK"),
                secondaryTitle: tr("复制错误", "Copy Error"),
                anchorWindow: anchorWindow,
                onPrimary: {},
                copyMessage: true)
        }
    }
}

@MainActor
final class WeakWindowBox {
    weak var value: NSWindow?
    init(_ value: NSWindow? = nil) { self.value = value }
}

@MainActor
struct HostWindowReader: NSViewRepresentable {
    let box: WeakWindowBox

    func makeNSView(context: Context) -> HostWindowProbeView {
        let view = HostWindowProbeView()
        let boxRef = box
        view.onWindowChange = { boxRef.value = $0 }
        return view
    }

    func updateNSView(_ nsView: HostWindowProbeView, context: Context) {
        let boxRef = box
        nsView.onWindowChange = { boxRef.value = $0 }
        if boxRef.value !== nsView.window { boxRef.value = nsView.window }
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

enum NativeErrorContext {
    @TaskLocal static var window: WeakWindowBox?
}

/// Presents native sheets and standalone alerts for Helper prompts and operation failures.
@MainActor
final class HelperPromptController: NSObject, NSWindowDelegate {
    private let state: AppState
    private let pasteboard: NSPasteboard
    private var activeAlert: NSAlert?
    private var presentation: HelperPromptPresentation?
    private var pendingErrors: [HelperPromptPresentation] = []
    private var escapeKeyMonitor: Any?
    private var active = false

    var panelWindow: NSWindow? {
        guard let window = activeAlert?.window, window.isVisible else { return nil }
        return window
    }

    var presentedAlertForTesting: NSAlert? { activeAlert }

    init(state: AppState, pasteboard: NSPasteboard = .general) {
        self.state = state
        self.pasteboard = pasteboard
        super.init()
    }

    func install() {
        guard !active else { return }
        active = true
        state.onHelperPrompt = { [weak self] prompt, anchorWindow in
            self?.present(prompt, anchorWindow: anchorWindow)
        }
        state.onNativeError = { [weak self] title, message, source in
            let anchor = source == nil ? Self.foregroundFeatureWindow : source?.value
            self?.present(.error(title: title, message: message), anchorWindow: anchor)
        }
    }

    func shutdown() {
        active = false
        state.onHelperPrompt = nil
        state.onNativeError = nil
        pendingErrors.removeAll()
        closeSilently()
    }

    private static var foregroundFeatureWindow: NSWindow? {
        guard NSApp.isActive, var window = NSApp.keyWindow else { return nil }
        while let parent = window.sheetParent { window = parent }
        return window is FeatureWindow ? window : nil
    }

    static func targetAlertOrigin(alertSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        let margin: CGFloat = 16
        let rawX = round(visibleFrame.midX - alertSize.width / 2)
        let rawY = round(visibleFrame.minY + visibleFrame.height * 0.58 - alertSize.height / 2)
        let maxX = max(visibleFrame.minX + margin, visibleFrame.maxX - alertSize.width - margin)
        let maxY = max(visibleFrame.minY + margin, visibleFrame.maxY - alertSize.height - margin)
        return NSPoint(
            x: min(max(rawX, visibleFrame.minX + margin), maxX),
            y: min(max(rawY, visibleFrame.minY + margin), maxY))
    }

    func present(_ rawPrompt: HelperPrompt, anchorWindow: NSWindow? = nil) {
        guard active else { return }
        let prompt = HelperPromptPresentation.make(
            for: rawPrompt, language: state.language, anchorWindow: anchorWindow)
        guard presentation == nil else {
            if prompt.copyMessage { pendingErrors.append(prompt) }
            return
        }
        present(prompt)
    }

    private func present(_ prompt: HelperPromptPresentation) {
        let alert = makeConfiguredAlert(for: prompt)
        presentation = prompt
        activeAlert = alert
        alert.window.appearance = state.resolvedAppearance

        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, event.keyCode == 53, event.window === self.activeAlert?.window else {
                return event
            }
            self.dismiss(promptID: prompt.id, response: .cancel)
            return nil
        }

        if var anchor = prompt.anchorWindow, anchor.isVisible, !anchor.isMiniaturized {
            while let sheet = anchor.attachedSheet, sheet.isVisible { anchor = sheet }
            alert.beginSheetModal(for: anchor) { [weak self] response in
                Task { @MainActor [weak self] in self?.dismiss(promptID: prompt.id, response: response) }
            }
        } else {
            presentStandaloneAlert(alert)
        }
    }

    private func makeConfiguredAlert(for prompt: HelperPromptPresentation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = prompt.alertStyle
        alert.messageText = prompt.title
        if prompt.message.count > 1200 {
            let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
            scrollView.hasVerticalScroller = true
            let textView = NSTextView(frame: scrollView.bounds)
            textView.string = prompt.message
            textView.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            textView.isEditable = false
            textView.isSelectable = true
            textView.isVerticallyResizable = true
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            scrollView.documentView = textView
            alert.accessoryView = scrollView
        } else {
            alert.informativeText = prompt.message
        }
        alert.addButton(withTitle: prompt.primaryTitle)
        if let secondaryTitle = prompt.secondaryTitle {
            alert.addButton(withTitle: secondaryTitle).keyEquivalent = ""
        }
        return alert
    }

    private func presentStandaloneAlert(_ alert: NSAlert) {
        for (index, button) in alert.buttons.enumerated() {
            button.tag = index
            button.target = self
            button.action = #selector(handleStandaloneAlertButton(_:))
        }
        alert.layout()

        let window = alert.window
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self

        let visibleFrame =
            FloatingToastController.preferredTargetScreen()?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
        window.setFrameOrigin(
            Self.targetAlertOrigin(alertSize: window.frame.size, visibleFrame: visibleFrame))
        window.orderFront(nil)
        WindowManager.activateCurrentApplication()
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func handleStandaloneAlertButton(_ sender: NSButton) {
        guard let id = presentation?.id else { return }
        dismiss(
            promptID: id,
            response: sender.tag == 0 ? .alertFirstButtonReturn : .alertSecondButtonReturn)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === activeAlert?.window,
            let id = presentation?.id
        else { return }
        dismiss(promptID: id, response: .cancel)
    }

    private func dismiss(promptID: UUID, response: NSApplication.ModalResponse) {
        guard active, let prompt = presentation, prompt.id == promptID else { return }
        closeSilently()
        if response == .alertFirstButtonReturn {
            prompt.onPrimary()
        } else if response == .alertSecondButtonReturn, prompt.copyMessage {
            pasteboard.clearContents()
            pasteboard.setString(prompt.message, forType: .string)
        }
        if !pendingErrors.isEmpty {
            present(pendingErrors.removeFirst())
        } else {
            DispatchQueue.main.async {
                guard NSApp.activationPolicy() == .accessory, NSApp.isActive,
                    !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeKey })
                else { return }
                NSApp.deactivate()
            }
        }
    }

    private func closeSilently() {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
        let window = activeAlert?.window
        activeAlert = nil
        presentation = nil
        guard let window else { return }
        window.animationBehavior = .none
        window.delegate = nil
        if let parent = window.sheetParent { parent.endSheet(window, returnCode: .cancel) }
        window.orderOut(nil)
    }
}
