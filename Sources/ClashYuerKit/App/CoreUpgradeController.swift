import Foundation
import Observation

/// Manages Mihomo release checking, SHA-256 deduplicated download/extraction, installation switching,
/// and rollback without invalidating global `AppState` observers on download progress ticks.
@Observable
@MainActor
final class CoreUpgradeController {
    var latestRelease: CoreReleaseInfo?
    private(set) var isChecking = false
    private(set) var isDownloading = false
    private(set) var downloadProgress: Double?

    @ObservationIgnored private weak var state: AppState?
    @ObservationIgnored private var downloadGeneration: UInt64 = 0

    func bind(to state: AppState) {
        self.state = state
    }

    var availableUpdate: CoreReleaseInfo? {
        guard let release = latestRelease,
            let selected = state?.selectedInstallation,
            !release.assets.isEmpty
        else { return nil }
        return CoreVersionComparator.isVersion(release.version, newerThan: selected.version) ? release : nil
    }

    @discardableResult
    func checkLatestRelease(showErrorToast: Bool = true) async -> String? {
        guard !isChecking, let state else { return nil }
        isChecking = true
        defer { isChecking = false }
        state.lastError = nil
        do {
            latestRelease = try await state.coreManager.driver.latestRelease(
                architecture: .current,
                runningListeners: state.coreState.runningInfo?.listeners)
            return nil
        } catch {
            return state.reportError(error, showToast: showErrorToast)
        }
    }

    @discardableResult
    func installRelease(
        _ release: CoreReleaseInfo,
        asset: CoreReleaseAsset,
        showErrorToast: Bool = true
    ) async -> String? {
        guard !isDownloading, let state else { return nil }
        isDownloading = true
        defer {
            isDownloading = false
            downloadProgress = nil
        }
        downloadGeneration &+= 1
        let downloadGen = downloadGeneration
        let stopGeneration = state.coreOps.stopGeneration
        let initialSubscription = state.selectedSubscriptionID
        let initialInstallation = state.selectedInstallationID
        downloadProgress = 0
        state.lastError = nil
        let driver = state.coreManager.driver

        var installedRecord: CoreInstallation?
        var createdNewRecord = false
        var downloadError: String?
        do {
            let id = UUID()
            let dest = state.storage.coreBinaryURL(engineID: driver.id, id: id)
            let sha = try await driver.downloadAndExtract(
                asset: asset,
                to: dest,
                runningListeners: state.coreState.runningInfo?.listeners
            ) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.isDownloading, self.downloadGeneration == downloadGen else { return }
                    self.downloadProgress = fraction
                }
            }

            if let existing = state.installations.first(where: { $0.sha256 == sha }) {
                try? FileManager.default.removeItem(at: dest)
                state.appendLog(.info, "Mihomo \(existing.version) is already installed.")
                state.showToast(
                    state.tr("已安装相同版本：\(existing.version)", "Already installed: \(existing.version)"),
                    style: .info)
                installedRecord = existing
            } else {
                let version: String
                do {
                    version = try await driver.probeVersion(binaryURL: dest)
                } catch {
                    try? FileManager.default.removeItem(at: dest)
                    throw error
                }
                let record = CoreInstallation(
                    id: id, engineID: driver.id, version: version, binaryPath: dest.path, sha256: sha)
                state.installations.append(record)
                state.saveData()
                state.appendLog(.info, "Installed Mihomo \(version).")
                installedRecord = record
                createdNewRecord = true
            }
        } catch {
            downloadError = state.reportError(error, showToast: showErrorToast)
        }

        if downloadGeneration == downloadGen { downloadProgress = nil }
        if let downloadError { return downloadError }
        guard let record = installedRecord else { return nil }
        guard !Task.isCancelled, !state.isShuttingDown, !state.coreOps.stopRequested,
            state.coreOps.stopGeneration == stopGeneration,
            state.selectedSubscriptionID == initialSubscription,
            state.selectedInstallationID == initialInstallation
        else { return CoreOperationCoordinator.abortedSyncError }

        let previousInstallationID = state.selectedInstallationID
        var switchError: String?
        if state.coreState.isRunning {
            switchError = await selectInstallation(record.id, showErrorToast: showErrorToast)
        } else {
            state.selectedInstallationID = record.id
            state.saveData()
            if state.selectedSubscription != nil {
                switchError = await state.startCore(showErrorToast: showErrorToast)
                if state.coreState.runningInfo?.installationID != record.id,
                    let previousInstallationID,
                    previousInstallationID != record.id
                {
                    state.selectedInstallationID = previousInstallationID
                    state.saveData()
                }
            }
        }
        let newVersionActive =
            state.selectedInstallationID == record.id
            && (state.selectedSubscription == nil
                || state.coreState.runningInfo?.installationID == record.id)
        if newVersionActive {
            let superseded = state.installations.filter { $0.id != record.id }
            for old in superseded { try? FileManager.default.removeItem(atPath: old.binaryPath) }
            if !superseded.isEmpty {
                state.installations.removeAll { $0.id != record.id }
                state.saveData()
            }
            if latestRelease?.version == release.version { latestRelease = nil }
        } else if state.selectedInstallationID == record.id {
            if latestRelease?.version == release.version { latestRelease = nil }
        } else if createdNewRecord, let previousInstallationID, previousInstallationID != record.id {
            try? FileManager.default.removeItem(atPath: record.binaryPath)
            state.installations.removeAll { $0.id == record.id }
            state.saveData()
        }
        return switchError
    }

    @discardableResult
    func selectInstallation(_ id: UUID, showErrorToast: Bool = true) async -> String? {
        guard let state else { return nil }
        if state.coreOps.isLocked { await state.coreOps.waitUntilIdle(timeout: .seconds(8)) }
        guard !state.coreOps.isShuttingDown, !state.coreOps.stopRequested else {
            return CoreOperationCoordinator.abortedSyncError
        }
        guard id != state.selectedInstallationID,
            state.installations.contains(where: { $0.id == id })
        else { return nil }
        let previous = state.selectedInstallationID
        let recovery = CoreRecoveryPoint(state: state)
        state.selectedInstallationID = id
        state.saveData()
        if state.coreState.isRunning || state.coreOps.isLocked {
            let err = await state.syncRunningCoreIfNeeded(showErrorToast: showErrorToast)
            if state.selectedInstallationID == id,
                err != nil || (state.coreState.isRunning && state.coreState.runningInfo?.installationID != id)
            {
                state.selectedInstallationID = previous
                state.saveData()
                if let err { return await recovery.recover(after: err, in: state) }
            }
            return err
        }
        return nil
    }
}
