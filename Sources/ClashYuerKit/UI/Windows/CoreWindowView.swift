import AppKit
import SwiftUI

// MARK: - Standalone Core & Maintenance Window

@MainActor
struct CoreWindowView: View {
    let state: AppState

    var body: some View {
        ZStack(alignment: .top) {
            CoreMaintenancePage(
                state: state,
                onError: { message in
                    guard message != CoreOperationCoordinator.abortedSyncError,
                        !state.isPresentedCoreFailure(message)
                    else { return }
                    state.presentNativeError(message)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: WindowTitleMetrics.height)
            }

            FeatureHeader(
                title: state.t("window.core", fallback: state.tr("内核与维护", "Core & Maintenance")),
                language: state.language,
                showsPinButton: false
            ) { EmptyView() }
            .background(alignment: .top) {
                NativeHeaderMaterial()
                    .frame(height: WindowTitleMetrics.height + 16)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

// MARK: - Core & Maintenance Content Page

struct ProviderListState {
    private(set) var session: CoreRunState.RoutingIdentity?
    private(set) var providers: [ProviderInfo] = []
    private(set) var resolvableIDs: Set<String> = []
    private var generation: UInt64 = 0

    mutating func reset(for session: CoreRunState.RoutingIdentity?) {
        generation &+= 1
        self.session = session
        providers = []
        resolvableIDs = []
    }

    mutating func beginLoad() -> UInt64 {
        generation &+= 1
        return generation
    }

    func accepts(_ request: UInt64, liveSession: CoreRunState.RoutingIdentity?) -> Bool {
        !Task.isCancelled && session != nil && session == liveSession && generation == request
    }

    mutating func publish(
        _ entries: [ProviderInfo], resolvable: Set<String>, request: UInt64,
        liveSession: CoreRunState.RoutingIdentity?
    ) {
        guard accepts(request, liveSession: liveSession) else { return }
        providers = entries
        resolvableIDs = resolvable
    }
}

@MainActor
struct CoreMaintenancePage: View {
    let state: AppState
    var onError: (@MainActor (String) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var providerList = ProviderListState()
    @State private var refreshingProviderIDs: Set<String> = []
    @State private var inspectedProvider: ProviderInfo?
    @State private var confirmingCache: String?
    @State private var confirmingUninstallHelper = false
    @State private var showingRecovery = false
    @State private var isUpdatingGeo = false
    @State private var geoFeedback = TransientFeedback()
    @State private var dnsFeedback = TransientFeedback()
    @State private var fakeIPFeedback = TransientFeedback()
    @State private var upToDateFeedback = TransientFeedback()
    @State private var hostWindow = WeakWindowBox()

    var body: some View {
        let dnsCleared = dnsFeedback.isActive
        let fakeIPCleared = fakeIPFeedback.isActive
        let geoSent = geoFeedback.isActive

        Form {
            Section(state.tr("内核", "Core")) {
                coreStatusRow
                coreUpdateRow
            }

            Section(state.t("settings.controller", fallback: state.tr("管理接口", "Controller"))) {
                LabeledContent(state.tr("连接状态", "Connection Status")) {
                    Text(
                        state.coreState.isRunning ? state.tr("已连接", "Connected") : state.tr("已停止", "Stopped")
                    )
                    .foregroundStyle(state.coreState.isRunning ? .green : .secondary)
                }
                .frame(height: SettingsFormMetrics.rowContentHeight)

                if let info = state.coreState.runningInfo {
                    let localURL = "http://127.0.0.1:\(info.endpoint.port)"
                    HStack(spacing: 8) {
                        Text(state.tr("本机地址", "Local Address"))
                        Spacer(minLength: 4)
                        Text(localURL)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                        CopyIconButton(
                            title: state.tr("复制", "Copy"),
                            copiedTitle: state.tr("已复制", "Copied"), size: 26
                        ) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(localURL, forType: .string)
                        }
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)

                    LabeledContent(state.tr("局域网访问", "LAN Access")) {
                        Text(
                            info.controllerAllowLAN
                                ? "0.0.0.0:\(info.endpoint.port)" : state.tr("关闭", "Off")
                        )
                        .foregroundStyle(.secondary)
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                }
            }

            Section(state.tr("缓存清理", "Cache Actions")) {
                actionRow(
                    title: state.tr("清理 DNS 缓存", "Clear DNS Cache"), symbol: "network",
                    trailing: dnsCleared ? "checkmark" : "trash",
                    detail: dnsCleared ? state.tr("已清理", "Cleared") : nil, detailColor: .green,
                    first: true
                ) { confirmingCache = "dns" }
                .disabled(!state.coreState.isRunning || state.isCoreLifecycleBusy)

                actionRow(
                    title: state.tr("清理 FakeIP 缓存", "Clear FakeIP Cache"),
                    symbol: "arrow.triangle.2.circlepath",
                    trailing: fakeIPCleared ? "checkmark" : "trash",
                    detail: fakeIPCleared ? state.tr("已清理", "Cleared") : nil, detailColor: .green,
                    last: true
                ) { confirmingCache = "fakeip" }
                .disabled(!state.coreState.isRunning || state.isCoreLifecycleBusy)
            }

            Section(state.tr("数据目录", "Directories")) {
                actionRow(
                    title: state.tr("打开订阅目录", "Open Subscriptions Directory"),
                    symbol: "folder", trailing: "arrow.up.forward.square", first: true
                ) { state.openDirectory(.sources) }
                actionRow(
                    title: state.tr("打开日志目录", "Open Logs Directory"),
                    symbol: "doc.text", trailing: "arrow.up.forward.square"
                ) { state.openDirectory(.logs) }
                actionRow(
                    title: state.tr("打开内核目录", "Open Cores Directory"),
                    symbol: "cpu", trailing: "arrow.up.forward.square"
                ) { state.openDirectory(.installations) }
                actionRow(
                    title: state.tr("打开数据根目录", "Open Application Data Directory"),
                    symbol: "externaldrive", trailing: "arrow.up.forward.square", last: true
                ) { state.openDirectory(.applicationData) }
            }

            Section(state.tr("其他维护", "Maintenance")) {
                actionRow(
                    title: state.tr("更新 GEO 数据", "Update GEO Data"),
                    symbol: "globe.asia.australia", trailing: "arrow.clockwise",
                    detail: geoCommandDetail,
                    detailColor: geoSent && !isUpdatingGeo ? .green : .secondary, first: true
                ) { triggerGeoUpdate() }
                .disabled(!state.coreState.isRunning || state.isCoreLifecycleBusy || isUpdatingGeo)

                actionRow(
                    title: state.helperState.hasLegacyLocal
                        ? state.tr("迁移特权助手至正式服务", "Migrate Privileged Helper")
                        : state.tr("授权特权助手", "Authorize Privileged Helper"),
                    symbol: "lock.shield", trailing: "key",
                    detail: state.helperState.isBusy ? state.tr("授权中…", "Authorizing…") : helperStatusText,
                    detailColor: state.helperState.status == .enabled && !state.helperState.hasLegacyLocal
                        ? .green : .secondary
                ) { Task { await state.authorizeHelperInteractive(anchorWindow: hostWindow.value) } }
                .disabled(state.helperState.isBusy)

                if state.helperState.status == .enabled || state.helperState.status == .needsApproval
                    || state.helperState.hasInstalledLocal
                {
                    actionRow(
                        title: state.tr("卸载特权助手…", "Uninstall Privileged Helper…"),
                        symbol: "trash.slash", trailing: "xmark.shield"
                    ) { confirmingUninstallHelper = true }
                    .disabled(state.helperState.isBusy || state.isCoreLifecycleBusy)
                }

                actionRow(
                    title: state.tr("系统网络恢复…", "System Network Recovery…"),
                    symbol: "bandage", trailing: "chevron.right", last: true
                ) { showingRecovery = true }
            }

            providerSection(
                title: state.tr("代理集合", "Proxy Providers"),
                items: providerList.providers.filter { $0.kind == .proxy })
            providerSection(
                title: state.tr("规则集合", "Rule Providers"),
                items: providerList.providers.filter { $0.kind == .rule })
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(HostWindowReader(box: hostWindow))
        .task(id: state.coreState.routingIdentity) {
            guard !Task.isCancelled else { return }
            providerList.reset(for: state.coreState.routingIdentity)
            inspectedProvider = nil
            refreshingProviderIDs = []
            if let identity = providerList.session { _ = try? await loadProviders(for: identity) }
        }
        .onAppear { state.refreshHelperStatus() }
        .onDisappear {
            providerList.reset(for: nil)
            geoFeedback.cancel()
            dnsFeedback.cancel()
            fakeIPFeedback.cancel()
            upToDateFeedback.cancel()
            inspectedProvider = nil
            refreshingProviderIDs.removeAll(keepingCapacity: false)
        }
        .sheet(isPresented: $showingRecovery) { NetworkRecoverySheet(state: state) }
        .sheet(item: $inspectedProvider) { provider in
            if let identity = providerList.session {
                ProviderInformationSheet(state: state, provider: provider, identity: identity) {
                    try await loadProviders(for: identity, refreshing: provider).first {
                        $0.id == provider.id
                    }
                }
            }
        }
        .confirmationDialog(
            state.tr("确认卸载特权助手？", "Uninstall Privileged Helper?"),
            isPresented: $confirmingUninstallHelper
        ) {
            Button(state.tr("卸载", "Uninstall"), role: .destructive) {
                Task {
                    if let err = await SystemServices.uninstallHelper(in: state), !err.isEmpty {
                        onError?(err)
                    }
                }
            }
            Button(state.tr("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(
                state.tr(
                    "将关闭系统代理与 TUN 虚拟网卡，并移除后台特权助手服务。",
                    "System Proxy and TUN will be disabled and the background helper service will be removed."
                ))
        }
        .confirmationDialog(
            confirmingCache == "dns"
                ? state.tr("确认清理 DNS 缓存？", "Clear DNS Cache?")
                : state.tr("确认清理 FakeIP 缓存？", "Clear FakeIP Cache?"),
            isPresented: Binding(get: { confirmingCache != nil }, set: { if !$0 { confirmingCache = nil } })
        ) {
            Button(state.tr("清理", "Clear"), role: .destructive) {
                let target = confirmingCache
                confirmingCache = nil
                Task {
                    let err =
                        target == "dns"
                        ? await state.clearDNSCache(showErrorToast: false, showSuccessToast: false)
                        : (target == "fakeip"
                            ? await state.clearFakeIPCache(showErrorToast: false, showSuccessToast: false)
                            : nil)
                    if let err, !err.isEmpty {
                        onError?(err)
                    } else if target == "dns" {
                        dnsFeedback.trigger(duration: .milliseconds(2500))
                    } else if target == "fakeip" {
                        fakeIPFeedback.trigger(duration: .milliseconds(2500))
                    }
                }
            }
            Button(state.tr("取消", "Cancel"), role: .cancel) { confirmingCache = nil }
        }
    }

    private var coreStatusRow: some View {
        let isRunning = state.coreState.isRunning
        let stopUnconfirmed = state.coreState.isStopUnconfirmed
        let isTransitioning =
            state.isCoreLifecycleBusy || state.coreState == .starting || state.coreState == .stopping
        let inst = state.selectedInstallation
        return HStack(spacing: 12) {
            Image(systemName: "cpu")
                .font(.system(size: 27, weight: .light)).foregroundStyle(.secondary).frame(width: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(inst?.engineID.capitalized ?? state.tr("代理内核", "Core"))
                    .font(.system(size: 14, weight: .semibold))
                Text(
                    inst.map { "\($0.version) · \(CoreArchitecture.current.rawValue)" }
                        ?? state.tr("尚未安装内核", "No core installed")
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                Task {
                    await NativeErrorContext.$window.withValue(hostWindow) {
                        let error: String?
                        if stopUnconfirmed {
                            error = await state.stopCore(showErrorToast: false)
                        } else if isRunning {
                            error = await state.restartCore(showErrorToast: false)
                        } else {
                            error = await state.startCore(showErrorToast: false)
                        }
                        if let error { onError?(error) }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isTransitioning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(stopUnconfirmed ? Color.orange : (isRunning ? .green : .secondary))
                            .frame(width: 5, height: 5)
                    }
                    if stopUnconfirmed {
                        Text(state.tr("重试停止", "Retry Stop"))
                    } else {
                        Text(isRunning ? state.tr("运行中", "Running") : state.tr("已停止", "Stopped"))
                    }
                    if !isTransitioning {
                        Image(systemName: stopUnconfirmed ? "stop" : (isRunning ? "arrow.clockwise" : "play"))
                            .font(.system(size: 10, weight: .medium))
                    }
                }
                .font(.system(size: 11))
            }
            .buttonStyle(WindowActionStyle(minWidth: 78, height: 28, inset: 5))
            .disabled(
                (!stopUnconfirmed && (inst == nil || state.selectedSubscription == nil)) || isTransitioning
                    || state.helperState.isRecoveryBusy
            )
            .help(
                stopUnconfirmed
                    ? state.tr("上次停止未确认，点击重试", "Core exit is unconfirmed. Click to stop it again.")
                    : (isRunning
                        ? state.tr("点击重启内核", "Click to restart core")
                        : state.tr("点击启动内核", "Click to start core")))
        }
        .frame(minHeight: 44)
        .padding(.vertical, 4)
    }

    private var coreUpdateRow: some View {
        let upgrader = state.coreUpgrader
        let isChecking = upgrader.isChecking
        let isDownloading = upgrader.isDownloading
        return Group {
            if state.selectedInstallation.map({ FileManager.default.isExecutableFile(atPath: $0.binaryPath) })
                != true
            {
                Button(action: triggerDownloadLatestCore) {
                    updateRowLabel(
                        title: state.selectedInstallation == nil
                            ? state.tr("下载内核", "Download Core") : state.tr("重新安装内核", "Reinstall Core"),
                        detail: coreDownloadDetail,
                        detailColor: .secondary, loading: isChecking || isDownloading, accent: false,
                        trailing: "arrow.down.to.line")
                }
                .buttonStyle(SettingsActionRowStyle(last: true))
                .disabled(isChecking || isDownloading)
            } else if let release = upgrader.availableUpdate {
                Button {
                    triggerInstallCoreUpdate(release: release)
                } label: {
                    updateRowLabel(
                        title: upgrader.damagedInstallationID == state.selectedInstallationID
                            ? state.tr("重新安装内核", "Reinstall Core") : state.tr("更新内核", "Update Core"),
                        detail: isDownloading ? coreDownloadingText : release.version,
                        detailColor: isDownloading ? .secondary : AppTheme.accent(for: colorScheme),
                        loading: isDownloading, accent: true, trailing: "arrow.down.to.line")
                }
                .buttonStyle(SettingsActionRowStyle(last: true))
                .disabled(isDownloading)
            } else {
                Button(action: triggerCheckCoreUpdate) {
                    updateRowLabel(
                        title: state.tr("检查内核更新", "Check for Core Updates"), detail: coreCheckDetail,
                        detailColor: upToDateFeedback.isActive && !isChecking ? .green : .secondary,
                        loading: isChecking, accent: false, trailing: "arrow.clockwise")
                }
                .buttonStyle(SettingsActionRowStyle(last: true))
                .disabled(isChecking || isDownloading)
            }
        }
    }

    private var coreDownloadingText: String {
        guard let progress = state.coreUpgrader.downloadProgress else {
            return state.tr("下载中…", "Downloading…")
        }
        let pct = min(100, max(0, Int((progress * 100).rounded())))
        return state.tr("下载中 \(pct)%", "Downloading \(pct)%")
    }

    private var coreDownloadDetail: String? {
        if state.coreUpgrader.isDownloading { return coreDownloadingText }
        return state.coreUpgrader.isChecking ? state.tr("检查中…", "Checking…") : nil
    }

    private var coreCheckDetail: String? {
        if state.coreUpgrader.isChecking { return state.tr("检查中…", "Checking…") }
        return upToDateFeedback.isActive ? state.tr("已是最新版本", "Up to date") : nil
    }

    private func triggerDownloadLatestCore() {
        upToDateFeedback.cancel()
        Task {
            await NativeErrorContext.$window.withValue(hostWindow) {
                if let checkErr = await state.coreUpgrader.checkLatestRelease(showErrorToast: false),
                    !checkErr.isEmpty
                {
                    onError?(checkErr)
                    return
                }
                if let release = state.coreUpgrader.latestRelease,
                    let installErr = await state.coreUpgrader.installRelease(
                        release, showErrorToast: false),
                    !installErr.isEmpty
                {
                    onError?(installErr)
                }
            }
        }
    }

    private func triggerInstallCoreUpdate(release: CoreReleaseInfo) {
        upToDateFeedback.cancel()
        Task {
            await NativeErrorContext.$window.withValue(hostWindow) {
                if let err = await state.coreUpgrader.installRelease(
                    release, showErrorToast: false),
                    !err.isEmpty
                {
                    onError?(err)
                }
            }
        }
    }

    private func triggerCheckCoreUpdate() {
        upToDateFeedback.cancel()
        Task {
            if let err = await state.coreUpgrader.checkLatestRelease(showErrorToast: false), !err.isEmpty {
                onError?(err)
                return
            }
            if state.coreUpgrader.availableUpdate == nil {
                upToDateFeedback.trigger(duration: .milliseconds(2500))
            }
        }
    }

    private func updateRowLabel(
        title: String, detail: String?, detailColor: Color, loading: Bool = false,
        accent: Bool, trailing: String
    ) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(accent ? AppTheme.accent(for: colorScheme) : .primary)
            Spacer(minLength: 6)
            if loading { ProgressView().controlSize(.mini) }
            if let detail {
                Text(detail).font(.system(size: 11)).monospacedDigit().lineLimit(1)
                    .foregroundStyle(detailColor)
            }
            Image(systemName: trailing).font(.system(size: 12)).frame(width: 26)
        }
        .frame(height: SettingsFormMetrics.rowContentHeight)
    }

    private var geoCommandDetail: String? {
        if isUpdatingGeo { return state.tr("发送中…", "Sending…") }
        return geoFeedback.isActive ? state.tr("指令已发送至内核", "Sent to core") : nil
    }

    private func triggerGeoUpdate() {
        guard !isUpdatingGeo else { return }
        geoFeedback.cancel()
        isUpdatingGeo = true
        Task {
            defer { isUpdatingGeo = false }
            if let err = await state.refreshGeo(showErrorToast: false), !err.isEmpty {
                onError?(err)
            } else {
                geoFeedback.trigger(duration: .milliseconds(2500))
            }
        }
    }

    private var helperStatusText: String {
        switch state.helperState.status {
        case .enabled: state.tr("已授权", "Authorized")
        case .needsApproval: state.tr("需在系统设置批准", "Needs Approval")
        case .notInstalled: state.tr("未安装", "Not Installed")
        case .notConfigured: state.tr("未授权", "Not Authorized")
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
                    Text(detail).font(.system(size: 11)).foregroundStyle(detailColor).lineLimit(1)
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
        Section(state.coreState.isRunning && !items.isEmpty ? "\(title) · \(items.count)" : title) {
            if !state.coreState.isRunning {
                Text(state.tr("启动内核后可查看运行期集合。", "Start core to view runtime providers."))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(height: SettingsFormMetrics.rowContentHeight)
            } else if items.isEmpty {
                Text(
                    state.tr(
                        "当前订阅未配置\(title)。", "No \(title.lowercased()) in the active subscription.")
                )
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(height: SettingsFormMetrics.rowContentHeight)
            } else {
                ForEach(items) { provider in
                    let vehicle = provider.vehicleType.lowercased()
                    let isRefreshing = refreshingProviderIDs.contains(provider.id)
                    HStack(spacing: 8) {
                        Image(systemName: vehicle == "file" ? "doc.text" : "globe")
                            .font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
                        Text(provider.name)
                            .font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                            .layoutPriority(1).help(provider.name)
                        Spacer(minLength: 4)
                        if vehicle == "http", let identity = providerList.session {
                            Button {
                                Task { await refreshProvider(provider, for: identity) }
                            } label: {
                                if isRefreshing {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(WindowActionStyle(minWidth: 26, height: 26, inset: 0))
                            .disabled(isRefreshing)
                            .help(state.tr("刷新 \(provider.name)", "Refresh \(provider.name)"))
                        }
                        WindowIconButton(
                            symbol: "arrow.up.forward.app",
                            title: state.tr("使用默认程序打开资源文件", "Open Resource File"), size: 26
                        ) {
                            guard let identity = providerList.session else { return }
                            Task {
                                if let err = await ConfigPreviewReader.openProviderFile(
                                    provider, for: identity, state: state, showErrorToast: false),
                                    !err.isEmpty
                                {
                                    onError?(err)
                                }
                            }
                        }
                        .disabled(!providerList.resolvableIDs.contains(provider.id))

                        WindowIconButton(
                            symbol: "info.circle",
                            title: state.tr("来源与信息", "Source & Info"), size: 26
                        ) { inspectedProvider = provider }
                    }
                    .frame(height: SettingsFormMetrics.rowContentHeight)
                }
            }
        }
    }

    private func loadProviders(
        for identity: CoreRunState.RoutingIdentity, refreshing provider: ProviderInfo? = nil
    )
        async throws -> [ProviderInfo]
    {
        guard !Task.isCancelled, providerList.session == identity,
            state.coreState.routingIdentity == identity,
            let running = state.coreState.runningInfo
        else { throw AppError.cancelled }
        let request = providerList.beginLoad()
        let loaded = try await state.coreManager.providers(
            for: identity, refreshing: provider, expectedSequence: state.coreOps.lastStateSequence)
        var validIDs: Set<String> = []
        for provider in loaded {
            guard providerList.accepts(request, liveSession: state.coreState.routingIdentity) else {
                throw AppError.cancelled
            }
            let vehicle = provider.vehicleType.lowercased()
            if (vehicle == "file" || vehicle == "http"),
                await ConfigPreviewReader.hasProviderFile(
                    for: provider, storage: state.storage, runningInfo: running)
            {
                validIDs.insert(provider.id)
            }
        }
        guard await state.coreManager.currentState().routingIdentity == identity,
            providerList.accepts(request, liveSession: state.coreState.routingIdentity)
        else { throw AppError.cancelled }
        providerList.publish(
            loaded, resolvable: validIDs, request: request, liveSession: state.coreState.routingIdentity)
        if provider?.kind == .proxy { await state.proxySession.retryPendingSelections() }
        return loaded
    }

    private func refreshProvider(_ provider: ProviderInfo, for identity: CoreRunState.RoutingIdentity) async {
        guard providerList.session == identity, !refreshingProviderIDs.contains(provider.id) else { return }
        refreshingProviderIDs.insert(provider.id)
        defer { if providerList.session == identity { refreshingProviderIDs.remove(provider.id) } }
        do {
            _ = try await loadProviders(for: identity, refreshing: provider)
        } catch {
            guard providerList.session == identity, state.coreState.routingIdentity == identity,
                (error as? AppError) != .cancelled, !Task.isCancelled
            else { return }
            state.reportError(error, showToast: false)
            onError?((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}
