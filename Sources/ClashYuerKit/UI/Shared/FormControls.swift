import AppKit
import SwiftUI

// MARK: - Settings Form Metrics & Row Style

extension NSTextContentType {
    static let inertConfigurationInput = NSTextContentType(rawValue: "clashyuer.input")
}

extension View {
    func suppressSystemTextAssistants() -> some View {
        self.textContentType(.inertConfigurationInput).autocorrectionDisabled().writingToolsBehavior(
            .disabled)
    }

    @MainActor
    func sheetUnsavedGuard(
        isBusy: Bool = false,
        hasUnsaved: Bool,
        confirmingDiscard: Binding<Bool>,
        language: AppLanguage,
        onRequestCancel: @escaping () -> Void,
        onDiscard: @escaping () -> Void
    ) -> some View {
        self
            .background(Color(nsColor: .textBackgroundColor))
            .background(SheetUnsavedChangesTracker(hasUnsavedChanges: isBusy || hasUnsaved))
            .interactiveDismissDisabled(isBusy || hasUnsaved)
            .onExitCommand(perform: onRequestCancel)
            .confirmationDialog(
                L10n.tr(language, "放弃未保存的修改？", "Discard unsaved changes?"),
                isPresented: confirmingDiscard
            ) {
                Button(L10n.tr(language, "放弃", "Discard"), role: .destructive, action: onDiscard)
                Button(L10n.tr(language, "继续编辑", "Keep Editing"), role: .cancel) {}
            }
    }
}

extension Binding where Value == [SettingsValidationField: String] {
    func optionalValue(for key: SettingsValidationField) -> Binding<String?> {
        Binding<String?>(
            get: { wrappedValue[key] },
            set: { newVal in
                if let newVal { wrappedValue[key] = newVal } else { wrappedValue.removeValue(forKey: key) }
            })
    }

    func setOptional(_ value: String?, for key: SettingsValidationField) {
        if let value { wrappedValue[key] = value } else { wrappedValue.removeValue(forKey: key) }
    }
}

enum NativeTextInputSanitizer {
    private static let didRegisterDefaults: Void = {
        UserDefaults.standard.register(defaults: [
            "NSAutoFillHeuristicsEnabled": false,
            "NSAutoFillPanelEnabled": false,
        ])
    }()

    static func registerProcessDefaults() { _ = didRegisterDefaults }

    @MainActor
    static func sanitize(_ responder: NSResponder?) {
        _ = didRegisterDefaults
        if let field = responder as? NSTextField {
            sanitizeTextField(field)
        } else if let tv = responder as? NSTextView {
            if let ownerField = tv.delegate as? NSTextField { sanitizeTextField(ownerField) }
            tv.isAutomaticTextCompletionEnabled = false
            tv.writingToolsBehavior = .none
            if tv.contentType == nil { tv.contentType = .inertConfigurationInput }
        }
    }

    @MainActor
    static func sanitizeTextField(_ field: NSTextField) {
        field.isAutomaticTextCompletionEnabled = false
        if #available(macOS 15.2, *) { field.allowsWritingTools = false }
        if #available(macOS 15.4, *) { field.allowsWritingToolsAffordance = false }
        if field.contentType == nil { field.contentType = .inertConfigurationInput }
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
    static let formInset: CGFloat = 10
    var first = false
    var last = false
    var compensatesFormInsets = true

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, first: first, last: last)
            .padding(compensatesFormInsets ? -Self.formInset : 0)
    }

    private struct Face: View {
        let configuration: Configuration
        let first: Bool
        let last: Bool
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            let topR: CGFloat = first ? 10 : 0
            let botR: CGFloat = last ? 10 : 0
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: topR, bottomLeadingRadius: botR,
                bottomTrailingRadius: botR, topTrailingRadius: topR)
            let pressed = enabled && configuration.isPressed
            let hot = enabled && (hovered || pressed)
            configuration.label
                .foregroundStyle(enabled ? .primary : .secondary)
                .padding(SettingsActionRowStyle.formInset)
                .background(
                    hot ? AppTheme.hoverRowFill(for: colorScheme, pressed: pressed) : .clear, in: shape
                )
                .contentShape(shape)
                .opacity(enabled ? 1 : 0.48)
                .onHover { hovered = $0 }
                .focusEffectDisabled()
        }
    }
}

// MARK: - Sheet Footer

@MainActor
struct SheetActionFooter<Actions: View>: View {
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 8) { actions() }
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
    var body: some View { Button(title, action: action).keyboardShortcut(.cancelAction) }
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
        title: String, labelsHidden: Bool = false, value: Binding<Int>, range: ClosedRange<Int>,
        isEnabled: Bool = true, hasExternalError: Bool = false, width: CGFloat? = nil,
        rawText: Binding<String?>? = nil, errorMessage: @escaping (ClosedRange<Int>) -> String,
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

    private var isInvalid: Bool { isEnabled && parsedValidValue == nil }
    private var currentError: String? { isInvalid ? errorMessage(range) : nil }

    private func syncEditedText() {
        if let valid = parsedValidValue {
            if value != valid { value = valid }
            rawText?.wrappedValue = nil
        } else if isEnabled {
            rawText?.wrappedValue = text
        }
        onErrorChange?(currentError)
    }

    var body: some View {
        let base = TextField(title, text: $text)
            .suppressSystemTextAssistants()
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(
                !isEnabled ? Color.secondary : ((isInvalid || hasExternalError) ? Color.red : Color.primary)
            )
            .disabled(!isEnabled)
            .frame(width: width)
            .onAppear {
                text = rawText?.wrappedValue ?? String(value)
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
                    if parsedValidValue != value { text = String(value) }
                    rawText?.wrappedValue = nil
                }
                onErrorChange?(currentError)
            }
            .onChange(of: range) { _, _ in syncEditedText() }
            .onChange(of: text) { _, _ in syncEditedText() }

        if labelsHidden { base.labelsHidden() } else { base }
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
        HStack(spacing: 10) {
            Text(title)
            Spacer(minLength: 12)
            ValidatedIntTextField(
                title: L10n.tr(language, "端口", "Port"), labelsHidden: true,
                value: $port.number, range: 1...65535, isEnabled: port.enabled,
                hasExternalError: hasConflict, width: 70, rawText: rawText,
                errorMessage: { _ in L10n.tr(language, "端口范围需为 1–65535", "Port must be 1–65535") },
                onErrorChange: onErrorChange)
            Toggle(title, isOn: $port.enabled)
                .labelsHidden().toggleStyle(.switch).controlSize(.mini).fixedSize()
        }
        .font(.system(size: 13))
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }
}

// MARK: - GEO Address Row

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
        title: String, url: Binding<URL>, first: Bool = false, last: Bool = false,
        language: AppLanguage = .simplifiedChinese, rawText: Binding<String?>? = nil,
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
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty,
            let resolved = components.url
        else { return nil }
        return resolved
    }

    private var parsedURL: URL? { Self.validatedHTTPURL(text) }
    private var isInvalid: Bool { parsedURL == nil }
    private var currentError: String? {
        isInvalid
            ? L10n.tr(language, "需为有效的 http:// 或 https:// 地址", "Must be a valid http:// or https:// URL")
            : nil
    }

    private var summaryText: String {
        if let parsed = parsedURL {
            let component = parsed.lastPathComponent
            if !component.isEmpty && component != "/" { return component }
            if let host = parsed.host, !host.isEmpty { return host }
        }
        return L10n.tr(language, "自定义地址", "Custom URL")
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
            .buttonStyle(
                SettingsActionRowStyle(first: first, last: last && !expanded, compensatesFormInsets: false)
            )
            // Apply the Form inset outside the button so its full highlight stays clickable.
            .padding(-SettingsActionRowStyle.formInset)

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr(language, "资源地址", "Resource URL"))
                        .font(.system(size: 10))
                        .foregroundStyle(isInvalid ? Color.red : Color.secondary)
                    TextField("", text: $text, prompt: Text("https://"))
                        .suppressSystemTextAssistants().labelsHidden().textFieldStyle(.plain)
                        .font(.system(size: 12)).lineLimit(1).focused($focused)
                        .accessibilityLabel(title)
                        .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18, alignment: .leading)
                        .padding(.horizontal, 10).frame(height: 30)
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
                .padding(.top, 12).padding(.bottom, 6)
            }
        }
        .onAppear {
            text = rawText?.wrappedValue ?? url.absoluteString
            onErrorChange?(currentError)
        }
        .onChange(of: expanded) { _, isExpanded in if !isExpanded { focused = false } }
        .onChange(of: url) { _, newURL in
            if rawText?.wrappedValue == nil, parsedURL != newURL { text = newURL.absoluteString }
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

// MARK: - Live Reorder Engine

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

    func renderOrder(fallback: [ItemID]) -> [ItemID] {
        if draggingID != nil, !dragSessionBaseOrder.isEmpty { return dragSessionBaseOrder }
        if let committedOrder, committedOrder.count == fallback.count, Set(committedOrder) == Set(fallback) {
            return committedOrder
        }
        return fallback
    }

    private func shiftDirection(for index: Int) -> Int {
        if originIndex < targetIndex, (originIndex + 1...targetIndex).contains(index) { return -1 }
        if originIndex > targetIndex, (targetIndex...originIndex - 1).contains(index) { return 1 }
        return 0
    }

    func offsetY(forIndex index: Int, id: ItemID, rowPitch: CGFloat) -> CGFloat {
        guard let draggingID else { return 0 }
        return id == draggingID ? dragTranslationY : CGFloat(shiftDirection(for: index)) * max(24, rowPitch)
    }

    func visualSlot(forIndex index: Int, id: ItemID) -> Int {
        guard let draggingID else { return index }
        return id == draggingID ? targetIndex : (index + shiftDirection(for: index))
    }

    func updateDrag(id: ItemID, translationY: CGFloat, rowPitch: CGFloat, baseOrder: () -> [ItemID]) {
        if isSettling { finalizeSettleImmediately() }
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
        guard draggingID == id, dragSessionBaseOrder.count > 1 else { return }
        let count = dragSessionBaseOrder.count

        let minOffset = -CGFloat(originIndex) * pitch
        let maxOffset = CGFloat(count - 1 - originIndex) * pitch
        let clampedY: CGFloat =
            if translationY < minOffset {
                minOffset + max(-6, (translationY - minOffset) * 0.25)
            } else if translationY > maxOffset {
                maxOffset + min(6, (translationY - maxOffset) * 0.25)
            } else {
                translationY
            }

        var noAnim = Transaction(animation: nil)
        noAnim.disablesAnimations = true
        withTransaction(noAnim) { dragTranslationY = clampedY }

        let nextTarget = min(count - 1, max(0, originIndex + Int((clampedY / pitch).rounded())))
        if nextTarget != targetIndex {
            withAnimation(.snappy(duration: 0.20, extraBounce: 0)) { targetIndex = nextTarget }
        }
    }

    private func scheduleSettleFinalize() {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.isSettling else { return }
            self.finalizeSettleImmediately()
        }
    }

    func endDrag(rowPitch: CGFloat, apply: @escaping ([ItemID]) -> Void) {
        guard draggingID != nil, !isSettling else { return }
        pendingApply = apply
        isSettling = true
        let settledY = CGFloat(targetIndex - originIndex) * max(24, rowPitch)
        withAnimation(.snappy(duration: 0.14, extraBounce: 0)) { dragTranslationY = settledY }
        scheduleSettleFinalize()
    }

    func cancelIfAborted() {
        guard draggingID != nil, !isSettling else { return }
        pendingApply = nil
        isSettling = true
        withAnimation(.snappy(duration: 0.14, extraBounce: 0)) {
            targetIndex = originIndex
            dragTranslationY = 0
        }
        scheduleSettleFinalize()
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
            if didMove { committedOrder = reordered }
            draggingID = nil
            isSettling = false
            originIndex = 0
            targetIndex = 0
            dragTranslationY = 0
            dragSessionBaseOrder = []
            if didMove { callback?(reordered) }
        }

        if didMove {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.draggingID == nil else { return }
                var clearTx = Transaction(animation: nil)
                clearTx.disablesAnimations = true
                withTransaction(clearTx) { self.committedOrder = nil }
            }
        }
    }
}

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
            guard let win = window, win.sheetParent != nil, win.isDocumentEdited != hasUnsaved else { return }
            win.isDocumentEdited = hasUnsaved
        }
    }
}

// MARK: - Shared Override Reference Picker Menu

@MainActor
struct OverrideReferenceMenu: View {
    let library: [(id: UUID, name: String)]
    @Binding var references: [UUID]
    var language: AppLanguage = .simplifiedChinese

    var body: some View {
        AnchoredMenu {
            if library.isEmpty {
                return [.action(L10n.tr(language, "暂无覆写", "No Overrides"), enabled: false) {}]
            }
            return library.map { entry in
                let included = references.contains(entry.id)
                return .action(entry.name, selected: included, enabled: !included) {
                    if !references.contains(entry.id) { references.append(entry.id) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Label(L10n.tr(language, "添加", "Add"), systemImage: "plus")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
        }
        .buttonStyle(WindowActionStyle())
        .fixedSize()
    }
}
