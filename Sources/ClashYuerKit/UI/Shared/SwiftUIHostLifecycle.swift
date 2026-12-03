import AppKit
import Observation
import SwiftUI

/// Framework-level AppKit + SwiftUI hosting lifecycle helpers that guarantee deterministic
/// `AttributeGraph`, `ViewResponder` closure, and `@Observable` (`ObservationRegistrar`) teardown.
///
/// Why this exists:
/// 1. On macOS 26 (Tahoe), destroying and recreating `NSPopover` on every click leaks orphaned
///    `NSGlassView` / `RenderBox` `IOSurface` buffers — so a single `NSPopover` shell must be reused.
/// 2. Conversely, keeping a live `NSHostingController` attached to an ordered-out `_NSPopoverWindow`
///    (even after replacing `rootView` with `EmptyView` / `Color.clear`) retains SwiftUI's
///    `TooltipBridge`, `HoverResponder` closures, `@State` boxes, `DisplayList.ViewUpdater.ViewCache`,
///    and `AppState._$observationRegistrar` entries while hidden.
/// 3. `ReusablePopoverHostShell` solves both invariants simultaneously: it reuses a single `NSPopover`
///    instance across the app's lifetime, swaps `contentViewController` to a 1x1 AppKit-only
///    placeholder `NSViewController` after `performClose(nil)`, and releases the `NSHostingController`
///    completely so ARC tears down 100% of the SwiftUI graph on close.
@MainActor
enum SwiftUIHostLifecycle {
    /// Synchronously unmounts the SwiftUI view hierarchy inside an `AnyView`-backed `NSHostingView`
    /// before detaching it from an `NSWindow`, ensuring `NSViewRepresentable.dismantleNSView`,
    /// `FocusState` / `UndoManager`, and `@Observable` tracking tear down immediately.
    static func tearDownWindowContent(of window: NSWindow) {
        window.makeFirstResponder(nil)
        if let host = window.contentView as? NSHostingView<AnyView> {
            host.rootView = AnyView(EmptyView())
            _ = host.fittingSize
            host.layoutSubtreeIfNeeded()
        }
        window.contentView = nil
    }
}

@MainActor
private final class InertPopoverPlaceholderController: NSViewController {
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// Reusable single-instance `NSPopover` shell that prevents macOS 26 `NSGlassView` surface leaks
/// across open/close cycles while releasing its `NSHostingController` completely on close.
@MainActor
final class ReusablePopoverHostShell<Content: View> {
    private var popover: NSPopover?
    private var hostingController: NSHostingController<AnyView>?
    private lazy var inertPlaceholder = InertPopoverPlaceholderController()
    private weak var popoverWindowRef: NSWindow?
    private var lastWidth: CGFloat = 0
    private var lastMinHeight: CGFloat = 0
    private var lastMaxMeasureHeight: CGFloat = 0

    var isShown: Bool { popover?.isShown == true }
    var isContentMounted: Bool { hostingController != nil }
    var activePopoverWindow: NSWindow? { hostingController?.view.window ?? popoverWindowRef }
    var activePopoverWindowFrame: NSRect? { activePopoverWindow?.frame }
    var activePopoverIdentifier: ObjectIdentifier? { popover.map(ObjectIdentifier.init) }
    internal var activeHostedViewForTesting: NSView? { hostingController?.view }

    func syncAppearance(_ appearance: NSAppearance?) {
        popover?.appearance = appearance
        hostingController?.view.appearance = appearance
        activePopoverWindow?.appearance = appearance
    }

    /// Mounts `content` in a fresh `NSHostingController`, measures its fitted height for `width`,
    /// and presents the reused `NSPopover` anchored to `anchorView`.
    func present(
        content: Content,
        width: CGFloat,
        minHeight: CGFloat,
        maxMeasureHeight: CGFloat,
        appearance: NSAppearance?,
        behavior: NSPopover.Behavior = .applicationDefined,
        delegate: NSPopoverDelegate,
        relativeTo positioningRect: NSRect,
        of anchorView: NSView,
        preferredEdge: NSRectEdge
    ) {
        let pop: NSPopover
        if let existingPop = popover {
            pop = existingPop
        } else {
            let createdPop = NSPopover()
            createdPop.animates = false
            popover = createdPop
            pop = createdPop
        }
        pop.behavior = behavior

        let host = NSHostingController(rootView: AnyView(content))
        host.sceneBridgingOptions = []
        host.sizingOptions = [.preferredContentSize]

        pop.delegate = delegate
        pop.appearance = appearance
        host.view.appearance = appearance
        pop.contentViewController = host
        hostingController = host

        lastWidth = width
        lastMinHeight = minHeight
        lastMaxMeasureHeight = maxMeasureHeight

        let fitted = host.sizeThatFits(in: NSSize(width: width, height: maxMeasureHeight))
        let initialSize = NSSize(width: width, height: max(minHeight, ceil(fitted.height)))
        host.view.frame = NSRect(origin: .zero, size: initialSize)
        host.view.layoutSubtreeIfNeeded()
        host.view.displayIfNeeded()
        pop.contentSize = initialSize

        pop.show(relativeTo: positioningRect, of: anchorView, preferredEdge: preferredEdge)
        popoverWindowRef = host.view.window
        activePopoverWindow?.appearance = appearance
        if behavior == .applicationDefined {
            activePopoverWindow?.makeKey()
        }
    }

    /// Reconciles `popover.contentSize` with the mounted SwiftUI `rootView`'s latest fitted height
    /// (e.g. after asynchronous proxy-group hydration completes on an already-shown popover).
    func refreshContentSize() {
        guard let pop = popover, pop.isShown, let host = hostingController, lastWidth > 0 else { return }
        let fitted = host.sizeThatFits(in: NSSize(width: lastWidth, height: lastMaxMeasureHeight))
        let nextSize = NSSize(width: lastWidth, height: max(lastMinHeight, ceil(fitted.height)))
        if pop.contentSize != nextSize {
            pop.contentSize = nextSize
        }
    }

    /// Orders out the popover if currently shown without destroying the reusable shell.
    func performCloseIfShown() {
        if let popover, popover.isShown {
            popover.performClose(nil)
        }
    }

    /// Unmounts the SwiftUI `rootView` (cancelling child `.task` modifiers and firing `dismantleNSView`),
    /// detaches `NSHostingController` from `_NSPopoverWindow`, and replaces `contentViewController`
    /// with a reusable 1x1 AppKit-only placeholder so ARC destroys 100% of the SwiftUI `ViewGraph`,
    /// `NSHostingView`, responder closures, `@State`, and `@Observable` registrations.
    func unmountContent() {
        guard let host = hostingController else { return }
        autoreleasepool {
            let popWindow = host.view.window ?? popoverWindowRef
            popWindow?.makeFirstResponder(nil)
            if popWindow?.initialFirstResponder != nil {
                popWindow?.initialFirstResponder = nil
            }
            host.rootView = AnyView(EmptyView())
            _ = host.sizeThatFits(in: .zero)
            host.view.layoutSubtreeIfNeeded()
            host.view.removeFromSuperview()
            if let pop = popover {
                pop.contentViewController = inertPlaceholder
            }
        }
        hostingController = nil
        lastWidth = 0
        lastMinHeight = 0
        lastMaxMeasureHeight = 0
    }

    /// Completely tears down and releases the `NSPopover` and `NSHostingController` on app shutdown.
    func destroy() {
        performCloseIfShown()
        unmountContent()
        if let pop = popover {
            let popWindow = popoverWindowRef ?? pop.contentViewController?.view.window
            popWindow?.animationBehavior = .none
            popWindow?.orderOut(nil)
            pop.contentViewController = nil
            pop.delegate = nil
        }
        popoverWindowRef = nil
        hostingController = nil
        popover = nil
    }
}

// MARK: - Zero-Leak Shared Auxiliary Popover & AnchoredPopoverButton

@Observable
@MainActor
final class PopoverAnchorBox {
    var isShown = false
    @ObservationIgnored weak var anchorView: NSView?
}

/// Shared single-instance auxiliary `NSPopover` controller for inline help/validation bubbles,
/// eliminating SwiftUI `.popover(isPresented:)` per-click `IOSurface` leaks on macOS 26.
@MainActor
final class AuxiliaryPopoverController: NSObject, NSPopoverDelegate {
    static let shared = AuxiliaryPopoverController()

    private let shell = ReusablePopoverHostShell<AnyView>()
    private weak var activeBox: PopoverAnchorBox?
    private weak var suppressedBox: PopoverAnchorBox?
    private var suppressedAt: ContinuousClock.Instant?
    private var isClosingExplicitly = false

    internal var isShownForTesting: Bool { shell.isShown }
    internal var isContentMountedForTesting: Bool { shell.isContentMounted }
    internal var activePopoverIdentifierForTesting: ObjectIdentifier? { shell.activePopoverIdentifier }

    override private init() {
        super.init()
        MemoryReclamation.shared.register(id: "AuxiliaryPopoverController") { [weak self] trigger in
            guard let self else { return }
            switch trigger {
            case .popoverClosed, .windowClosed:
                self.close()
            case .coreStopped:
                break
            case .shutdown:
                self.destroy()
            }
        }
    }

    func present<Content: View>(
        for box: PopoverAnchorBox,
        width: CGFloat,
        preferredEdge: Edge,
        content: Content
    ) {
        guard let anchor = box.anchorView,
            anchor.window?.isVisible == true,
            !anchor.visibleRect.intersection(anchor.bounds).isEmpty
        else {
            if box.isShown { box.isShown = false }
            return
        }
        if activeBox != nil || shell.isShown || shell.isContentMounted {
            close()
        }
        let nsEdge: NSRectEdge =
            switch preferredEdge {
            case .bottom: anchor.isFlipped ? .maxY : .minY
            case .top: anchor.isFlipped ? .minY : .maxY
            case .leading: .minX
            case .trailing: .maxX
            }
        activeBox = box
        box.isShown = true
        shell.present(
            content: AnyView(content),
            width: width,
            minHeight: 36,
            maxMeasureHeight: 420,
            appearance: anchor.window?.appearance,
            behavior: .transient,
            delegate: self,
            relativeTo: anchor.bounds,
            of: anchor,
            preferredEdge: nsEdge)
    }

    func toggle<Content: View>(
        for box: PopoverAnchorBox,
        width: CGFloat,
        preferredEdge: Edge,
        content: () -> Content
    ) {
        if let sup = suppressedBox, let at = suppressedAt {
            suppressedBox = nil
            suppressedAt = nil
            if sup === box && at.duration(to: .now) < .milliseconds(400) {
                return
            }
        }
        if activeBox === box && shell.isShown {
            close()
        } else {
            present(for: box, width: width, preferredEdge: preferredEdge, content: content())
        }
    }

    func close() {
        isClosingExplicitly = true
        defer { isClosingExplicitly = false }
        let prev = activeBox
        activeBox = nil
        shell.performCloseIfShown()
        shell.unmountContent()
        if prev?.isShown == true { prev?.isShown = false }
    }

    func closeIfOwned(by box: PopoverAnchorBox) {
        if activeBox === box { close() }
    }

    func destroy() {
        isClosingExplicitly = true
        defer { isClosingExplicitly = false }
        let prev = activeBox
        activeBox = nil
        suppressedBox = nil
        suppressedAt = nil
        shell.destroy()
        if prev?.isShown == true { prev?.isShown = false }
    }

    func popoverDidClose(_ notification: Notification) {
        if !isClosingExplicitly,
            let box = activeBox,
            let anchor = box.anchorView,
            let win = anchor.window
        {
            let screenRect = win.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            if screenRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) {
                suppressedBox = box
                suppressedAt = .now
            }
        }
        let prev = activeBox
        activeBox = nil
        shell.unmountContent()
        if prev?.isShown == true { prev?.isShown = false }
    }
}

@MainActor
struct AnchoredPopoverButton<Label: View, PopoverContent: View>: View {
    let width: CGFloat
    var preferredEdge: Edge = .bottom
    var isPresented: Binding<Bool>? = nil
    var helpText: String? = nil
    var accessibilityLabelText: String? = nil
    @ViewBuilder let label: (_ isShown: Bool) -> Label
    @ViewBuilder let content: () -> PopoverContent
    @State private var anchorBox = PopoverAnchorBox()

    @ViewBuilder
    private var coreButton: some View {
        let base = Button {
            AuxiliaryPopoverController.shared.toggle(
                for: anchorBox, width: width, preferredEdge: preferredEdge, content: content)
        } label: {
            label(anchorBox.isShown)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(helpText ?? "")
        .background(PopoverAnchorRepresentable(box: anchorBox))

        if let accessibilityLabelText {
            base.accessibilityLabel(accessibilityLabelText)
        } else {
            base
        }
    }

    var body: some View {
        coreButton
            .onAppear {
                if isPresented?.wrappedValue == true && !anchorBox.isShown {
                    DispatchQueue.main.async {
                        if isPresented?.wrappedValue == true && !anchorBox.isShown {
                            AuxiliaryPopoverController.shared.present(
                                for: anchorBox, width: width, preferredEdge: preferredEdge,
                                content: content())
                        }
                    }
                }
            }
            .onChange(of: anchorBox.isShown) { _, shown in
                if let isPresented, isPresented.wrappedValue != shown {
                    isPresented.wrappedValue = shown
                }
            }
            .onChange(of: isPresented?.wrappedValue) { _, wantShown in
                guard let wantShown else { return }
                if wantShown && !anchorBox.isShown {
                    AuxiliaryPopoverController.shared.present(
                        for: anchorBox, width: width, preferredEdge: preferredEdge, content: content())
                } else if !wantShown && anchorBox.isShown {
                    AuxiliaryPopoverController.shared.closeIfOwned(by: anchorBox)
                }
            }
    }
}

private struct PopoverAnchorRepresentable: NSViewRepresentable {
    let box: PopoverAnchorBox

    func makeNSView(context: Context) -> PopoverAnchorNSView {
        let view = PopoverAnchorNSView()
        view.box = box
        box.anchorView = view
        return view
    }

    func updateNSView(_ view: PopoverAnchorNSView, context: Context) {
        view.box = box
        box.anchorView = view
    }

    static func dismantleNSView(_ view: PopoverAnchorNSView, coordinator: ()) {
        if let box = view.box {
            AuxiliaryPopoverController.shared.closeIfOwned(by: box)
            if box.anchorView === view { box.anchorView = nil }
        }
        view.box = nil
    }
}

private final class PopoverAnchorNSView: NSView {
    weak var box: PopoverAnchorBox?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow !== window, let box {
            AuxiliaryPopoverController.shared.closeIfOwned(by: box)
        }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { box?.anchorView = self }
    }
}
