import CryptoKit
import Darwin
import Foundation
import Observation

/// Manages Mihomo release checking, SHA-256 deduplicated download/extraction, installation switching
/// without invalidating global `AppState` observers on download progress ticks.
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
            let selected = state?.selectedInstallation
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

        let id = UUID()
        let destination = state.storage.coreBinaryURL(engineID: driver.id, id: id)
        var keepDownloadedBinary = false
        defer { if !keepDownloadedBinary { _ = unlink(destination.path) } }

        func canActivate() -> Bool {
            !state.isShuttingDown && !state.coreOps.stopRequested
                && state.coreOps.stopGeneration == stopGeneration
        }

        let record: CoreInstallation
        do {
            let sha = try await driver.downloadAndExtract(
                asset: release.asset,
                to: destination,
                runningListeners: state.coreState.runningInfo?.listeners
            ) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.isDownloading, self.downloadGeneration == downloadGen else { return }
                    self.downloadProgress = fraction
                }
            }
            let existing = state.installations.first {
                $0.sha256 == sha
                    && $0.binaryPath == state.storage.coreBinaryURL(engineID: driver.id, id: $0.id).path
            }
            let repairExisting: Bool
            if let existing {
                repairExisting = !(await Self.binaryMatchesRecord(existing))
                if repairExisting { _ = try await driver.probeVersion(binaryURL: destination) }
                record = existing
            } else {
                repairExisting = false
                let version = try await driver.probeVersion(binaryURL: destination)
                record = CoreInstallation(
                    id: id, engineID: driver.id, version: version, binaryPath: destination.path, sha256: sha)
            }
            try await state.coreOps.settingsGate.withLock {
                guard !Task.isCancelled, canActivate(),
                    state.selectedSubscriptionID == initialSubscription,
                    state.selectedInstallationID == initialInstallation
                else {
                    throw AppError.cancelled
                }
                if let existing, repairExisting {
                    guard rename(destination.path, existing.binaryPath) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                if existing == nil || state.selectedInstallationID != record.id {
                    var candidate = state.persistableData
                    if existing == nil { candidate.installations.append(record) }
                    candidate.selectedInstallationID = record.id
                    state.coreOps.backgroundSaveState = .deferred
                    defer {
                        let needsSave = state.coreOps.backgroundSaveState == .requested
                        state.coreOps.backgroundSaveState = .idle
                        if needsSave { state.saveData() }
                    }
                    try await state.storage.saveStateConfirmed(candidate)
                    if existing == nil {
                        state.installations.append(record)
                        keepDownloadedBinary = true
                    }
                    state.selectedInstallationID = record.id
                }
            }
            if let existing {
                if repairExisting {
                    state.appendLog(.info, "Restored Mihomo \(existing.version).")
                } else {
                    state.showToast(
                        state.tr("已安装相同版本：\(existing.version)", "Already installed: \(existing.version)"),
                        style: .info)
                }
                if damagedInstallationID == existing.id { damagedInstallationID = nil }
            } else {
                state.appendLog(.info, "Installed Mihomo \(record.version).")
            }
        } catch {
            if error is CancellationError || (error as? AppError) == .cancelled {
                return CoreOperationCoordinator.abortedSyncError
            }
            return state.reportError(error, showToast: showErrorToast)
        }

        downloadProgress = nil
        // Once the installation is selected on disk, finish applying it to the latest subscription.
        return await Task { @MainActor () -> String? in
            guard canActivate(), state.selectedInstallationID == record.id else {
                return CoreOperationCoordinator.abortedSyncError
            }
            if state.selectedSubscription != nil,
                state.coreState.runningInfo?.installationID != record.id,
                let error = await state.startCore(showErrorToast: showErrorToast)
            {
                return error
            }

            do {
                let obsolete = try await state.coreOps.settingsGate.withLock {
                    guard canActivate(), state.selectedInstallationID == record.id,
                        state.coreState.runningInfo?.installationID == record.id
                            || (state.coreState.runningInfo == nil && state.selectedSubscription == nil)
                    else { return [CoreInstallation]() }
                    let obsolete = state.installations.filter { $0.id != record.id }
                    guard !obsolete.isEmpty else { return obsolete }
                    var candidate = state.persistableData
                    candidate.installations = [record]
                    state.coreOps.backgroundSaveState = .deferred
                    defer {
                        let needsSave = state.coreOps.backgroundSaveState == .requested
                        state.coreOps.backgroundSaveState = .idle
                        if needsSave { state.saveData() }
                    }
                    try await state.storage.saveStateConfirmed(candidate)
                    state.installations = candidate.installations
                    return obsolete
                }
                for old in obsolete
                where old.binaryPath == state.storage.coreBinaryURL(engineID: driver.id, id: old.id).path {
                    _ = unlink(old.binaryPath)
                }
            } catch {
                return state.reportError(error, showToast: showErrorToast)
            }
            if state.selectedInstallationID == record.id, self.latestRelease?.version == release.version {
                self.latestRelease = nil
            }
            return nil
        }.value
    }
}
