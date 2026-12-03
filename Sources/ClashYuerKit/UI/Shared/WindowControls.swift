import AppKit
import SwiftUI

// MARK: - Unified Adaptive Palette

enum AppTheme {
    static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.44, green: 0.73, blue: 1.0)
            : Color(red: 0.06, green: 0.44, blue: 0.86)
    }

    static func accentFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.17, green: 0.48, blue: 0.88)
            : Color(red: 0.09, green: 0.41, blue: 0.86)
    }

    static func greenFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.14, green: 0.58, blue: 0.34)
            : Color(red: 0.15, green: 0.62, blue: 0.35)
    }

    static func segmentThumbFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.16) : Color(nsColor: .controlBackgroundColor)
    }

    static func segmentThumbBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.18) : Color.primary.opacity(0.08)
    }

    static func hoverRowFill(for scheme: ColorScheme, pressed: Bool) -> Color {
        scheme == .dark
            ? Color.white.opacity(pressed ? 0.14 : 0.08)
            : Color.primary.opacity(pressed ? 0.09 : 0.045)
    }
}

// MARK: - Window Action & Undimmed Plain Button Styles

struct UndimmedPlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

extension ButtonStyle where Self == UndimmedPlainButtonStyle {
    static var undimmedPlain: UndimmedPlainButtonStyle { UndimmedPlainButtonStyle() }
}

@MainActor
struct WindowActionStyle: ButtonStyle {
    var active = false
    var confirmed = false
    var minWidth: CGFloat?
    var height: CGFloat = 28
    var inset: CGFloat = 8
    var restingFill = 0.0
    var foreground: Color = .secondary
    var destructive = false
    var fontSize: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, style: self)
    }

    private struct Face: View {
        let configuration: Configuration
        let style: WindowActionStyle
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            let confirmedColor =
                colorScheme == .dark
                ? Color(red: 0.25, green: 0.85, blue: 0.56)
                : Color(red: 0.11, green: 0.65, blue: 0.33)
            let isConfirmed = enabled && style.confirmed
            let emphasized = enabled && (hovered || configuration.isPressed || style.active || isConfirmed)
            let tint =
                isConfirmed
                ? confirmedColor
                : (style.destructive ? Color.red : AppTheme.accent(for: colorScheme))
            let shape = RoundedRectangle(cornerRadius: 7)
            configuration.label
                .lineLimit(1)
                .font(.system(size: style.fontSize, weight: .medium))
                .foregroundStyle(enabled ? (emphasized ? tint : style.foreground) : .secondary)
                .padding(.horizontal, style.inset)
                .frame(minWidth: style.minWidth, minHeight: style.height)
                .background(
                    emphasized
                        ? tint.opacity(
                            configuration.isPressed ? 0.18 : (style.active || isConfirmed) ? 0.12 : 0.10)
                        : Color.primary.opacity(style.restingFill),
                    in: shape
                )
                .contentShape(shape)
                .focusEffectDisabled()
                .opacity(enabled ? 1 : 0.50)
                .onHover { hovered = $0 }
        }
    }

    static var filter: Self { .init(height: 32, inset: 0, restingFill: 0.045, foreground: .primary) }
    static var section: Self { .init(height: 26, inset: 7, fontSize: 11) }
}

// MARK: - Search, Filter & Icon Controls

@MainActor
struct WindowSearchField: View {
    @Binding var search: String
    var prompt: String
    var clearLabel: String = "Clear"
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $search)
                .suppressSystemTextAssistants()
                .textFieldStyle(.plain)
                .focused($isFocused)
            if !search.isEmpty {
                Button {
                    search = ""
                    isFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(clearLabel)
                .accessibilityLabel(clearLabel)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
    }
}

@MainActor
struct WindowFilterLabel: View {
    let title: String
    var width: CGFloat
    var language: AppLanguage = .simplifiedChinese

    private var localizedWidth: CGFloat {
        guard language == .english else { return width }
        let textWidth = (title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium)
        ]).width
        return min(width + 40, max(width, ceil(textWidth) + 40))
    }

    var body: some View {
        HStack(spacing: 0) {
            Text(title).lineLimit(1)
            Spacer(minLength: 8)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .padding(.horizontal, 10)
        .frame(width: localizedWidth, height: 32)
        .help(title)
    }
}

@MainActor
struct WindowIconButton: View {
    let symbol: String
    let title: String
    var active = false
    var confirmed = false
    var confirmedSymbol = "checkmark"
    var size: CGFloat = 28
    var restingFill = 0.0
    var destructive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: confirmed ? confirmedSymbol : symbol)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(
            WindowActionStyle(
                active: active, confirmed: confirmed, minWidth: size, height: size, inset: 0,
                restingFill: restingFill, destructive: destructive)
        )
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Transient Confirmation Feedback

@Observable
@MainActor
final class TransientFeedback {
    private(set) var isActive = false
    private var resetTask: Task<Void, Never>?

    func trigger(duration: Duration = .milliseconds(1500)) {
        resetTask?.cancel()
        withAnimation(.easeInOut(duration: 0.16)) { isActive = true }
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeInOut(duration: 0.2)) { self.isActive = false }
            self.resetTask = nil
        }
    }

    func cancel() {
        resetTask?.cancel()
        resetTask = nil
        if isActive {
            withAnimation(.easeInOut(duration: 0.18)) { isActive = false }
        }
    }
}

@Observable
@MainActor
final class TransientKeyedFeedback<Key: Hashable> {
    private(set) var activeKeys: Set<Key> = []
    private var resetTasks: [Key: Task<Void, Never>] = [:]

    func isActive(_ key: Key) -> Bool { activeKeys.contains(key) }

    func trigger(_ key: Key, duration: Duration = .milliseconds(1500)) {
        resetTasks[key]?.cancel()
        withAnimation(.easeInOut(duration: 0.16)) { _ = activeKeys.insert(key) }
        resetTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeInOut(duration: 0.2)) { _ = self.activeKeys.remove(key) }
            self.resetTasks.removeValue(forKey: key)
        }
    }

    func cancelAll() {
        for task in resetTasks.values { task.cancel() }
        resetTasks.removeAll()
        if !activeKeys.isEmpty { activeKeys.removeAll() }
    }
}

@MainActor
struct CopyIconButton: View {
    let title: String
    var copiedTitle: String?
    var size: CGFloat = 28
    let onCopy: @MainActor () -> Void
    @State private var feedback = TransientFeedback()

    var body: some View {
        WindowIconButton(
            symbol: "doc.on.doc",
            title: feedback.isActive ? (copiedTitle ?? title) : title,
            confirmed: feedback.isActive,
            size: size
        ) {
            onCopy()
            feedback.trigger()
        }
        .onDisappear { feedback.cancel() }
    }
}

// MARK: - Anchored Native Menu

enum NativeMenuEntry {
    case action(
        _ title: String,
        symbol: String? = nil,
        selected: Bool = false,
        enabled: Bool = true,
        action: @MainActor () -> Void)
    case separator

    @MainActor
    static func buildMenu(from entries: [NativeMenuEntry], appearance: NSAppearance?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = appearance ?? NSApp.effectiveAppearance
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .action(let title, let symbol, let selected, let enabled, let handler):
                let item = ContextMenuBuilder.item(title, action: handler)
                item.isEnabled = enabled
                item.state = selected ? .on : .off
                if let symbol {
                    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                }
                menu.addItem(item)
            }
        }
        return menu
    }
}

@MainActor
struct AnchoredMenu<Label: View>: View {
    let entries: () -> [NativeMenuEntry]
    @ViewBuilder let label: () -> Label
    @State private var anchorBox = MenuAnchorBox()

    var body: some View {
        Button {
            anchorBox.present(entries())
        } label: {
            label()
        }
        .background(MenuAnchorRepresentable(box: anchorBox))
    }
}

extension View {
    /// Attaches a leak-free AppKit right-click / Control-click `NSMenu` without instantiating
    /// SwiftUI's `ContextMenuResponder`.
    @MainActor
    func nativeContextMenu(_ entries: @escaping @MainActor () -> [NativeMenuEntry]) -> some View {
        overlay(NativeContextMenuRepresentable(entries: entries))
    }

    @MainActor
    func localErrorAlert(state: AppState, presentedError: Binding<String?>) -> some View {
        let dismissAction: @MainActor () -> Void = {
            let dismissed = presentedError.wrappedValue
            presentedError.wrappedValue = nil
            if state.lastError == dismissed { state.lastError = nil }
        }
        return alert(
            state.tr("操作失败", "Error"),
            isPresented: Binding(
                get: { presentedError.wrappedValue != nil },
                set: { if !$0 { dismissAction() } })
        ) {
            Button(state.tr("复制错误", "Copy Error")) {
                if let msg = presentedError.wrappedValue {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(msg, forType: .string)
                }
                dismissAction()
            }
            Button(state.tr("确认", "OK"), role: .cancel, action: dismissAction)
        } message: {
            Text(presentedError.wrappedValue ?? "")
        }
    }
}

private struct NativeContextMenuRepresentable: NSViewRepresentable {
    let entries: @MainActor () -> [NativeMenuEntry]

    func makeNSView(context: Context) -> NativeContextMenuNSView {
        let view = NativeContextMenuNSView()
        view.entriesProvider = entries
        return view
    }

    func updateNSView(_ nsView: NativeContextMenuNSView, context: Context) {
        nsView.entriesProvider = entries
    }

    static func dismantleNSView(_ nsView: NativeContextMenuNSView, coordinator: ()) {
        nsView.entriesProvider = nil
    }
}

@MainActor
private final class NativeContextMenuNSView: NSView {
    var entriesProvider: (@MainActor () -> [NativeMenuEntry])?
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview != nil ? convert(point, from: superview) : point
        guard bounds.contains(local),
            let event = NSApp.currentEvent,
            event.window == nil || event.window === window
        else { return nil }
        let isSecondaryClick =
            event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        return isSecondaryClick ? self : nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let entries = entriesProvider?(), !entries.isEmpty else { return nil }
        return NativeMenuEntry.buildMenu(from: entries, appearance: window?.effectiveAppearance)
    }
}

@MainActor
private final class MenuAnchorBox {
    weak var anchor: NSView?
    weak var activeMenu: NSMenu?

    func present(_ entries: [NativeMenuEntry]) {
        guard let anchor, anchor.window?.isVisible == true, !entries.isEmpty,
            !anchor.visibleRect.intersection(anchor.bounds).isEmpty
        else { return }
        anchor.layoutSubtreeIfNeeded()

        let menu = NativeMenuEntry.buildMenu(from: entries, appearance: anchor.window?.effectiveAppearance)
        menu.minimumWidth = anchor.bounds.width
        activeMenu = menu
        let point = NSPoint(
            x: anchor.bounds.minX,
            y: anchor.isFlipped ? anchor.bounds.maxY + 4 : anchor.bounds.minY - 4)
        _ = menu.popUp(positioning: nil, at: point, in: anchor)
        activeMenu = nil
    }

    func cancelActiveMenu() {
        activeMenu?.cancelTracking()
        activeMenu = nil
    }
}

private struct MenuAnchorRepresentable: NSViewRepresentable {
    let box: MenuAnchorBox

    func makeNSView(context: Context) -> MenuAnchorNSView {
        let view = MenuAnchorNSView()
        view.box = box
        box.anchor = view
        return view
    }

    func updateNSView(_ view: MenuAnchorNSView, context: Context) {
        view.box = box
        box.anchor = view
    }

    static func dismantleNSView(_ view: MenuAnchorNSView, coordinator: ()) {
        view.box?.cancelActiveMenu()
        if view.box?.anchor === view { view.box?.anchor = nil }
        view.box = nil
    }
}

private final class MenuAnchorNSView: NSView {
    weak var box: MenuAnchorBox?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow !== window { box?.cancelActiveMenu() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { box?.anchor = self }
    }
}

@MainActor
struct WindowSelectionMenu<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]
    let title: String
    let width: CGFloat
    var language: AppLanguage = .simplifiedChinese
    var counts: (() -> [Value: Int])?

    var body: some View {
        let current = options.first { $0.0 == selection }?.1 ?? title
        AnchoredMenu {
            let resolvedCounts = counts?()
            return options.map { value, name in
                let caption = resolvedCounts.map { "\(name)  ·  \($0[value, default: 0])" } ?? name
                return .action(caption, selected: value == selection) { selection = value }
            }
        } label: {
            WindowFilterLabel(title: current, width: width, language: language)
        }
        .buttonStyle(WindowActionStyle.filter)
        .accessibilityLabel(title)
        .accessibilityValue(current)
    }
}

// MARK: - Window List Layout & Shared List Chrome

enum WindowListLayout {
    static let edge: CGFloat = 18
    static let tableInset: CGFloat = 18
}

enum WindowColumnAlignment {
    case leading, trailing
    var swiftUI: Alignment { self == .leading ? .leading : .trailing }
}

struct WindowColumns {
    struct Column {
        let title: String?
        let width: CGFloat?
        let alignment: WindowColumnAlignment

        init(_ title: String?, _ width: CGFloat? = nil, _ alignment: WindowColumnAlignment = .leading) {
            self.title = title
            self.width = width
            self.alignment = alignment
        }
    }

    let columns: [Column]
    let gap: CGFloat
    let headerHeight: CGFloat

    static func routing(language: AppLanguage) -> Self {
        Self(
            columns: [
                .init("#", 34, .trailing),
                .init(L10n.tr(language, "类型", "Type"), 147),
                .init(L10n.tr(language, "匹配内容", "Match")),
                .init(L10n.tr(language, "出站策略", "Policy"), 112),
            ],
            gap: 14, headerHeight: 28)
    }

    static func connections(language: AppLanguage) -> Self {
        Self(
            columns: [
                .init(L10n.tr(language, "目标", "Target")),
                .init(L10n.tr(language, "链路", "Route"), 130),
                .init(L10n.tr(language, "上传", "Upload"), 96, .trailing),
                .init(L10n.tr(language, "下载", "Download"), 96, .trailing),
                .init(L10n.tr(language, "时长", "Duration"), 64, .trailing),
                .init(nil, 26),
            ],
            gap: 16, headerHeight: 28)
    }

    static func logs(language: AppLanguage) -> Self {
        Self(
            columns: [
                .init(L10n.tr(language, "时间", "Time"), 88),
                .init(L10n.tr(language, "来源", "Source"), 58),
                .init(L10n.tr(language, "级别", "Level"), 48),
                .init(L10n.tr(language, "消息", "Message")),
            ],
            gap: 14, headerHeight: 26)
    }
}

extension View {
    @ViewBuilder
    func windowColumn(_ column: WindowColumns.Column) -> some View {
        if let width = column.width {
            frame(width: width, alignment: column.alignment.swiftUI)
        } else {
            frame(maxWidth: .infinity, alignment: column.alignment.swiftUI)
        }
    }
}

@MainActor
struct WindowFilterBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) { content() }
            .padding(.horizontal, WindowListLayout.edge)
            .padding(.vertical, 8)
    }
}

@MainActor
struct WindowColumnsHeader: View {
    let layout: WindowColumns
    var background: Color = Color(nsColor: .controlBackgroundColor)

    var body: some View {
        HStack(spacing: layout.gap) {
            ForEach(layout.columns.indices, id: \.self) { index in
                let column = layout.columns[index]
                Group {
                    if let title = column.title {
                        Text(title).lineLimit(1)
                    } else {
                        Color.clear.accessibilityHidden(true)
                    }
                }
                .windowColumn(column)
            }
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, WindowListLayout.tableInset)
        .frame(height: layout.headerHeight)
        .background(background)
    }
}

@MainActor
struct WindowListFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack {
            content()
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, WindowListLayout.edge)
        .frame(height: 28)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

@MainActor
struct WindowListEmpty: View {
    let title: String
    var detail: String? = nil

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
