import CryptoKit
import Darwin
import Foundation
import Synchronization
import zlib

struct CoreReleaseAsset: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let downloadURL: URL
    let expectedSize: Int64
    let expectedSHA256: String?
}

struct CoreReleaseInfo: Equatable, Sendable {
    let engineID: String
    let version: String
    let repository: String
    let assets: [CoreReleaseAsset]
}

extension MihomoDriver {
    static let maxDecompressedBytes = 128 * 1024 * 1024

    // MARK: - Release Discovery & Streaming Download

    private static func makeReleaseSession(
        timeoutSeconds: TimeInterval = 20,
        proxyDictionary: [String: Any]? = nil
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        if let proxyDictionary {
            config.connectionProxyDictionary = proxyDictionary
        }
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = max(60, timeoutSeconds * 2)
        return URLSession(configuration: config)
    }

    func latestRelease(
        architecture: CoreArchitecture,
        runningListeners: ListenerSettings? = nil
    ) async throws -> CoreReleaseInfo {
        if let listeners = runningListeners, listeners.hasProxyListener {
            let proxyDict = SourceFetcher.resolvedProxyDictionary(
                proxyRoute: .currentCore, runningListeners: listeners)
            do {
                return try await fetchLatestRelease(architecture: architecture, proxyDictionary: proxyDict)
            } catch is CancellationError {
                throw CancellationError()
            } catch {}
        }
        return try await fetchLatestRelease(architecture: architecture, proxyDictionary: nil)
    }

    private func fetchLatestRelease(
        architecture: CoreArchitecture,
        proxyDictionary: [String: Any]?
    ) async throws -> CoreReleaseInfo {
        let session = Self.makeReleaseSession(timeoutSeconds: 20, proxyDictionary: proxyDictionary)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(
            url: Self.latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppError.network("GitHub release check failed.")
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            return try await latestReleaseViaWebRedirect(architecture: architecture, session: session)
        }
        guard http.statusCode == 200 else {
            throw AppError.network("GitHub release check failed (HTTP \(http.statusCode)).")
        }
        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        let arch = architecture == .arm64 ? "arm64" : "amd64"
        let prefix = "mihomo-darwin-\(arch)-"
        let exactName = "\(prefix)\(dto.tagName).gz"
        let matchingAssets = dto.assets.compactMap { asset -> CoreReleaseAsset? in
            guard asset.name.hasPrefix(prefix), asset.name.hasSuffix(".gz"),
                !asset.name.contains("compatible")
            else {
                return nil
            }
            let sha = asset.digest?.hasPrefix("sha256:") == true ? String(asset.digest!.dropFirst(7)) : nil
            return CoreReleaseAsset(
                id: String(asset.id),
                name: asset.name,
                downloadURL: asset.browserDownloadURL,
                expectedSize: asset.size,
                expectedSHA256: sha)
        }
        guard
            let selectedAsset = matchingAssets.first(where: { $0.name == exactName })
                ?? matchingAssets.first(where: { !$0.name.contains("-go1") })
                ?? matchingAssets.first
        else {
            throw AppError.notFound("No compatible macOS Mihomo asset found in \(dto.tagName).")
        }
        return CoreReleaseInfo(
            engineID: id, version: dto.tagName, repository: Self.repository, assets: [selectedAsset])
    }

    private func latestReleaseViaWebRedirect(
        architecture: CoreArchitecture, session: URLSession
    ) async throws -> CoreReleaseInfo {
        let latestPage = URL(string: "https://github.com/\(Self.repository)/releases/latest")!
        var req = URLRequest(url: latestPage, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "HEAD"
        req.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse,
            (200...399).contains(http.statusCode),
            let finalURL = resp.url,
            finalURL.scheme?.lowercased() == "https",
            finalURL.host?.lowercased() == "github.com",
            let tag = finalURL.pathComponents.last,
            tag.hasPrefix("v"),
            tag.count > 1,
            tag.dropFirst().allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" || $0 == "+")
            })
        else {
            throw AppError.network("GitHub API rate limit reached and fallback release redirect failed.")
        }
        let arch = architecture == .arm64 ? "arm64" : "amd64"
        let assetName = "mihomo-darwin-\(arch)-\(tag).gz"
        let downloadURL = URL(
            string: "https://github.com/\(Self.repository)/releases/download/\(tag)/\(assetName)")!
        let expectedSHA = try await fetchWebAssetSHA256(tag: tag, assetName: assetName, session: session)
        let asset = CoreReleaseAsset(
            id: assetName, name: assetName, downloadURL: downloadURL, expectedSize: 0,
            expectedSHA256: expectedSHA)
        return CoreReleaseInfo(engineID: id, version: tag, repository: Self.repository, assets: [asset])
    }

    private func fetchWebAssetSHA256(
        tag: String, assetName: String, session: URLSession
    ) async throws -> String {
        for suffix in ["\(assetName).sha256", "sha256sum", "checksums.txt"] {
            if let checksumURL = URL(
                string: "https://github.com/\(Self.repository)/releases/download/\(tag)/\(suffix)")
            {
                var req = URLRequest(
                    url: checksumURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                req.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await session.data(for: req),
                    let http = resp as? HTTPURLResponse, http.statusCode == 200,
                    let text = String(data: data, encoding: .utf8),
                    let parsed = Self.extractHexSHA256(
                        for: assetName,
                        fromChecksumText: text,
                        allowSingleUnnamedHash: suffix.hasSuffix(".sha256"))
                {
                    return parsed
                }
            }
        }

        guard
            let assetsURL = URL(
                string: "https://github.com/\(Self.repository)/releases/expanded_assets/\(tag)")
        else {
            throw AppError.network("Could not construct GitHub assets metadata URL.")
        }
        var req = URLRequest(url: assetsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
            let html = String(data: data, encoding: .utf8)
        else {
            throw AppError.network(
                "GitHub API rate limit reached and release checksum metadata could not be verified.")
        }
        let pattern =
            NSRegularExpression.escapedPattern(for: assetName)
            + "(?:(?!</li|<li)[\\s\\S]){0,1500}?sha256:([0-9a-fA-F]{64})"
        if let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
            let range = Range(match.range(at: 1), in: html)
        {
            return String(html[range]).lowercased()
        }
        throw AppError.network(
            "Could not verify SHA-256 checksum for \(assetName) from GitHub release metadata.")
    }

    static func extractHexSHA256(
        for assetName: String,
        fromChecksumText text: String,
        allowSingleUnnamedHash: Bool = false
    ) -> String? {
        let nonEmptyLines = text.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        for rawLine in nonEmptyLines {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first, first.count == 64, first.allSatisfy(\.isHexDigit) else { continue }
            if parts.count == 1 {
                if allowSingleUnnamedHash && nonEmptyLines.count == 1 {
                    return first.lowercased()
                }
                continue
            }
            let nameField = parts.dropFirst().joined(separator: " ").trimmingCharacters(
                in: CharacterSet(charactersIn: "*./"))
            if nameField == assetName || nameField.hasSuffix("/\(assetName)") {
                return first.lowercased()
            }
        }
        return nil
    }

    func downloadAndExtract(
        asset: CoreReleaseAsset,
        to destinationURL: URL,
        runningListeners: ListenerSettings? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        let scheme = asset.downloadURL.scheme?.lowercased() ?? ""
        let host = asset.downloadURL.host ?? ""
        let isLocalLoopback = SourceFetcher.isStrictLoopbackHost(host)
        guard scheme == "https" || (scheme == "http" && isLocalLoopback) else {
            throw AppError.invalidInput("Core release download requires HTTPS.")
        }
        if !isLocalLoopback && (asset.expectedSHA256?.isEmpty != false) {
            throw AppError.network(
                "Refusing to install remote core archive without a verified SHA-256 digest.")
        }

        var request = URLRequest(
            url: asset.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue(ProductInfo.name, forHTTPHeaderField: "User-Agent")
        let archiveFileURL: URL
        if isLocalLoopback {
            archiveFileURL = try await downloadFileWithProgress(
                request: request, expectedSize: asset.expectedSize, allowPlainLoopback: true,
                proxyDictionary: [:], onProgress: onProgress)
        } else if let listeners = runningListeners, listeners.hasProxyListener {
            let proxyDict = SourceFetcher.resolvedProxyDictionary(
                proxyRoute: .currentCore, runningListeners: listeners)
            do {
                archiveFileURL = try await downloadFileWithProgress(
                    request: request, expectedSize: asset.expectedSize, allowPlainLoopback: false,
                    proxyDictionary: proxyDict, onProgress: onProgress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                archiveFileURL = try await downloadFileWithProgress(
                    request: request, expectedSize: asset.expectedSize, allowPlainLoopback: false,
                    proxyDictionary: nil, onProgress: onProgress)
            }
        } else {
            archiveFileURL = try await downloadFileWithProgress(
                request: request, expectedSize: asset.expectedSize, allowPlainLoopback: false,
                proxyDictionary: nil, onProgress: onProgress)
        }
        defer { try? FileManager.default.removeItem(at: archiveFileURL) }

        let extractTask = Task.detached(priority: .userInitiated) {
            try Self.streamGunzip(
                from: archiveFileURL,
                to: destinationURL,
                expectedArchiveSHA256: asset.expectedSHA256)
        }
        return try await withTaskCancellationHandler {
            try await extractTask.value
        } onCancel: {
            extractTask.cancel()
        }
    }

    private func downloadFileWithProgress(
        request: URLRequest,
        expectedSize: Int64,
        allowPlainLoopback: Bool,
        proxyDictionary: [String: Any]?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        try Task.checkCancellation()
        let cancelHook = CancellationHookBox()
        defer { cancelHook.clear() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = OnceContinuation(continuation)
                let delegate = CoreDownloadDelegate(
                    expectedSize: expectedSize,
                    allowPlainLoopback: allowPlainLoopback,
                    onProgress: onProgress,
                    once: once)
                let config = URLSessionConfiguration.ephemeral
                if let proxyDictionary {
                    config.connectionProxyDictionary = proxyDictionary
                }
                config.timeoutIntervalForRequest = 120
                config.timeoutIntervalForResource = 300
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                delegate.setSession(session)
                let task = session.downloadTask(with: request)
                if cancelHook.register({
                    task.cancel()
                    session.invalidateAndCancel()
                    _ = once.resume(throwing: CancellationError())
                }) {
                    task.resume()
                }
            }
        } onCancel: {
            cancelHook.cancel()
        }
    }

    static func streamGunzip(
        from sourceURL: URL,
        to destinationURL: URL,
        expectedArchiveSHA256: String? = nil
    ) throws -> String {
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stagingURL = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let outFD = Darwin.open(stagingURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o755)
        guard outFD >= 0 else {
            throw AppError.coreProcessFailed("Failed to create temporary core binary file (errno \(errno)).")
        }
        var outClosed = false
        var renamed = false
        defer {
            if !outClosed { Darwin.close(outFD) }
            if !renamed { try? FileManager.default.removeItem(at: stagingURL) }
        }

        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else {
            throw AppError.coreProcessFailed("Failed to initialize zlib decompressor.")
        }
        defer { inflateEnd(&stream) }

        let chunkSize = 64 * 1024
        var outBuffer = [UInt8](repeating: 0, count: chunkSize)
        var archiveHasher = expectedArchiveSHA256 != nil ? SHA256() : nil
        var binaryHasher = SHA256()
        var totalWritten = 0
        var sawInput = false
        var finalStatus: Int32 = Z_OK

        while finalStatus == Z_OK {
            try Task.checkCancellation()
            guard let inChunk = try inHandle.read(upToCount: chunkSize), !inChunk.isEmpty else { break }
            sawInput = true
            archiveHasher?.update(data: inChunk)

            finalStatus = try inChunk.withUnsafeBytes { rawIn in
                guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
                stream.next_in = UnsafeMutablePointer(mutating: baseIn)
                stream.avail_in = uInt(rawIn.count)

                var status: Int32 = Z_OK
                repeat {
                    status = try outBuffer.withUnsafeMutableBytes { rawOut in
                        guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                            return Z_MEM_ERROR
                        }
                        stream.next_out = outPtr
                        stream.avail_out = uInt(chunkSize)
                        let step = inflate(&stream, Z_NO_FLUSH)
                        guard step == Z_OK || step == Z_STREAM_END else { return step }
                        let produced = chunkSize - Int(stream.avail_out)
                        if produced > 0 {
                            totalWritten += produced
                            if totalWritten > maxDecompressedBytes {
                                throw AppError.coreProcessFailed(
                                    "Decompressed core archive exceeds 128 MB safety limit.")
                            }
                            binaryHasher.update(
                                bufferPointer: UnsafeRawBufferPointer(start: outPtr, count: produced))
                            var remaining = produced
                            var offset = 0
                            while remaining > 0 {
                                let w = Darwin.write(
                                    outFD, UnsafeRawPointer(outPtr).advanced(by: offset), remaining)
                                if w < 0 {
                                    if errno == EINTR { continue }
                                    throw AppError.coreProcessFailed(
                                        "Failed writing extracted core binary (errno \(errno)).")
                                }
                                offset += w
                                remaining -= w
                            }
                        }
                        return step
                    }
                } while status == Z_OK && (stream.avail_in > 0 || stream.avail_out == 0)
                return status
            }
        }

        if let expected = expectedArchiveSHA256, var archiveHasher {
            while let extra = try inHandle.read(upToCount: chunkSize), !extra.isEmpty {
                archiveHasher.update(data: extra)
            }
            let actualArchiveHex = HexEncoding.lowercaseHex(archiveHasher.finalize(), count: 32)
            guard actualArchiveHex.lowercased() == expected.lowercased() else {
                throw AppError.network("Downloaded archive SHA-256 mismatch.")
            }
        }

        guard sawInput else {
            throw AppError.coreProcessFailed("Downloaded .gz core archive is empty.")
        }
        guard finalStatus == Z_STREAM_END, totalWritten > 0 else {
            throw AppError.coreProcessFailed("Failed to decompress .gz core archive.")
        }

        _ = Darwin.fchmod(outFD, 0o755)
        _ = Darwin.fsync(outFD)
        Darwin.close(outFD)
        outClosed = true

        guard Darwin.rename(stagingURL.path, destinationURL.path) == 0 else {
            throw AppError.coreProcessFailed("Failed to finalize extracted core binary (errno \(errno)).")
        }
        renamed = true
        return HexEncoding.lowercaseHex(binaryHasher.finalize(), count: 32)
    }
}

private struct GitHubReleaseDTO: Decodable {
    struct Asset: Decodable {
        let id: Int64
        let name: String
        let size: Int64
        let browserDownloadURL: URL
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case id, name, size, digest
            case browserDownloadURL = "browser_download_url"
        }
    }
    let tagName: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }
}

private final class CoreDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private static let maxArchiveBytes: Int64 = 128 * 1024 * 1024

    private struct State {
        var lastReportedPercent = -1
        var session: URLSession?
    }

    private let state = Mutex(State())
    private let fallbackExpectedSize: Int64
    private let allowPlainLoopback: Bool
    private let onProgress: (@Sendable (Double) -> Void)?
    private let once: OnceContinuation<URL>

    init(
        expectedSize: Int64,
        allowPlainLoopback: Bool,
        onProgress: (@Sendable (Double) -> Void)?,
        once: OnceContinuation<URL>
    ) {
        self.fallbackExpectedSize = expectedSize
        self.allowPlainLoopback = allowPlainLoopback
        self.onProgress = onProgress
        self.once = once
    }

    func setSession(_ session: URLSession) {
        state.withLock { $0.session = session }
    }

    private func finish(_ result: Result<URL, Error>) {
        let sess = state.withLock { s -> URLSession? in
            let current = s.session
            s.session = nil
            return current
        }
        sess?.invalidateAndCancel()
        if !once.resume(with: result), case .success(let orphanedURL) = result {
            try? FileManager.default.removeItem(at: orphanedURL)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
            let nextScheme = nextURL.scheme?.lowercased(),
            let nextHost = nextURL.host, !nextHost.isEmpty
        else {
            task.cancel()
            completionHandler(nil)
            finish(.failure(AppError.network("Blocked invalid redirect during core download.")))
            return
        }
        if allowPlainLoopback {
            guard
                (nextScheme == "https" || nextScheme == "http")
                    && SourceFetcher.isStrictLoopbackHost(nextHost)
            else {
                task.cancel()
                completionHandler(nil)
                finish(
                    .failure(AppError.network("Blocked non-loopback redirect during local core download.")))
                return
            }
        } else {
            guard nextScheme == "https" && !SourceFetcher.isNonPublicHost(nextHost) else {
                task.cancel()
                completionHandler(nil)
                finish(
                    .failure(
                        AppError.network("Blocked insecure or private-network redirect during core download.")
                    ))
                return
            }
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > Self.maxArchiveBytes
            || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > Self.maxArchiveBytes)
        {
            downloadTask.cancel()
            finish(.failure(AppError.network("Downloaded core archive exceeds 128 MB limit.")))
            return
        }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : fallbackExpectedSize
        guard total > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(total)))
        let percent = Int((fraction * 100).rounded())
        let shouldReport = state.withLock { s -> Bool in
            guard percent != s.lastReportedPercent else { return false }
            s.lastReportedPercent = percent
            return true
        }
        if shouldReport { onProgress?(fraction) }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(AppError.network("Core download received a non-HTTP response.")))
            return
        }
        guard http.statusCode == 200 else {
            finish(.failure(AppError.network("Core download failed (HTTP \(http.statusCode)).")))
            return
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: location.path),
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
            fileSize > Self.maxArchiveBytes
        {
            finish(.failure(AppError.network("Downloaded core archive exceeds 128 MB limit.")))
            return
        }
        let stagingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-core-\(UUID().uuidString).gz")
        do {
            try FileManager.default.moveItem(at: location, to: stagingURL)
            onProgress?(1.0)
            finish(.success(stagingURL))
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(.failure(error ?? AppError.network("Core download did not return file data.")))
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        finish(.failure(error ?? CancellationError()))
    }
}
