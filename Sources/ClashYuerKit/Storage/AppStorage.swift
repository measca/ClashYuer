import ClashYuerHelperProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

struct LoadedState: Sendable {
    let data: PersistedData
    let recoveryNotice: String?
}

/// Atomic file-based storage with `.bak` recovery, `saveQueue`-serialized reads/writes,
/// race-free `flushPendingSavesSync` (`[2.16]`), chunked log persistence (`[4.4]`), and `0o700`/`0o600` permissions.
final class AppStorage: @unchecked Sendable {
    private struct PendingSaveState: @unchecked Sendable {
        var state: PersistedData?
        var errorHandlers: [@Sendable (Error) -> Void] = []
        var workItem: DispatchWorkItem?
        var isWriting = false
    }

    private struct LogBufferState: Sendable {
        var pendingLines: [String] = []
        var flushScheduled = false
    }

    let rootURL: URL
    private let dirInitMutex = Mutex(false)
    private let pendingSaveMutex = Mutex(PendingSaveState())
    private let suppressStateWrites = Mutex(false)
    private let saveQueue = DispatchQueue(label: "com.clashyuer.storage.save", qos: .userInitiated)
    private let cachedInlineOverrideDigests = Mutex<[UUID: String]>([:])

    private let logBufferMutex = Mutex(LogBufferState())
    private var logFileHandle: FileHandle?
    private let logQueue = DispatchQueue(label: "com.clashyuer.storage.log", qos: .default)
    private static let maxLogFileBytes: UInt64 = 5 * 1024 * 1024
    private static let maxPendingLogLines = 512
    private static let maxSingleLogLineBytes = 8 * 1024
    private static let maxCorruptSnapshots = 5

    deinit {
        try? logFileHandle?.close()
    }

    var stateFileURL: URL { rootURL.appendingPathComponent("state.json") }
    var backupFileURL: URL { rootURL.appendingPathComponent("state.json.bak") }
    var subscriptionsDir: URL { rootURL.appendingPathComponent("subscriptions", isDirectory: true) }
    var overridesDir: URL { rootURL.appendingPathComponent("overrides", isDirectory: true) }
    var coresDir: URL { rootURL.appendingPathComponent("cores", isDirectory: true) }
    var runtimeDir: URL { rootURL.appendingPathComponent("runtime", isDirectory: true) }
    var pacFileURL: URL { rootURL.appendingPathComponent("proxy.pac") }
    var logsDir: URL { rootURL.appendingPathComponent("logs", isDirectory: true) }

    var runtimeConfigURL: URL { runtimeDir.appendingPathComponent("config.yaml") }
    var corePIDURL: URL { runtimeDir.appendingPathComponent("core.pid") }
    var coreStderrURL: URL { logsDir.appendingPathComponent("core-stderr.log") }
    var appLogURL: URL { logsDir.appendingPathComponent("app.log") }

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let base =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                    "Library/Application Support")
            self.rootURL = base.appendingPathComponent(ProductInfo.name, isDirectory: true)
        }
    }

    func ensureDirectories() throws {
        try dirInitMutex.withLock { directoriesReady in
            if directoriesReady, Darwin.access(rootURL.path, F_OK) == 0,
                Darwin.access(pacFileURL.path, F_OK) == 0
            {
                return
            }
            let fm = FileManager.default
            for dir in [rootURL, subscriptionsDir, overridesDir, coresDir, runtimeDir, logsDir] {
                try fm.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                _ = Darwin.chmod(dir.path, 0o700)
            }
            if Darwin.access(pacFileURL.path, F_OK) != 0 {
                let defaultPAC = Self.defaultPACScript()
                try Self.writePrivateAtomically(Data(defaultPAC.utf8), to: pacFileURL)
            }
            directoriesReady = true
        }
    }

    private func ensurePrivateDirectory(_ dir: URL) {
        if Darwin.access(dir.path, F_OK) != 0 {
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            _ = Darwin.chmod(dir.path, 0o700)
        }
    }

    // MARK: - Persisted State

    func inlineOverrideFileURL(subscriptionID: UUID) -> URL {
        overridesDir.appendingPathComponent("inline-\(subscriptionID.uuidString).yaml")
    }

    private func hydrateInlineOverrides(_ data: inout PersistedData) -> Bool {
        var migratedLegacyInline = false
        for idx in data.subscriptions.indices {
            let subID = data.subscriptions[idx].id
            let extURL = inlineOverrideFileURL(subscriptionID: subID)
            if case .success(let rawBytes) = SafeFileIO.readRegularFile(
                atPath: extURL.path, maxBytes: YAMLCodec.maxBytes, allowEmpty: true),
                let extText = String(data: rawBytes, encoding: .utf8)
            {
                data.subscriptions[idx].inlineOverrideYAML = extText
                let digest = Self.sha256Hex(extText)
                cachedInlineOverrideDigests.withLock { $0[subID] = digest }
            } else if !data.subscriptions[idx].inlineOverrideYAML.isEmpty {
                migratedLegacyInline = true
            }
        }
        return migratedLegacyInline
    }

    func loadStateWithNotice() -> LoadedState {
        flushPendingSavesSync()
        return saveQueue.sync {
            try? ensureDirectories()
            suppressStateWrites.withLock { $0 = false }
            let fm = FileManager.default
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            func finalizeLoaded(_ rawDecoded: PersistedData, baseNotice: String?) -> LoadedState {
                var working = rawDecoded
                let dropped = working.droppedEntriesDuringDecode
                working.droppedEntriesDuringDecode = 0
                let migratedInline = hydrateInlineOverrides(&working)
                let (normalized, generatedSecret) = ensureControllerSecret(working)
                if generatedSecret || migratedInline {
                    try? writeStateSynchronously(normalized)
                }
                if dropped > 0 {
                    appendLogLine(
                        "[WARN] Ignored \(dropped) incompatible item(s) while decoding state.json.")
                }
                return LoadedState(data: normalized, recoveryNotice: baseNotice)
            }

            if fm.fileExists(atPath: stateFileURL.path) {
                let primaryData: Data
                do {
                    primaryData = try Data(contentsOf: stateFileURL)
                } catch {
                    // Transient POSIX/Cocoa I/O error (`EMFILE`, `EIO`, etc.) — NEVER delete or overwrite `state.json` (`[1.8]`)!
                    if let bakData = try? Data(contentsOf: backupFileURL),
                        let recovered = try? decoder.decode(PersistedData.self, from: bakData)
                    {
                        var working = recovered
                        working.droppedEntriesDuringDecode = 0
                        _ = hydrateInlineOverrides(&working)
                        let (normalized, _) = ensureControllerSecret(working)
                        suppressStateWrites.withLock { $0 = true }
                        return LoadedState(
                            data: normalized,
                            recoveryNotice:
                                "state.json could not be read (\(error.localizedDescription)); loaded in-memory state from state.json.bak without overwriting state.json."
                        )
                    }
                    let (fallback, _) = ensureControllerSecret(PersistedData())
                    suppressStateWrites.withLock { $0 = true }
                    return LoadedState(
                        data: fallback,
                        recoveryNotice:
                            "state.json could not be read (\(error.localizedDescription)); running with temporary defaults without overwriting state.json."
                    )
                }

                if let decoded = try? decoder.decode(PersistedData.self, from: primaryData) {
                    if decoded.schemaVersion > PersistedData.currentSchemaVersion {
                        let stamp = Int(Date().timeIntervalSince1970)
                        let futureBackup = rootURL.appendingPathComponent(
                            "state.schema-v\(decoded.schemaVersion)-\(stamp).json")
                        try? Self.writePrivateAtomically(primaryData, to: futureBackup)
                    }
                    return finalizeLoaded(decoded, baseNotice: nil)
                }

                // Confirmed `DecodingError` / corrupt JSON payload: quarantine and recover from `.bak`.
                let corruptName = preserveCorruptStateFile(rawBytes: primaryData)
                if let bakData = try? Data(contentsOf: backupFileURL),
                    let recovered = try? decoder.decode(PersistedData.self, from: bakData)
                {
                    let (normalized, _) = ensureControllerSecret(recovered)
                    var hydrated = normalized
                    let dropped = hydrated.droppedEntriesDuringDecode
                    hydrated.droppedEntriesDuringDecode = 0
                    _ = hydrateInlineOverrides(&hydrated)
                    try? writeStateSynchronously(hydrated)
                    var notice =
                        "state.json was corrupted (backed up to \(corruptName)) and restored from state.json.bak."
                    if dropped > 0 {
                        notice += " Ignored \(dropped) incompatible item(s)."
                    }
                    return LoadedState(data: hydrated, recoveryNotice: notice)
                }
                let (fresh, _) = ensureControllerSecret(PersistedData())
                try? writeStateSynchronously(fresh)
                let notice =
                    "state.json was corrupted (backed up to \(corruptName)). Loaded default settings."
                return LoadedState(data: fresh, recoveryNotice: notice)
            }

            if let bakData = try? Data(contentsOf: backupFileURL),
                let recovered = try? decoder.decode(PersistedData.self, from: bakData)
            {
                let loaded = finalizeLoaded(recovered, baseNotice: nil)
                try? writeStateSynchronously(loaded.data)
                return loaded
            }

            let (fresh, _) = ensureControllerSecret(PersistedData())
            try? writeStateSynchronously(fresh)
            return LoadedState(data: fresh, recoveryNotice: nil)
        }
    }

    func saveState(_ state: PersistedData) throws {
        pendingSaveMutex.withLock { s in
            s.workItem?.cancel()
            s.workItem = nil
            s.state = nil
            s.errorHandlers.removeAll()
        }
        try saveQueue.sync {
            try writeStateSynchronously(state)
        }
    }

    /// Coalesces rapid state mutations (e.g. proxy selection / usage metadata) over a 150ms window.
    func saveStateAsync(_ state: PersistedData, onError: (@Sendable (Error) -> Void)? = nil) {
        pendingSaveMutex.withLock { s in
            s.state = state
            if let onError { s.errorHandlers.append(onError) }
            guard s.workItem == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                self?.drainPendingSaves()
            }
            s.workItem = item
            saveQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: item)
        }
    }

    /// Synchronously flushes any pending OR currently in-flight debounced `saveStateAsync` snapshot (`[2.16]`).
    func flushPendingSavesSync() {
        let shouldWaitOnQueue: Bool = pendingSaveMutex.withLock { s in
            guard s.state != nil || s.isWriting else { return false }
            s.workItem?.cancel()
            s.workItem = nil
            return true
        }
        guard shouldWaitOnQueue else { return }
        saveQueue.sync {
            drainPendingSaves()
        }
    }

    private func drainPendingSaves() {
        while true {
            let batch: (PersistedData, [@Sendable (Error) -> Void])? = pendingSaveMutex.withLock { s in
                guard let latest = s.state else {
                    s.workItem = nil
                    s.isWriting = false
                    return nil
                }
                let handlers = s.errorHandlers
                s.state = nil
                s.errorHandlers.removeAll()
                s.workItem = nil
                s.isWriting = true
                return (latest, handlers)
            }
            guard let (latest, handlers) = batch else { return }
            var caughtError: Error?
            do {
                try writeStateSynchronously(latest)
            } catch {
                caughtError = error
            }
            pendingSaveMutex.withLock { s in
                if s.state == nil {
                    s.isWriting = false
                }
            }
            if let caughtError, !handlers.isEmpty {
                // Deliver error callbacks off `saveQueue` so reentrant `loadState`/`saveState` cannot deadlock (`[2.16]`).
                DispatchQueue.global(qos: .utility).async {
                    for handler in handlers {
                        handler(caughtError)
                    }
                }
            }
        }
    }

    private func writeStateSynchronously(_ state: PersistedData) throws {
        guard !suppressStateWrites.withLock({ $0 }) else { return }
        try ensureDirectories()
        var toSave = state
        toSave.schemaVersion = PersistedData.currentSchemaVersion
        toSave.droppedEntriesDuringDecode = 0

        // Externalize `inlineOverrideYAML` to `overrides/inline-<subID>.yaml` using 64-byte SHA-256 digests
        // so neither `state.json` nor `AppStorage` holds duplicate multi-MB inline YAML strings in RAM.
        var activeSubIDs = Set<UUID>()
        for idx in toSave.subscriptions.indices {
            let subID = toSave.subscriptions[idx].id
            activeSubIDs.insert(subID)
            let inlineText = toSave.subscriptions[idx].inlineOverrideYAML
            let extURL = inlineOverrideFileURL(subscriptionID: subID)
            if inlineText.isEmpty {
                let hadCached = cachedInlineOverrideDigests.withLock { $0.removeValue(forKey: subID) != nil }
                if hadCached || Darwin.access(extURL.path, F_OK) == 0 {
                    _ = Darwin.unlink(extURL.path)
                }
            } else {
                let digest = Self.sha256Hex(inlineText)
                let cachedDigest = cachedInlineOverrideDigests.withLock { $0[subID] }
                if cachedDigest != digest || Darwin.access(extURL.path, F_OK) != 0 {
                    try Self.writePrivateStringAtomically(inlineText, to: extURL, durable: true)
                    cachedInlineOverrideDigests.withLock { $0[subID] = digest }
                }
                toSave.subscriptions[idx].inlineOverrideYAML = ""
            }
        }
        let staleIDs: [UUID] = cachedInlineOverrideDigests.withLock { map in
            let stale = map.keys.filter { !activeSubIDs.contains($0) }
            for id in stale { map.removeValue(forKey: id) }
            return stale
        }
        for staleID in staleIDs {
            _ = Darwin.unlink(inlineOverrideFileURL(subscriptionID: staleID).path)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(toSave)

        if Darwin.access(stateFileURL.path, F_OK) == 0 {
            let bakTmpURL = rootURL.appendingPathComponent(".state.json.bak.tmp-\(UUID().uuidString)")
            if Darwin.copyfile(
                stateFileURL.path,
                bakTmpURL.path,
                nil,
                copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA)) == 0
            {
                _ = Darwin.chmod(bakTmpURL.path, 0o600)
                if Darwin.rename(bakTmpURL.path, backupFileURL.path) != 0 {
                    _ = Darwin.unlink(bakTmpURL.path)
                }
            } else {
                _ = Darwin.unlink(bakTmpURL.path)
            }
        }
        try Self.writePrivateAtomically(data, to: stateFileURL, durable: true)
    }

    /// Writes private `0o600` UTF-8 text atomically without allocating an intermediate `Data` copy.
    static func writePrivateStringAtomically(
        _ text: String, to url: URL, durable: Bool = true
    ) throws {
        var utf8 = text
        try utf8.withUTF8 { buf in
            try writePrivateBufferAtomically(UnsafeRawBufferPointer(buf), to: url, durable: durable)
        }
    }

    /// Writes private `0o600` data atomically; set `durable: false` for ephemeral runtime/candidate configs.
    static func writePrivateAtomically(_ data: Data, to url: URL, durable: Bool = true) throws {
        try data.withUnsafeBytes { raw in
            try writePrivateBufferAtomically(raw, to: url, durable: durable)
        }
    }

    private static func writePrivateBufferAtomically(
        _ raw: UnsafeRawBufferPointer, to url: URL, durable: Bool
    ) throws {
        let dir = url.deletingLastPathComponent()
        if Darwin.access(dir.path, F_OK) != 0 {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            _ = Darwin.chmod(dir.path, 0o700)
        }
        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AppError.storage(
                "Failed to create private file at \(url.lastPathComponent) (errno \(errno)).")
        }
        var closed = false
        var renamed = false
        defer {
            if !closed { Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tmpURL.path) }
        }
        if let base = raw.baseAddress, raw.count > 0 {
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw AppError.storage("Failed to write \(url.lastPathComponent) (errno \(errno)).")
                }
                offset += written
                remaining -= written
            }
        }
        if Darwin.fchmod(fd, 0o600) != 0 {
            throw AppError.storage("Failed to set permissions on \(url.lastPathComponent) (errno \(errno)).")
        }
        if durable, Darwin.fsync(fd) != 0 {
            throw AppError.storage("Failed to sync \(url.lastPathComponent) (errno \(errno)).")
        }
        let closeRC = Darwin.close(fd)
        closed = true
        guard closeRC == 0 else {
            throw AppError.storage("Failed to close \(url.lastPathComponent) (errno \(errno)).")
        }
        guard Darwin.rename(tmpURL.path, url.path) == 0 else {
            throw AppError.storage("Failed to atomically replace \(url.lastPathComponent) (errno \(errno)).")
        }
        renamed = true
    }

    private func preserveCorruptStateFile(rawBytes: Data? = nil) -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(8)
        let name = "state.corrupt-\(stamp)-\(suffix).json"
        let dest = rootURL.appendingPathComponent(name)
        if let raw = rawBytes ?? (try? Data(contentsOf: stateFileURL)) {
            try? Self.writePrivateAtomically(raw, to: dest)
        }
        try? FileManager.default.removeItem(at: stateFileURL)
        pruneCorruptSnapshots()
        return name
    }

    private func pruneCorruptSnapshots() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) else {
            return
        }
        let snapshots =
            entries
            .filter { $0.lastPathComponent.hasPrefix("state.corrupt-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if snapshots.count > Self.maxCorruptSnapshots {
            for old in snapshots.prefix(snapshots.count - Self.maxCorruptSnapshots) {
                try? fm.removeItem(at: old)
            }
        }
    }

    private func ensureControllerSecret(_ data: PersistedData) -> (PersistedData, Bool) {
        guard data.settings.controller.secret.isEmpty else { return (data, false) }
        var updated = data
        updated.settings.controller.secret = Self.generateSecret()
        return (updated, true)
    }

    static func generateSecret(byteCount: Int = 24) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for idx in 0..<byteCount {
                bytes[idx] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return HexEncoding.lowercaseHex(bytes, count: byteCount)
    }

    // MARK: - Subscription & Override Bodies

    func subscriptionFileURL(id: UUID) -> URL {
        subscriptionsDir.appendingPathComponent("\(id.uuidString).yaml")
    }

    func readSubscriptionBody(id: UUID) throws -> String {
        let url = subscriptionFileURL(id: id)
        switch SafeFileIO.readRegularFile(
            atPath: url.path, maxBytes: YAMLCodec.maxBytes, allowEmpty: true)
        {
        case .success(let bytes):
            guard let text = String(data: bytes, encoding: .utf8) else {
                throw AppError.storage("Subscription file is not valid UTF-8.")
            }
            return text
        case .failure(.missing):
            throw AppError.notFound("Subscription file not found.")
        case .failure(.corruptOrOutOfBounds):
            throw AppError.invalidInput("Subscription file exceeds 16 MB limit.")
        case .failure(.untrusted(let msg)):
            throw AppError.storage("Failed to read subscription file (\(msg)).")
        }
    }

    func writeSubscriptionBody(_ body: String, id: UUID) throws {
        try ensureDirectories()
        let url = subscriptionFileURL(id: id)
        try Self.writePrivateStringAtomically(body, to: url)
    }

    func writeSubscriptionBodyAsync(_ body: String, id: UUID) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            try self.writeSubscriptionBody(body, id: id)
        }.value
    }

    func deleteSubscriptionBody(id: UUID) {
        pendingSaveMutex.withLock { s in
            s.state?.subscriptions.removeAll { $0.id == id }
        }
        _ = cachedInlineOverrideDigests.withLock { $0.removeValue(forKey: id) }
        let subPath = subscriptionFileURL(id: id).path
        let inlinePath = inlineOverrideFileURL(subscriptionID: id).path
        _ = Darwin.unlink(subPath)
        _ = Darwin.unlink(inlinePath)
        saveQueue.async { [weak self] in
            _ = self?.cachedInlineOverrideDigests.withLock { $0.removeValue(forKey: id) }
            _ = Darwin.unlink(subPath)
            _ = Darwin.unlink(inlinePath)
        }
    }

    /// Creates a zero-copy APFS clone backup of an existing subscription file for transactional rollback (`[3.2]`).
    func cloneSubscriptionBackup(id: UUID) -> URL? {
        let src = subscriptionFileURL(id: id)
        guard Darwin.access(src.path, F_OK) == 0 else { return nil }
        let backupURL = subscriptionsDir.appendingPathComponent(
            ".\(id.uuidString).rollback-\(UUID().uuidString).yaml")
        if Darwin.copyfile(
            src.path,
            backupURL.path,
            nil,
            copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA)) == 0
        {
            _ = Darwin.chmod(backupURL.path, 0o600)
            return backupURL
        }
        _ = Darwin.unlink(backupURL.path)
        return nil
    }

    func restoreSubscriptionBackup(_ backupURL: URL, id: UUID) {
        let dst = subscriptionFileURL(id: id)
        if Darwin.rename(backupURL.path, dst.path) != 0 {
            _ = Darwin.unlink(backupURL.path)
        }
    }

    func removeSubscriptionBackup(_ backupURL: URL?) {
        guard let backupURL else { return }
        _ = Darwin.unlink(backupURL.path)
    }

    func overrideFileURL(id: UUID) -> URL {
        overridesDir.appendingPathComponent("\(id.uuidString).yaml")
    }

    func readOverrideBody(id: UUID) -> String {
        guard
            case .success(let bytes) = SafeFileIO.readRegularFile(
                atPath: overrideFileURL(id: id).path, maxBytes: YAMLCodec.maxBytes, allowEmpty: true),
            let text = String(data: bytes, encoding: .utf8)
        else { return "" }
        return text
    }

    func writeOverrideBody(_ body: String, id: UUID) throws {
        try ensureDirectories()
        let url = overrideFileURL(id: id)
        try Self.writePrivateStringAtomically(body, to: url)
    }

    func deleteOverrideBody(id: UUID) {
        pendingSaveMutex.withLock { s in
            s.state?.overrides.removeAll { $0.id == id }
            s.state?.globalOverrideIDs?.removeAll { $0 == id }
        }
        let path = overrideFileURL(id: id).path
        _ = Darwin.unlink(path)
        saveQueue.async {
            _ = Darwin.unlink(path)
        }
    }

    func restoreOverrideBody(_ body: String, id: UUID) throws {
        saveQueue.sync {}
        try writeOverrideBody(body, id: id)
    }

    func writeSubscriptionWithBackupAsync(yaml: String, id: UUID) async throws -> URL? {
        try await Task.detached(priority: .userInitiated) { [self] in
            let clone = self.cloneSubscriptionBackup(id: id)
            try self.writeSubscriptionBody(yaml, id: id)
            return clone
        }.value
    }

    func restoreSubscriptionBackupAsync(_ backupURL: URL?, id: UUID) async {
        guard let backupURL else { return }
        await Task.detached(priority: .userInitiated) { [self] in
            self.restoreSubscriptionBackup(backupURL, id: id)
        }.value
    }

    func removeSubscriptionBackupAsync(_ backupURL: URL?) {
        guard let backupURL else { return }
        Task.detached(priority: .utility) { [self] in
            self.removeSubscriptionBackup(backupURL)
        }
    }

    func commitOverrideBodiesAsync(
        orderedWrites: [(UUID, String)],
        backupTargetIDs: Set<UUID>,
        newlyCreatedIDs: Set<UUID>,
        removedIDs: Set<UUID>
    ) async throws -> [UUID: String] {
        try await Task.detached(priority: .userInitiated) { [self] in
            var backups: [UUID: String] = [:]
            for id in backupTargetIDs { backups[id] = self.readOverrideBody(id: id) }
            var writtenIDs: [UUID] = []
            do {
                for (id, yaml) in orderedWrites {
                    try self.writeOverrideBody(yaml, id: id)
                    writtenIDs.append(id)
                }
            } catch {
                for id in writtenIDs {
                    if let prev = backups[id] {
                        try? self.restoreOverrideBody(prev, id: id)
                    } else if newlyCreatedIDs.contains(id) {
                        self.deleteOverrideBody(id: id)
                    }
                }
                throw error
            }
            for removed in removedIDs { self.deleteOverrideBody(id: removed) }
            return backups
        }.value
    }

    func rollbackOverrideBodiesAsync(backups: [UUID: String], newlyCreatedIDs: Set<UUID>) async {
        await Task.detached(priority: .userInitiated) { [self] in
            for (id, prev) in backups { try? self.restoreOverrideBody(prev, id: id) }
            for id in newlyCreatedIDs { self.deleteOverrideBody(id: id) }
        }.value
    }

    // MARK: - Core Binaries & PAC

    func coreBinaryURL(engineID: String, id: UUID) -> URL {
        coresDir.appendingPathComponent("\(engineID)-\(id.uuidString)")
    }

    func readPACScript() -> String {
        guard
            case .success(let bytes) = SafeFileIO.readRegularFile(
                atPath: pacFileURL.path, maxBytes: 1_048_576, allowEmpty: true),
            let text = String(data: bytes, encoding: .utf8)
        else {
            return Self.defaultPACScript()
        }
        return text
    }

    func writePACScript(_ text: String) throws {
        try ensureDirectories()
        try Self.writePrivateStringAtomically(text, to: pacFileURL)
    }

    func writePACScriptAsync(_ text: String) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            try self.writePACScript(text)
        }.value
    }

    // MARK: - Rotating Persistent Logs (`logs/app.log` & `logs/core-stderr.log`)

    func appendLogLine(_ line: String) {
        let boundedLine = UTF8Truncator.truncate(line, maxBytes: Self.maxSingleLogLineBytes)
        let shouldSchedule: Bool = logBufferMutex.withLock { s in
            if s.pendingLines.count >= Self.maxPendingLogLines {
                s.pendingLines.removeFirst(s.pendingLines.count - Self.maxPendingLogLines + 64)
            }
            s.pendingLines.append(boundedLine)
            guard !s.flushScheduled else { return false }
            s.flushScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        logQueue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            self?.flushBufferedLogsOnQueue()
        }
    }

    func flushLogsSync() {
        logQueue.sync {
            flushBufferedLogsOnQueue()
        }
    }

    private func flushBufferedLogsOnQueue() {
        let lines: [String] = logBufferMutex.withLock { s in
            let batch = s.pendingLines
            s.pendingLines.removeAll(keepingCapacity: s.pendingLines.capacity <= 128)
            s.flushScheduled = false
            return batch
        }
        guard !lines.isEmpty else { return }
        let fm = FileManager.default
        ensurePrivateDirectory(logsDir)
        if rotateLogIfNeeded(at: appLogURL) {
            try? logFileHandle?.close()
            logFileHandle = nil
        }
        if !fm.fileExists(atPath: appLogURL.path) {
            try? logFileHandle?.close()
            logFileHandle = nil
            fm.createFile(atPath: appLogURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if logFileHandle == nil {
            if let handle = try? FileHandle(forWritingTo: appLogURL) {
                _ = try? handle.seekToEnd()
                logFileHandle = handle
            }
        }
        guard var handle = logFileHandle else { return }

        // Stream in <= 64 KB chunks so flushing 512 lines never allocates a duplicate multi-MB `Data` (`[4.4]`).
        var chunk = Data()
        chunk.reserveCapacity(64 * 1024)

        func writeChunk(_ data: Data) {
            guard !data.isEmpty else { return }
            do {
                try handle.write(contentsOf: data)
            } catch {
                try? handle.close()
                logFileHandle = nil
                if let reopened = try? FileHandle(forWritingTo: appLogURL) {
                    _ = try? reopened.seekToEnd()
                    try? reopened.write(contentsOf: data)
                    logFileHandle = reopened
                    handle = reopened
                }
            }
        }

        for line in lines {
            if chunk.count + line.utf8.count + 1 > 64 * 1024, !chunk.isEmpty {
                writeChunk(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            chunk.append(contentsOf: line.utf8)
            chunk.append(0x0A)
        }
        writeChunk(chunk)
    }

    /// Appends a bounded crash stdout/stderr tail captured from `CoreOutputRingCapture` (`[2.6]`).
    func appendCoreStderrCrashTail(_ tail: String) {
        let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        logQueue.async { [self] in
            let fm = FileManager.default
            ensurePrivateDirectory(logsDir)
            _ = rotateLogIfNeeded(at: coreStderrURL)
            if !fm.fileExists(atPath: coreStderrURL.path) {
                fm.createFile(
                    atPath: coreStderrURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let handle = try? FileHandle(forWritingTo: coreStderrURL) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            if let data = (trimmed + "\n").data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
        }
    }

    @discardableResult
    private func rotateLogIfNeeded(at url: URL) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
            let size = (attrs[.size] as? NSNumber)?.uint64Value,
            size >= Self.maxLogFileBytes
        else { return false }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let archive2 = logsDir.appendingPathComponent("\(base).2.\(ext)")
        let archive1 = logsDir.appendingPathComponent("\(base).1.\(ext)")
        try? fm.removeItem(at: archive2)
        if fm.fileExists(atPath: archive1.path) {
            try? fm.moveItem(at: archive1, to: archive2)
        }
        try? fm.moveItem(at: url, to: archive1)
        return true
    }

    private static let cachedDefaultPACScript: String = {
        if let url = AppResources.bundle.url(forResource: "DefaultPAC", withExtension: "pac"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        {
            return text
        }
        return """
            function FindProxyForURL(url, host) {
              if (isPlainHostName(host)
                  || host === "localhost"
                  || host === "::1"
                  || host === "[::1]"
                  || dnsDomainIs(host, ".local")
                  || dnsDomainIs(host, ".localhost")) {
                return "DIRECT";
              }
              var cleanHost = host.charAt(0) === "[" && host.charAt(host.length - 1) === "]"
                  ? host.slice(1, -1)
                  : host;
              if (cleanHost.indexOf(":") !== -1) {
                if (cleanHost === "::1"
                    || /^f[cd][0-9a-f]{0,2}:/i.test(cleanHost)
                    || /^fe[89ab][0-9a-f]:/i.test(cleanHost)) {
                  return "DIRECT";
                }
              }
              if (/^\\d+\\.\\d+\\.\\d+\\.\\d+$/.test(host)) {
                if (isInNet(host, "127.0.0.0", "255.0.0.0")
                    || isInNet(host, "10.0.0.0", "255.0.0.0")
                    || isInNet(host, "172.16.0.0", "255.240.0.0")
                    || isInNet(host, "192.168.0.0", "255.255.0.0")
                    || isInNet(host, "169.254.0.0", "255.255.0.0")) {
                  return "DIRECT";
                }
              }
              return "%proxy-chain%";
            }
            """
    }()

    static func defaultPACScript() -> String {
        cachedDefaultPACScript
    }

    static func sha256Hex(_ data: Data) -> String {
        HexEncoding.lowercaseHex(SHA256.hash(data: data), count: 32)
    }

    static func sha256Hex(_ text: String) -> String {
        var str = text
        return str.withUTF8 { buf in
            var hasher = SHA256()
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            return HexEncoding.lowercaseHex(hasher.finalize(), count: 32)
        }
    }
}
