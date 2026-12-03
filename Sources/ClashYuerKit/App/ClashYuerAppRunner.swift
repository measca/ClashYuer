import AppKit
import Darwin
import Foundation
import Synchronization

public enum ClashYuerAppRunner {
    @MainActor
    public static func main() {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--validate-pac"] {
            // Bound the worker's lifetime even if its supervising app terminates mid-validation.
            signal(SIGALRM, SIG_DFL)
            alarm(4)
            exit(PACServer.evaluateStandardInput() ? 0 : 1)
        }
        NativeTextInputSanitizer.registerProcessDefaults()
        if args == ["--version"] {
            print("\(ProductInfo.name) \(ProductInfo.version)")
            return
        }
        if args == ["--verify-resources"] {
            do {
                let report = try verifyBundledResources()
                print(report)
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }

        let app = NSApplication.shared
        if app.activationPolicy() != .accessory {
            app.setActivationPolicy(.accessory)
        }
        let delegate = ClashYuerAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    /// Accessory apps launched without a storyboard have `mainMenu == nil`, which breaks Cmd+C/V/X/A/Z/W/Q
    /// inside all TextFields, TextEditors, and windows. Install a standard minimal main menu.
    @MainActor
    static func installMainMenu(on app: NSApplication, language: AppLanguage? = nil) {
        let resolvedLang =
            language
            ?? (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .simplifiedChinese : .english)
        let en = resolvedLang == .english
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: ProductInfo.name)
        appMenu.addItem(
            withTitle: en ? "Hide \(ProductInfo.name)" : "隐藏 \(ProductInfo.name)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: en ? "Quit \(ProductInfo.name)" : "退出 \(ProductInfo.name)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: en ? "Edit" : "编辑")
        editMenu.addItem(withTitle: en ? "Undo" : "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: en ? "Redo" : "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: en ? "Cut" : "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(
            withTitle: en ? "Copy" : "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(
            withTitle: en ? "Paste" : "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(
            withTitle: en ? "Select All" : "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: en ? "Window" : "窗口")
        windowMenu.addItem(
            withTitle: en ? "Close" : "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(
            withTitle: en ? "Minimize" : "最小化", action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        app.mainMenu = mainMenu
    }

    private static func verifyBundledResources() throws -> String {
        let pac = AppStorage.defaultPACScript()
        try PACServer.validate(script: PACServer.render(template: pac, listeners: ListenerSettings()))

        for locale in ["en", "zh-Hans"] {
            let found = [locale, locale.lowercased()].contains { candidate in
                guard let lproj = AppResources.bundle.path(forResource: candidate, ofType: "lproj"),
                    let stringsBundle = Bundle(path: lproj)
                else { return false }
                return stringsBundle.path(forResource: "Localizable", ofType: "strings") != nil
            }
            guard found else {
                throw AppError.notFound("Missing bundled localization table for \(locale).")
            }
        }

        let requiredIcons = [
            "ClashYuerIdle",
            "ClashYuerRunning",
            "ClashYuerTun",
            "ClashYuerTunProxy",
            "ClashYuerStopped",
        ]
        for icon in requiredIcons {
            guard AppResources.bundle.url(forResource: icon, withExtension: "png") != nil else {
                throw AppError.notFound("Missing bundled status bar icon \(icon).png.")
            }
        }

        let report: [String: String] = [
            "app": ProductInfo.name,
            "version": ProductInfo.version,
            "ageEngine": "native-cryptokit",
            "localizations": "en,zh-Hans",
            "statusBarIcons": "\(requiredIcons.count)",
            "pac": "ok",
        ]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

@MainActor
final class ClashYuerAppDelegate: NSObject, NSApplicationDelegate {
    private enum TerminationPhase {
        case idle
        case closing(replyTo: NSApplication?)
        case ready
    }

    private enum InstanceLockOutcome {
        case acquired
        case alreadyRunning
        case ioFailure(Int32)
    }

    private let storage = AppStorage()
    private var state: AppState?
    private var floatingToast: FloatingToastController?
    private var helperPrompt: HelperPromptController?
    private var windows: WindowManager?
    private var statusBar: StatusBarController?
    private var bootstrapTask: Task<Void, Never>?
    private var lockFD: Int32 = -1
    private var termination: TerminationPhase = .idle
    private var lastObservedLanguage: AppLanguage?
    private var observingLanguage = false
    private var languageObserveGeneration: UInt64 = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        switch acquireInstanceLock() {
        case .acquired:
            break
        case .alreadyRunning:
            let en = !(Locale.preferredLanguages.first?.hasPrefix("zh") == true)
            let alert = NSAlert()
            alert.messageText = ProductInfo.name
            alert.informativeText =
                en
                ? "ClashYuer is already running."
                : "ClashYuer 已在运行中。"
            alert.runModal()
            termination = .ready
            NSApp.terminate(nil)
            return
        case .ioFailure(let code):
            let en = !(Locale.preferredLanguages.first?.hasPrefix("zh") == true)
            let alert = NSAlert()
            alert.messageText = ProductInfo.name
            alert.informativeText =
                en
                ? "Cannot access application data directory (errno \(code))."
                : "无法访问应用数据目录（errno \(code)）。"
            alert.runModal()
            termination = .ready
            NSApp.terminate(nil)
            return
        }

        // Single `state.json` load + single `installMainMenu` construction on cold launch (`[1.11]`, `[5.7]`).
        let appState = AppState(storage: storage)
        self.state = appState
        self.lastObservedLanguage = appState.language
        ClashYuerAppRunner.installMainMenu(on: NSApp, language: appState.language)

        let toastCtrl = FloatingToastController(state: appState)
        let promptCtrl = HelperPromptController(state: appState)
        let wm = WindowManager(state: appState)
        wm.onResumePendingTermination = { [weak self] in
            self?.requestQuit()
        }
        let sb = StatusBarController(
            state: appState, windows: wm,
            auxiliaryWindowsProvider: { [weak promptCtrl, weak toastCtrl] in
                [promptCtrl?.panelWindow, toastCtrl?.panelWindow].compactMap { $0 }
            }
        ) { [weak self] in
            self?.requestQuit()
        }
        self.floatingToast = toastCtrl
        self.helperPrompt = promptCtrl
        self.windows = wm
        self.statusBar = sb
        toastCtrl.install()
        promptCtrl.install()
        sb.install()
        observingLanguage = true
        languageObserveGeneration &+= 1
        observeLanguageChanges(generation: languageObserveGeneration)

        bootstrapTask = Task {
            await appState.bootstrap()
        }
    }

    private func observeLanguageChanges(generation: UInt64) {
        guard observingLanguage, languageObserveGeneration == generation, let state else { return }
        let lang = withObservationTracking {
            state.settings.general.language
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeLanguageChanges(generation: generation)
            }
        }
        if lastObservedLanguage != lang {
            lastObservedLanguage = lang
            ClashYuerAppRunner.installMainMenu(on: NSApp, language: lang)
            windows?.updateOpenWindowTitles()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windows?.handleApplicationReopen(hasVisibleWindows: flag)
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        windows?.takeRequestedFocusWindow()?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch termination {
        case .ready:
            return .terminateNow
        case .idle:
            if let windows, !windows.canCloseAllWindowsForTermination() {
                return .terminateCancel
            }
            beginTermination(replyTo: sender)
            return .terminateLater
        case .closing:
            termination = .closing(replyTo: sender)
            return .terminateLater
        }
    }

    private func requestQuit() {
        guard case .idle = termination else { return }
        if let windows, !windows.canCloseAllWindowsForTermination() {
            return
        }
        beginTermination(replyTo: nil)
    }

    private func beginTermination(replyTo sender: NSApplication?) {
        observingLanguage = false
        languageObserveGeneration &+= 1
        termination = .closing(replyTo: sender)
        bootstrapTask?.cancel()
        bootstrapTask = nil
        floatingToast?.shutdown()
        helperPrompt?.shutdown()
        windows?.closeAll(updateActivationPolicy: false)
        statusBar?.shutdown()

        guard let appState = state else {
            completeTermination()
            return
        }
        let (core, net) = appState.prepareShutdown()
        Task { @MainActor in
            await appState.persistFinalState()
            stopServicesForTermination(core: core, net: net)
        }
    }

    private func stopServicesForTermination(core: CoreManager, net: SystemNetworkManager) {
        let completionGate = Mutex(false)
        let finishOnMain: @Sendable () -> Void = { [weak self] in
            let first = completionGate.withLock { fired -> Bool in
                guard !fired else { return false }
                fired = true
                return true
            }
            guard first else { return }
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    self?.completeTermination()
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }

        let cleanupTask = Task.detached(priority: .userInitiated) {
            await core.markShuttingDown()
            // Race `core.stop()` against a 3.5s cap using an unstructured detached task rather than
            // `withTaskGroup` (which implicitly awaits blocked child tasks before exiting scope),
            // so final network cleanup gets a chance even if the core does not stop in time.
            let stopRace = Mutex<(done: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
            let finishStopRace: @Sendable () -> Void = {
                let cont = stopRace.withLock { state -> CheckedContinuation<Void, Never>? in
                    guard !state.done else { return nil }
                    state.done = true
                    let waiting = state.cont
                    state.cont = nil
                    return waiting
                }
                cont?.resume()
            }
            let stopWorker = Task.detached(priority: .userInitiated) {
                await core.stop()
                finishStopRace()
            }
            let stopTimeout = Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .milliseconds(3500))
                finishStopRace()
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeImmediately = stopRace.withLock { state -> Bool in
                    if state.done { return true }
                    state.cont = cont
                    return false
                }
                if resumeImmediately {
                    cont.resume()
                }
            }
            stopTimeout.cancel()
            stopWorker.cancel()

            await net.cleanupAll(finalShutdown: true)
            finishOnMain()
        }
        Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(6500))
            cleanupTask.cancel()
            finishOnMain()
        }
    }

    private func completeTermination() {
        guard case .closing(let sender) = termination else { return }
        termination = .ready
        if let sender {
            // Keep `.instance.lock` held until kernel closes `lockFD` on process exit.
            sender.reply(toApplicationShouldTerminate: true)
        } else {
            NSApp.terminate(nil)
        }
    }

    private func acquireInstanceLock() -> InstanceLockOutcome {
        do {
            try storage.ensureDirectories()
        } catch {
            return .ioFailure(errno)
        }
        let lockPath = storage.rootURL.appendingPathComponent(".instance.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .ioFailure(errno) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            return (err == EWOULDBLOCK || err == EAGAIN) ? .alreadyRunning : .ioFailure(err)
        }
        lockFD = fd
        return .acquired
    }
}
