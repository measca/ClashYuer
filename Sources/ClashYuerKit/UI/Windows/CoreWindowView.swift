import AppKit
import SwiftUI

// MARK: - Standalone Core & Maintenance Window

@MainActor
public struct CoreWindowView: View {
    public let state: AppState
    @State private var presentedError: String?

    public init(state: AppState) {
        self.state = state
    }

    private var en: Bool { state.language == .english }

    public var body: some View {
        ZStack(alignment: .top) {
            CoreMaintenancePage(state: state, onError: presentLocalError)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    Color.clear.frame(height: WindowTitleMetrics.height)
                }

            FeatureHeader(
                title: state.t("window.core", fallback: en ? "Core & Maintenance" : "内核与维护"),
                language: state.language,
                showsPinButton: false
            ) {
                EmptyView()
            }
            .background(alignment: .top) {
                NativeHeaderMaterial()
                    .frame(height: WindowTitleMetrics.height + 16)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .alert(
            en ? "Error" : "操作失败",
            isPresented: Binding(
                get: { presentedError != nil },
                set: { if !$0 { dismissPresentedError() } })
        ) {
            Button(en ? "Copy Error" : "复制错误") {
                if let msg = presentedError {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(msg, forType: .string)
                }
                dismissPresentedError()
            }
            Button(en ? "OK" : "确认", role: .cancel) {
                dismissPresentedError()
            }
        } message: {
            Text(presentedError ?? "")
        }
    }

    private func presentLocalError(_ message: String) {
        guard !message.isEmpty else { return }
        presentedError = message
    }

    private func dismissPresentedError() {
        let dismissed = presentedError
        presentedError = nil
        if state.lastError == dismissed {
            state.lastError = nil
        }
    }
}

// MARK: - Core & Maintenance Content Page

@MainActor
struct CoreMaintenancePage: View {
    let state: AppState
    var onError: (@MainActor (String) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var providers: [ProviderInfo] = []
    @State private var resolvableProviderIDs: Set<String> = []
    @State private var refreshingProviderIDs: Set<String> = []
    @State private var inspectedProvider: ProviderInfo?
    @State private var confirmingCache: String?
    @State private var confirmingUninstallHelper = false
    @State private var showingRecovery = false
    @State private var geoFeedback = TransientFeedback()
    @State private var dnsFeedback = TransientFeedback()
    @State private var fakeIPFeedback = TransientFeedback()
    @State private var upToDateFeedback = TransientFeedback()
    @State private var hostWindow = WeakWindowBox()

    private var en: Bool { state.language == .english }

    var body: some View {
        let dnsCleared = dnsFeedback.isActive
        let fakeIPCleared = fakeIPFeedback.isActive
        let geoSent = geoFeedback.isActive
        Form {
            Section(en ? "Core" : "内核") {
                coreStatusRow
                coreUpdateRow
            }

            Section(state.t("settings.controller", fallback: en ? "Controller" : "管理接口")) {
                LabeledContent(en ? "Connection Status" : "连接状态") {
                    if state.coreState.isRunning {
                        Text(en ? "Connected" : "已连接").foregroundStyle(.green)
                    } else {
                        Text(en ? "Stopped" : "已停止").foregroundStyle(.secondary)
                    }
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                if let info = state.coreState.runningInfo {
                    let localURL = "http://127.0.0.1:\(info.endpoint.port)"
                    HStack(spacing: 8) {
                        Text(en ? "Local Address" : "本机地址")
                        Spacer(minLength: 4)
                        Text(localURL)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        CopyIconButton(
                            title: en ? "Copy" : "复制",
                            copiedTitle: en ? "Copied" : "已复制",
                            size: 26
                        ) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(localURL, forType: .string)
                        }
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)

                    LabeledContent(en ? "LAN Access" : "局域网访问") {
                        Text(info.controllerAllowLAN ? "0.0.0.0:\(info.endpoint.port)" : (en ? "Off" : "关闭"))
                            .foregroundStyle(.secondary)
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                }
            }

            Section(en ? "Cache Actions" : "缓存清理") {
                actionRow(
                    title: en ? "Clear DNS Cache" : "清理 DNS 缓存",
                    symbol: "network",
                    trailing: dnsCleared ? "checkmark" : "trash",
                    detail: dnsCleared ? (en ? "Cleared" : "已清理") : nil,
                    detailColor: .green,
                    first: true, last: false
                ) {
                    confirmingCache = "dns"
                }
                .disabled(!state.coreState.isRunning || state.isCoreLifecycleBusy)

                actionRow(
                    title: en ? "Clear FakeIP Cache" : "清理 FakeIP 缓存",
                    symbol: "arrow.triangle.2.circlepath",
                    trailing: fakeIPCleared ? "checkmark" : "trash",
                    detail: fakeIPCleared ? (en ? "Cleared" : "已清理") : nil,
                    detailColor: .green,
                    first: false, last: true
                ) {
                    confirmingCache = "fakeip"
                }
                .disabled(!state.coreState.isRunning || state.isCoreLifecycleBusy)
            }

            Section(en ? "Directories" : "数据目录") {
                actionRow(
                    title: en ? "Open Subscriptions Directory" : "打开订阅目录", symbol: "folder",
                    trailing: "arrow.up.forward.square", first: true
                ) {
                    state.openDirectory(.sources)
                }
                actionRow(
                    title: en ? "Open Logs Directory" : "打开日志目录", symbol: "doc.text",
                    trailing: "arrow.up.forward.square"
                ) {
                    state.openDirectory(.logs)
                }
                actionRow(
                    title: en ? "Open Cores Directory" : "打开内核目录", symbol: "cpu",
                    trailing: "arrow.up.forward.square"
                ) {
                    state.openDirectory(.installations)
                }
                actionRow(
                    title: en ? "Open Application Data Directory" : "打开数据根目录", symbol: "externaldrive",
                    trailing: "arrow.up.forward.square", last: true
                ) {
                    state.openDirectory(.applicationData)
                }
            }

            Section(en ? "Maintenance" : "其他维护") {
                actionRow(
                    title: en ? "Update GEO Data" : "更新 GEO 数据",
                    symbol: "globe.asia.australia",
                    trailing: "arrow.clockwise",
                    detail: geoCommandDetail,
                    detailColor: geoSent && !state.isGeoUpdating ? .green : .secondary,
                    first: true,
                    last: false
                ) {
                    triggerGeoUpdate()
                }
                .disabled(!state.coreState.isRunning || state.isCoreLifecycleBusy || state.isGeoUpdating)
                actionRow(
                    title: state.hasLegacyLocalHelperDaemon
                        ? (en ? "Migrate Privileged Helper" : "迁移特权助手至正式服务")
                        : (en ? "Authorize Privileged Helper" : "授权特权助手"),
                    symbol: "lock.shield",
                    trailing: "key",
                    detail: state.isHelperAuthBusy
                        ? (en ? "Authorizing…" : "授权中…")
                        : helperStatusText,
                    detailColor: state.helperAuthStatus == .enabled && !state.hasLegacyLocalHelperDaemon
                        ? .green : .secondary,
                    first: false,
                    last: false
                ) {
                    Task { await state.authorizeHelperInteractive(anchorWindow: hostWindow.value) }
                }
                .disabled(state.isHelperAuthBusy)

                if state.helperAuthStatus == .enabled || state.helperAuthStatus == .needsApproval
                    || state.hasInstalledLocalHelper
                {
                    actionRow(
                        title: en ? "Uninstall Privileged Helper…" : "卸载特权助手…",
                        symbol: "trash.slash",
                        trailing: "xmark.shield",
                        first: false,
                        last: false
                    ) {
                        confirmingUninstallHelper = true
                    }
                    .disabled(state.isHelperAuthBusy || state.isCoreLifecycleBusy)
                }

                actionRow(
                    title: en ? "System Network Recovery…" : "系统网络恢复…",
                    symbol: "bandage",
                    trailing: "chevron.right",
                    first: false,
                    last: true
                ) {
                    showingRecovery = true
                }
            }

            providerSection(
                title: en ? "Proxy Providers" : "代理集合",
                items: providers.filter { $0.kind == .proxy })
            providerSection(
                title: en ? "Rule Providers" : "规则集合",
                items: providers.filter { $0.kind == .rule })
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(HostWindowReader(box: hostWindow))
        .task(id: state.coreState) { await loadProviders() }
        .onAppear { state.refreshHelperStatus() }
        .onDisappear {
            geoFeedback.cancel()
            dnsFeedback.cancel()
            fakeIPFeedback.cancel()
            upToDateFeedback.cancel()
            inspectedProvider = nil
            providers.removeAll(keepingCapacity: false)
            resolvableProviderIDs.removeAll(keepingCapacity: false)
            refreshingProviderIDs.removeAll(keepingCapacity: false)
            state.clearCachedProviderPaths()
        }
        .sheet(isPresented: $showingRecovery) {
            NetworkRecoverySheet(state: state)
        }
        .sheet(item: $inspectedProvider) { provider in
            ProviderInformationSheet(state: state, provider: provider) {
                await loadProviders()
            }
        }
        .confirmationDialog(
            en ? "Uninstall Privileged Helper?" : "确认卸载特权助手？",
            isPresented: $confirmingUninstallHelper
        ) {
            Button(en ? "Uninstall" : "卸载", role: .destructive) {
                Task {
                    if let err = await state.uninstallHelperInteractive(),
                        !err.isEmpty
                    {
                        onError?(err)
                    }
                }
            }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        } message: {
            Text(
                en
                    ? "System Proxy and TUN will be disabled and the background helper service will be removed."
                    : "将关闭系统代理与 TUN 虚拟网卡，并移除后台特权助手服务。")
        }
        .confirmationDialog(
            confirmingCache == "dns"
                ? (en ? "Clear DNS Cache?" : "确认清理 DNS 缓存？")
                : (en ? "Clear FakeIP Cache?" : "确认清理 FakeIP 缓存？"),
            isPresented: Binding(get: { confirmingCache != nil }, set: { if !$0 { confirmingCache = nil } })
        ) {
            Button(en ? "Clear" : "清理", role: .destructive) {
                let target = confirmingCache
                confirmingCache = nil
                Task {
                    let err: String?
                    if target == "dns" {
                        err = await state.clearDNSCache(showErrorToast: false, showSuccessToast: false)
                    } else if target == "fakeip" {
                        err = await state.clearFakeIPCache(showErrorToast: false, showSuccessToast: false)
                    } else {
                        err = nil
                    }
                    if let err, !err.isEmpty {
                        onError?(err)
                    } else if target == "dns" {
                        dnsFeedback.trigger(duration: .milliseconds(2500))
                    } else if target == "fakeip" {
                        fakeIPFeedback.trigger(duration: .milliseconds(2500))
                    }
                }
            }
            Button(en ? "Cancel" : "取消", role: .cancel) { confirmingCache = nil }
        }
    }

    private var coreStatusRow: some View {
        let isRunning = state.coreState.isRunning
        let isTransitioning =
            state.isCoreLifecycleBusy || state.coreState == .starting || state.coreState == .stopping
        let inst = state.selectedInstallation
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "cpu")
                    .font(.system(size: 27, weight: .light))
                    .foregroundStyle(.secondary)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(inst?.engineID.capitalized ?? (en ? "Core" : "代理内核"))
                        .font(.system(size: 14, weight: .semibold))
                    if let inst {
                        Text("\(inst.version) · \(CoreArchitecture.current.rawValue)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(en ? "No core installed" : "尚未安装内核")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    Task {
                        let err =
                            isRunning
                            ? await state.restartCore(showErrorToast: false)
                            : await state.startCore(showErrorToast: false)
                        if let err, !err.isEmpty {
                            onError?(err)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isTransitioning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Circle().fill(isRunning ? Color.green : .secondary).frame(width: 5, height: 5)
                        }
                        Text(isRunning ? (en ? "Running" : "运行中") : (en ? "Stopped" : "已停止"))
                        if !isTransitioning {
                            Image(systemName: isRunning ? "arrow.clockwise" : "play")
                                .font(.system(size: 10, weight: .medium))
                        }
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(WindowActionStyle(minWidth: 78, height: 28, inset: 5))
                .disabled(
                    inst == nil || state.selectedSubscription == nil || isTransitioning
                        || state.isNetworkRecoveryBusy
                )
                .help(
                    isRunning
                        ? (en ? "Click to restart core" : "点击重启内核") : (en ? "Click to start core" : "点击启动内核"))
            }
            .frame(minHeight: 44)
        }
        .padding(.vertical, 4)
    }

    private var coreUpdateRow: some View {
        let isChecking = state.isCheckingCoreUpdate
        let isDownloading = state.isDownloadingCore
        return Group {
            if state.selectedInstallation == nil {
                Button {
                    triggerDownloadLatestCore()
                } label: {
                    updateRowLabel(
                        title: en ? "Download Core" : "下载内核",
                        detail: coreDownloadDetail,
                        detailColor: .secondary,
                        loading: isChecking || isDownloading,
                        accent: false,
                        trailing: "arrow.down.to.line")
                }
                .buttonStyle(SettingsActionRowStyle(last: true))
                .disabled(isChecking || isDownloading)
            } else if let release = state.availableCoreUpdate, let asset = release.assets.first {
                Button {
                    triggerInstallCoreUpdate(release: release, asset: asset)
                } label: {
                    updateRowLabel(
                        title: en ? "Update Core" : "更新内核",
                        detail: isDownloading
                            ? coreDownloadingText
                            : release.version,
                        detailColor: isDownloading ? .secondary : AppTheme.accent(for: colorScheme),
                        loading: isDownloading,
                        accent: true,
                        trailing: "arrow.down.to.line")
                }
                .buttonStyle(SettingsActionRowStyle(last: true))
                .disabled(isDownloading)
            } else {
                Button {
                    triggerCheckCoreUpdate()
                } label: {
                    updateRowLabel(
                        title: en ? "Check for Core Updates" : "检查内核更新",
                        detail: coreCheckDetail,
                        detailColor: upToDateFeedback.isActive && !isChecking ? .green : .secondary,
                        loading: isChecking,
                        accent: false,
                        trailing: "arrow.clockwise")
                }
                .buttonStyle(SettingsActionRowStyle(last: true))
                .disabled(isChecking || isDownloading)
            }
        }
    }

    private var coreDownloadingText: String {
        if let progress = state.coreDownloadProgress {
            let pct = min(100, max(0, Int((progress * 100).rounded())))
            return en ? "Downloading \(pct)%" : "下载中 \(pct)%"
        }
        return en ? "Downloading…" : "下载中…"
    }

    private var coreDownloadDetail: String? {
        if state.isDownloadingCore { return coreDownloadingText }
        if state.isCheckingCoreUpdate { return en ? "Checking…" : "检查中…" }
        return nil
    }

    private var coreCheckDetail: String? {
        if state.isCheckingCoreUpdate { return en ? "Checking…" : "检查中…" }
        if upToDateFeedback.isActive { return en ? "Up to date" : "已是最新版本" }
        return nil
    }

    private func triggerDownloadLatestCore() {
        upToDateFeedback.cancel()
        Task {
            if let checkErr = await state.checkLatestCoreRelease(showErrorToast: false), !checkErr.isEmpty {
                onError?(checkErr)
                return
            }
            if let release = state.latestRelease, let asset = release.assets.first {
                if let installErr = await state.installCoreRelease(
                    release, asset: asset, showErrorToast: false), !installErr.isEmpty
                {
                    onError?(installErr)
                }
            }
        }
    }

    private func triggerInstallCoreUpdate(release: CoreReleaseInfo, asset: CoreReleaseAsset) {
        upToDateFeedback.cancel()
        Task {
            if let err = await state.installCoreRelease(release, asset: asset, showErrorToast: false),
                !err.isEmpty
            {
                onError?(err)
            }
        }
    }

    private func triggerCheckCoreUpdate() {
        upToDateFeedback.cancel()
        Task {
            if let err = await state.checkLatestCoreRelease(showErrorToast: false), !err.isEmpty {
                onError?(err)
                return
            }
            if state.availableCoreUpdate == nil {
                upToDateFeedback.trigger(duration: .milliseconds(2500))
            }
        }
    }

    private func updateRowLabel(
        title: String,
        detail: String?,
        detailColor: Color,
        loading: Bool = false,
        accent: Bool,
        trailing: String
    ) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(accent ? AppTheme.accent(for: colorScheme) : .primary)
            Spacer(minLength: 6)
            if loading {
                ProgressView().controlSize(.mini)
            }
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(detailColor)
            }
            Image(systemName: trailing).font(.system(size: 12)).frame(width: 26)
        }
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }

    private var geoCommandDetail: String? {
        if state.isGeoUpdating { return en ? "Sending…" : "发送中…" }
        if geoFeedback.isActive { return en ? "Sent to core" : "指令已发送至内核" }
        return nil
    }

    private func triggerGeoUpdate() {
        geoFeedback.cancel()
        Task {
            if let err = await state.refreshGeo(showErrorToast: false), !err.isEmpty {
                onError?(err)
            } else {
                geoFeedback.trigger(duration: .milliseconds(2500))
            }
        }
    }

    private var helperStatusText: String {
        switch state.helperAuthStatus {
        case .enabled: en ? "Authorized" : "已授权"
        case .needsApproval: en ? "Needs Approval" : "需在系统设置批准"
        case .notInstalled: en ? "Not Installed" : "未安装"
        case .notConfigured: en ? "Not Authorized" : "未授权"
        case .error(let msg): msg
        }
    }

    private func actionRow(
        title: String, symbol: String, trailing: String,
        detail: String? = nil, detailColor: Color = .secondary,
        first: Bool = false, last: Bool = false,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
                Text(title).font(.system(size: 13))
                Spacer(minLength: 6)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(detailColor)
                        .lineLimit(1)
                }
                Image(systemName: trailing)
                    .font(.system(size: 12))
                    .foregroundStyle(
                        trailing == "checkmark" ? AnyShapeStyle(Color.green) : AnyShapeStyle(.primary)
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 26)
            }
            .frame(height: SettingsFormMetrics.rowContentHeight)
        }
        .buttonStyle(SettingsActionRowStyle(first: first, last: last))
    }

    @ViewBuilder
    private func providerSection(title: String, items: [ProviderInfo]) -> some View {
        Section {
            if !state.coreState.isRunning {
                Text(en ? "Start core to view runtime providers." : "启动内核后可查看运行期集合。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            } else if items.isEmpty {
                Text(en ? "No \(title.lowercased()) in the active subscription." : "当前订阅未配置\(title)。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            } else {
                ForEach(items) { provider in
                    let vehicle = provider.vehicleType.lowercased()
                    let canOpenFile = resolvableProviderIDs.contains(provider.id)
                    let isRefreshing = refreshingProviderIDs.contains(provider.id)
                    HStack(spacing: 8) {
                        Image(systemName: vehicle == "file" ? "doc.text" : "globe")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(provider.name)
                            .font(.system(size: 13))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                            .help(provider.name)
                        Spacer(minLength: 4)
                        if vehicle == "http" {
                            Button {
                                Task { await refreshProvider(provider) }
                            } label: {
                                if isRefreshing {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(WindowActionStyle(minWidth: 26, height: 26, inset: 0))
                            .disabled(isRefreshing)
                            .help(en ? "Refresh \(provider.name)" : "刷新 \(provider.name)")
                        }
                        WindowIconButton(
                            symbol: "arrow.up.forward.app",
                            title: en ? "Open Resource File" : "使用默认程序打开资源文件",
                            size: 26
                        ) {
                            Task {
                                if let err = await state.openProviderFileAsync(
                                    provider, showErrorToast: false),
                                    !err.isEmpty
                                {
                                    onError?(err)
                                }
                            }
                        }
                        .disabled(!canOpenFile)
                        WindowIconButton(
                            symbol: "info.circle",
                            title: en ? "Source & Info" : "来源与信息",
                            size: 26
                        ) {
                            inspectedProvider = provider
                        }
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                }
            }
        } header: {
            Text(state.coreState.isRunning && !items.isEmpty ? "\(title) · \(items.count)" : title)
        }
    }

    private func loadProviders() async {
        guard let session = await state.currentSession() else {
            providers = []
            resolvableProviderIDs = []
            return
        }
        let loaded = (try? await session.providers()) ?? []
        var validIDs: Set<String> = []
        for provider in loaded {
            let vehicle = provider.vehicleType.lowercased()
            if vehicle == "file" || vehicle == "http" {
                if await state.hasProviderFileAsync(for: provider) {
                    validIDs.insert(provider.id)
                }
            }
        }
        providers = loaded
        resolvableProviderIDs = validIDs
    }

    private func refreshProvider(_ provider: ProviderInfo) async {
        guard !refreshingProviderIDs.contains(provider.id) else { return }
        guard let session = await state.currentSession() else { return }
        refreshingProviderIDs.insert(provider.id)
        defer { refreshingProviderIDs.remove(provider.id) }
        do {
            if provider.kind == .proxy {
                try await session.refreshProxyProvider(name: provider.name)
            } else {
                try await session.refreshRuleProvider(name: provider.name)
            }
            await loadProviders()
        } catch {
            state.reportError(error, showToast: false)
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            onError?(msg)
        }
    }
}
