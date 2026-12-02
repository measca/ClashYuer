import AppKit
import Observation
import SwiftUI

// MARK: - Window-Scoped Host Accessor & Non-Blocking Helper Prompt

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

/// Observes `state.activeHelperPrompt` and presents either a window-attached native sheet or a standalone
/// non-blocking native `NSAlert` decoupled from Popover/app deactivation.
@MainActor
final class HelperPromptController: NSObject, NSWindowDelegate {
    private let state: AppState
    private var activeAlert: NSAlert?
    private var onPrimaryAction: (@MainActor () -> Void)?
    private var onDismiss: (@MainActor () -> Void)?
    private var escapeKeyMonitor: Any?
    private var presentedHelperPromptID: UUID?
    private var active = false
    private var observeGeneration: UInt64 = 0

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
        observeGeneration &+= 1
        observeHelperPrompt(generation: observeGeneration)
    }

    func shutdown() {
        active = false
        observeGeneration &+= 1
        presentedHelperPromptID = nil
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
            if activeAlert != nil { closeSilently() }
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
            self?.presentedHelperPromptID = nil
            self?.state.dismissActiveHelperPrompt()
        }

        NSRunningApplication.current.activate(options: [])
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
