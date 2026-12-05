import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI
import XCTest

@testable import ClashYuerKit

@Observable
@MainActor
private final class PresentationDriver {
    var isPresented = false
}

/// Framework-level memory & UI hosting lifecycle guardrails.
///
/// These tests enforce real ARC object deallocation (`weak == nil`), bounded `phys_footprint` across
/// repeated UI open/close cycles, and static source-code invariants so future changes cannot silently
/// reintroduce offscreen SwiftUI `AttributeGraph` retention, `ContextMenuResponder` retain cycles,
/// `NSGlassView` surface leaks, or 1 MB default `DispatchIO` buffers.
final class MemoryLifecycleGuardrailTests: XCTestCase {
    private final class LifetimeCanary {}

    @MainActor
    func testFailedIconCacheEvictsOldestWithinTTL() {
        var failures: [String: ContinuousClock.Instant] = [:]
        let start = ContinuousClock.now
        for index in 0...64 {
            GroupIconCache.recordFailure(for: String(index), at: start + .seconds(index), in: &failures)
            XCTAssertLessThanOrEqual(failures.count, 64)
        }
        XCTAssertNil(failures["0"])
        XCTAssertNotNil(failures["64"])
        GroupIconCache.recordFailure(for: "64", at: start + .seconds(65), in: &failures)
        XCTAssertEqual(failures.count, 64)
    }

    @MainActor
    private struct AnchoredCanaryHostView: View {
        @Bindable var driver: PresentationDriver
        let state: AppState
        let tracker: DismantleTracker

        var body: some View {
            AnchoredPopoverButton(
                width: 240,
                isPresented: $driver.isPresented,
                helpText: "Help",
                accessibilityLabelText: "Help"
            ) { isShown in
                Text(isShown ? "Open" : "Closed")
                    .frame(width: 48, height: 24)
            } content: {
                tracker.makeContent(state: state)
            }
        }
    }

    @MainActor
    private final class DismantleTracker {
        var dismantledCount = 0
        weak var mountedNSView: NSView?
        weak var hoverPayload: LifetimeCanary?
        weak var stateCanary: LifetimeCanary?

        func makeContent(state: AppState) -> CanaryHostedView {
            let payload = LifetimeCanary()
            hoverPayload = payload
            return CanaryHostedView(state: state, hoverPayload: payload, tracker: self)
        }

        func assertMounted(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNotNil(mountedNSView, file: file, line: line)
            XCTAssertNotNil(hoverPayload, file: file, line: line)
            XCTAssertNotNil(stateCanary, file: file, line: line)
        }

        func assertReleased(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertGreaterThanOrEqual(dismantledCount, 1, file: file, line: line)
            XCTAssertNil(mountedNSView, file: file, line: line)
            XCTAssertNil(hoverPayload, file: file, line: line)
            XCTAssertNil(stateCanary, file: file, line: line)
        }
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
                tracker.stateCanary = stateCanary
            }
        }
    }

    private final class NoopPopoverDelegate: NSObject, NSPopoverDelegate {}

    @MainActor
    private func withMainAutoreleasePool(_ body: @MainActor () -> Void) {
        autoreleasepool { MainActor.assumeIsolated { body() } }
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
        let state = AppState(storage: makeTempStorage())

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

        func present(appearance: NSAppearance.Name) {
            withMainAutoreleasePool {
                shell.present(
                    content: tracker.makeContent(state: state),
                    width: 240,
                    minHeight: 80,
                    maxMeasureHeight: 400,
                    appearance: .init(named: appearance),
                    delegate: delegate,
                    relativeTo: anchorView.bounds,
                    of: anchorView,
                    preferredEdge: .minY)
            }
        }
        present(appearance: .aqua)
        drainMainRunLoop()

        XCTAssertTrue(shell.isShown)
        XCTAssertTrue(shell.isContentMounted)
        tracker.assertMounted()
        let firstPopoverID = try XCTUnwrap(shell.activePopoverIdentifier)

        // Close popover in the exact production order: order out first, then unmount offscreen.
        withMainAutoreleasePool {
            shell.performCloseIfShown()
            shell.unmountContent()
        }
        drainMainRunLoop(iterations: 10)

        XCTAssertFalse(shell.isShown)
        XCTAssertFalse(shell.isContentMounted)
        tracker.assertReleased()

        // Reopening must reuse the exact same NSPopover instance (preventing macOS 26 NSGlassView leaks).
        present(appearance: .darkAqua)
        drainMainRunLoop(iterations: 4)
        XCTAssertEqual(
            shell.activePopoverIdentifier,
            firstPopoverID,
            "ReusablePopoverHostShell must preserve the single NSPopover shell across open/close cycles")
    }

    @MainActor
    func testAnchoredPopoverButtonReusesShellAndDeallocatesContentOnClose() throws {
        _ = NSApplication.shared
        let state = AppState(storage: makeTempStorage())
        let driver = PresentationDriver()
        let tracker = DismantleTracker()

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 140, y: 420, width: 120, height: 48),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        hostWindow.isReleasedWhenClosed = false
        defer {
            AuxiliaryPopoverController.shared.destroy()
            SwiftUIHostLifecycle.tearDownWindowContent(of: hostWindow)
            hostWindow.orderOut(nil)
            hostWindow.close()
        }

        withMainAutoreleasePool {
            let root = AnchoredCanaryHostView(driver: driver, state: state, tracker: tracker)
            let hostView = NSHostingView(rootView: AnyView(root))
            hostWindow.contentView = hostView
            hostView.layoutSubtreeIfNeeded()
            hostWindow.orderFrontRegardless()
        }
        drainMainRunLoop()

        withMainAutoreleasePool { driver.isPresented = true }
        drainMainRunLoop(iterations: 8)

        XCTAssertTrue(AuxiliaryPopoverController.shared.isShownForTesting)
        XCTAssertTrue(AuxiliaryPopoverController.shared.isContentMountedForTesting)
        tracker.assertMounted()
        let firstShellID = try XCTUnwrap(
            AuxiliaryPopoverController.shared.activePopoverIdentifierForTesting)

        withMainAutoreleasePool { driver.isPresented = false }
        drainMainRunLoop(iterations: 10)

        XCTAssertFalse(AuxiliaryPopoverController.shared.isShownForTesting)
        XCTAssertFalse(AuxiliaryPopoverController.shared.isContentMountedForTesting)
        tracker.assertReleased()

        withMainAutoreleasePool { driver.isPresented = true }
        drainMainRunLoop(iterations: 6)
        XCTAssertEqual(
            AuxiliaryPopoverController.shared.activePopoverIdentifierForTesting,
            firstShellID,
            "AuxiliaryPopoverController must reuse a single NSPopover shell (zero macOS 26 IOSurface leaks)")

        // Tearing down the parent window while open must automatically close & unmount the auxiliary popover.
        withMainAutoreleasePool { SwiftUIHostLifecycle.tearDownWindowContent(of: hostWindow) }
        drainMainRunLoop(iterations: 8)
        XCTAssertFalse(AuxiliaryPopoverController.shared.isShownForTesting)
        XCTAssertFalse(AuxiliaryPopoverController.shared.isContentMountedForTesting)
        tracker.assertReleased()
    }

    // MARK: - 2. Real StatusBarController NodesPanelView Unmount & MemoryReclamation Integration

    @MainActor
    func testRealStatusBarPopoverKeepsGroupsThroughRefreshAndReleasesContentOnClose() async throws {
        _ = NSApplication.shared
        let state = AppState(storage: makeTempStorage())
        let sub = Subscription(name: "Sub", kind: .remote)
        let installation = CoreInstallation(version: "test", binaryPath: "", sha256: "")
        state.subscriptions = [sub]
        state.selectedSubscriptionID = sub.id
        state.installations = [installation]
        state.selectedInstallationID = installation.id
        state.coreState = .starting
        let groups = (1...6).map { ProxyGroup(name: "Proxy \($0)", type: "Selector", nodes: []) }
        state.proxySession.groups = groups
        let statusBar = StatusBarController(state: state, windows: WindowManager(state: state), onQuit: {})
        statusBar.install()
        defer { statusBar.shutdown() }

        try await waitUntil(
            (statusBar.statusButtonWindowFrame?.minY ?? 0) > 100, attempts: 20, intervalMS: 40)

        let reliefBefore = MemoryReclamation.shared.reliefInvocationCountForTesting
        var observedPopoverCloseHook = false
        MemoryReclamation.shared.register(id: "TestProbe") { trigger in
            if trigger == .popoverClosed {
                observedPopoverCloseHook = true
            }
        }
        defer { MemoryReclamation.shared.unregister(id: "TestProbe") }

        weak var weakHostedPopoverView: NSView?
        withMainAutoreleasePool { statusBar.togglePopover() }
        try await waitUntil(statusBar.isPopoverShown, attempts: 20, intervalMS: 20)
        drainMainRunLoop()
        withMainAutoreleasePool { weakHostedPopoverView = statusBar.activePopoverHostedViewForTesting }
        XCTAssertNotNil(weakHostedPopoverView)
        XCTAssertTrue(statusBar.sidePanelController.hasLiveSubscriptionAnchorForTesting)

        let height = try XCTUnwrap(statusBar.activePopoverWindowFrame?.height)
        let waveformSamples: [TrafficSample] = [
            .zero,
            TrafficSample(uploadBytesPerSec: 4096, downloadBytesPerSec: 65_536),
            TrafficSample(uploadBytesPerSec: 32_768, downloadBytesPerSec: 8192),
        ]
        for sample in waveformSamples {
            state.telemetry.ingestTrafficSample(sample)
            drainMainRunLoop(iterations: 2)
        }
        XCTAssertEqual(state.telemetry.trafficHistory.suffix(waveformSamples.count), waveformSamples[...])

        state.refreshingSubscriptionIDs.insert(sub.id)
        state.handleCoreStateChange(.starting)
        drainMainRunLoop()
        XCTAssertTrue(state.proxySession.groups.isEmpty)
        XCTAssertEqual(statusBar.activePopoverWindowFrame?.height, height)
        state.proxySession.groups = Array(groups.dropLast())
        state.refreshingSubscriptionIDs.remove(sub.id)
        try await waitUntil(
            (statusBar.activePopoverWindowFrame?.height ?? height) < height, attempts: 20, intervalMS: 20)

        withMainAutoreleasePool { statusBar.closePopover() }
        await Task.yield()
        drainMainRunLoop(iterations: 12)

        XCTAssertFalse(statusBar.isPopoverShown)
        XCTAssertTrue(state.proxySession.groups.isEmpty)
        XCTAssertTrue(observedPopoverCloseHook)
        XCTAssertNil(weakHostedPopoverView)
        XCTAssertFalse(statusBar.sidePanelController.hasLiveSubscriptionAnchorForTesting)

        // Coalesced zone relief fires asynchronously after ~250ms idle delay.
        try await assertEventually(
            MemoryReclamation.shared.reliefInvocationCountForTesting > reliefBefore, attempts: 20,
            intervalMS: 30)
    }

    // MARK: - 3. FeatureWindow Deterministic Content Teardown & Full Window Lifecycle

    @MainActor
    func testFeatureWindowsDeterministicallyTearDownHostedSwiftUIViewsOnClose() async throws {
        _ = NSApplication.shared
        let state = AppState(storage: makeTempStorage())

        // Direct test of SwiftUIHostLifecycle.tearDownWindowContent even while NSWindow remains retained.
        let retainedWindow = FeatureWindow(specification: .core)
        let tracker = DismantleTracker()

        withMainAutoreleasePool {
            let view = tracker.makeContent(state: state)
            let host = NSHostingView(rootView: AnyView(view))
            retainedWindow.contentView = host
            host.layoutSubtreeIfNeeded()
            retainedWindow.displayIfNeeded()
        }
        drainMainRunLoop()
        tracker.assertMounted()

        withMainAutoreleasePool {
            SwiftUIHostLifecycle.tearDownWindowContent(of: retainedWindow)
        }
        drainMainRunLoop(iterations: 10)

        tracker.assertReleased()

        // Verify all 6 FeatureWindowKinds deallocate controller + window + host view on closeAll().
        let wm = WindowManager(state: state)
        var weakControllers: [FeatureWindowKind: () -> FeatureWindowController?] = [:]
        var weakWindows: [FeatureWindowKind: () -> NSWindow?] = [:]

        withMainAutoreleasePool {
            for kind in FeatureWindowKind.allCases {
                wm.show(kind)
                weak let ctrl = wm.activeController(for: kind)
                weak let win = ctrl?.window
                weakControllers[kind] = { ctrl }
                weakWindows[kind] = { win }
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

        withMainAutoreleasePool { wm.closeAll() }
        // Let AppKit and MainActor process queued close callbacks before checking ARC.
        try await waitUntil(
            FeatureWindowKind.allCases.allSatisfy {
                weakControllers[$0]?() == nil && weakWindows[$0]?() == nil
            },
            attempts: 50, intervalMS: 10)

        XCTAssertTrue(sawAllWindowsClosedEvent)
        for kind in FeatureWindowKind.allCases {
            XCTAssertNil(weakControllers[kind]?(), "\(kind.rawValue) controller survived close")
            XCTAssertNil(weakWindows[kind]?(), "\(kind.rawValue) window survived close")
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

        let state = AppState(storage: makeTempStorage())
        try await state.addLocalSubscription(
            name: "FootprintSub", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        let heavyNodes = (1...80).map {
            ProxyNode(name: "🇭🇰 Node-\($0)", type: "Shadowsocks", alive: true, delayMs: 30 + $0)
        }

        let wm = WindowManager(state: state)
        let statusBar = StatusBarController(state: state, windows: wm, onQuit: {})
        statusBar.install()
        defer { statusBar.shutdown() }

        try await waitUntil(
            (statusBar.statusButtonWindowFrame?.minY ?? 0) > 100, attempts: 20, intervalMS: 40)

        // Warm up one cycle so one-time AppKit/SwiftUI framework caches settle before baseline measurement.
        func showGroup(_ name: String) {
            state.proxySession.groups = [
                ProxyGroup(name: name, type: "Selector", selected: heavyNodes[0].name, nodes: heavyNodes)
            ]
            statusBar.togglePopover()
        }
        showGroup("🚀 Select")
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
            withMainAutoreleasePool { showGroup("🚀 Select-\(cycle)") }
            try await Task.sleep(for: .milliseconds(25))
            withMainAutoreleasePool {
                statusBar.closePopover()
                wm.show(cycle.isMultiple(of: 2) ? .routing : .connections)
                drainMainRunLoop(iterations: 2)
                wm.closeAll()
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

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFiles(in directory: URL) throws -> [URL] {
        let files = try XCTUnwrap(
            FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]))
        return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    private func removingLineComments(from source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    }

    func testSourceCodeEnforcesMemoryArchitectureInvariants() throws {
        let files = try swiftFiles(in: repoRoot.appendingPathComponent("Sources/ClashYuerKit"))
        XCTAssertFalse(files.isEmpty)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("AGENTS.md").path))
        let restrictions: [(pattern: String, exceptions: Set<String>, reason: String)] = [
            (#"\.contextMenu\s*(\(|\{)"#, [], "Use nativeContextMenu or AnchoredMenu"),
            (#"DispatchIO\("#, ["MemoryReclamation.swift"], "Use BoundedStreamIO.makeStreamChannel"),
            (#"NSPopover\("#, ["SwiftUIHostLifecycle.swift"], "Use ReusablePopoverHostShell"),
            (#"\.popover\s*\("#, [], "Use AnchoredPopoverButton or AuxiliaryPopoverController"),
            (
                #"setActivationPolicy\("#,
                ["FeatureWindowChrome.swift", "StatusBarController.swift", "ClashYuerAppRunner.swift"],
                "Route policy changes through WindowManager"
            ),
            (#"\bpublic\s+"#, ["ClashYuerAppRunner.swift"], "Keep ClashYuerKit declarations internal"),
        ]
        for file in files {
            let code = removingLineComments(from: try String(contentsOf: file, encoding: .utf8))
            for rule in restrictions where !rule.exceptions.contains(file.lastPathComponent) {
                XCTAssertNil(
                    code.range(of: rule.pattern, options: .regularExpression),
                    "\(file.lastPathComponent): \(rule.reason)")
            }
        }
    }

    // MARK: - 6. Anti-Bloat File Size, AppState Boundary & Codebase Budget Guardrails

    @MainActor
    func testCodebaseFileSizeAndTestDuplicationGuardrails() throws {
        let state = AppState(storage: makeTempStorage())
        let storedProps = Mirror(reflecting: state).children.filter { $0.label != "_$observationRegistrar" }
            .count
        XCTAssertGreaterThanOrEqual(storedProps, 12)
        XCTAssertLessThanOrEqual(storedProps, 25, "Extract cohesive AppState subcontrollers (AGENTS.md §2.6)")

        let sources = try swiftFiles(in: repoRoot.appendingPathComponent("Sources"))
        let tests = try swiftFiles(in: repoRoot.appendingPathComponent("Tests"))
        let sharedServers = repoRoot.appendingPathComponent("Tests/ClashYuerTests/Support/TestServers.swift")
            .standardizedFileURL
        let thisTest = URL(fileURLWithPath: #filePath).standardizedFileURL
        XCTAssertTrue(tests.contains { $0.standardizedFileURL == sharedServers })
        let appStateFiles = sources.filter { $0.lastPathComponent.hasPrefix("AppState") }
        let exemptLargeFiles = ["YAMLCodec.swift", "SystemConfigurationNetworkAdapter.swift"]
        var lineCounts: [URL: Int] = [:]
        for file in sources + tests {
            let source = try String(contentsOf: file, encoding: .utf8)
            let newlines = source.utf8.count { $0 == UInt8(ascii: "\n") }
            let lines = newlines + (source.isEmpty || source.utf8.last == UInt8(ascii: "\n") ? 0 : 1)
            lineCounts[file] = lines
            if !exemptLargeFiles.contains(file.lastPathComponent) {
                XCTAssertLessThanOrEqual(lines, 1_000, file.path)
            }
            if sources.contains(file) {
                let code = removingLineComments(from: source)
                if !appStateFiles.contains(file) {
                    XCTAssertNil(
                        code.range(of: #"\bextension\s+AppState\b"#, options: .regularExpression), file.path)
                }
                if file.pathComponents.contains("ClashYuerKit") {
                    XCTAssertFalse(code.contains("nonisolated(unsafe)"), file.path)
                }
            } else if file.standardizedFileURL != sharedServers && file.standardizedFileURL != thisTest {
                for pattern in ["BaseHTTPRequestHandler", "NWListener("] {
                    XCTAssertFalse(
                        source.contains(pattern),
                        "\(file.lastPathComponent): Move shared servers to TestServers.swift")
                }
            }
        }

        func totalLines(_ files: [URL]) -> Int { files.reduce(0) { $0 + lineCounts[$1, default: 0] } }
        XCTAssertLessThanOrEqual(appStateFiles.count, 3, "AppState*.swift files")
        XCTAssertLessThanOrEqual(totalLines(appStateFiles), 2_300, "AppState*.swift lines")
        XCTAssertLessThanOrEqual(
            sources.filter { $0.lastPathComponent.contains("+") }.count, 3, "Sources/*+*.swift files")
        XCTAssertLessThanOrEqual(sources.count, 75, "Sources Swift files")
        XCTAssertLessThanOrEqual(totalLines(sources), 38_800, "Sources Swift lines")
        XCTAssertLessThanOrEqual(totalLines(tests), 5_800, "Tests Swift lines")
    }
}
