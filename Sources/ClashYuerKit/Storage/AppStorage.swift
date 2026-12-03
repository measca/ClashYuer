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
        var generation: UInt64 = 0
    }

    private struct LogBufferState: Sendable {
        var pendingLines: [String] = []
        var flushScheduled = false
    }

    let rootURL: URL
    private let dirInitMutex = Mutex(false)
    private let pendingSaveMutex = Mutex(PendingSaveState())
    var confirmedSaveGenerationForTesting: UInt64 { pendingSaveMutex.withLock { $0.generation } }
    private let suppressStateWrites = Mutex(false)
    private let saveQueue: DispatchQueue
    private enum InlineFileState: Equatable {
        case loaded(String)
        case unreadable
    }
    private let inlineFileStates = Mutex<[UUID: InlineFileState]>([:])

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

    init(rootURL: URL? = nil, saveQueueTarget: DispatchQueue? = nil) {
        saveQueue = DispatchQueue(
            label: "com.clashyuer.storage.save", qos: .userInitiated, target: saveQueueTarget)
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
            let read = SafeFileIO.readRegularFile(
                atPath: extURL.path, maxBytes: YAMLCodec.maxBytes, allowEmpty: true)
            switch read {
            case .success(let bytes):
                guard let text = String(data: bytes, encoding: .utf8) else {
                    inlineFileStates.withLock { $0[subID] = .unreadable }
                    continue
                }
                data.subscriptions[idx].inlineOverrideYAML = text
                let digest = Self.sha256Hex(text)
                inlineFileStates.withLock { $0[subID] = .loaded(digest) }
            case .failure(.missing):
                migratedLegacyInline =
                    migratedLegacyInline || !data.subscriptions[idx].inlineOverrideYAML.isEmpty
            default:
                inlineFileStates.withLock { $0[subID] = .unreadable }
            }
        }
        return migratedLegacyInline
    }

    func requireReadableInlineOverride(for id: UUID) throws {
        if inlineFileStates.withLock({ $0[id] == .unreadable }) {
            throw AppError.storage(
                "Cannot read \(inlineOverrideFileURL(subscriptionID: id).lastPathComponent). Repair the file and reopen the app."
            )
        }
    }

    func loadStateWithNotice() -> LoadedState {
        flushPendingSavesSync()
        return saveQueue.sync {
            try? ensureDirectories()
            suppressStateWrites.withLock { $0 = false }
            inlineFileStates.withLock { $0.removeAll() }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            var notices: [String] = []
            func decodeState(_ bytes: Data) -> PersistedData? {
                struct Header: Decodable { let schemaVersion: Int }
                if let version = try? decoder.decode(Header.self, from: bytes).schemaVersion,
                    version > PersistedData.currentSchemaVersion
                {
                    let archive = rootURL.appendingPathComponent(
                        "state.schema-v\(version)-\(Self.sha256Hex(bytes)).json")
                    do { try Self.writePrivateAtomically(bytes, to: archive) } catch {
                        suppressStateWrites.withLock { $0 = true }
                        notices.append(
                            "Could not archive the newer state. Writes are disabled: \(error.localizedDescription)"
                        )
                    }
                }
                return try? decoder.decode(PersistedData.self, from: bytes)
            }

            func finalizeLoaded(_ raw: PersistedData, rewrite: Bool = false) -> LoadedState {
                let readOnly = suppressStateWrites.withLock { $0 }
                if !readOnly && !rewrite { retrySubscriptionDeletions(in: raw) }
                var working = raw
                if raw.duplicateIDsDuringDecode > 0 {
                    notices.append(
                        "Ignored \(raw.duplicateIDsDuringDecode) duplicate record ID(s). Kept the first record for each ID."
                    )
                }
                if raw.droppedEntriesDuringDecode > 0 {
                    appendLogLine(
                        "[WARN] Ignored \(raw.droppedEntriesDuringDecode) incompatible item(s) while decoding state.json."
                    )
                }
                working.duplicateIDsDuringDecode = 0
                working.droppedEntriesDuringDecode = 0
                let migrated = hydrateInlineOverrides(&working)
                let (normalized, generatedSecret) = ensureControllerSecret(working)
                if !readOnly && (rewrite || generatedSecret || migrated) {
                    do {
                        try writeStateSynchronously(normalized)
                        if rewrite { retrySubscriptionDeletions(in: normalized) }
                    } catch {
                        notices.append("Could not save recovered state: \(error.localizedDescription)")
                    }
                }
                let unreadable = inlineFileStates.withLock { files in
                    working.subscriptions.filter { files[$0.id] == .unreadable }.map(\.name)
                }
                if !unreadable.isEmpty {
                    notices.append(
                        "Could not read inline overrides for: " + unreadable.joined(separator: ", ")
                            + ". Repair the files and reopen the app.")
                }
                return LoadedState(
                    data: normalized, recoveryNotice: notices.isEmpty ? nil : notices.joined(separator: "\n"))
            }

            func recoverFromBackup(_ problem: String? = nil, protectPrimary: Bool = false) -> LoadedState {
                if let problem { notices.append(problem) }
                var recovered = PersistedData()
                var protect = protectPrimary
                do {
                    let bytes = try Data(contentsOf: backupFileURL)
                    if let decoded = decodeState(bytes) {
                        recovered = decoded
                        notices.append("Loaded state.json.bak.")
                    } else {
                        notices.append("Could not decode state.json.bak. Loaded default settings.")
                    }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    if problem != nil { notices.append("No backup found. Loaded default settings.") }
                } catch {
                    protect = true
                    notices.append(
                        "Could not read state.json.bak: \(error.localizedDescription). Using temporary defaults."
                    )
                }
                if protect {
                    suppressStateWrites.withLock { $0 = true }
                    notices.append("State files are protected from writes. Repair access and reopen the app.")
                }
                return finalizeLoaded(recovered, rewrite: !protect)
            }

            let primaryData: Data
            do { primaryData = try Data(contentsOf: stateFileURL) } catch let error as CocoaError
                where error.code == .fileReadNoSuchFile
            { return recoverFromBackup() } catch {
                return recoverFromBackup(
                    "Could not read state.json: \(error.localizedDescription)", protectPrimary: true)
            }
            if let decoded = decodeState(primaryData) { return finalizeLoaded(decoded) }
            if suppressStateWrites.withLock({ $0 }) {
                return recoverFromBackup(protectPrimary: true)
            }
            do {
                let name = try preserveCorruptStateFile()
                return recoverFromBackup("Corrupt state.json moved to \(name).")
            } catch {
                return recoverFromBackup(
                    "Could not move corrupt state.json: \(error.localizedDescription)", protectPrimary: true)
            }
        }
    }

    func saveState(_ state: PersistedData) throws {
        let outcome = Mutex<Result<Void, Error>>(.success(()))
        let item = enqueueConfirmedSave(state) { result in outcome.withLock { $0 = result } }
        item.wait()
        try outcome.withLock { try $0.get() }
    }

    func saveStateConfirmed(
        _ state: PersistedData, deletingSubscription id: UUID? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            _ = enqueueConfirmedSave(state, deletingSubscription: id) { continuation.resume(with: $0) }
        }
    }

    private func enqueueConfirmedSave(
        _ state: PersistedData, deletingSubscription id: UUID? = nil,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) -> DispatchWorkItem {
        let item = DispatchWorkItem { [self] in
            completion(
                Result {
                    if let id { try Self.writePrivateAtomically(Data(), to: deletionMarker(id)) }
                    try writeStateSynchronously(state)
                    if let id { finishSubscriptionDeletion(id, stillListed: false) }
                })
        }
        pendingSaveMutex.withLock { s in
            // A drain already writing an older snapshot must leave later edits behind this commit.
            s.generation &+= 1
            s.workItem?.cancel()
            s.workItem = nil
            s.state = nil
            s.errorHandlers.removeAll()
            saveQueue.async(execute: item)
        }
        return item
    }

    /// Coalesces rapid state mutations (e.g. proxy selection / usage metadata) over a 150ms window.
    func saveStateAsync(_ state: PersistedData, onError: (@Sendable (Error) -> Void)? = nil) {
        pendingSaveMutex.withLock { s in
            s.state = state
            if let onError { s.errorHandlers.append(onError) }
            guard s.workItem == nil else { return }
            let generation = s.generation
            let item = DispatchWorkItem { [weak self] in
                self?.drainPendingSaves(generation: generation)
            }
            s.workItem = item
            saveQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: item)
        }
    }

    /// Synchronously flushes any pending OR currently in-flight debounced `saveStateAsync` snapshot (`[2.16]`).
    func flushPendingSavesSync() {
        let generation: UInt64? = pendingSaveMutex.withLock { s in
            guard s.state != nil || s.isWriting else { return nil }
            s.workItem?.cancel()
            s.workItem = nil
            return s.generation
        }
        guard let generation else { return }
        saveQueue.sync {
            drainPendingSaves(generation: generation)
        }
    }

    private func drainPendingSaves(generation: UInt64) {
        while true {
            let batch: (PersistedData, [@Sendable (Error) -> Void])? = pendingSaveMutex.withLock { s in
                guard s.generation == generation else {
                    s.isWriting = false
                    return nil
                }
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
        guard !suppressStateWrites.withLock({ $0 }) else {
            throw AppError.storage(
                "Cannot save while the state files are protected. Repair access and reopen the app.")
        }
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
            if inlineFileStates.withLock({ $0[subID] == .unreadable }) { continue }
            let inlineText = toSave.subscriptions[idx].inlineOverrideYAML
            let extURL = inlineOverrideFileURL(subscriptionID: subID)
            if inlineText.isEmpty {
                try removeFileIfPresent(extURL)
                _ = inlineFileStates.withLock { $0.removeValue(forKey: subID) }
            } else {
                let digest = Self.sha256Hex(inlineText)
                let cachedDigest = inlineFileStates.withLock { $0[subID] }
                if cachedDigest != .loaded(digest) || Darwin.access(extURL.path, F_OK) != 0 {
                    try Self.writePrivateStringAtomically(inlineText, to: extURL, durable: true)
                    inlineFileStates.withLock { $0[subID] = .loaded(digest) }
                }
                toSave.subscriptions[idx].inlineOverrideYAML = ""
            }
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
        let staleIDs: [UUID] = inlineFileStates.withLock { map in
            let stale = map.keys.filter { !activeSubIDs.contains($0) }
            for id in stale { map.removeValue(forKey: id) }
            return stale
        }
        for staleID in staleIDs {
            _ = Darwin.unlink(inlineOverrideFileURL(subscriptionID: staleID).path)
        }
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

    private func preserveCorruptStateFile() throws -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        let name = "state.corrupt-\(stamp)-\(UUID().uuidString).json"
        let dest = rootURL.appendingPathComponent(name)
        guard Darwin.renamex_np(stateFileURL.path, dest.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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
        try readTextFile(subscriptionFileURL(id: id), maxBytes: YAMLCodec.maxBytes)
    }

    private func readTextFile(_ url: URL, maxBytes: Int) throws -> String {
        switch SafeFileIO.readRegularFile(atPath: url.path, maxBytes: maxBytes, allowEmpty: true) {
        case .success(let bytes):
            guard let text = String(data: bytes, encoding: .utf8) else {
                throw AppError.storage("\(url.lastPathComponent) is not valid UTF-8.")
            }
            return text
        case .failure(.missing):
            throw AppError.notFound("\(url.lastPathComponent) was not found.")
        case .failure(.corruptOrOutOfBounds(let message)), .failure(.untrusted(let message)):
            throw AppError.storage("Failed to read \(url.lastPathComponent): \(message)")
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

    private static let deletionPrefix = ".delete-subscription-"
    private func deletionMarker(_ id: UUID) -> URL {
        rootURL.appendingPathComponent(Self.deletionPrefix + id.uuidString)
    }

    private func retrySubscriptionDeletions(in state: PersistedData) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: rootURL.path) else { return }
        let retained = Set(state.subscriptions.map(\.id))
        for name in names where name.hasPrefix(Self.deletionPrefix) {
            if let id = UUID(uuidString: String(name.dropFirst(Self.deletionPrefix.count))) {
                finishSubscriptionDeletion(id, stillListed: retained.contains(id))
            }
        }
    }

    /// The committed manifest decides whether an interrupted deletion may remove these files.
    private func finishSubscriptionDeletion(_ id: UUID, stillListed: Bool) {
        do {
            if !stillListed {
                try removeFileIfPresent(subscriptionFileURL(id: id))
                try removeFileIfPresent(inlineOverrideFileURL(subscriptionID: id))
            }
            try removeFileIfPresent(deletionMarker(id))
        } catch {
            appendLogLine(
                "[WARN] Subscription cleanup will retry on next launch: \(error.localizedDescription)")
        }
    }

    func deleteSubscriptionBody(id: UUID) {
        pendingSaveMutex.withLock { s in
            s.state?.subscriptions.removeAll { $0.id == id }
        }
        _ = inlineFileStates.withLock { $0.removeValue(forKey: id) }
        let subPath = subscriptionFileURL(id: id).path
        let inlinePath = inlineOverrideFileURL(subscriptionID: id).path
        _ = Darwin.unlink(subPath)
        _ = Darwin.unlink(inlinePath)
        saveQueue.async { [weak self] in
            _ = self?.inlineFileStates.withLock { $0.removeValue(forKey: id) }
            _ = Darwin.unlink(subPath)
            _ = Darwin.unlink(inlinePath)
        }
    }

    enum SubscriptionBackup: Sendable {
        case unchanged
        case absent
        case file(URL)
    }

    private func cloneSubscriptionBackup(id: UUID) throws -> SubscriptionBackup {
        let source = subscriptionFileURL(id: id)
        var info = stat()
        if Darwin.lstat(source.path, &info) != 0 {
            if errno == ENOENT { return .absent }
            throw AppError.storage("Cannot inspect \(source.lastPathComponent) (errno \(errno)).")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw AppError.storage(
                "Cannot back up non-regular subscription file \(source.lastPathComponent).")
        }
        let copy = subscriptionsDir.appendingPathComponent(
            ".\(id.uuidString).rollback-\(UUID().uuidString).yaml")
        guard
            Darwin.copyfile(source.path, copy.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA))
                == 0,
            Darwin.chmod(copy.path, 0o600) == 0
        else {
            let code = errno
            _ = Darwin.unlink(copy.path)
            throw AppError.storage("Cannot back up \(source.lastPathComponent) (errno \(code)).")
        }
        return .file(copy)
    }

    private func removeFileIfPresent(_ url: URL) throws {
        if Darwin.unlink(url.path) != 0 && errno != ENOENT {
            throw AppError.storage("Cannot remove \(url.lastPathComponent) (errno \(errno)).")
        }
    }

    func overrideFileURL(id: UUID) -> URL {
        overridesDir.appendingPathComponent("\(id.uuidString).yaml")
    }

    func readOverrideBody(id: UUID) -> String {
        (try? readRequiredOverrideBody(id: id)) ?? ""
    }

    func readRequiredOverrideBody(id: UUID) throws -> String {
        try readTextFile(overrideFileURL(id: id), maxBytes: YAMLCodec.maxBytes)
    }

    func writeOverrideBody(_ body: String, id: UUID) throws {
        try ensureDirectories()
        let url = overrideFileURL(id: id)
        try Self.writePrivateStringAtomically(body, to: url)
    }

    func writeSubscriptionWithBackupAsync(yaml: String, id: UUID) async throws -> SubscriptionBackup {
        try await Task.detached(priority: .userInitiated) { [self] in
            let backup = try cloneSubscriptionBackup(id: id)
            do {
                try writeSubscriptionBody(yaml, id: id)
            } catch {
                removeSubscriptionBackup(backup)
                throw error
            }
            return backup
        }.value
    }

    func restoreSubscriptionBackupAsync(_ backup: SubscriptionBackup, id: UUID) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            let target = subscriptionFileURL(id: id)
            switch backup {
            case .unchanged: break
            case .absent: try removeFileIfPresent(target)
            case .file(let url):
                if Darwin.rename(url.path, target.path) != 0 {
                    throw AppError.storage(
                        "Could not restore \(target.lastPathComponent) (errno \(errno)). Backup: \(url.path)")
                }
            }
        }.value
    }

    func removeSubscriptionBackup(_ backup: SubscriptionBackup) {
        if case .file(let url) = backup { _ = Darwin.unlink(url.path) }
    }

    enum OverrideBodyBackup: Sendable {
        case absent
        case text(String)
    }

    func commitOverrideBodiesAsync(orderedWrites: [(UUID, String)], removedIDs: Set<UUID>) async throws
        -> [UUID: OverrideBodyBackup]
    {
        try await Task.detached(priority: .userInitiated) { [self] in
            var backups: [UUID: OverrideBodyBackup] = [:]
            for id in removedIDs.union(orderedWrites.map { $0.0 }) {
                do { backups[id] = .text(try readRequiredOverrideBody(id: id)) } catch AppError.notFound {
                    backups[id] = .absent
                }
            }
            var modified: Set<UUID> = []
            do {
                for (id, yaml) in orderedWrites {
                    try writeOverrideBody(yaml, id: id)
                    modified.insert(id)
                }
                for id in removedIDs {
                    try removeFileIfPresent(overrideFileURL(id: id))
                    modified.insert(id)
                }
            } catch {
                let original = error
                do {
                    try restoreOverrideBodies(backups.filter { modified.contains($0.key) })
                } catch {
                    throw AppError.storage("\(original.localizedDescription)\n\(error.localizedDescription)")
                }
                throw original
            }
            return backups
        }.value
    }

    func rollbackOverrideBodiesAsync(_ backups: [UUID: OverrideBodyBackup]) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in try restoreOverrideBodies(backups) }
            .value
    }

    private func restoreOverrideBodies(_ backups: [UUID: OverrideBodyBackup]) throws {
        var firstError: Error?
        for (id, backup) in backups {
            do {
                switch backup {
                case .absent: try removeFileIfPresent(overrideFileURL(id: id))
                case .text(let body): try writeOverrideBody(body, id: id)
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    // MARK: - Core Binaries & PAC

    func coreBinaryURL(engineID: String, id: UUID) -> URL {
        coresDir.appendingPathComponent("\(engineID)-\(id.uuidString)")
    }

    func readPACScript() throws -> String {
        do { return try readTextFile(pacFileURL, maxBytes: PACServer.maxScriptUTF8Bytes) } catch AppError
            .notFound
        { return Self.defaultPACScript() }
    }

    private func writePACScript(_ text: String) throws {
        try PACServer.validateSize(text)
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
