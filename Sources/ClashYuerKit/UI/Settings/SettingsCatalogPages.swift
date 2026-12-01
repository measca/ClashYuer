import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 5. Overrides Settings Page (Draft-Backed + Window-Wide Save `[1.2]`, `[5.3]`)

private struct OverrideEditRequest: Identifiable {
    let id = UUID()
    let existing: OverrideDraftItem?
}

private struct OverrideReferenceDetail: Identifiable {
    let id = UUID()
    let name: String
    let locations: [String]
}

private struct OverrideRemovalRequest: Identifiable {
    let id = UUID()
    let targetID: UUID
    let name: String
    let referenceCount: Int
}

@MainActor
struct OverrideCatalogRows<Content: View>: View {
    static var rowPitch: CGFloat { SettingsFormMetrics.catalogRowHeight }

    let order: () -> [UUID]
    let emptyText: String
    let language: AppLanguage
    let reorder: ([UUID]) -> Void
    @ViewBuilder let content: (UUID) -> Content

    @State private var controller = LiveListReorderController<UUID>()
    @State private var coordSpace = "override-list-\(UUID().uuidString)"
    @GestureState private var isDragGestureActive = false

    var body: some View {
        let baseOrder = order()
        let currentOrder = controller.renderOrder(fallback: baseOrder)
        if currentOrder.isEmpty {
            Text(emptyText)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(
                    maxWidth: .infinity, minHeight: SettingsFormMetrics.rowContentHeight, alignment: .leading)
        } else {
            let count = currentOrder.count
            let canReorder = count > 1
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(currentOrder.enumerated()), id: \.element) { index, refID in
                    let isDragging = controller.draggingID == refID
                    let slot = controller.visualSlot(forIndex: index, id: refID)
                    OverrideCatalogRowItem(
                        refID: refID,
                        isVisualFirst: slot == 0,
                        isVisualLast: slot == count - 1,
                        isDragging: isDragging,
                        canReorder: canReorder,
                        coordSpace: coordSpace,
                        language: language,
                        isDragGestureActive: $isDragGestureActive,
                        onDragChanged: { translationY in
                            controller.updateDrag(
                                id: refID,
                                translationY: translationY,
                                rowPitch: Self.rowPitch,
                                baseOrder: { baseOrder })
                        },
                        onDragEnded: {
                            controller.endDrag(rowPitch: Self.rowPitch, apply: reorder)
                        },
                        content: content
                    )
                    .offset(y: controller.offsetY(forIndex: index, id: refID, rowPitch: Self.rowPitch))
                    .zIndex(isDragging ? 100 : 0)
                }
            }
            .padding(-10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coordinateSpace(name: coordSpace)
            .onChange(of: isDragGestureActive) { _, active in
                if !active {
                    DispatchQueue.main.async {
                        controller.cancelIfAborted()
                    }
                }
            }
        }
    }
}

@MainActor
private struct OverrideCatalogRowItem<Content: View>: View {
    let refID: UUID
    let isVisualFirst: Bool
    let isVisualLast: Bool
    let isDragging: Bool
    let canReorder: Bool
    let coordSpace: String
    let language: AppLanguage
    var isDragGestureActive: GestureState<Bool>
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    @ViewBuilder let content: (UUID) -> Content
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    private var en: Bool { language == .english }

    private var rowShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isDragging ? 8 : (isVisualFirst ? 10 : 0),
            bottomLeadingRadius: isDragging ? 8 : (isVisualLast ? 10 : 0),
            bottomTrailingRadius: isDragging ? 8 : (isVisualLast ? 10 : 0),
            topTrailingRadius: isDragging ? 8 : (isVisualFirst ? 10 : 0))
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10.5))
                .foregroundStyle(isDragging ? AppTheme.accent(for: colorScheme) : .secondary)
                .opacity(canReorder ? 1 : 0.35)
                .frame(width: 16, height: SettingsFormMetrics.rowContentHeight)
                .help(en ? "Drag to reorder" : "拖动以排序")
            content(refID)
        }
        .padding(.horizontal, 10)
        .frame(height: OverrideCatalogRows<Content>.rowPitch)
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
            if !isDragging && !isVisualLast {
                Divider()
            }
        }
        .contentShape(rowShape)
        .onHover { hovered = $0 }
        .gesture(
            DragGesture(minimumDistance: canReorder ? 4 : 100_000, coordinateSpace: .named(coordSpace))
                .updating(isDragGestureActive) { _, active, _ in
                    if canReorder { active = true }
                }
                .onChanged { value in
                    guard canReorder else { return }
                    onDragChanged(value.translation.height)
                }
                .onEnded { _ in
                    guard canReorder else { return }
                    onDragEnded()
                }
        )
    }
}

@MainActor
struct OverridesSettingsPage: View {
    let state: AppState
    let draft: OverridesDraftModel

    @State private var editRequest: OverrideEditRequest?
    @State private var referenceDetail: OverrideReferenceDetail?
    @State private var removalRequest: OverrideRemovalRequest?

    private var en: Bool { state.language == .english }

    private func locations(for id: UUID) -> [String] {
        var result: [String] = []
        if draft.globalIDs.contains(id) {
            result.append(en ? "Global Overrides" : "全局覆写")
        }
        for sub in state.subscriptions where sub.enabledOverrideIDs.contains(id) {
            result.append(en ? "Subscription · \(sub.name)" : "订阅 · \(sub.name)")
        }
        return result
    }

    private var globalRefsBinding: Binding<[UUID]> {
        Binding(
            get: { draft.globalIDs },
            set: { draft.setGlobalIDs($0) })
    }

    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: draft.library.map { ($0.id, $0.name) })
        let globalIDs = draft.globalIDs
        Form {
            Section {
                OverrideCatalogRows(
                    order: { globalIDs },
                    emptyText: en ? "No global overrides added." : "暂无全局覆写。",
                    language: state.language,
                    reorder: { draft.setGlobalIDs($0) }
                ) { refID in
                    let name = names[refID] ?? (en ? "Unavailable" : "不可用")
                    Image(systemName: "link")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    Text(name).font(.system(size: 13)).lineLimit(1)
                    Spacer(minLength: 4)
                    WindowIconButton(
                        symbol: "minus.circle",
                        title: en ? "Remove" : "移除",
                        size: 22,
                        destructive: true
                    ) {
                        draft.removeFromGlobal(refID)
                    }
                }
            } header: {
                HStack {
                    Text(en ? "Global Overrides" : "全局覆写")
                    Spacer()
                    OverrideReferenceMenu(
                        library: draft.library.map { ($0.id, $0.name) },
                        references: globalRefsBinding,
                        language: state.language)
                }
            } footer: {
                Text(
                    en
                        ? "Global overrides apply in order before per-subscription overrides. Drag to reorder."
                        : "全局覆写按顺序作用于所有订阅，优先于订阅专属覆写。拖动可调整顺序。"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }

            Section {
                OverrideCatalogRows(
                    order: { draft.library.map(\.id) },
                    emptyText: en ? "No overrides in library." : "覆写库为空。",
                    language: state.language,
                    reorder: { draft.reorderLibrary($0) }
                ) { refID in
                    if let entry = draft.library.first(where: { $0.id == refID }) {
                        let refs = locations(for: refID)
                        Image(systemName: "doc.text")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(entry.name)
                            .font(.system(size: 13))
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: 4)
                        Button {
                            referenceDetail = OverrideReferenceDetail(name: entry.name, locations: refs)
                        } label: {
                            Text(en ? "\(refs.count) refs" : "\(refs.count) 处引用")
                        }
                        .buttonStyle(WindowActionStyle.section)
                        .help(en ? "View override references" : "查看引用位置")
                        WindowIconButton(symbol: "square.and.pencil", title: en ? "Edit" : "编辑", size: 22) {
                            editRequest = OverrideEditRequest(existing: entry)
                        }
                        WindowIconButton(
                            symbol: "trash", title: en ? "Delete" : "删除", size: 22, destructive: true
                        ) {
                            removalRequest = OverrideRemovalRequest(
                                targetID: refID,
                                name: entry.name,
                                referenceCount: refs.count)
                        }
                    }
                }
            } header: {
                HStack {
                    Text(en ? "Override Library" : "覆写库")
                    Spacer()
                    Button {
                        editRequest = OverrideEditRequest(existing: nil)
                    } label: {
                        Label(en ? "New" : "新建", systemImage: "plus")
                    }
                    .buttonStyle(WindowActionStyle())
                }
            } footer: {
                Text(
                    en
                        ? "Drag to reorder. Click Save in the top-right corner to validate and apply changes."
                        : "拖动可调整顺序。修改完成后点击右上角「保存」统一校验并生效。"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            draft.loadIfNeeded(from: state)
        }
        .sheet(item: $editRequest) { req in
            OverrideEditorSheet(
                existing: req.existing,
                initialYAMLText: req.existing.map { draft.yamlForEditing(id: $0.id, storage: state.storage) },
                existingNames: Set(
                    draft.library.filter { $0.id != req.existing?.id }.map { $0.name.lowercased() }),
                language: state.language
            ) { committedName, committedYAML in
                draft.upsertOverride(id: req.existing?.id, name: committedName, yaml: committedYAML)
            }
        }
        .sheet(item: $referenceDetail) { detail in
            OverrideReferencesSheet(detail: detail, language: state.language)
        }
        .alert(
            en ? "Delete Override?" : "删除覆写？",
            isPresented: Binding(get: { removalRequest != nil }, set: { if !$0 { removalRequest = nil } })
        ) {
            Button(en ? "Delete" : "删除", role: .destructive) {
                if let req = removalRequest {
                    removalRequest = nil
                    draft.deleteFromLibrary(req.targetID)
                }
            }
            Button(en ? "Cancel" : "取消", role: .cancel) { removalRequest = nil }
        } message: {
            if let req = removalRequest {
                if req.referenceCount > 0 {
                    Text(
                        en
                            ? "\"\(req.name)\" is referenced in \(req.referenceCount) place(s). Deleting it will also remove those references after saving."
                            : "“\(req.name)”当前有 \(req.referenceCount) 处引用，删除后将在保存时一并移除这些引用。")
                } else {
                    Text(
                        en
                            ? "Delete \"\(req.name)\" from the library? Click Save to apply."
                            : "将从覆写库中删除“\(req.name)”，点击右上角「保存」后生效。")
                }
            }
        }
    }
}

@MainActor
private struct OverrideReferencesSheet: View {
    let detail: OverrideReferenceDetail
    let language: AppLanguage
    @State private var copyFeedback = TransientFeedback()
    @Environment(\.dismiss) private var dismiss

    private var en: Bool { language == .english }

    private var bodyText: String {
        if detail.locations.isEmpty {
            return en ? "Not referenced by Global Overrides or any subscription." : "当前未被全局覆写或任何订阅引用。"
        }
        return detail.locations.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(detail.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(
                        en
                            ? "Referenced in \(detail.locations.count) place(s)"
                            : "共 \(detail.locations.count) 处引用"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button(copyFeedback.isActive ? (en ? "Copied" : "已复制") : (en ? "Copy" : "复制")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bodyText, forType: .string)
                    copyFeedback.trigger()
                }
                Button(en ? "Done" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if detail.locations.isEmpty {
                        Text(bodyText)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(detail.locations.enumerated()), id: \.offset) { _, loc in
                            HStack(spacing: 8) {
                                Image(systemName: "link")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text(loc)
                                    .font(.system(size: 12.5))
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.09))
                    .allowsHitTesting(false)
            }
        }
        .padding(24)
        .frame(width: NativeSheetGeometry.catalogDetail.width, height: 320)
        .background(Color(nsColor: .textBackgroundColor))
        .onDisappear {
            copyFeedback.cancel()
        }
    }
}

@MainActor
private struct OverrideEditorSheet: View {
    let existing: OverrideDraftItem?
    let initialYAMLText: String?
    let existingNames: Set<String>
    let language: AppLanguage
    let onCommit: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var yaml = ""
    @State private var initialName = ""
    @State private var initialYAML = ""
    @State private var isYAMLDirty = false
    @State private var errorText: String?
    @State private var confirmingDiscard = false

    private var en: Bool { language == .english }

    private var hasChanges: Bool {
        name != initialName || isYAMLDirty
    }

    private var nameIssue: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return en ? "Name is required." : "名称不能为空。" }
        if existingNames.contains(trimmed.lowercased()) {
            return en ? "An override with this name already exists." : "已存在同名覆写。"
        }
        return nil
    }

    private func requestCancel() {
        if hasChanges {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    private func commit() {
        guard nameIssue == nil else { return }
        if !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                _ = try YAMLCodec.parseOptionalMapping(yaml)
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
        }
        onCommit(name.trimmingCharacters(in: .whitespacesAndNewlines), yaml)
        dismiss()
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                Text(existing == nil ? (en ? "New Override" : "新建覆写") : (en ? "Edit Override" : "编辑覆写"))
                    .font(.system(size: 16, weight: .semibold))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Text(en ? "Name" : "名称").font(.system(size: 12)).frame(width: 90, alignment: .leading)
                        TextField(en ? "Required" : "必填", text: $name)
                            .suppressSystemTextAssistants()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13))
                    }
                    if !name.isEmpty, let nameIssue {
                        Text(nameIssue).font(.system(size: 11)).foregroundStyle(.red)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(en ? "YAML Content" : "YAML 内容").font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 4)
                        Text(
                            en
                                ? "Supports key!, +key, key+, <key>"
                                : "支持 key! 整块覆盖 · +key 前插 · key+ 后插 · <key> 转义"
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .help(
                            en
                                ? "Merged in 4 stages (key → key! → +key → key+): key! discards subscription and plain key values, merging multiple key! blocks across overrides using normal rules (deep-merging mappings, replacing arrays; nested +key / key+ arrays inside key! are supported). +key / key+ prepend or append array items."
                                : "按 key → key! → +key → key+ 分段生效：出现 key! 时屏蔽订阅与普通 key，多个文件的 key! 按正常 key 规则合并（字典深度合并、数组后盖前，key! 内部子数组也可直接用 +key / key+）；+key / key+ 用于数组头尾增补。"
                        )
                    }
                    NativeYAMLEditor(text: $yaml, onEscape: requestCancel)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        }
                }
                Text(
                    en
                        ? "Changes stay in draft until you click Save in the top-right corner."
                        : "修改暂存于草稿，点击右上角「保存」后统一校验并生效。"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)

            SheetActionFooter {
                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .help(errorText)
                }
                Spacer()
                SheetCancelButton(title: en ? "Cancel" : "取消") { requestCancel() }
                Button(en ? "Done" : "完成") {
                    commit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(nameIssue != nil || (existing != nil && !hasChanges))
            }
        }
        .frame(
            width: NativeSheetGeometry.overrideEditor.width, height: NativeSheetGeometry.overrideEditor.height
        )
        .background(Color(nsColor: .textBackgroundColor))
        .background(SheetUnsavedChangesTracker(hasUnsavedChanges: hasChanges))
        .interactiveDismissDisabled(hasChanges)
        .onExitCommand { requestCancel() }
        .onChange(of: name) { _, _ in errorText = nil }
        .onChange(of: yaml) { _, newValue in
            isYAMLDirty = (newValue != initialYAML)
            errorText = nil
        }
        .confirmationDialog(
            en ? "Discard unsaved changes?" : "放弃未保存的修改？",
            isPresented: $confirmingDiscard
        ) {
            Button(en ? "Discard" : "放弃修改", role: .destructive) { dismiss() }
            Button(en ? "Keep Editing" : "继续编辑", role: .cancel) {}
        }
        .onAppear {
            if let existing {
                name = existing.name
                yaml = initialYAMLText ?? ""
            } else {
                yaml = "dns:\n  enable: true\n"
            }
            initialName = name
            initialYAML = yaml
            isYAMLDirty = false
        }
    }
}

// MARK: - 6. External Resources (GEO) Settings Page

@MainActor
struct ResourcesSettingsPage: View {
    let state: AppState
    @Binding var draft: GeoSettings
    @Binding var rawFieldTexts: [SettingsValidationField: String]
    @Binding var rawFieldErrors: [SettingsValidationField: String]

    private var en: Bool { state.language == .english }

    private func rawTextBinding(for field: SettingsValidationField) -> Binding<String?> {
        Binding(
            get: { rawFieldTexts[field] },
            set: { newVal in
                if let newVal {
                    rawFieldTexts[field] = newVal
                } else {
                    rawFieldTexts.removeValue(forKey: field)
                }
            })
    }

    private func updateFieldError(_ field: SettingsValidationField, _ message: String?) {
        if let message {
            rawFieldErrors[field] = message
        } else {
            rawFieldErrors.removeValue(forKey: field)
        }
    }

    var body: some View {
        Form {
            Section(en ? "GEO Data Sources" : "GEO 数据源") {
                GEOAddressRow(
                    title: "GeoIP",
                    url: $draft.geoIPURL,
                    first: true,
                    language: state.language,
                    rawText: rawTextBinding(for: .geoIPURL)
                ) { updateFieldError(.geoIPURL, $0) }
                GEOAddressRow(
                    title: "GeoSite",
                    url: $draft.geoSiteURL,
                    language: state.language,
                    rawText: rawTextBinding(for: .geoSiteURL)
                ) { updateFieldError(.geoSiteURL, $0) }
                GEOAddressRow(
                    title: "MMDB",
                    url: $draft.mmdbURL,
                    language: state.language,
                    rawText: rawTextBinding(for: .mmdbURL)
                ) { updateFieldError(.mmdbURL, $0) }
                GEOAddressRow(
                    title: "ASN",
                    url: $draft.asnURL,
                    last: true,
                    language: state.language,
                    rawText: rawTextBinding(for: .asnURL)
                ) { updateFieldError(.asnURL, $0) }
            }

            Section {
                Picker(en ? "GEO Format" : "数据格式", selection: $draft.datMode) {
                    Text(verbatim: "DB / MMDB").tag(false)
                    Text(verbatim: "DAT").tag(true)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Toggle(en ? "Auto Update" : "自动更新", isOn: $draft.autoUpdate)
                    .frame(height: SettingsFormMetrics.rowContentHeight)

                HStack {
                    Text(en ? "Update Interval" : "更新间隔")
                    Spacer()
                    ValidatedIntTextField(
                        title: "",
                        labelsHidden: true,
                        value: $draft.intervalHours,
                        range: 1...720,
                        isEnabled: draft.autoUpdate,
                        width: 44,
                        rawText: rawTextBinding(for: .geoInterval),
                        errorMessage: { _ in en ? "Interval must be 1–720 hours" : "更新间隔需为 1–720 小时" },
                        onErrorChange: { updateFieldError(.geoInterval, $0) })
                    Text(en ? "hours" : "小时").foregroundStyle(.secondary)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
                .disabled(!draft.autoUpdate)
            } header: {
                Text(en ? "GEO Update Settings" : "GEO 更新设置")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}
