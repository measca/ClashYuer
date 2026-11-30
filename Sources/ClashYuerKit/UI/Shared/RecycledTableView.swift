import AppKit
import SwiftUI

// MARK: - AppKit NSTableView Row-Recycling Adapter (`[3.1]`, `[2.15c]`)

@MainActor
final class ContextMenuTableView: NSTableView {
    var menuProvider: ((Int) -> NSMenu?)?
    var onRowPrimaryClick: ((Int) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let r = row(at: pt)
        guard r >= 0 else { return nil }
        return menuProvider?(r)
    }

    static func isInteractiveSubcontrol(_ hit: NSView?, inside cell: NSView) -> Bool {
        var current = hit
        while let view = current, view !== cell {
            if view is NSButton || view is NSPopUpButton || view is NSSegmentedControl
                || view is NSSwitch || view is NSSlider
            {
                return true
            }
            if let textField = view as? NSTextField, textField.isEditable || textField.isSelectable {
                return true
            }
            current = view.superview
        }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let r = row(at: pt)
        if r >= 0, let cell = view(atColumn: 0, row: r, makeIfNecessary: false) {
            let localPt = cell.convert(pt, from: self)
            if Self.isInteractiveSubcontrol(cell.hitTest(localPt), inside: cell) {
                super.mouseDown(with: event)
                return
            }
        }
        let isPrimaryUnmodifiedClick =
            event.type == .leftMouseDown
            && event.buttonNumber == 0
            && !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.control)
        super.mouseDown(with: event)
        guard isPrimaryUnmodifiedClick, r >= 0, event.clickCount == 1, onRowPrimaryClick != nil else {
            return
        }
        if let endEvent = window?.currentEvent,
            endEvent.type == .leftMouseUp,
            endEvent.window === window
        {
            let upRow = row(at: convert(endEvent.locationInWindow, from: nil))
            guard upRow == r else { return }
        }
        onRowPrimaryClick?(r)
    }
}

@MainActor
struct RecycledTableView<Item>: NSViewRepresentable {
    let items: [Item]
    let reloadToken: Int
    var fixedRowHeight: CGFloat? = 30
    var measureHeight: (@MainActor (Item, CGFloat) -> CGFloat)? = nil
    var cellIdentifier: (@MainActor (Item) -> NSUserInterfaceItemIdentifier)
    var makeCell: (@MainActor (NSUserInterfaceItemIdentifier) -> NSView)
    var configureCell: (@MainActor (NSView, Item, Int) -> Void)
    var contextMenu: (@MainActor (Item, Int) -> NSMenu?)? = nil
    var onRowClick: (@MainActor (Item, Int) -> Void)? = nil
    var followsBottom: Bool = false
    var scrollToBottomToken: UInt64 = 0
    var onUserScrolledAwayFromBottom: (@MainActor () -> Void)? = nil
    var visibleTickToken: Int = 0
    var updateVisibleCellOnTick: (@MainActor (NSView, Item, Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let tableView = ContextMenuTableView()
        tableView.headerView = nil
        tableView.style = .plain
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.usesAutomaticRowHeights = false
        if let fixedRowHeight {
            tableView.rowHeight = fixedRowHeight
        }

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MainColumn"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let coordinator = context.coordinator
        tableView.delegate = coordinator
        tableView.dataSource = coordinator
        tableView.menuProvider = { [weak coordinator] row in
            guard let coordinator, row >= 0, row < coordinator.parent.items.count else { return nil }
            return coordinator.parent.contextMenu?(coordinator.parent.items[row], row)
        }
        tableView.onRowPrimaryClick = { [weak coordinator] row in
            guard let coordinator, row >= 0, row < coordinator.parent.items.count else { return }
            coordinator.parent.onRowClick?(coordinator.parent.items[row], row)
        }

        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        if measureHeight != nil && scrollView.contentSize.width <= 0 && items.count > 64 {
            coordinator.needsDeferredInitialReload = true
        } else {
            tableView.reloadData()
            if followsBottom && !items.isEmpty {
                coordinator.scrollToBottomProgrammatically()
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let prevReloadToken = coordinator.lastReloadToken
        let prevCount = coordinator.lastItemCount
        let prevFollowsBottom = coordinator.lastFollowsBottom
        let prevScrollToken = coordinator.lastScrollToBottomToken
        let prevTick = coordinator.lastVisibleTickToken

        coordinator.parent = self
        coordinator.lastReloadToken = reloadToken
        coordinator.lastItemCount = items.count
        coordinator.lastFollowsBottom = followsBottom
        coordinator.lastScrollToBottomToken = scrollToBottomToken
        coordinator.lastVisibleTickToken = visibleTickToken

        guard let tableView = coordinator.tableView else { return }
        if let fixedRowHeight, tableView.rowHeight != fixedRowHeight {
            tableView.rowHeight = fixedRowHeight
        }

        if coordinator.needsDeferredInitialReload && scrollView.contentSize.width <= 0 && measureHeight != nil
            && items.count > 64
        {
            return
        }

        let dataChanged =
            coordinator.needsDeferredInitialReload
            || (prevReloadToken != reloadToken)
            || (prevCount != items.count)
        coordinator.needsDeferredInitialReload = false
        if dataChanged {
            coordinator.beginProgrammaticReload()
            tableView.reloadData()
            coordinator.endProgrammaticReload()
            if followsBottom && !items.isEmpty {
                coordinator.scrollToBottomProgrammatically()
            }
        } else if followsBottom && (!prevFollowsBottom || prevScrollToken != scrollToBottomToken),
            !items.isEmpty
        {
            coordinator.scrollToBottomProgrammatically()
        } else if prevTick != visibleTickToken, let updater = updateVisibleCellOnTick {
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 {
                let upper = min(items.count, visible.location + visible.length)
                for row in max(0, visible.location)..<upper {
                    if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) {
                        updater(cell, items[row], row)
                    }
                }
            }
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: RecycledTableView
        weak var scrollView: NSScrollView?
        weak var tableView: ContextMenuTableView?
        var lastReloadToken: Int
        var lastItemCount: Int
        var lastFollowsBottom: Bool
        var lastScrollToBottomToken: UInt64
        var lastVisibleTickToken: Int
        var needsDeferredInitialReload = false
        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?
        private var lastMeasuredWidth: CGFloat = 0
        private var programmaticDepth = 0
        private var lastClipOriginY: CGFloat = 0

        init(_ parent: RecycledTableView) {
            self.parent = parent
            self.lastReloadToken = parent.reloadToken
            self.lastItemCount = parent.items.count
            self.lastFollowsBottom = parent.followsBottom
            self.lastScrollToBottomToken = parent.scrollToBottomToken
            self.lastVisibleTickToken = parent.visibleTickToken
        }

        func beginProgrammaticReload() { programmaticDepth += 1 }
        func endProgrammaticReload() { programmaticDepth = max(0, programmaticDepth - 1) }

        func attach(scrollView: NSScrollView, tableView: ContextMenuTableView) {
            self.scrollView = scrollView
            self.tableView = tableView
            scrollView.postsFrameChangedNotifications = true

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleClipBoundsChanged()
                }
            }

            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScrollFrameChanged()
                }
            }
        }

        func detach() {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
                self.frameObserver = nil
            }
            tableView?.delegate = nil
            tableView?.dataSource = nil
            tableView?.menuProvider = nil
            tableView?.onRowPrimaryClick = nil
        }

        func scrollToBottomProgrammatically() {
            guard let tableView, parent.items.count > 0 else { return }
            programmaticDepth += 1
            defer {
                programmaticDepth = max(0, programmaticDepth - 1)
                if let clip = scrollView?.contentView {
                    lastClipOriginY = clip.bounds.origin.y
                }
            }
            tableView.scrollRowToVisible(parent.items.count - 1)
        }

        private func handleClipBoundsChanged() {
            guard let clip = scrollView?.contentView, let doc = scrollView?.documentView else { return }
            let currentY = clip.bounds.origin.y
            let movedUpward = currentY < lastClipOriginY - 1.0
            lastClipOriginY = currentY
            guard programmaticDepth == 0, parent.followsBottom else { return }
            let maxScrollY = max(0, doc.bounds.height - clip.bounds.height)
            if movedUpward && currentY < maxScrollY - 12 {
                parent.onUserScrolledAwayFromBottom?()
            }
        }

        private func handleScrollFrameChanged() {
            guard let scrollView, let tableView else { return }
            let width = scrollView.contentSize.width
            if let col = tableView.tableColumns.first, abs(col.width - width) > 0.5, width > 0 {
                col.width = width
            }
            if needsDeferredInitialReload, width > 0 {
                needsDeferredInitialReload = false
                lastMeasuredWidth = width
                programmaticDepth += 1
                tableView.reloadData()
                programmaticDepth = max(0, programmaticDepth - 1)
                if parent.followsBottom && !parent.items.isEmpty {
                    scrollToBottomProgrammatically()
                }
                return
            }
            guard parent.measureHeight != nil, abs(width - lastMeasuredWidth) > 1.0, width > 0 else { return }
            lastMeasuredWidth = width
            if parent.items.count > 0 {
                programmaticDepth += 1
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<parent.items.count))
                programmaticDepth = max(0, programmaticDepth - 1)
                if parent.followsBottom {
                    scrollToBottomProgrammatically()
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.items.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if let measure = parent.measureHeight, row >= 0, row < parent.items.count {
                let width = max(240, scrollView?.contentSize.width ?? tableView.bounds.width)
                return max(24, measure(parent.items[row], width))
            }
            return parent.fixedRowHeight ?? 30
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < parent.items.count else { return nil }
            let item = parent.items[row]
            let id = parent.cellIdentifier(item)
            let cell =
                tableView.makeView(withIdentifier: id, owner: nil)
                ?? {
                    let created = parent.makeCell(id)
                    created.identifier = id
                    return created
                }()
            parent.configureCell(cell, item, row)
            return cell
        }
    }
}

@MainActor
final class MenuBlockTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(_ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: NSMenuItem) {
        handler()
    }
}

@MainActor
enum ContextMenuBuilder {
    static func item(_ title: String, action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let menuItem = NSMenuItem(
            title: title, action: #selector(MenuBlockTarget.invoke(_:)), keyEquivalent: "")
        let target = MenuBlockTarget(action)
        menuItem.target = target
        menuItem.representedObject = target
        return menuItem
    }
}
