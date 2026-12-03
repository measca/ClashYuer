import CryptoKit
import Darwin
import Foundation
import Observation

/// Manages Mihomo release checking, SHA-256 deduplicated download/extraction, installation switching,
/// and rollback without invalidating global `AppState` observers on download progress ticks.
@Observable
@MainActor
final class CoreUpgradeController {
    var latestRelease: CoreReleaseInfo?
    private(set) var damagedInstallationID: UUID?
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
        return damagedInstallationID == selected.id
            || CoreVersionComparator.isVersion(release.version, newerThan: selected.version) ? release : nil
    }

    private nonisolated static func binaryMatchesRecord(_ installation: CoreInstallation) async -> Bool {
        await Task.detached(priority: .utility) {
            let path = installation.binaryPath
            guard Darwin.access(path, X_OK) == 0 else { return false }
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_size > 0, info.st_size <= MihomoDriver.maxDecompressedBytes
            else { return false }
            var digest = SHA256()
            do {
                var remaining = Int(info.st_size)
                while remaining > 0 {
                    guard let chunk = try file.read(upToCount: min(remaining, 256 * 1024)), !chunk.isEmpty
                    else { return false }
                    remaining -= chunk.count
                    digest.update(data: chunk)
                }
                return HexEncoding.lowercaseHex(digest.finalize(), count: 32) == installation.sha256
            } catch { return false }
        }.value
    }

    @discardableResult
    func checkLatestRelease(showErrorToast: Bool = true) async -> String? {
        guard !isChecking, let state else { return nil }
        isChecking = true
        defer { isChecking = false }
        state.lastError = nil
        do {
            if let selected = state.selectedInstallation {
                damagedInstallationID = await Self.binaryMatchesRecord(selected) ? nil : selected.id
            }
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

        let record: CoreInstallation
        let createdNewRecord: Bool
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

            if let existing = state.installations.first(where: {
                $0.sha256 == sha
                    && $0.binaryPath == state.storage.coreBinaryURL(engineID: driver.id, id: $0.id).path
            }) {
                defer { _ = unlink(dest.path) }
                if await Self.binaryMatchesRecord(existing) {
                    state.showToast(
                        state.tr("已安装相同版本：\(existing.version)", "Already installed: \(existing.version)"),
                        style: .info)
                } else {
                    _ = try await driver.probeVersion(binaryURL: dest)
                    guard rename(dest.path, existing.binaryPath) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    state.appendLog(.info, "Restored Mihomo \(existing.version).")
                }
                if damagedInstallationID == existing.id { damagedInstallationID = nil }
                record = existing
                createdNewRecord = false
            } else {
                let version: String
                do {
                    version = try await driver.probeVersion(binaryURL: dest)
                } catch {
                    try? FileManager.default.removeItem(at: dest)
                    throw error
                }
                record = CoreInstallation(
                    id: id, engineID: driver.id, version: version, binaryPath: dest.path, sha256: sha)
                do {
                    try await state.coreOps.settingsGate.withLock {
                        guard !state.isShuttingDown else { throw AppError.cancelled }
                        var candidate = state.persistableData
                        candidate.installations.append(record)
                        try await state.storage.saveStateConfirmed(candidate)
                        state.installations.append(record)
                        state.saveData()
                    }
                } catch {
                    try? FileManager.default.removeItem(at: dest)
                    throw error
                }
                state.appendLog(.info, "Installed Mihomo \(version).")
                createdNewRecord = true
            }
        } catch {
            return state.reportError(error, showToast: showErrorToast)
        }

        downloadProgress = nil
        guard !Task.isCancelled, !state.isShuttingDown, !state.coreOps.stopRequested,
            state.coreOps.stopGeneration == stopGeneration,
            state.selectedSubscriptionID == initialSubscription,
            state.selectedInstallationID == initialInstallation
        else { return CoreOperationCoordinator.abortedSyncError }

        let previousInstallationID = state.selectedInstallationID
        let wasRunning = state.coreState.isRunning
        var switchError: String?
        if wasRunning {
            switchError = await selectInstallation(record.id, showErrorToast: showErrorToast)
        } else {
            state.selectedInstallationID = record.id
            if state.selectedSubscription != nil {
                switchError = await state.startCore(showErrorToast: showErrorToast)
                if let failure = switchError, state.selectedInstallationID == record.id,
                    state.selectedSubscriptionID == initialSubscription, !state.isShuttingDown,
                    state.coreOps.stopGeneration == stopGeneration
                {
                    if state.coreState.runningInfo?.installationID == record.id,
                        let error = await state.stopCore()
                    {
                        switchError = failure + "\n" + error
                    }
                    if !state.coreState.isRunning, state.selectedInstallationID == record.id,
                        state.selectedSubscriptionID == initialSubscription, let previousInstallationID
                    {
                        state.selectedInstallationID = previousInstallationID
                    }
                }
            }
        }
        do {
            let obsolete = try await state.coreOps.settingsGate.withLock {
                guard !state.isShuttingDown else { throw AppError.cancelled }
                let newVersionActive =
                    state.selectedInstallationID == record.id
                    && (state.coreState.runningInfo?.installationID == record.id
                        || (!state.coreState.isRunning && state.selectedSubscription == nil))
                let obsolete: [CoreInstallation]
                if newVersionActive && switchError == nil {
                    obsolete = state.installations.filter { $0.id != record.id }
                } else if createdNewRecord, state.selectedInstallationID != record.id,
                    state.coreState.runningInfo?.installationID != record.id
                {
                    obsolete = [record]
                } else {
                    obsolete = []
                }
                let obsoleteIDs = Set(obsolete.map(\.id))
                let original = state.installations
                state.installations.removeAll { obsoleteIDs.contains($0.id) }
                do { try await state.storage.saveStateConfirmed(state.persistableData) } catch {
                    state.installations = original
                    throw error
                }
                return obsolete
            }
            for old in obsolete
            where old.binaryPath == state.storage.coreBinaryURL(engineID: driver.id, id: old.id).path {
                _ = unlink(old.binaryPath)
            }
        } catch {
            var message = error.localizedDescription
            if state.selectedInstallationID == record.id, state.selectedSubscriptionID == initialSubscription,
                !state.isShuttingDown, state.coreOps.stopGeneration == stopGeneration
            {
                if wasRunning, let initialInstallation, initialInstallation != record.id {
                    if let restoreError = await selectInstallation(initialInstallation, showErrorToast: false)
                    {
                        message += "\n" + restoreError
                    }
                } else if !wasRunning {
                    if state.coreState.runningInfo?.installationID == record.id,
                        let stopError = await state.stopCore()
                    {
                        message += "\n" + stopError
                    }
                    if !state.coreState.isRunning && state.selectedInstallationID == record.id {
                        state.selectedInstallationID = initialInstallation
                    }
                }
            }
            state.saveData()
            return state.reportError(AppError.storage(message), showToast: showErrorToast)
        }
        if switchError == nil, state.selectedInstallationID == record.id,
            latestRelease?.version == release.version
        {
            latestRelease = nil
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
                if let err {
                    return await recovery.recover(after: err, in: state, restoreChangedConfig: true)
                }
            }
            return err
        }
        return nil
    }
}
