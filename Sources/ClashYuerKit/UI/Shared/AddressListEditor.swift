import AppKit
import SwiftUI

// MARK: - Address List Editor

@MainActor
final class AddressInputCommitCoordinator {
    private var handlers: [UUID: @MainActor () -> Void] = [:]

    func register(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        handlers[id] = handler
        return id
    }

    func unregister(_ id: UUID?) { if let id { handlers.removeValue(forKey: id) } }
    func commitAll() { for handler in Array(handlers.values) { handler() } }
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

    private var hasPendingInput: Bool {
        !addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || editingRowCount > 0
    }

    var body: some View {
        let baseKeys = AddressRowKey.keys(for: addresses)
        let keys = reorder.renderOrder(fallback: baseKeys)
        let canReorder = keys.count > 1
        let addPrompt = L10n.tr(language, "新增\(itemName)，按回车添加", "Add \(itemName), press Return")

        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(keys.enumerated()), id: \.element) { index, row in
                let isDragging = reorder.draggingID == row
                AddressEditableRow(
                    row: row, isVisualFirst: reorder.visualSlot(forIndex: index, id: row) == 0,
                    isDragging: isDragging, canReorder: canReorder, coordSpace: coordSpace,
                    itemName: itemName, language: language, addresses: $addresses,
                    isDragGestureActive: $isDragGestureActive,
                    onDuplicate: { duplicateFeedback.trigger(duration: .milliseconds(1800)) },
                    onEditingChange: { editingRowCount = max(0, editingRowCount + ($0 ? 1 : -1)) },
                    onDragChanged: { translationY in
                        reorder.updateDrag(
                            id: row, translationY: translationY, rowPitch: Self.rowPitch,
                            baseOrder: { baseKeys })
                    },
                    onDragEnded: { reorder.endDrag(rowPitch: Self.rowPitch) { addresses = $0.map(\.value) } }
                )
                .offset(y: reorder.offsetY(forIndex: index, id: row, rowPitch: Self.rowPitch))
                .zIndex(isDragging ? 100 : 0)
            }

            let topR: CGFloat = keys.isEmpty ? 10 : 0
            let addShape = UnevenRoundedRectangle(
                topLeadingRadius: topR, bottomLeadingRadius: 10,
                bottomTrailingRadius: 10, topTrailingRadius: topR)
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 18, height: 22)
                TextField("", text: $addition, prompt: Text(addPrompt))
                    .suppressSystemTextAssistants().labelsHidden().textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                    .focused($adding)
                    .onSubmit(commitAddition)
                    .onExitCommand {
                        adding = false
                        addition = ""
                    }
                if duplicateFeedback.isActive {
                    Text(L10n.tr(language, "该项已存在", "Already in list"))
                        .font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(1)
                } else if adding {
                    Image(systemName: "return")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .frame(width: 26, height: 22).accessibilityHidden(true)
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
            .onChange(of: editingRowCount) { _, _ in onPendingInputChange?(hasPendingInput) }
            .onChange(of: adding) { _, focused in if !focused { flushAddition() } }
            .onAppear {
                if commitToken == nil, let commitCoordinator {
                    commitToken = commitCoordinator.register { flushAddition() }
                }
            }
            .onDisappear {
                commitCoordinator?.unregister(commitToken)
                commitToken = nil
                commitAddition()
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
            if !active { DispatchQueue.main.async { reorder.cancelIfAborted() } }
        }
    }

    private func flushAddition() {
        commitAddition()
        addition = ""
        onPendingInputChange?(hasPendingInput)
    }

    private func commitAddition() {
        let value = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if addresses.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            duplicateFeedback.trigger(duration: .milliseconds(1800))
            return
        }
        addresses.append(value)
        adding = false
        addition = ""
        duplicateFeedback.cancel()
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

    private var rowShape: UnevenRoundedRectangle {
        let topR: CGFloat = isDragging ? 8 : (isVisualFirst ? 10 : 0)
        let botR: CGFloat = isDragging ? 8 : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: topR, bottomLeadingRadius: botR,
            bottomTrailingRadius: botR, topTrailingRadius: topR)
    }

    var body: some View {
        let dragAllowed = canReorder && !editing
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11))
                .foregroundStyle(isDragging ? AppTheme.accent(for: colorScheme) : .secondary)
                .opacity(canReorder ? 1 : 0.35)
                .frame(width: 18, height: 22)
                .help(L10n.tr(language, "拖动以排序", "Drag to reorder"))

            if editing {
                TextField(
                    "", text: $buffer,
                    prompt: Text(L10n.tr(language, "编辑\(itemName)", "Edit \(itemName)"))
                )
                .suppressSystemTextAssistants().labelsHidden().textFieldStyle(.plain)
                .font(.system(size: 13, design: .monospaced))
                .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                .focused($focused)
                .onAppear { DispatchQueue.main.async { if editing { focused = true } } }
                .onSubmit(finishEditing)
                .onExitCommand {
                    editing = false
                    focused = false
                }
                Image(systemName: "return")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(width: 26, height: 22).accessibilityHidden(true)
            } else {
                Text(row.value)
                    .font(.system(size: 13, design: .monospaced)).lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: beginEditing)
                WindowIconButton(
                    symbol: "pencil", title: L10n.tr(language, "编辑", "Edit"), size: 22,
                    action: beginEditing)
                WindowIconButton(
                    symbol: "minus.circle", title: L10n.tr(language, "移除", "Remove"), size: 22,
                    destructive: true
                ) { confirmingRemoval = true }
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
        .overlay(alignment: .bottom) { if !isDragging { Divider() } }
        .contentShape(rowShape)
        .onHover { hovered = $0 }
        .gesture(
            DragGesture(minimumDistance: dragAllowed ? 4 : 100_000, coordinateSpace: .named(coordSpace))
                .updating(isDragGestureActive) { _, active, _ in if dragAllowed { active = true } }
                .onChanged { if dragAllowed { onDragChanged($0.translation.height) } }
                .onEnded { _ in if dragAllowed { onDragEnded() } }
        )
        .onChange(of: editing) { oldVal, newVal in if oldVal != newVal { onEditingChange(newVal) } }
        .onChange(of: focused) { _, isFocused in if !isFocused && editing { finishEditing() } }
        .onAppear {
            if commitToken == nil, let commitCoordinator {
                commitToken = commitCoordinator.register { if editing { finishEditing() } }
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
            L10n.tr(language, "删除此\(itemName)吗？", "Remove this \(itemName)?"),
            isPresented: $confirmingRemoval
        ) {
            Button(L10n.tr(language, "移除", "Remove"), role: .destructive) {
                if let idx = AddressRowKey.keys(for: addresses).firstIndex(of: row) {
                    addresses.remove(at: idx)
                }
            }
            Button(L10n.tr(language, "取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(
                L10n.tr(
                    language,
                    "将从列表中移除“\(row.value)”。保存设置后生效。",
                    "\"\(row.value)\" will be removed from the list. Save settings to apply."))
        }
    }

    private func beginEditing() {
        buffer = row.value
        editing = true
    }

    private func finishEditing() {
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = AddressRowKey.keys(for: addresses).firstIndex(of: row), !value.isEmpty {
            let isDuplicate = addresses.enumerated().contains {
                $0.offset != index && $0.element.caseInsensitiveCompare(value) == .orderedSame
            }
            if isDuplicate { onDuplicate() } else { addresses[index] = value }
        }
        editing = false
    }
}
