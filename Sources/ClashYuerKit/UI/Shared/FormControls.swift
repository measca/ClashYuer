import AppKit
import ImageIO
import SwiftUI
import Synchronization

// MARK: - Settings Form Metrics & Row Style

extension NSTextContentType {
    /// Inert non-nil content type so AppKit's `NSAutoFillHeuristicController` skips OTP, Password,
    /// Contact, and Credit-Card heuristic probing and never spawns a transient blank `SPRoundedWindow`.
    static let inertConfigurationInput = NSTextContentType(rawValue: "clashyuer.input")
}

extension View {
    func suppressSystemTextAssistants() -> some View {
        self
            .textContentType(.inertConfigurationInput)
            .autocorrectionDisabled()
            .writingToolsBehavior(.disabled)
    }
}

enum NativeTextInputSanitizer {
    private static let didRegisterDefaults: Void = {
        UserDefaults.standard.register(defaults: [
            "NSAutoFillHeuristicsEnabled": false,
            "NSAutoFillPanelEnabled": false,
        ])
    }()

    static func registerProcessDefaults() {
        _ = didRegisterDefaults
    }

    @MainActor
    static func sanitize(_ responder: NSResponder?) {
        _ = didRegisterDefaults
        if let field = responder as? NSTextField {
            sanitizeTextField(field)
        } else if let tv = responder as? NSTextView {
            if let ownerField = tv.delegate as? NSTextField {
                sanitizeTextField(ownerField)
            }
            tv.isAutomaticTextCompletionEnabled = false
            tv.writingToolsBehavior = .none
            if tv.contentType == nil {
                tv.contentType = .inertConfigurationInput
            }
        }
    }

    @MainActor
    static func sanitizeTextField(_ field: NSTextField) {
        field.isAutomaticTextCompletionEnabled = false
        if #available(macOS 15.2, *) {
            field.allowsWritingTools = false
        }
        if #available(macOS 15.4, *) {
            field.allowsWritingToolsAffordance = false
        }
        if field.contentType == nil {
            field.contentType = .inertConfigurationInput
        }
    }
}

enum SettingsFormMetrics {
    static let rowContentHeight: CGFloat = 20
    static let catalogRowHeight: CGFloat = 38
    static let sidebarWidth: CGFloat = 180
    static let titleInset: CGFloat = 30
}

enum NativeSheetGeometry {
    static let connectionDetail = CGSize(width: 520, height: 510)
    static let subscriptionDetail = CGSize(width: 420, height: 480)
    static let overrideEditor = CGSize(width: 560, height: 440)
    static let catalogDetail = CGSize(width: 530, height: 430)
    static let importWidth: CGFloat = 410
    static let newYAMLWidth: CGFloat = 420
}

@MainActor
struct SettingsActionRowStyle: ButtonStyle {
    var first = false
    var last = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, first: first, last: last)
    }

    private struct Face: View {
        let configuration: Configuration
        let first: Bool
        let last: Bool
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: first ? 10 : 0,
                bottomLeadingRadius: last ? 10 : 0,
                bottomTrailingRadius: last ? 10 : 0,
                topTrailingRadius: first ? 10 : 0)
            let pressed = enabled && configuration.isPressed
            let hot = enabled && (hovered || pressed)
            configuration.label
                .foregroundStyle(enabled ? .primary : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(
                    hot ? AppTheme.hoverRowFill(for: colorScheme, pressed: pressed) : .clear,
                    in: shape
                )
                .contentShape(shape)
                .opacity(enabled ? 1 : 0.48)
                .onHover { hovered = $0 }
                .focusEffectDisabled()
                .padding(.horizontal, -10)
                .padding(.vertical, -10)
        }
    }
}

// MARK: - Sheet Footer

@MainActor
struct SheetActionFooter<Actions: View>: View {
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 8) {
            actions()
        }
        .controlSize(.regular)
        .padding(.horizontal, 24)
        .padding(.top, 4)
        .padding(.bottom, 24)
    }
}

@MainActor
struct SheetCancelButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .keyboardShortcut(.cancelAction)
    }
}

// MARK: - Validated Integer Field & Listener Port Row

@MainActor
struct ValidatedIntTextField: View {
    let title: String
    var labelsHidden: Bool = false
    @Binding var value: Int
    let range: ClosedRange<Int>
    var isEnabled: Bool = true
    var hasExternalError: Bool = false
    var width: CGFloat? = nil
    var rawText: Binding<String?>? = nil
    let errorMessage: (ClosedRange<Int>) -> String
    var onErrorChange: ((String?) -> Void)? = nil

    @State private var text: String

    init(
        title: String,
        labelsHidden: Bool = false,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        isEnabled: Bool = true,
        hasExternalError: Bool = false,
        width: CGFloat? = nil,
        rawText: Binding<String?>? = nil,
        errorMessage: @escaping (ClosedRange<Int>) -> String,
        onErrorChange: ((String?) -> Void)? = nil
    ) {
        self.title = title
        self.labelsHidden = labelsHidden
        self._value = value
        self.range = range
        self.isEnabled = isEnabled
        self.hasExternalError = hasExternalError
        self.width = width
        self.rawText = rawText
        self.errorMessage = errorMessage
        self.onErrorChange = onErrorChange
        self._text = State(initialValue: rawText?.wrappedValue ?? String(value.wrappedValue))
    }

    private var parsedValidValue: Int? {
        guard let num = Int(text.trimmingCharacters(in: .whitespaces)), range.contains(num) else {
            return nil
        }
        return num
    }

    private var isInvalid: Bool {
        isEnabled && parsedValidValue == nil
    }

    private var currentError: String? {
        isInvalid ? errorMessage(range) : nil
    }

    var body: some View {
        let base = TextField(title, text: $text)
            .suppressSystemTextAssistants()
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(
                !isEnabled
                    ? Color.secondary
                    : (isInvalid || hasExternalError)
                        ? Color.red
                        : Color.primary
            )
            .disabled(!isEnabled)
            .onAppear {
                if let storedRaw = rawText?.wrappedValue {
                    text = storedRaw
                } else {
                    text = String(value)
                }
                onErrorChange?(currentError)
            }
            .onChange(of: value) { _, newValue in
                if rawText?.wrappedValue == nil,
                    Int(text.trimmingCharacters(in: .whitespaces)) != newValue
                {
                    text = String(newValue)
                }
                onErrorChange?(currentError)
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    if parsedValidValue != value {
                        text = String(value)
                    }
                    rawText?.wrappedValue = nil
                }
                onErrorChange?(currentError)
            }
            .onChange(of: range) { _, _ in
                if let valid = parsedValidValue {
                    if value != valid { value = valid }
                    rawText?.wrappedValue = nil
                } else if isEnabled {
                    rawText?.wrappedValue = text
                }
                onErrorChange?(currentError)
            }
            .onChange(of: text) { _, _ in
                if let valid = parsedValidValue {
                    if value != valid { value = valid }
                    rawText?.wrappedValue = nil
                } else if isEnabled {
                    rawText?.wrappedValue = text
                }
                onErrorChange?(currentError)
            }

        if labelsHidden {
            if let width {
                base.labelsHidden().frame(width: width)
            } else {
                base.labelsHidden()
            }
        } else if let width {
            base.frame(width: width)
        } else {
            base
        }
    }
}

@MainActor
struct ListenerPortRow: View {
    let title: String
    @Binding var port: ListenerPort
    var language: AppLanguage = .simplifiedChinese
    var hasConflict = false
    var rawText: Binding<String?>? = nil
    var onErrorChange: ((String?) -> Void)? = nil

    var body: some View {
        let en = language == .english
        HStack(spacing: 10) {
            Text(title)
            Spacer(minLength: 12)
            ValidatedIntTextField(
                title: en ? "Port" : "端口",
                labelsHidden: true,
                value: $port.number,
                range: 1...65535,
                isEnabled: port.enabled,
                hasExternalError: hasConflict,
                width: 70,
                rawText: rawText,
                errorMessage: { _ in en ? "Port must be 1–65535" : "端口范围需为 1–65535" },
                onErrorChange: onErrorChange)
            Toggle(title, isOn: $port.enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
        }
        .font(.system(size: 13))
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }
}

// MARK: - GEO Address Row (Expandable + Single-Line Scrollable NSTextField)

@MainActor
struct GEOAddressRow: View {
    let title: String
    @Binding var url: URL
    var first = false
    var last = false
    var language: AppLanguage = .simplifiedChinese
    var rawText: Binding<String?>? = nil
    var onErrorChange: ((String?) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var text: String
    @State private var expanded = false
    @FocusState private var focused: Bool

    init(
        title: String,
        url: Binding<URL>,
        first: Bool = false,
        last: Bool = false,
        language: AppLanguage = .simplifiedChinese,
        rawText: Binding<String?>? = nil,
        onErrorChange: ((String?) -> Void)? = nil
    ) {
        self.title = title
        self._url = url
        self.first = first
        self.last = last
        self.language = language
        self.rawText = rawText
        self.onErrorChange = onErrorChange
        self._text = State(initialValue: rawText?.wrappedValue ?? url.wrappedValue.absoluteString)
    }

    static func validatedHTTPURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty,
            let resolved = components.url
        else { return nil }
        return resolved
    }

    private var parsedURL: URL? {
        Self.validatedHTTPURL(text)
    }

    private var isInvalid: Bool {
        parsedURL == nil
    }

    private var currentError: String? {
        guard isInvalid else { return nil }
        return language == .english
            ? "Must be a valid http:// or https:// URL"
            : "需为有效的 http:// 或 https:// 地址"
    }

    private var summaryText: String {
        if let parsed = parsedURL {
            let component = parsed.lastPathComponent
            if !component.isEmpty && component != "/" {
                return component
            }
            if let host = parsed.host, !host.isEmpty {
                return host
            }
        }
        return language == .english ? "Custom URL" : "自定义地址"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(verbatim: title).font(.system(size: 13))
                    Spacer(minLength: 8)
                    Text(summaryText)
                        .font(.system(size: 11))
                        .foregroundStyle(isInvalid ? Color.red : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
            }
            .buttonStyle(SettingsActionRowStyle(first: first, last: last && !expanded))

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(language == .english ? "Resource URL" : "资源地址")
                        .font(.system(size: 10))
                        .foregroundStyle(isInvalid ? Color.red : Color.secondary)
                    TextField("", text: $text, prompt: Text("https://"))
                        .suppressSystemTextAssistants()
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .focused($focused)
                        .accessibilityLabel(title)
                        .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(
                            Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 6).strokeBorder(
                                isInvalid
                                    ? Color.red
                                    : (focused
                                        ? AppTheme.accent(for: colorScheme) : Color.primary.opacity(0.10)),
                                lineWidth: (focused || isInvalid) ? 1.5 : 1)
                        }
                }
                .padding(.top, 12)
                .padding(.bottom, 6)
            }
        }
        .onAppear {
            if let storedRaw = rawText?.wrappedValue {
                text = storedRaw
            } else {
                text = url.absoluteString
            }
            onErrorChange?(currentError)
        }
        .onChange(of: expanded) { _, isExpanded in
            if !isExpanded {
                focused = false
            }
        }
        .onChange(of: url) { _, newURL in
            if rawText?.wrappedValue == nil, parsedURL != newURL {
                text = newURL.absoluteString
            }
            onErrorChange?(currentError)
        }
        .onChange(of: text) { _, _ in
            if let valid = parsedURL {
                if url != valid { url = valid }
                rawText?.wrappedValue = nil
            } else {
                rawText?.wrappedValue = text
            }
            onErrorChange?(currentError)
        }
    }
}

// MARK: - Live Reorder Engine (Fixed-Slot 1:1 Cursor Lock + Zero-Flash Settle Handoff)

@Observable
@MainActor
final class LiveListReorderController<ItemID: Hashable> {
    private(set) var draggingID: ItemID?
    private(set) var isSettling = false
    private(set) var originIndex: Int = 0
    private(set) var targetIndex: Int = 0
    private(set) var dragTranslationY: CGFloat = 0

    @ObservationIgnored private var dragSessionBaseOrder: [ItemID] = []
    @ObservationIgnored private var pendingApply: (([ItemID]) -> Void)?
    private var committedOrder: [ItemID]?
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    /// Keeps `ForEach` slots stationary during drag/settle so the dragged row never fights a layout swap,
    /// and bridges `committedOrder` across the 1-frame parent `@Binding` propagation gap on release.
    func renderOrder(fallback: [ItemID]) -> [ItemID] {
        if draggingID != nil, !dragSessionBaseOrder.isEmpty {
            return dragSessionBaseOrder
        }
        if let committedOrder,
            committedOrder.count == fallback.count,
            Set(committedOrder) == Set(fallback)
        {
            return committedOrder
        }
        return fallback
    }

    func offsetY(forIndex index: Int, id: ItemID, rowPitch: CGFloat) -> CGFloat {
        guard let draggingID else { return 0 }
        let pitch = max(24, rowPitch)
        if id == draggingID {
            return dragTranslationY
        }
        if originIndex < targetIndex, (originIndex + 1...targetIndex).contains(index) {
            return -pitch
        }
        if originIndex > targetIndex, (targetIndex...originIndex - 1).contains(index) {
            return pitch
        }
        return 0
    }

    func visualSlot(forIndex index: Int, id: ItemID) -> Int {
        guard let draggingID else { return index }
        if id == draggingID {
            return targetIndex
        }
        if originIndex < targetIndex, (originIndex + 1...targetIndex).contains(index) {
            return index - 1
        }
        if originIndex > targetIndex, (targetIndex...originIndex - 1).contains(index) {
            return index + 1
        }
        return index
    }

    func updateDrag(
        id: ItemID,
        translationY: CGFloat,
        rowPitch: CGFloat,
        baseOrder: () -> [ItemID]
    ) {
        if isSettling {
            finalizeSettleImmediately()
        }
        let pitch = max(24, rowPitch)
        if draggingID == nil {
            let order = committedOrder ?? baseOrder()
            guard order.count > 1, let idx = order.firstIndex(of: id) else { return }
            dragSessionBaseOrder = order
            draggingID = id
            originIndex = idx
            targetIndex = idx
            dragTranslationY = 0
        }
        guard draggingID == id else { return }
        let count = dragSessionBaseOrder.count
        guard count > 1 else { return }

        let minOffset = -CGFloat(originIndex) * pitch
        let maxOffset = CGFloat(count - 1 - originIndex) * pitch
        let clampedY: CGFloat
        if translationY < minOffset {
            clampedY = minOffset + max(-6, (translationY - minOffset) * 0.25)
        } else if translationY > maxOffset {
            clampedY = maxOffset + min(6, (translationY - maxOffset) * 0.25)
        } else {
            clampedY = translationY
        }

        var noAnim = Transaction(animation: nil)
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            dragTranslationY = clampedY
        }

        let rawSlot = originIndex + Int((clampedY / pitch).rounded())
        let nextTarget = min(count - 1, max(0, rawSlot))
        if nextTarget != targetIndex {
            withAnimation(.snappy(duration: 0.20, extraBounce: 0)) {
                targetIndex = nextTarget
            }
        }
    }

    func endDrag(rowPitch: CGFloat, apply: @escaping ([ItemID]) -> Void) {
        guard draggingID != nil, !isSettling else { return }
        let pitch = max(24, rowPitch)
        let settledY = CGFloat(targetIndex - originIndex) * pitch
        pendingApply = apply
        isSettling = true

        withAnimation(.snappy(duration: 0.14, extraBounce: 0)) {
            dragTranslationY = settledY
        }

        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.isSettling else { return }
            self.finalizeSettleImmediately()
        }
    }

    func finalizeSettleImmediately() {
        settleTask?.cancel()
        settleTask = nil
        guard draggingID != nil else {
            isSettling = false
            pendingApply = nil
            return
        }
        var reordered = dragSessionBaseOrder
        let didMove =
            originIndex != targetIndex
            && reordered.indices.contains(originIndex)
            && reordered.indices.contains(targetIndex)
        if didMove {
            let item = reordered.remove(at: originIndex)
            reordered.insert(item, at: targetIndex)
        }
        let callback = pendingApply
        pendingApply = nil

        var noAnim = Transaction(animation: nil)
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            if didMove {
                committedOrder = reordered
            }
            draggingID = nil
            isSettling = false
            originIndex = 0
            targetIndex = 0
            dragTranslationY = 0
            dragSessionBaseOrder = []
            if didMove {
                callback?(reordered)
            }
        }

        if didMove {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.draggingID == nil else { return }
                var clearTx = Transaction(animation: nil)
                clearTx.disablesAnimations = true
                withTransaction(clearTx) {
                    self.committedOrder = nil
                }
            }
        }
    }

    func cancelIfAborted() {
        guard draggingID != nil, !isSettling else { return }
        pendingApply = nil
        isSettling = true
        withAnimation(.snappy(duration: 0.14, extraBounce: 0)) {
            targetIndex = originIndex
            dragTranslationY = 0
        }
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.isSettling else { return }
            self.finalizeSettleImmediately()
        }
    }
}

/// Marks the hosting sheet `NSWindow` with `isDocumentEdited` when unsaved edits exist (`[2.19]`).
@MainActor
struct SheetUnsavedChangesTracker: NSViewRepresentable {
    let hasUnsavedChanges: Bool

    func makeNSView(context: Context) -> NSView {
        let view = SheetEditedProbeView()
        view.hasUnsaved = hasUnsavedChanges
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? SheetEditedProbeView else { return }
        view.hasUnsaved = hasUnsavedChanges
        view.syncWindow()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        nsView.window?.isDocumentEdited = false
    }

    @MainActor
    private final class SheetEditedProbeView: NSView {
        var hasUnsaved = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncWindow()
        }

        func syncWindow() {
            guard let win = window, win.sheetParent != nil else { return }
            if win.isDocumentEdited != hasUnsaved {
                win.isDocumentEdited = hasUnsaved
            }
        }
    }
}

// MARK: - Address List Editor (Synchronous Save Commit + Live Reorder + Confirm Delete)

@MainActor
final class AddressInputCommitCoordinator {
    private var handlers: [UUID: @MainActor () -> Void] = [:]

    func register(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        handlers[id] = handler
        return id
    }

    func unregister(_ id: UUID?) {
        guard let id else { return }
        handlers.removeValue(forKey: id)
    }

    func commitAll() {
        for handler in Array(handlers.values) {
            handler()
        }
    }
}

private struct AddressInputCommitCoordinatorKey: EnvironmentKey {
    static let defaultValue: AddressInputCommitCoordinator? = nil
}

extension EnvironmentValues {
    var addressInputCommitCoordinator: AddressInputCommitCoordinator? {
        get { self[AddressInputCommitCoordinatorKey.self] }
        set { self[AddressInputCommitCoordinatorKey.self] = newValue }
    }
}

struct AddressRowKey: Hashable, Sendable {
    let value: String
    let occurrence: Int

    static func keys(for addresses: [String]) -> [Self] {
        var counts: [String: Int] = [:]
        return addresses.map { value in
            let ordinal = counts[value, default: 0]
            counts[value] = ordinal + 1
            return Self(value: value, occurrence: ordinal)
        }
    }
}

@MainActor
struct AddressListEditor: View {
    static let rowPitch: CGFloat = SettingsFormMetrics.catalogRowHeight

    @Binding var addresses: [String]
    var itemName: String
    var language: AppLanguage = .simplifiedChinese
    var onPendingInputChange: ((Bool) -> Void)? = nil
    @Environment(\.addressInputCommitCoordinator) private var commitCoordinator
    @State private var coordSpace = "address-list-\(UUID().uuidString)"
    @State private var addition = ""
    @State private var editingRowCount = 0
    @State private var duplicateFeedback = TransientFeedback()
    @State private var addHovered = false
    @State private var reorder = LiveListReorderController<AddressRowKey>()
    @State private var commitToken: UUID?
    @GestureState private var isDragGestureActive = false
    @FocusState private var adding: Bool

    private var en: Bool { language == .english }

    private var newPrompt: String {
        en ? "Add \(itemName), press Return" : "新增\(itemName)，按回车添加"
    }

    private var hasPendingInput: Bool {
        !addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || editingRowCount > 0
    }

    var body: some View {
        let baseKeys = AddressRowKey.keys(for: addresses)
        let keys = reorder.renderOrder(fallback: baseKeys)
        let canReorder = keys.count > 1
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(keys.enumerated()), id: \.element) { index, row in
                let isDragging = reorder.draggingID == row
                let slot = reorder.visualSlot(forIndex: index, id: row)
                AddressEditableRow(
                    row: row,
                    isVisualFirst: slot == 0,
                    isDragging: isDragging,
                    canReorder: canReorder,
                    coordSpace: coordSpace,
                    itemName: itemName,
                    language: language,
                    addresses: $addresses,
                    isDragGestureActive: $isDragGestureActive,
                    onDuplicate: {
                        duplicateFeedback.trigger(duration: .milliseconds(1800))
                    },
                    onEditingChange: { isEditing in
                        editingRowCount = max(0, editingRowCount + (isEditing ? 1 : -1))
                    },
                    onDragChanged: { translationY in
                        reorder.updateDrag(
                            id: row,
                            translationY: translationY,
                            rowPitch: Self.rowPitch,
                            baseOrder: { baseKeys })
                    },
                    onDragEnded: {
                        reorder.endDrag(rowPitch: Self.rowPitch) { newKeys in
                            addresses = newKeys.map(\.value)
                        }
                    }
                )
                .offset(y: reorder.offsetY(forIndex: index, id: row, rowPitch: Self.rowPitch))
                .zIndex(isDragging ? 100 : 0)
            }

            let addShape = UnevenRoundedRectangle(
                topLeadingRadius: keys.isEmpty ? 10 : 0,
                bottomLeadingRadius: 10,
                bottomTrailingRadius: 10,
                topTrailingRadius: keys.isEmpty ? 10 : 0)
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 22)
                TextField("", text: $addition, prompt: Text(newPrompt))
                    .suppressSystemTextAssistants()
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                    .focused($adding)
                    .onSubmit { commitAddition() }
                    .onExitCommand {
                        adding = false
                        addition = ""
                    }
                if duplicateFeedback.isActive {
                    Text(en ? "Already in list" : "该项已存在")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if adding {
                    Image(systemName: "return")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 22)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Self.rowPitch)
            .background(addHovered && !adding ? Color.primary.opacity(0.03) : .clear, in: addShape)
            .contentShape(addShape)
            .onHover { addHovered = $0 }
            .onTapGesture { adding = true }
            .onChange(of: addition) { _, newValue in
                if (adding || !newValue.isEmpty) && duplicateFeedback.isActive {
                    duplicateFeedback.cancel()
                }
                onPendingInputChange?(hasPendingInput)
            }
            .onChange(of: editingRowCount) { _, _ in
                onPendingInputChange?(hasPendingInput)
            }
            .onChange(of: adding) { _, focused in
                if !focused {
                    if commitAddition() != .duplicate {
                        addition = ""
                    }
                    onPendingInputChange?(hasPendingInput)
                }
            }
            .onAppear {
                if commitToken == nil, let commitCoordinator {
                    commitToken = commitCoordinator.register {
                        if commitAddition() != .duplicate {
                            addition = ""
                        }
                        onPendingInputChange?(hasPendingInput)
                    }
                }
            }
            .onDisappear {
                commitCoordinator?.unregister(commitToken)
                commitToken = nil
                _ = commitAddition()
                addition = ""
                editingRowCount = 0
                duplicateFeedback.cancel()
                onPendingInputChange?(false)
            }
        }
        .padding(-10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .coordinateSpace(name: coordSpace)
        .onChange(of: isDragGestureActive) { _, active in
            if !active {
                DispatchQueue.main.async {
                    reorder.cancelIfAborted()
                }
            }
        }
    }

    private enum CommitOutcome {
        case empty
        case added
        case duplicate
    }

    @discardableResult
    private func commitAddition() -> CommitOutcome {
        let value = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return .empty }
        if addresses.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            duplicateFeedback.trigger(duration: .milliseconds(1800))
            return .duplicate
        }
        addresses.append(value)
        adding = false
        addition = ""
        duplicateFeedback.cancel()
        return .added
    }
}

@MainActor
private struct AddressEditableRow: View {
    let row: AddressRowKey
    let isVisualFirst: Bool
    let isDragging: Bool
    let canReorder: Bool
    let coordSpace: String
    let itemName: String
    let language: AppLanguage
    @Binding var addresses: [String]
    var isDragGestureActive: GestureState<Bool>
    let onDuplicate: () -> Void
    let onEditingChange: (Bool) -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.addressInputCommitCoordinator) private var commitCoordinator
    @State private var buffer = ""
    @State private var editing = false
    @State private var confirmingRemoval = false
    @State private var hovered = false
    @State private var commitToken: UUID?
    @FocusState private var focused: Bool

    private var en: Bool { language == .english }

    private var rowShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isDragging ? 8 : (isVisualFirst ? 10 : 0),
            bottomLeadingRadius: isDragging ? 8 : 0,
            bottomTrailingRadius: isDragging ? 8 : 0,
            topTrailingRadius: isDragging ? 8 : (isVisualFirst ? 10 : 0))
    }

    var body: some View {
        let dragAllowed = canReorder && !editing
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11))
                .foregroundStyle(isDragging ? AppTheme.accent(for: colorScheme) : .secondary)
                .opacity(canReorder ? 1 : 0.35)
                .frame(width: 18, height: 22)
                .help(en ? "Drag to reorder" : "拖动以排序")

            if editing {
                TextField("", text: $buffer, prompt: Text(en ? "Edit \(itemName)" : "编辑\(itemName)"))
                    .suppressSystemTextAssistants()
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                    .focused($focused)
                    .onAppear {
                        DispatchQueue.main.async {
                            if editing {
                                focused = true
                            }
                        }
                    }
                    .onSubmit { finishEditing() }
                    .onExitCommand { cancelEditing() }
                Image(systemName: "return")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 22)
                    .accessibilityHidden(true)
            } else {
                Text(row.value)
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: beginEditing)
                WindowIconButton(
                    symbol: "pencil",
                    title: en ? "Edit" : "编辑",
                    size: 22,
                    action: beginEditing)
                WindowIconButton(
                    symbol: "minus.circle",
                    title: en ? "Remove" : "移除",
                    size: 22,
                    destructive: true
                ) {
                    confirmingRemoval = true
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: AddressListEditor.rowPitch)
        .background {
            if isDragging {
                rowShape
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.12), radius: 8, y: 2)
                    .overlay {
                        rowShape.strokeBorder(AppTheme.accent(for: colorScheme).opacity(0.45), lineWidth: 1)
                    }
            } else if hovered {
                rowShape.fill(Color.primary.opacity(0.035))
            }
        }
        .overlay(alignment: .bottom) {
            if !isDragging {
                Divider()
            }
        }
        .contentShape(rowShape)
        .onHover { hovered = $0 }
        .gesture(
            DragGesture(minimumDistance: dragAllowed ? 4 : 100_000, coordinateSpace: .named(coordSpace))
                .updating(isDragGestureActive) { _, active, _ in
                    if dragAllowed {
                        active = true
                    }
                }
                .onChanged { value in
                    guard dragAllowed else { return }
                    onDragChanged(value.translation.height)
                }
                .onEnded { _ in
                    guard dragAllowed else { return }
                    onDragEnded()
                }
        )
        .onChange(of: editing) { oldVal, newVal in
            if oldVal != newVal {
                onEditingChange(newVal)
            }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused && editing { finishEditing() }
        }
        .onAppear {
            if commitToken == nil, let commitCoordinator {
                commitToken = commitCoordinator.register {
                    if editing {
                        finishEditing()
                    }
                }
            }
        }
        .onDisappear {
            commitCoordinator?.unregister(commitToken)
            commitToken = nil
            if editing {
                finishEditing()
                editing = false
                onEditingChange(false)
            }
        }
        .alert(
            en ? "Remove this \(itemName)?" : "删除此\(itemName)吗？",
            isPresented: $confirmingRemoval
        ) {
            Button(en ? "Remove" : "移除", role: .destructive) {
                if let idx = AddressRowKey.keys(for: addresses).firstIndex(of: row) {
                    addresses.remove(at: idx)
                }
            }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        } message: {
            Text(
                en
                    ? "\"\(row.value)\" will be removed from the list. Save settings to apply."
                    : "将从列表中移除“\(row.value)”。保存设置后生效。")
        }
    }

    private func beginEditing() {
        buffer = row.value
        editing = true
    }

    private func cancelEditing() {
        editing = false
        focused = false
    }

    private func finishEditing() {
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = AddressRowKey.keys(for: addresses).firstIndex(of: row), !value.isEmpty {
            let isDuplicate = addresses.enumerated().contains {
                $0.offset != index && $0.element.caseInsensitiveCompare(value) == .orderedSame
            }
            if isDuplicate {
                onDuplicate()
            } else {
                addresses[index] = value
            }
        }
        editing = false
    }
}

// MARK: - Shared Override Reference Picker Menu (+ 添加 ⌄)

@MainActor
struct OverrideReferenceMenu: View {
    let library: [(id: UUID, name: String)]
    @Binding var references: [UUID]
    var language: AppLanguage = .simplifiedChinese

    private var en: Bool { language == .english }

    var body: some View {
        AnchoredMenu {
            if library.isEmpty {
                return [.action(en ? "No Overrides" : "暂无覆写", enabled: false) {}]
            }
            return library.map { entry in
                let included = references.contains(entry.id)
                return .action(entry.name, selected: included, enabled: !included) {
                    if !references.contains(entry.id) {
                        references.append(entry.id)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Label(en ? "Add" : "添加", systemImage: "plus")
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
        }
        .buttonStyle(WindowActionStyle())
        .fixedSize()
    }
}

// MARK: - Native Code/YAML Editor (Monospace, Smart Quotes/Dashes Disabled)

final class CodeEditorTextView: NSTextView {
    var onEscape: (() -> Void)?
    var onMarkedTextCommitted: (() -> Void)?
    private var editorUndoManager: UndoManager?

    override var undoManager: UndoManager? {
        guard allowsUndo else { return nil }
        if let existing = editorUndoManager {
            return existing
        }
        let created = UndoManager()
        editorUndoManager = created
        return created
    }

    func clearUndoHistory() {
        guard let um = editorUndoManager else { return }
        while um.groupingLevel > 0 {
            um.endUndoGrouping()
        }
        um.removeAllActions()
    }

    fileprivate func tearDownUndoManager() {
        clearUndoHistory()
        if let um = editorUndoManager {
            RunLoop.current.cancelPerformSelectors(withTarget: um)
        }
        editorUndoManager = nil
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        if wasMarked && !hasMarkedText() {
            onMarkedTextCommitted?()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        if let onEscape {
            onEscape()
        } else {
            window?.makeFirstResponder(nil)
        }
    }

    override func complete(_ sender: Any?) {
        // Suppress macOS English dictionary completion popup on Esc/F5 inside YAML/PAC code editors.
    }
}

@MainActor
struct NativeYAMLEditor: NSViewRepresentable {
    static let editorFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let incrementalLineHighlightThreshold = 32_768

    @Binding var text: String
    var syntax: SyntaxLanguage = .yaml
    var readOnly: Bool = false
    var drawsBackground: Bool = true
    var onEscape: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @discardableResult
    static func applyProgrammaticText(
        _ newText: String,
        to textView: NSTextView,
        syntax: SyntaxLanguage = .yaml
    ) -> NSRange {
        let nsText = newText as NSString
        let maxLen = nsText.length
        let clamped = textView.selectedRanges.map { value -> NSValue in
            let r = value.rangeValue
            var loc = min(max(0, r.location), maxLen)
            if loc < maxLen {
                loc = nsText.rangeOfComposedCharacterSequence(at: loc).location
            }
            var end = min(max(loc, loc + max(0, r.length)), maxLen)
            if end < maxLen && end > loc {
                let seq = nsText.rangeOfComposedCharacterSequence(at: end)
                if seq.location < end {
                    end = seq.location
                }
            }
            return NSValue(range: NSRange(location: loc, length: end - loc))
        }
        if let editor = textView as? CodeEditorTextView {
            editor.clearUndoHistory()
        } else {
            textView.undoManager?.removeAllActions()
        }
        let font = textView.font ?? Self.editorFont
        textView.font = font
        textView.textColor = SyntaxPalette.plain
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: SyntaxPalette.plain,
        ]
        textView.string = newText
        let covered = SyntaxHighlighter.apply(to: textView, language: syntax)
        if let editor = textView as? CodeEditorTextView {
            editor.clearUndoHistory()
        } else {
            textView.undoManager?.removeAllActions()
        }
        if !textView.isEditable {
            textView.selectedRanges = [NSValue(range: NSRange(location: 0, length: 0))]
            if let clipView = textView.enclosingScrollView?.contentView, clipView.bounds.origin != .zero {
                clipView.scroll(to: .zero)
                textView.enclosingScrollView?.reflectScrolledClipView(clipView)
            }
        } else {
            textView.selectedRanges =
                clamped.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : clamped
        }
        return covered
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        // Initialize directly with AppKit's native TextKit 1 network (`usingTextLayoutManager: false`)
        // with contiguous layout (`allowsNonContiguousLayout = false`) so word-wrapped YAML/rule lines
        // have exact, non-drifting vertical coordinates throughout scrolling.
        let textView = CodeEditorTextView(usingTextLayoutManager: false)
        textView.layoutManager?.allowsNonContiguousLayout = false
        textView.isEditable = !readOnly
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = !readOnly
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.writingToolsBehavior = .none
        textView.contentType = .inertConfigurationInput
        textView.font = Self.editorFont
        textView.textColor = SyntaxPalette.plain
        textView.typingAttributes = [
            .font: Self.editorFont,
            .foregroundColor: SyntaxPalette.plain,
        ]
        textView.backgroundColor = drawsBackground ? .textBackgroundColor : .clear
        textView.drawsBackground = drawsBackground
        textView.textContainerInset =
            drawsBackground ? NSSize(width: 8, height: 8) : NSSize(width: 6, height: 8)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.onEscape = onEscape
        textView.onMarkedTextCommitted = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView, !coordinator.parent.readOnly else { return }
            let committed = textView.string
            if coordinator.lastSyncedText != committed {
                coordinator.lastSyncedText = committed
                coordinator.parent.text = committed
            }
            coordinator.coveredHighlightRange = SyntaxHighlighter.apply(
                to: textView, language: coordinator.parent.syntax)
        }
        textView.delegate = context.coordinator
        scrollView.documentView = textView

        textView.string = text
        let initialCovered = SyntaxHighlighter.apply(to: textView, language: syntax)
        textView.clearUndoHistory()
        context.coordinator.lastSyncedText = text
        context.coordinator.lastSyntax = syntax
        context.coordinator.coveredHighlightRange = initialCovered

        scrollView.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observeScrollBounds(of: scrollView.contentView, textView: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? CodeEditorTextView else { return }
        textView.isEditable = !readOnly
        textView.allowsUndo = !readOnly
        textView.drawsBackground = drawsBackground
        textView.backgroundColor = drawsBackground ? .textBackgroundColor : .clear
        textView.onEscape = onEscape
        if text != context.coordinator.lastSyncedText {
            guard !textView.hasMarkedText() else { return }
            let covered = Self.applyProgrammaticText(text, to: textView, syntax: syntax)
            context.coordinator.lastSyncedText = text
            context.coordinator.lastSyntax = syntax
            context.coordinator.coveredHighlightRange = covered
        } else if syntax != context.coordinator.lastSyntax {
            if !textView.hasMarkedText() {
                context.coordinator.coveredHighlightRange = SyntaxHighlighter.apply(
                    to: textView, language: syntax)
            }
            context.coordinator.lastSyntax = syntax
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelScheduledHighlight()
        coordinator.removeScrollObserver()
        if let textView = scrollView.documentView as? CodeEditorTextView {
            if textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
            textView.delegate = nil
            textView.onEscape = nil
            textView.onMarkedTextCommitted = nil
            textView.tearDownUndoManager()
            textView.string = ""
        }
        scrollView.documentView = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeYAMLEditor
        var lastSyncedText: String
        var lastSyntax: SyntaxLanguage
        var coveredHighlightRange = NSRange(location: 0, length: 0)
        private var pendingEditedRange: NSRange?
        private var scheduledHighlight: DispatchWorkItem?
        private var trailingScrollHighlight: DispatchWorkItem?
        private var lastViewportHighlightAt: ContinuousClock.Instant?
        private var scrollObserver: NSObjectProtocol?

        init(_ parent: NativeYAMLEditor) {
            self.parent = parent
            self.lastSyncedText = parent.text
            self.lastSyntax = parent.syntax
        }

        private func isCurrentViewportCovered(in tv: CodeEditorTextView, totalLength: Int) -> Bool {
            guard coveredHighlightRange.length > 0 else { return false }
            if coveredHighlightRange.location == 0 && coveredHighlightRange.length >= totalLength {
                return true
            }
            let nsString = (tv.textStorage?.string ?? "") as NSString
            let needed = SyntaxHighlighter.visibleParagraphRange(
                for: tv,
                nsString: nsString,
                totalLength: totalLength,
                verticalPad: 200
            )
            return NSLocationInRange(needed.location, coveredHighlightRange)
                && NSMaxRange(needed) <= NSMaxRange(coveredHighlightRange)
        }

        func observeScrollBounds(of clipView: NSClipView, textView: CodeEditorTextView) {
            removeScrollObserver()
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self, weak textView] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv = textView,
                        let storage = tv.textStorage,
                        storage.length > SyntaxHighlighter.viewportHighlightThreshold,
                        !tv.hasMarkedText(),
                        !self.isCurrentViewportCovered(in: tv, totalLength: storage.length)
                    else { return }
                    let now = ContinuousClock.now
                    let throttleInterval = Duration.milliseconds(48)
                    if self.lastViewportHighlightAt == nil
                        || self.lastViewportHighlightAt!.duration(to: now) >= throttleInterval
                    {
                        self.trailingScrollHighlight?.cancel()
                        self.trailingScrollHighlight = nil
                        self.lastViewportHighlightAt = now
                        self.coveredHighlightRange = SyntaxHighlighter.apply(
                            to: tv, language: self.parent.syntax)
                    } else if self.trailingScrollHighlight == nil {
                        let work = DispatchWorkItem { [weak self, weak tv] in
                            MainActor.assumeIsolated {
                                guard let self else { return }
                                self.trailingScrollHighlight = nil
                                self.lastViewportHighlightAt = .now
                                guard let tv,
                                    let storage = tv.textStorage,
                                    !tv.hasMarkedText(),
                                    !self.isCurrentViewportCovered(in: tv, totalLength: storage.length)
                                else { return }
                                self.coveredHighlightRange = SyntaxHighlighter.apply(
                                    to: tv, language: self.parent.syntax)
                            }
                        }
                        self.trailingScrollHighlight = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(48), execute: work)
                    }
                }
            }
        }

        func removeScrollObserver() {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
                self.scrollObserver = nil
            }
        }

        func cancelScheduledHighlight() {
            scheduledHighlight?.cancel()
            scheduledHighlight = nil
            trailingScrollHighlight?.cancel()
            trailingScrollHighlight = nil
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            if let replacementString {
                pendingEditedRange = NSRange(
                    location: affectedCharRange.location,
                    length: (replacementString as NSString).length)
            } else {
                pendingEditedRange = nil
            }
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, !parent.readOnly else { return }
            let editedRange = pendingEditedRange
            pendingEditedRange = nil
            guard !tv.hasMarkedText() else { return }
            let updated = tv.string
            lastSyncedText = updated
            parent.text = updated
            let totalLen = (updated as NSString).length
            if totalLen > NativeYAMLEditor.incrementalLineHighlightThreshold,
                parent.syntax == .yaml || parent.syntax == .ruleSet
            {
                cancelScheduledHighlight()
                let targetRange = editedRange ?? tv.selectedRange()
                SyntaxHighlighter.apply(
                    to: tv,
                    language: parent.syntax,
                    editedParagraphOnly: targetRange)
            } else {
                // Coalesce full-buffer syntax highlighting across rapid keystrokes (`[4.8]`).
                scheduledHighlight?.cancel()
                let syntax = parent.syntax
                let work = DispatchWorkItem { [weak self, weak tv] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.scheduledHighlight = nil
                        guard let tv, !tv.hasMarkedText() else { return }
                        self.coveredHighlightRange = SyntaxHighlighter.apply(to: tv, language: syntax)
                    }
                }
                scheduledHighlight = work
                DispatchQueue.main.async(execute: work)
            }
        }
    }
}

// MARK: - Lightweight Cached Group Icon View (`[4.2]`)

@MainActor
final class GroupIconCache {
    static let shared = GroupIconCache()
    private static let maxCompressedBytes = 512 * 1024
    private static let maxThumbnailPixelSize = 32
    private static let maxTotalDecodedBytes = 2 * 1024 * 1024
    private static let maxItemCount = 128
    private static let negativeCacheTTL: Duration = .seconds(300)

    private final class PublicIconRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                let scheme = url.scheme?.lowercased(),
                scheme == "https" || scheme == "http",
                let host = url.host,
                !host.isEmpty,
                !SourceFetcher.isLoopbackOrPrivateHost(host)
            else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private static let iconRedirectDelegate = PublicIconRedirectDelegate()

    private static let iconSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 8
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg, delegate: iconRedirectDelegate, delegateQueue: nil)
    }()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = maxItemCount
        c.totalCostLimit = maxTotalDecodedBytes
        return c
    }()
    private var failedAt: [String: ContinuousClock.Instant] = [:]
    private var inFlight: [String: Task<(NSImage, Int)?, Never>] = [:]

    func cached(_ urlString: String) -> NSImage? {
        cache.object(forKey: urlString as NSString)
    }

    func purgeMemoryCache() {
        cache.removeAllObjects()
    }

    nonisolated static func decodeDownsampledIcon(_ data: Data, maxPixelSize: Int = 32) -> (NSImage, Int)? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let src = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary),
                cgThumb.width > 0,
                cgThumb.height > 0
            {
                let decodedBytes = max(256, cgThumb.bytesPerRow * cgThumb.height)
                let img = NSImage(
                    cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
                return (img, decodedBytes)
            }
        }
        // Fallback for vector `.svg` icons unsupported by ImageIO (`[2.20]`): rasterize into a bounded bitmap.
        return autoreleasepool {
            guard let vector = NSImage(data: data) else { return nil }
            let srcSize = vector.size
            let aspect: CGFloat =
                (srcSize.width > 0 && srcSize.height > 0) ? (srcSize.width / srcSize.height) : 1.0
            let maxSide = CGFloat(max(8, maxPixelSize))
            let pxW: Int
            let pxH: Int
            if aspect >= 1.0 {
                pxW = Int(maxSide)
                pxH = max(1, Int((maxSide / max(0.05, aspect)).rounded()))
            } else {
                pxH = Int(maxSide)
                pxW = max(1, Int((maxSide * aspect).rounded()))
            }
            guard
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: pxW,
                    pixelsHigh: pxH,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                ),
                let ctx = NSGraphicsContext(bitmapImageRep: rep)
            else { return nil }
            let logicalSize = NSSize(width: pxW, height: pxH)
            rep.size = logicalSize
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            vector.draw(
                in: NSRect(origin: .zero, size: logicalSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            guard let cgImg = rep.cgImage else { return nil }
            let outImg = NSImage(cgImage: cgImg, size: logicalSize)
            return (outImg, max(256, rep.bytesPerRow * pxH))
        }
    }

    private nonisolated static func fetchBoundedIconData(
        from url: URL,
        session: URLSession,
        maxBytes: Int
    ) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse,
                (200...299).contains(http.statusCode),
                http.expectedContentLength <= Int64(maxBytes)
            else {
                return nil
            }
            var buffer = Data()
            if http.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
            }
            for try await byte in bytes {
                if buffer.count >= maxBytes {
                    return nil
                }
                buffer.append(byte)
            }
            return buffer.isEmpty ? nil : buffer
        } catch {
            return nil
        }
    }

    func load(_ urlString: String) async -> NSImage? {
        if let existing = cache.object(forKey: urlString as NSString) { return existing }
        if let failedTime = failedAt[urlString] {
            if failedTime.duration(to: .now) < Self.negativeCacheTTL {
                return nil
            }
            failedAt.removeValue(forKey: urlString)
        }
        if let task = inFlight[urlString] {
            return await task.value?.0
        }
        guard let url = URL(string: urlString),
            let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            let host = url.host,
            !host.isEmpty,
            !SourceFetcher.isLoopbackOrPrivateHost(host)
        else { return nil }

        let maxBytes = Self.maxCompressedBytes
        let maxPx = Self.maxThumbnailPixelSize
        let session = Self.iconSession
        let task = Task.detached(priority: .utility) { () -> (NSImage, Int)? in
            guard let data = await Self.fetchBoundedIconData(from: url, session: session, maxBytes: maxBytes)
            else { return nil }
            return Self.decodeDownsampledIcon(data, maxPixelSize: maxPx)
        }
        inFlight[urlString] = task
        let result = await task.value
        inFlight.removeValue(forKey: urlString)
        if let (img, bytes) = result {
            cache.setObject(img, forKey: urlString as NSString, cost: bytes)
            return img
        } else {
            if failedAt.count >= 64 {
                let now = ContinuousClock.now
                failedAt = failedAt.filter { $0.value.duration(to: now) < Self.negativeCacheTTL }
            }
            failedAt[urlString] = .now
            return nil
        }
    }
}

@MainActor
struct DemandIconView: View {
    let urlString: String?
    var size: CGFloat = 14
    @State private var image: NSImage?

    var body: some View {
        let activeImage = image ?? urlString.flatMap { $0.isEmpty ? nil : GroupIconCache.shared.cached($0) }
        Group {
            if let activeImage {
                Image(nsImage: activeImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else if let urlString, !urlString.isEmpty {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.primary.opacity(0.05))
                    .frame(width: size, height: size)
            }
        }
        .task(id: urlString) {
            guard let urlString, !urlString.isEmpty else {
                image = nil
                return
            }
            if let cached = GroupIconCache.shared.cached(urlString) {
                image = cached
            } else {
                image = await GroupIconCache.shared.load(urlString)
            }
        }
    }
}
