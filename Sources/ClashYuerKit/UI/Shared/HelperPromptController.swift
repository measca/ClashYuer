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

    static func tunEnableFailed(
        errText: String?,
        restoredNormalProxy: Bool,
        language: AppLanguage
    ) -> HelperPrompt {
        func tr(_ zh: String, _ en: String) -> String { L10n.tr(language, zh, en) }
        let isConflict =
            errText.map {
                $0.localizedCaseInsensitiveContains("already present")
                    || $0.localizedCaseInsensitiveContains("resourceOccupied")
                    || $0.localizedCaseInsensitiveContains("tunnel interface")
            } ?? false
        let friendlyMsg: String
        if isConflict {
            friendlyMsg =
                restoredNormalProxy
                ? tr(
                    "检测到其他代理或 VPN 的 TUN 虚拟网卡正在运行，请先关闭后再启用。已自动恢复常规代理运行。",
                    "Another proxy or VPN TUN interface is already active. Please disable it first. Restored normal proxy mode."
                )
                : tr(
                    "检测到其他代理或 VPN 的 TUN 虚拟网卡正在运行，请先关闭后再启用。",
                    "Another proxy or VPN TUN interface is already active. Please disable it first.")
        } else {
            let base = errText ?? tr("未知错误", "Unknown error")
            friendlyMsg =
                restoredNormalProxy
                ? tr("\(base)，已自动恢复常规代理运行。", "\(base). Restored normal proxy mode.")
                : base
        }
        return .error(title: tr("无法启用 TUN", "Failed to Enable TUN"), message: friendlyMsg)
    }
}

struct HelperInstallState: Equatable, Sendable {
    var status: HelperAuthorizationStatus = .notConfigured
    var hasLegacyLocal = false
    var hasInstalledLocal = false
    var isBusy = false
    var isRecoveryBusy = false
    var recoveryNeedsSave = false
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
                primaryTitle: tr("好", "OK"),
                secondaryTitle: nil,
                anchorWindow: anchorWindow,
                onPrimary: {})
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

/// Presents either a window-attached native sheet or a standalone non-blocking native `NSAlert`
/// decoupled from Popover/app deactivation when `AppState` emits `onHelperPrompt`.
@MainActor
final class HelperPromptController: NSObject, NSWindowDelegate {
    private let state: AppState
    private var activeAlert: NSAlert?
    private var onPrimaryAction: (@MainActor () -> Void)?
    private var onDismiss: (@MainActor () -> Void)?
    private var escapeKeyMonitor: Any?
    private var isPresentingPrompt = false
    private var active = false

    var panelWindow: NSWindow? {
        guard let win = activeAlert?.window, win.isVisible else { return nil }
        return win
    }

    var presentedAlertForTesting: NSAlert? { activeAlert }

    init(state: AppState) {
        self.state = state
        super.init()
    }

    func install() {
        guard !active else { return }
        active = true
        state.onHelperPrompt = { [weak self] prompt, anchorWindow in
            self?.present(prompt, anchorWindow: anchorWindow)
        }
    }

    func shutdown() {
        active = false
        state.onHelperPrompt = nil
        isPresentingPrompt = false
        closeSilently()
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
        guard active, !isPresentingPrompt else { return }
        let prompt = HelperPromptPresentation.make(
            for: rawPrompt, language: state.language, anchorWindow: anchorWindow)
        isPresentingPrompt = true

        if let window = prompt.anchorWindow, window.isVisible {
            closeSilently()
            let alert = makeConfiguredAlert(for: prompt)
            alert.beginSheetModal(for: window) { [weak self] response in
                Task { @MainActor [weak self] in
                    self?.isPresentingPrompt = false
                    if response == .alertFirstButtonReturn { prompt.onPrimary() }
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

        let visibleFrame =
            FloatingToastController.preferredTargetScreen()?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
        alertWindow.setFrameOrigin(
            Self.targetAlertOrigin(alertSize: alertWindow.frame.size, visibleFrame: visibleFrame))

        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self,
                event.keyCode == 53,
                let win = self.activeAlert?.window,
                event.window === win
            else { return event }
            if let buttons = self.activeAlert?.buttons, buttons.count >= 2 {
                buttons[1].performClick(nil)
            } else {
                self.dismissStandaloneAlert(runPrimary: false)
            }
            return nil
        }

        activeAlert = alert
        onPrimaryAction = prompt.onPrimary
        onDismiss = { [weak self] in
            self?.isPresentingPrompt = false
        }

        alertWindow.orderFront(nil)
        WindowManager.activateCurrentApplication()
        alertWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func handleStandaloneAlertButton(_ sender: NSButton) {
        dismissStandaloneAlert(runPrimary: sender.tag == 0)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWin = notification.object as? NSWindow,
            closingWin === activeAlert?.window
        else { return }
        dismissStandaloneAlert(runPrimary: false)
    }

    private func dismissStandaloneAlert(runPrimary: Bool) {
        let primary = onPrimaryAction
        let dismiss = onDismiss
        closeSilently()
        dismiss?()
        if runPrimary { primary?() }
        DispatchQueue.main.async {
            guard NSApp.activationPolicy() == .accessory,
                NSApp.isActive,
                !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeKey })
            else { return }
            NSApp.deactivate()
        }
    }

    private func closeSilently() {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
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
