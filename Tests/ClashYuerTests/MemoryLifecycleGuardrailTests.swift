import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest

@testable import ClashYuerKit

/// Framework-level memory & UI hosting lifecycle guardrails.
///
/// These tests enforce real ARC object deallocation (`weak == nil`), bounded `phys_footprint` across
/// repeated UI open/close cycles, and static source-code invariants so future changes cannot silently
/// reintroduce offscreen SwiftUI `AttributeGraph` retention, `ContextMenuResponder` retain cycles,
/// `NSGlassView` surface leaks, or 1 MB default `DispatchIO` buffers.
final class MemoryLifecycleGuardrailTests: XCTestCase {
    private final class LifetimeCanary {}

    @MainActor
    private final class DismantleTracker {
        var dismantledCount = 0
        weak var mountedNSView: NSView?
    }

    private struct CanaryProbeRepresentable: NSViewRepresentable {
        let tracker: DismantleTracker

        func makeNSView(context: Context) -> NSView {
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
            tracker.mountedNSView = v
            return v
        }

        func updateNSView(_ nsView: NSView, context: Context) {
            tracker.mountedNSView = nsView
        }

        func makeCoordinator() -> DismantleTracker {
            tracker
        }

        static func dismantleNSView(_ nsView: NSView, coordinator: DismantleTracker) {
            coordinator.dismantledCount += 1
        }
    }

    @MainActor
    private struct CanaryHostedView: View {
        let state: AppState
        let hoverPayload: LifetimeCanary
        let tracker: DismantleTracker
        @State private var stateCanary = LifetimeCanary()
        @State private var isHovered = false
        let onStateMounted: (LifetimeCanary) -> Void

        var body: some View {
            VStack(spacing: 6) {
                Text(state.language == .english ? "Canary EN" : "Canary ZH")
                Text("\(state.subscriptions.count) · \(state.coreState.isRunning ? "1" : "0")")
                Button("Action") {
                    _ = hoverPayload
                }
                .buttonStyle(.plain)
                .help("Tooltip verifying HelpStyleConfiguration teardown")
                .onHover { hovering in
                    _ = hoverPayload
                    isHovered = hovering
                }
                CanaryProbeRepresentable(tracker: tracker)
                    .frame(width: 8, height: 8)
            }
            .padding(12)
            .frame(width: 240)
            .onAppear {
                onStateMounted(stateCanary)
            }
        }
    }

    private typealias CYStorage = ClashYuerKit.AppStorage
    private final class NoopPopoverDelegate: NSObject, NSPopoverDelegate {}

    private func makeTempStorage() -> CYStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-mem-guard-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return CYStorage(rootURL: dir)
    }

    @MainActor
    private func drainMainRunLoop(iterations: Int = 6, sliceSeconds: TimeInterval = 0.015) {
        for _ in 0..<iterations {
            autoreleasepool {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: sliceSeconds))
            }
        }
    }

    // MARK: - 1. ReusablePopoverHostShell True ARC Deallocation While Preserving NSPopover Shell

    @MainActor
    func testReusablePopoverHostShellDeallocatesSwiftUISubgraphAndClosuresOnClose() throws {
        _ = NSApplication.shared
        let storage = makeTempStorage()
        let state = AppState(storage: storage)

        let anchorWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 400, width: 64, height: 24),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        anchorWindow.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 24))
        anchorWindow.contentView = anchorView
        anchorWindow.orderFrontRegardless()
        defer {
            anchorWindow.orderOut(nil)
            anchorWindow.contentView = nil
            anchorWindow.close()
        }

        let shell = ReusablePopoverHostShell<CanaryHostedView>()
        defer { shell.destroy() }
        let delegate = NoopPopoverDelegate()
        let tracker = DismantleTracker()

        weak var weakHoverPayload: LifetimeCanary?
        weak var weakStateCanary: LifetimeCanary?

        autoreleasepool {
            MainActor.assumeIsolated {
                let hoverPayload = LifetimeCanary()
                weakHoverPayload = hoverPayload
                let content = CanaryHostedView(
                    state: state,
                    hoverPayload: hoverPayload,
                    tracker: tracker,
                    onStateMounted: { weakStateCanary = $0 })
                shell.present(
                    content: content,
                    width: 240,
                    minHeight: 80,
                    maxMeasureHeight: 400,
                    appearance: .init(named: .aqua),
                    delegate: delegate,
                    relativeTo: anchorView.bounds,
                    of: anchorView,
                    preferredEdge: .minY)
            }
        }
        drainMainRunLoop()

        XCTAssertTrue(shell.isShown)
        XCTAssertTrue(shell.isContentMounted)
        XCTAssertNotNil(weakHoverPayload, "Hover closure payload must be alive while mounted")
        XCTAssertNotNil(weakStateCanary, "@State canary must be alive while mounted")
        XCTAssertNotNil(tracker.mountedNSView, "NSViewRepresentable must mount NSView while shown")
        let firstPopoverID = try XCTUnwrap(shell.activePopoverIdentifier)

        // Close popover in the exact production order: order out first, then unmount offscreen.
        autoreleasepool {
            MainActor.assumeIsolated {
                shell.performCloseIfShown()
                shell.unmountContent()
            }
        }
        drainMainRunLoop(iterations: 10)

        XCTAssertFalse(shell.isShown)
        XCTAssertFalse(shell.isContentMounted)
        XCTAssertGreaterThanOrEqual(
            tracker.dismantledCount, 1,
            "Offscreen unmount must synchronously invoke NSViewRepresentable.dismantleNSView")
        XCTAssertNil(
            tracker.mountedNSView,
            "Mounted NSView inside popover must deallocate when unmounted")
        XCTAssertNil(
            weakHoverPayload,
            "HoverResponder closure captures must deallocate immediately on popover close (no offscreen AttributeGraph retention)"
        )
        XCTAssertNil(
            weakStateCanary,
            "SwiftUI @State storage must deallocate immediately on popover close")

        // Reopening must reuse the exact same NSPopover instance (preventing macOS 26 NSGlassView leaks).
        autoreleasepool {
            MainActor.assumeIsolated {
                let secondPayload = LifetimeCanary()
                let content2 = CanaryHostedView(
                    state: state,
                    hoverPayload: secondPayload,
                    tracker: tracker,
                    onStateMounted: { _ in })
                shell.present(
                    content: content2,
                    width: 240,
                    minHeight: 80,
                    maxMeasureHeight: 400,
                    appearance: .init(named: .darkAqua),
                    delegate: delegate,
                    relativeTo: anchorView.bounds,
                    of: anchorView,
                    preferredEdge: .minY)
            }
        }
        drainMainRunLoop(iterations: 4)
        XCTAssertEqual(
            shell.activePopoverIdentifier,
            firstPopoverID,
            "ReusablePopoverHostShell must preserve the single NSPopover shell across open/close cycles")
    }

    // MARK: - 2. Real StatusBarController NodesPanelView Unmount & MemoryReclamation Integration

    @MainActor
    func testRealStatusBarPopoverReleasesMountedAnchorAndTriggersMemoryReclamation() async throws {
        _ = NSApplication.shared
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        try await state.addLocalSubscription(name: "Sub", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        state.proxySession.groups = [
            ProxyGroup(
                name: "Proxy",
                type: "Selector",
                selected: "HK-01",
                icon: "https://example.invalid/icon.png",
                nodes: (1...40).map { ProxyNode(name: "Node-\($0)", type: "Vless", delayMs: $0 * 5) }
            )
        ]

        let wm = WindowManager(state: state)
        let statusBar = StatusBarController(state: state, windows: wm, onQuit: {})
        statusBar.install()
        defer { statusBar.shutdown() }

        for _ in 0..<20 {
            if let f = statusBar.statusButtonWindowFrame, f.minY > 100 { break }
            try await Task.sleep(for: .milliseconds(40))
        }

        let reliefBefore = MemoryReclamation.shared.reliefInvocationCountForTesting
        var observedPopoverCloseHook = false
        MemoryReclamation.shared.register(id: "TestProbe") { trigger in
            if trigger == .popoverClosed {
                observedPopoverCloseHook = true
            }
        }
        defer { MemoryReclamation.shared.unregister(id: "TestProbe") }

        weak var weakHostedPopoverView: NSView?
        autoreleasepool {
            MainActor.assumeIsolated {
                statusBar.togglePopover()
            }
        }
        for _ in 0..<20 where !statusBar.isPopoverShown {
            try await Task.sleep(for: .milliseconds(20))
        }
        drainMainRunLoop()
        autoreleasepool {
            MainActor.assumeIsolated {
                weakHostedPopoverView = statusBar.activePopoverHostedViewForTesting
            }
        }
        XCTAssertTrue(statusBar.isPopoverShown)
        XCTAssertNotNil(weakHostedPopoverView)
        XCTAssertTrue(
            statusBar.sidePanelController.hasLiveSubscriptionAnchorForTesting,
            "Opening StatusBarController popover must mount SubscriptionCardAnchor NSView inside NodesPanelView"
        )

        autoreleasepool {
            MainActor.assumeIsolated {
                statusBar.closePopover()
            }
        }
        await Task.yield()
        drainMainRunLoop(iterations: 12)

        XCTAssertFalse(statusBar.isPopoverShown)
        XCTAssertTrue(state.proxySession.groups.isEmpty)
        XCTAssertTrue(
            observedPopoverCloseHook, "Closing popover must notify MemoryReclamation(.popoverClosed)")
        XCTAssertNil(
            weakHostedPopoverView,
            "Closing popover must completely deallocate NSHostingView<NodesPanelView>"
        )
        XCTAssertFalse(
            statusBar.sidePanelController.hasLiveSubscriptionAnchorForTesting,
            "Closing popover must truly unmount NodesPanelView and deallocate its child PassthroughAnchorView"
        )

        // Coalesced zone relief fires asynchronously after ~250ms idle delay.
        for _ in 0..<20
        where MemoryReclamation.shared.reliefInvocationCountForTesting <= reliefBefore {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertGreaterThan(
            MemoryReclamation.shared.reliefInvocationCountForTesting,
            reliefBefore,
            "Idle transition after closing popover must run coalesced malloc_zone_pressure_relief")
    }

    // MARK: - 3. FeatureWindow Deterministic Content Teardown & Full Window Lifecycle

    @MainActor
    func testFeatureWindowsDeterministicallyTearDownHostedSwiftUIViewsOnClose() async throws {
        _ = NSApplication.shared
        let storage = makeTempStorage()
        let state = AppState(storage: storage)

        // Direct test of SwiftUIHostLifecycle.tearDownWindowContent even while NSWindow remains retained.
        let retainedWindow = FeatureWindow(specification: .core)
        let tracker = DismantleTracker()
        weak var weakHoverPayload: LifetimeCanary?
        weak var weakStateCanary: LifetimeCanary?

        autoreleasepool {
            MainActor.assumeIsolated {
                let payload = LifetimeCanary()
                weakHoverPayload = payload
                let view = CanaryHostedView(
                    state: state,
                    hoverPayload: payload,
                    tracker: tracker,
                    onStateMounted: { weakStateCanary = $0 })
                let host = NSHostingView(rootView: AnyView(view))
                retainedWindow.contentView = host
                host.layoutSubtreeIfNeeded()
                retainedWindow.displayIfNeeded()
            }
        }
        drainMainRunLoop()
        XCTAssertNotNil(weakHoverPayload)
        XCTAssertNotNil(weakStateCanary)
        XCTAssertNotNil(tracker.mountedNSView)

        autoreleasepool {
            MainActor.assumeIsolated {
                SwiftUIHostLifecycle.tearDownWindowContent(of: retainedWindow)
            }
        }
        drainMainRunLoop(iterations: 10)

        XCTAssertGreaterThanOrEqual(tracker.dismantledCount, 1)
        XCTAssertNil(tracker.mountedNSView)
        XCTAssertNil(weakHoverPayload, "tearDownWindowContent must release responder closures immediately")
        XCTAssertNil(weakStateCanary, "tearDownWindowContent must release @State storage immediately")

        // Verify all 6 FeatureWindowKinds deallocate controller + window + host view on closeAll().
        let wm = WindowManager(state: state)
        var weakControllers: [FeatureWindowKind: () -> FeatureWindowController?] = [:]
        var weakWindows: [FeatureWindowKind: () -> NSWindow?] = [:]

        autoreleasepool {
            MainActor.assumeIsolated {
                for kind in FeatureWindowKind.allCases {
                    wm.show(kind)
                    weak let ctrl = wm.activeController(for: kind)
                    weak let win = ctrl?.window
                    weakControllers[kind] = { ctrl }
                    weakWindows[kind] = { win }
                }
            }
        }
        drainMainRunLoop()
        XCTAssertEqual(FeatureWindowKind.allCases.compactMap { weakControllers[$0]?() }.count, 6)

        var sawAllWindowsClosedEvent = false
        MemoryReclamation.shared.register(id: "WindowCloseProbe") { trigger in
            if trigger == .windowClosed(allWindowsClosed: true) {
                sawAllWindowsClosedEvent = true
            }
        }
        defer { MemoryReclamation.shared.unregister(id: "WindowCloseProbe") }

        autoreleasepool {
            MainActor.assumeIsolated {
                wm.closeAll()
            }
        }
        drainMainRunLoop(iterations: 20, sliceSeconds: 0.025)

        XCTAssertTrue(sawAllWindowsClosedEvent)
        for kind in FeatureWindowKind.allCases {
            XCTAssertNil(
                weakControllers[kind]?(),
                "FeatureWindowController for \(kind.rawValue) must deallocate after close")
            XCTAssertNil(
                weakWindows[kind]?(),
                "FeatureWindow for \(kind.rawValue) must deallocate after close")
        }
    }

    // MARK: - 4. Bounded Physical Footprint Across Repeated UI Open/Close Cycles

    @MainActor
    func testRepeatedPopoverAndWindowCyclesMaintainBoundedPhysicalFootprint() async throws {
        _ = NSApplication.shared
        let initialFootprint = try XCTUnwrap(
            MemoryFootprintInspector.currentPhysicalFootprintBytes(),
            "task_vm_info phys_footprint must be readable on macOS")
        XCTAssertGreaterThan(initialFootprint, 1_000_000)

        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        try await state.addLocalSubscription(
            name: "FootprintSub", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        let heavyNodes = (1...80).map {
            ProxyNode(name: "🇭🇰 Node-\($0)", type: "Shadowsocks", alive: true, delayMs: 30 + $0)
        }

        let wm = WindowManager(state: state)
        let statusBar = StatusBarController(state: state, windows: wm, onQuit: {})
        statusBar.install()
        defer { statusBar.shutdown() }

        for _ in 0..<20 {
            if let f = statusBar.statusButtonWindowFrame, f.minY > 100 { break }
            try await Task.sleep(for: .milliseconds(40))
        }

        // Warm up one cycle so one-time AppKit/SwiftUI framework caches settle before baseline measurement.
        state.proxySession.groups = [
            ProxyGroup(name: "🚀 Select", type: "Selector", selected: heavyNodes[0].name, nodes: heavyNodes)
        ]
        statusBar.togglePopover()
        try await Task.sleep(for: .milliseconds(60))
        statusBar.closePopover()
        wm.show(.settings)
        wm.show(.subscriptions)
        drainMainRunLoop(iterations: 4)
        wm.closeAll()
        drainMainRunLoop(iterations: 10)
        MemoryReclamation.shared.performZoneReliefNow()

        let baselineBytes = try XCTUnwrap(MemoryFootprintInspector.currentPhysicalFootprintBytes())

        // Execute 12 full open/close cycles of populated Popover + FeatureWindows.
        for cycle in 0..<12 {
            autoreleasepool {
                MainActor.assumeIsolated {
                    state.proxySession.groups = [
                        ProxyGroup(
                            name: "🚀 Select-\(cycle)",
                            type: "Selector",
                            selected: heavyNodes[0].name,
                            nodes: heavyNodes)
                    ]
                    statusBar.togglePopover()
                }
            }
            try await Task.sleep(for: .milliseconds(25))
            autoreleasepool {
                MainActor.assumeIsolated {
                    statusBar.closePopover()
                    wm.show(cycle.isMultiple(of: 2) ? .routing : .connections)
                    drainMainRunLoop(iterations: 2)
                    wm.closeAll()
                }
            }
            drainMainRunLoop(iterations: 4)
        }

        drainMainRunLoop(iterations: 12, sliceSeconds: 0.02)
        MemoryReclamation.shared.performZoneReliefNow()

        let afterBytes = try XCTUnwrap(MemoryFootprintInspector.currentPhysicalFootprintBytes())
        let deltaBytes = afterBytes > baselineBytes ? (afterBytes - baselineBytes) : 0
        let maxAllowedGrowthBytes: UInt64 = 16 * 1024 * 1024  // 16 MB ceiling across 12 full UI cycles
        XCTAssertLessThan(
            deltaBytes,
            maxAllowedGrowthBytes,
            "phys_footprint grew by \(deltaBytes / 1024) KB across 12 UI open/close cycles (baseline \(baselineBytes / 1024) KB -> after \(afterBytes / 1024) KB); check for retained IOSurfaces or SwiftUI view graphs"
        )
    }

    @MainActor
    func testDecoupledAppStateSubcontrollersDeallocateCleanlyOnShutdown() async throws {
        let storage = makeTempStorage()
        weak var weakState: AppState?
        weak var weakProxySession: ProxySessionStore?
        weak var weakCoreUpgrader: CoreUpgradeController?
        weak var weakScheduler: SubscriptionScheduler?
        weak var weakReachability: NetworkReachabilityMonitor?

        do {
            let state = AppState(storage: storage)
            weakState = state
            weakProxySession = state.proxySession
            weakCoreUpgrader = state.coreUpgrader
            weakScheduler = state.subscriptionScheduler
            weakReachability = state.networkManager.reachability
            state.installWakeObserver()
            state.startNetworkPathMonitorIfNeeded()
            state.subscriptions = [
                Subscription(
                    name: "Scheduled", kind: .remote, url: URL(string: "https://example.invalid/sub"),
                    autoUpdateEnabled: true, autoUpdateIntervalMinutes: 60, updatedAt: Date())
            ]
            state.startSubscriptionScheduler()
            XCTAssertTrue(state.subscriptionScheduler.isScheduledForTesting)
            await state.shutdown()
        }
        await Task.yield()
        drainMainRunLoop(iterations: 12, sliceSeconds: 0.02)

        XCTAssertNil(weakState, "AppState must deallocate cleanly after shutdown (no subcontroller cycles)")
        XCTAssertNil(weakProxySession, "ProxySessionStore must deallocate with AppState")
        XCTAssertNil(weakCoreUpgrader, "CoreUpgradeController must deallocate with AppState")
        XCTAssertNil(weakScheduler, "SubscriptionScheduler must deallocate with AppState")
        XCTAssertNil(weakReachability, "NetworkReachabilityMonitor must deallocate with SystemNetworkManager")
    }

    // MARK: - 5. Static Source-Code Architecture Lint (Prevents Future Regression Patterns)

    func testSourceCodeEnforcesMemoryArchitectureInvariants() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let kitDir = repoRoot.appendingPathComponent("Sources/ClashYuerKit", isDirectory: true)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: kitDir.path),
            "Expected Sources/ClashYuerKit at \(kitDir.path)")

        let agentsDoc = repoRoot.appendingPathComponent("AGENTS.md")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: agentsDoc.path),
            "Repository root must maintain AGENTS.md documenting architecture & memory guardrails")

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: kitDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]))

        var swiftFiles: [URL] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            swiftFiles.append(fileURL)
        }
        XCTAssertFalse(swiftFiles.isEmpty)

        for fileURL in swiftFiles {
            let fileName = fileURL.lastPathComponent
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let codeLines =
                source
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")

            // Rule 1: Never use SwiftUI's `.contextMenu` modifier (leaks `ContextMenuResponder <-> AppKitMenuDelegate`).
            // Use `.nativeContextMenu` or `AnchoredMenu` in `WindowControls.swift` instead.
            XCTAssertFalse(
                codeLines.range(of: #"\.contextMenu\s*(\(|\{)"#, options: .regularExpression) != nil,
                "[\(fileName)] Forbidden SwiftUI `.contextMenu` modifier detected; use `.nativeContextMenu` or `AnchoredMenu` instead (see AGENTS.md)."
            )

            // Rule 2: Never instantiate raw `DispatchIO(` outside `MemoryReclamation.swift` (`BoundedStreamIO`).
            if fileName != "MemoryReclamation.swift" {
                XCTAssertFalse(
                    codeLines.contains("DispatchIO("),
                    "[\(fileName)] Raw `DispatchIO(` detected; use `BoundedStreamIO.makeStreamChannel` so `highWater` is explicitly bounded instead of defaulting to 1 MB (see AGENTS.md)."
                )
            }

            // Rule 3: Never instantiate raw `NSPopover()` outside `SwiftUIHostLifecycle.swift` (`ReusablePopoverHostShell`).
            if fileName != "SwiftUIHostLifecycle.swift" {
                XCTAssertFalse(
                    codeLines.contains("NSPopover("),
                    "[\(fileName)] Raw `NSPopover()` detected; use `ReusablePopoverHostShell` to prevent macOS 26 `NSGlassView` surface leaks and offscreen SwiftUI `AttributeGraph` retention (see AGENTS.md)."
                )
            }

            // Rule 4: Never call `setActivationPolicy(` outside `WindowManager` (`FeatureWindowChrome.swift`),
            // `StatusBarController.swift` (.accessory bootstrap), or `ClashYuerAppRunner.swift` (.accessory launch),
            // so `xctest` never enters `.regular` and spams macOS 26 Dock with phantom `exec` icons.
            let allowedPolicyFiles: Set<String> = [
                "FeatureWindowChrome.swift", "StatusBarController.swift", "ClashYuerAppRunner.swift",
            ]
            if !allowedPolicyFiles.contains(fileName) {
                XCTAssertFalse(
                    codeLines.contains("setActivationPolicy("),
                    "[\(fileName)] Direct `setActivationPolicy(` call detected; route activation policy through `WindowManager` so `xctest` never spawns phantom Dock icons (see AGENTS.md)."
                )
            }

            // Rule 5: Keep `ClashYuerKit` internal by default; only `ClashYuerAppRunner.swift` may declare `public`.
            if fileName != "ClashYuerAppRunner.swift" {
                XCTAssertFalse(
                    codeLines.range(of: #"\bpublic\s+"#, options: .regularExpression) != nil,
                    "[\(fileName)] Unexpected `public` declaration in ClashYuerKit; keep internal visibility and synthesized memberwise initializers (see AGENTS.md §2.6)."
                )
            }
        }
    }

    // MARK: - 6. Anti-Bloat File Size, AppState Boundary & Codebase Budget Guardrails

    private static func countAppStateInstanceStoredProperties(in source: String) -> Int {
        guard let classRange = source.range(of: "final class AppState") else { return 0 }
        let tail = source[classRange.upperBound...]
        guard let openBraceIdx = tail.firstIndex(of: "{") else { return 0 }

        var depth = 0
        var i = openBraceIdx
        var currentStmt = ""
        var propBlockBody = ""
        var trackingComputedOrObserverBody = false
        var storedCount = 0

        func classifyTopLevelDeclaration(_ rawDecl: String, braceBody: String?) {
            let trimmed = rawDecl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                !trimmed.contains("static "),
                let kwMatch = trimmed.range(of: #"\b(let|var)\s+[A-Za-z_]"#, options: .regularExpression)
            else { return }
            let prefix = trimmed[..<kwMatch.lowerBound]
            guard
                prefix.range(
                    of: #"\b(func|init|enum|struct|class|typealias)\b"#, options: .regularExpression) == nil
            else { return }
            let isLet = trimmed[kwMatch].hasPrefix("let")
            if isLet {
                storedCount += 1
                return
            }
            if trimmed.contains("=") {
                storedCount += 1
                return
            }
            guard let braceBody else {
                storedCount += 1
                return
            }
            if braceBody.range(of: #"\b(didSet|willSet)\b"#, options: .regularExpression) != nil {
                storedCount += 1
            }
        }

        while i < tail.endIndex {
            let ch = tail[i]
            let nextIdx = tail.index(after: i)
            if ch == "/" && nextIdx < tail.endIndex && tail[nextIdx] == "/" {
                while i < tail.endIndex && tail[i] != "\n" { i = tail.index(after: i) }
                continue
            }
            if ch == "\"" {
                if depth == 1 {
                    currentStmt.append(ch)
                } else if trackingComputedOrObserverBody {
                    propBlockBody.append(ch)
                }
                i = nextIdx
                while i < tail.endIndex {
                    let c = tail[i]
                    if depth == 1 {
                        currentStmt.append(c)
                    } else if trackingComputedOrObserverBody {
                        propBlockBody.append(c)
                    }
                    if c == "\\" {
                        i = tail.index(after: i)
                        if i < tail.endIndex { i = tail.index(after: i) }
                        continue
                    }
                    i = tail.index(after: i)
                    if c == "\"" { break }
                }
                continue
            }
            if ch == "{" {
                if depth == 1 {
                    let header = currentStmt.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isPropHeader =
                        header.range(of: #"\b(let|var)\s+[A-Za-z_]"#, options: .regularExpression) != nil
                        && header.range(
                            of: #"\b(func|init|enum|struct|class)\b"#, options: .regularExpression) == nil
                    trackingComputedOrObserverBody = isPropHeader
                    propBlockBody = ""
                } else if trackingComputedOrObserverBody && depth >= 2 {
                    propBlockBody.append(ch)
                }
                depth += 1
                i = nextIdx
                continue
            }
            if ch == "}" {
                depth -= 1
                if depth == 0 {
                    classifyTopLevelDeclaration(currentStmt, braceBody: nil)
                    break
                }
                if depth == 1 {
                    if trackingComputedOrObserverBody {
                        classifyTopLevelDeclaration(currentStmt, braceBody: propBlockBody)
                        trackingComputedOrObserverBody = false
                        propBlockBody = ""
                    }
                    currentStmt = ""
                } else if trackingComputedOrObserverBody {
                    propBlockBody.append(ch)
                }
                i = nextIdx
                continue
            }
            if depth == 1 {
                if ch == "\n" {
                    let trimmed = currentStmt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !trimmed.hasSuffix(":") && !trimmed.hasSuffix("=")
                        && !trimmed.hasPrefix("@")
                        || (trimmed.contains("let ") || trimmed.contains("var "))
                            && !trimmed.hasSuffix("=")
                    {
                        classifyTopLevelDeclaration(currentStmt, braceBody: nil)
                        currentStmt = ""
                    } else {
                        currentStmt.append(" ")
                    }
                } else {
                    currentStmt.append(ch)
                }
            } else if trackingComputedOrObserverBody && depth >= 2 {
                propBlockBody.append(ch)
            }
            i = nextIdx
        }
        return storedCount
    }

    func testCodebaseFileSizeAndTestDuplicationGuardrails() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let exemptLargeFiles: Set<String> = [
            "YAMLCodec.swift",
            "SystemConfigurationNetworkAdapter.swift",
        ]
        let selfFileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
        let sharedServersURL = repoRoot.appendingPathComponent(
            "Tests/ClashYuerTests/Support/TestServers.swift"
        ).standardizedFileURL
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: sharedServersURL.path),
            "Expected shared test server harness at \(sharedServersURL.path)")

        var sourcesSwiftFileCount = 0
        var sourcesPlusExtensionFileCount = 0
        var sourcesTotalLines = 0
        var testsTotalLines = 0
        var appStateFiles: [(relPath: String, lines: Int)] = []

        for rootName in ["Sources", "Tests"] {
            let dir = repoRoot.appendingPathComponent(rootName, isDirectory: true)
            let enumerator = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]))
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let stdURL = fileURL.standardizedFileURL
                let fileName = stdURL.lastPathComponent
                let relPath = stdURL.path.replacingOccurrences(
                    of: repoRoot.standardizedFileURL.path + "/", with: "")
                let source = try String(contentsOf: stdURL, encoding: .utf8)
                let codeWithoutLineComments =
                    source
                    .components(separatedBy: .newlines)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                let newlineCount = source.utf8.reduce(into: 0) { count, byte in
                    if byte == UInt8(ascii: "\n") { count += 1 }
                }
                let lineCount =
                    source.isEmpty ? 0 : (newlineCount + (source.hasSuffix("\n") ? 0 : 1))

                if !exemptLargeFiles.contains(fileName) {
                    XCTAssertLessThanOrEqual(
                        lineCount,
                        1_000,
                        "[\(relPath)] File has \(lineCount) lines, exceeding the 1,000-line anti-bloat ceiling (see AGENTS.md §2.6)."
                    )
                }

                if rootName == "Sources" {
                    sourcesSwiftFileCount += 1
                    sourcesTotalLines += lineCount
                    if fileName.contains("+") {
                        sourcesPlusExtensionFileCount += 1
                    }
                    if fileName.hasPrefix("AppState") {
                        appStateFiles.append((relPath, lineCount))
                    } else {
                        XCTAssertFalse(
                            codeWithoutLineComments.range(
                                of: #"\bextension\s+AppState\b"#, options: .regularExpression) != nil,
                            "[\(relPath)] Forbidden `extension AppState` outside AppState*.swift; extract a cohesive domain type instead (see AGENTS.md §2.6)."
                        )
                    }
                    if relPath.hasPrefix("Sources/ClashYuerKit/") {
                        XCTAssertFalse(
                            codeWithoutLineComments.contains("nonisolated(unsafe)"),
                            "[\(relPath)] Forbidden `nonisolated(unsafe)` in ClashYuerKit; use `Synchronization.Mutex` or actor isolation instead (see AGENTS.md §2.6)."
                        )
                    }
                    if fileName == "AppState.swift" {
                        let storedProps = Self.countAppStateInstanceStoredProperties(in: source)
                        XCTAssertGreaterThanOrEqual(
                            storedProps, 12,
                            "AppState stored property counter returned unexpectedly low count (\(storedProps)); verify parser."
                        )
                        XCTAssertLessThanOrEqual(
                            storedProps, 25,
                            "[AppState.swift] AppState has \(storedProps) instance stored properties (ceiling <= 25); extract cohesive subcontrollers instead of growing AppState (see AGENTS.md §2.6)."
                        )
                    }
                } else {
                    testsTotalLines += lineCount
                }

                if rootName == "Tests" && stdURL != sharedServersURL && stdURL != selfFileURL {
                    XCTAssertFalse(
                        source.contains("BaseHTTPRequestHandler"),
                        "[\(relPath)] Duplicate Python HTTP mock server detected; reuse `Tests/ClashYuerTests/Support/TestServers.swift` (see AGENTS.md §2.6)."
                    )
                    XCTAssertFalse(
                        source.contains("NWListener("),
                        "[\(relPath)] Duplicate `NWListener` mock server detected; reuse `Tests/ClashYuerTests/Support/TestServers.swift` (see AGENTS.md §2.6)."
                    )
                }
            }
        }

        let appStateTotalLines = appStateFiles.reduce(0) { $0 + $1.lines }
        XCTAssertLessThanOrEqual(
            appStateFiles.count, 3,
            "AppState*.swift spanned \(appStateFiles.count) files (ceiling <= 3): \(appStateFiles.map(\.relPath))"
        )
        XCTAssertLessThanOrEqual(
            appStateTotalLines, 2_200,
            "AppState*.swift totaled \(appStateTotalLines) lines (ceiling <= 2,200); extract independent domain types rather than bloating AppState (see AGENTS.md §2.6)."
        )
        XCTAssertLessThanOrEqual(
            sourcesPlusExtensionFileCount, 3,
            "Sources/ has \(sourcesPlusExtensionFileCount) `*+*.swift` extension files (ceiling <= 3); never dodge per-file ceilings by spawning `+Extension.swift` files (see AGENTS.md §2.6)."
        )
        XCTAssertLessThanOrEqual(
            sourcesSwiftFileCount, 72,
            "Sources/ has \(sourcesSwiftFileCount) Swift files (ceiling <= 72); consolidate cohesive types rather than proliferating files (see AGENTS.md §2.6)."
        )
        XCTAssertLessThanOrEqual(
            sourcesTotalLines, 37_500,
            "Sources/ totaled \(sourcesTotalLines) Swift lines (budget <= 37,500); remove dead/duplicate code before adding volume (see AGENTS.md §2.6)."
        )
        XCTAssertLessThanOrEqual(
            testsTotalLines, 5_500,
            "Tests/ totaled \(testsTotalLines) Swift lines (budget <= 5,500); keep high-SNR tests and shared fixtures (see AGENTS.md §2.6)."
        )
    }
}
