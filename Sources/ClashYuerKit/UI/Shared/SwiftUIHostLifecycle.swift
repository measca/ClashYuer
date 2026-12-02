import AppKit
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
            createdPop.behavior = .applicationDefined
            createdPop.animates = false
            popover = createdPop
            pop = createdPop
        }

        let host = NSHostingController(rootView: AnyView(content))
        host.sceneBridgingOptions = []
        host.sizingOptions = [.preferredContentSize]

        pop.delegate = delegate
        pop.appearance = appearance
        host.view.appearance = appearance
        pop.contentViewController = host
        hostingController = host

        let fitted = host.sizeThatFits(in: NSSize(width: width, height: maxMeasureHeight))
        let initialSize = NSSize(width: width, height: max(minHeight, ceil(fitted.height)))
        host.view.frame = NSRect(origin: .zero, size: initialSize)
        host.view.layoutSubtreeIfNeeded()
        host.view.displayIfNeeded()
        pop.contentSize = initialSize

        pop.show(relativeTo: positioningRect, of: anchorView, preferredEdge: preferredEdge)
        popoverWindowRef = host.view.window
        activePopoverWindow?.appearance = appearance
        activePopoverWindow?.makeKey()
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
