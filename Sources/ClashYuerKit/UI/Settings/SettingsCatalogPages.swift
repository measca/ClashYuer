import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 5. Overrides Settings Page

private struct OverrideEditRequest: Identifiable {
    let id = UUID()
    let existing: OverrideDraftItem?
    var initialYAMLText: String? = nil
    var missingBody = false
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
                .font(.system(size: 12)).foregroundStyle(.secondary)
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
                        refID: refID, isVisualFirst: slot == 0, isVisualLast: slot == count - 1,
                        isDragging: isDragging, canReorder: canReorder, coordSpace: coordSpace,
                        language: language, isDragGestureActive: $isDragGestureActive,
                        onDragChanged: { translationY in
                            controller.updateDrag(
                                id: refID, translationY: translationY, rowPitch: Self.rowPitch,
                                baseOrder: { baseOrder })
                        },
                        onDragEnded: { controller.endDrag(rowPitch: Self.rowPitch, apply: reorder) },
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
                if !active { DispatchQueue.main.async { controller.cancelIfAborted() } }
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

    private var rowShape: UnevenRoundedRectangle {
        let topR: CGFloat = isDragging ? 8 : (isVisualFirst ? 10 : 0)
        let botR: CGFloat = isDragging ? 8 : (isVisualLast ? 10 : 0)
        return UnevenRoundedRectangle(
            topLeadingRadius: topR, bottomLeadingRadius: botR,
            bottomTrailingRadius: botR, topTrailingRadius: topR)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10.5))
                .foregroundStyle(isDragging ? AppTheme.accent(for: colorScheme) : .secondary)
                .opacity(canReorder ? 1 : 0.35)
                .frame(width: 16, height: SettingsFormMetrics.rowContentHeight)
                .help(L10n.tr(language, "拖动以排序", "Drag to reorder"))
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
        .overlay(alignment: .bottom) { if !isDragging && !isVisualLast { Divider() } }
        .contentShape(rowShape)
        .onHover { hovered = $0 }
        .gesture(
            DragGesture(minimumDistance: canReorder ? 4 : 100_000, coordinateSpace: .named(coordSpace))
                .updating(isDragGestureActive) { _, active, _ in if canReorder { active = true } }
                .onChanged { if canReorder { onDragChanged($0.translation.height) } }
                .onEnded { _ in if canReorder { onDragEnded() } }
        )
    }
}

@MainActor
struct OverridesSettingsPage: View {
    let state: AppState
    let draft: OverridesDraftModel
    let onError: (String) -> Void

    @State private var editRequest: OverrideEditRequest?
    @State private var referenceDetail: OverrideReferenceDetail?
    @State private var removalRequest: OverrideRemovalRequest?

    private func editOverride(_ entry: OverrideDraftItem) {
        do {
            let yaml = try draft.yamlForEditing(id: entry.id, storage: state.storage)
            editRequest = OverrideEditRequest(existing: entry, initialYAMLText: yaml)
        } catch AppError.notFound {
            editRequest = OverrideEditRequest(existing: entry, missingBody: true)
        } catch {
            onError(state.reportError(error, showToast: false))
        }
    }

    private func locations(for id: UUID) -> [String] {
        var result: [String] = []
        if draft.globalIDs.contains(id) {
            result.append(state.tr("全局覆写", "Global Overrides"))
        }
        for sub in state.subscriptions where sub.enabledOverrideIDs.contains(id) {
            result.append(state.tr("订阅 · \(sub.name)", "Subscription · \(sub.name)"))
        }
        return result
    }

    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: draft.library.map { ($0.id, $0.name) })
        let globalIDs = draft.globalIDs
        let globalRefsBinding = Binding<[UUID]>(
            get: { draft.globalIDs }, set: { draft.setGlobalIDs($0) })

        Form {
            Section {
                OverrideCatalogRows(
                    order: { globalIDs },
                    emptyText: state.tr("暂无全局覆写。", "No global overrides added."),
                    language: state.language,
                    reorder: { draft.setGlobalIDs($0) }
                ) { refID in
                    Image(systemName: "link")
                        .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 16)
                    Text(names[refID] ?? state.tr("不可用", "Unavailable")).font(.system(size: 13)).lineLimit(1)
                    Spacer(minLength: 4)
                    WindowIconButton(
                        symbol: "minus.circle", title: state.tr("移除", "Remove"), size: 22, destructive: true
                    ) { draft.removeFromGlobal(refID) }
                }
            } header: {
                HStack {
                    Text(state.tr("全局覆写", "Global Overrides"))
                    Spacer()
                    OverrideReferenceMenu(
                        library: draft.library.map { ($0.id, $0.name) },
                        references: globalRefsBinding, language: state.language)
                }
            } footer: {
                Text(
                    state.tr(
                        "全局覆写按顺序最先作用于所有订阅，同名项可被订阅专属覆写覆盖。拖动可调整顺序。",
                        "Global overrides apply first in order, and matching keys can be overridden by per-subscription overrides. Drag to reorder."
                    )
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Section {
                OverrideCatalogRows(
                    order: { draft.library.map(\.id) },
                    emptyText: state.tr("覆写库为空。", "No overrides in library."),
                    language: state.language,
                    reorder: { draft.reorderLibrary($0) }
                ) { refID in
                    if let entry = draft.library.first(where: { $0.id == refID }) {
                        let refs = locations(for: refID)
                        Image(systemName: "doc.text")
                            .font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
                        Text(entry.name).font(.system(size: 13)).lineLimit(1).layoutPriority(1)
                        Spacer(minLength: 4)
                        Button {
                            referenceDetail = OverrideReferenceDetail(name: entry.name, locations: refs)
                        } label: {
                            Text(state.tr("\(refs.count) 处引用", "\(refs.count) refs"))
                        }
                        .buttonStyle(WindowActionStyle.section)
                        .help(state.tr("查看引用位置", "View override references"))
                        WindowIconButton(
                            symbol: "square.and.pencil", title: state.tr("编辑", "Edit"), size: 22
                        ) { editOverride(entry) }
                        WindowIconButton(
                            symbol: "trash", title: state.tr("删除", "Delete"), size: 22, destructive: true
                        ) {
                            removalRequest = OverrideRemovalRequest(
                                targetID: refID, name: entry.name, referenceCount: refs.count)
                        }
                    }
                }
            } header: {
                HStack {
                    Text(state.tr("覆写库", "Override Library"))
                    Spacer()
                    Button {
                        editRequest = OverrideEditRequest(existing: nil)
                    } label: {
                        Label(state.tr("新建", "New"), systemImage: "plus")
                    }
                    .buttonStyle(WindowActionStyle())
                }
            } footer: {
                Text(
                    state.tr(
                        "拖动可调整顺序。修改完成后点击右上角「保存」统一校验并生效。",
                        "Drag to reorder. Click Save in the top-right corner to validate and apply changes.")
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { draft.loadIfNeeded(from: state) }
        .sheet(item: $editRequest) { req in
            OverrideEditorSheet(
                existing: req.existing,
                initialYAMLText: req.initialYAMLText,
                missingBody: req.missingBody,
                existingNames: Set(
                    draft.library.filter { $0.id != req.existing?.id }.map { $0.name.lowercased() }),
                language: state.language
            ) { draft.upsertOverride(id: req.existing?.id, name: $0, yaml: $1) }
        }
        .sheet(item: $referenceDetail) { OverrideReferencesSheet(detail: $0, language: state.language) }
        .alert(
            state.tr("删除覆写？", "Delete Override?"),
            isPresented: Binding(get: { removalRequest != nil }, set: { if !$0 { removalRequest = nil } })
        ) {
            Button(state.tr("删除", "Delete"), role: .destructive) {
                if let req = removalRequest {
                    removalRequest = nil
                    draft.deleteFromLibrary(req.targetID)
                }
            }
            Button(state.tr("取消", "Cancel"), role: .cancel) { removalRequest = nil }
        } message: {
            if let req = removalRequest {
                Text(
                    req.referenceCount > 0
                        ? state.tr(
                            "“\(req.name)”当前有 \(req.referenceCount) 处引用，删除后将在保存时一并移除这些引用。",
                            "\"\(req.name)\" is referenced in \(req.referenceCount) place(s). Deleting it will also remove those references after saving."
                        )
                        : state.tr(
                            "将从覆写库中删除“\(req.name)”，点击右上角「保存」后生效。",
                            "Delete \"\(req.name)\" from the library? Click Save to apply."))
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

    private var bodyText: String {
        detail.locations.isEmpty
            ? L10n.tr(language, "当前未被全局覆写或任何订阅引用。", "Not referenced by Global Overrides or any subscription.")
            : detail.locations.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(detail.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(
                        L10n.tr(
                            language, "共 \(detail.locations.count) 处引用",
                            "Referenced in \(detail.locations.count) place(s)")
                    )
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button(
                    copyFeedback.isActive
                        ? L10n.tr(language, "已复制", "Copied") : L10n.tr(language, "复制", "Copy")
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bodyText, forType: .string)
                    copyFeedback.trigger()
                }
                Button(L10n.tr(language, "完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if detail.locations.isEmpty {
                        Text(bodyText).font(.system(size: 12)).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(detail.locations.enumerated()), id: \.offset) { _, loc in
                            HStack(spacing: 8) {
                                Image(systemName: "link").font(.system(size: 11)).foregroundStyle(.secondary)
                                Text(loc).font(.system(size: 12.5)).textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.09)).allowsHitTesting(false)
            }
        }
        .padding(24)
        .frame(width: NativeSheetGeometry.catalogDetail.width, height: 320)
        .background(Color(nsColor: .textBackgroundColor))
        .onDisappear { copyFeedback.cancel() }
    }
}

@MainActor
private struct OverrideEditorSheet: View {
    let existing: OverrideDraftItem?
    let initialYAMLText: String?
    let missingBody: Bool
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

    private var hasChanges: Bool { name != initialName || isYAMLDirty }

    private var nameIssue: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return L10n.tr(language, "名称不能为空。", "Name is required.") }
        if existingNames.contains(trimmed.lowercased()) {
            return L10n.tr(language, "已存在同名覆写。", "An override with this name already exists.")
        }
        return nil
    }

    private func requestCancel() {
        if hasChanges { confirmingDiscard = true } else { dismiss() }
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
                Text(
                    existing == nil
                        ? L10n.tr(language, "新建覆写", "New Override")
                        : L10n.tr(language, "编辑覆写", "Edit Override")
                )
                .font(.system(size: 16, weight: .semibold))

                if missingBody {
                    Text(
                        L10n.tr(
                            language, "找不到覆写文件。填写 YAML 并保存即可重建。",
                            "The override file is missing. Enter YAML and save to recreate it.")
                    )
                    .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Text(L10n.tr(language, "名称", "Name"))
                            .font(.system(size: 12)).frame(width: 90, alignment: .leading)
                        TextField(L10n.tr(language, "必填", "Required"), text: $name)
                            .suppressSystemTextAssistants().textFieldStyle(.roundedBorder)
                            .font(.system(size: 13))
                    }
                    if !name.isEmpty, let nameIssue {
                        Text(nameIssue).font(.system(size: 11)).foregroundStyle(.red)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(L10n.tr(language, "YAML 内容", "YAML Content"))
                            .font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 4)
                        Text(
                            L10n.tr(
                                language, "支持 key! 整块覆盖 · +key 前插 · key+ 后插 · <key> 转义",
                                "Supports key!, +key, key+, <key>")
                        )
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .help(
                            L10n.tr(
                                language,
                                "按 key → key! → +key → key+ 分段生效：出现 key! 时屏蔽订阅与普通 key，多个文件的 key! 按正常 key 规则合并（字典深度合并、数组后盖前，key! 内部子数组也可直接用 +key / key+）；+key / key+ 用于数组头尾增补。",
                                "Merged in 4 stages (key → key! → +key → key+): key! discards subscription and plain key values, merging multiple key! blocks across overrides using normal rules (deep-merging mappings, replacing arrays; nested +key / key+ arrays inside key! are supported). +key / key+ prepend or append array items."
                            ))
                    }
                    NativeYAMLEditor(text: $yaml, onEscape: requestCancel)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        }
                }
                Text(
                    L10n.tr(
                        language,
                        "修改暂存于草稿，点击右上角「保存」后统一校验并生效。",
                        "Changes stay in draft until you click Save in the top-right corner.")
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24).padding(.top, 24)

            SheetActionFooter {
                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(.red).lineLimit(2).help(errorText)
                }
                Spacer()
                SheetCancelButton(title: L10n.tr(language, "取消", "Cancel"), action: requestCancel)
                Button(L10n.tr(language, "完成", "Done"), action: commit)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(nameIssue != nil || (existing != nil && !hasChanges))
            }
        }
        .frame(
            width: NativeSheetGeometry.overrideEditor.width, height: NativeSheetGeometry.overrideEditor.height
        )
        .sheetUnsavedGuard(
            hasUnsaved: hasChanges, confirmingDiscard: $confirmingDiscard,
            language: language, onRequestCancel: requestCancel, onDiscard: { dismiss() }
        )
        .onChange(of: name) { _, _ in errorText = nil }
        .onChange(of: yaml) { _, newValue in
            isYAMLDirty = (newValue != initialYAML)
            errorText = nil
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

    var body: some View {
        let lang = state.language
        Form {
            Section(state.tr("GEO 数据源", "GEO Data Sources")) {
                GEOAddressRow(
                    title: "GeoIP", url: $draft.geoIPURL, first: true, language: lang,
                    rawText: $rawFieldTexts.optionalValue(for: .geoIPURL)
                ) { $rawFieldErrors.setOptional($0, for: .geoIPURL) }
                GEOAddressRow(
                    title: "GeoSite", url: $draft.geoSiteURL, language: lang,
                    rawText: $rawFieldTexts.optionalValue(for: .geoSiteURL)
                ) { $rawFieldErrors.setOptional($0, for: .geoSiteURL) }
                GEOAddressRow(
                    title: "MMDB", url: $draft.mmdbURL, language: lang,
                    rawText: $rawFieldTexts.optionalValue(for: .mmdbURL)
                ) { $rawFieldErrors.setOptional($0, for: .mmdbURL) }
                GEOAddressRow(
                    title: "ASN", url: $draft.asnURL, last: true, language: lang,
                    rawText: $rawFieldTexts.optionalValue(for: .asnURL)
                ) { $rawFieldErrors.setOptional($0, for: .asnURL) }
            }

            Section(state.tr("GEO 更新设置", "GEO Update Settings")) {
                Picker(state.tr("数据格式", "GEO Format"), selection: $draft.datMode) {
                    Text(verbatim: "DB / MMDB").tag(false)
                    Text(verbatim: "DAT").tag(true)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                Toggle(state.tr("自动更新", "Auto Update"), isOn: $draft.autoUpdate)
                    .frame(height: SettingsFormMetrics.rowContentHeight)

                HStack {
                    Text(state.tr("更新间隔", "Update Interval"))
                    Spacer()
                    ValidatedIntTextField(
                        title: "", labelsHidden: true, value: $draft.intervalHours,
                        range: 1...720, isEnabled: draft.autoUpdate, width: 44,
                        rawText: $rawFieldTexts.optionalValue(for: .geoInterval),
                        errorMessage: { _ in state.tr("更新间隔需为 1–720 小时", "Interval must be 1–720 hours") },
                        onErrorChange: { $rawFieldErrors.setOptional($0, for: .geoInterval) })
                    Text(state.tr("小时", "hours")).foregroundStyle(.secondary)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)
                .disabled(!draft.autoUpdate)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}
