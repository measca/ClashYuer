import Darwin
import Foundation

public enum SafeFileReadError: Error, Equatable, Sendable {
    case missing
    case untrusted(String)
    case corruptOrOutOfBounds(String)
}

/// Shared `O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC` + `fstat`-verified file I/O helpers (`[5.6]`).
public enum SafeFileIO {
    public static func readRegularFileWithStat(
        atPath path: String,
        maxBytes: Int,
        allowEmpty: Bool = false,
        requireRootOwnership: Bool = false,
        forbidGroupOtherWrite: Bool = false
    ) -> Result<(data: Data, stat: stat), SafeFileReadError> {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return .failure(.missing) }
            return .failure(.untrusted("File could not be safely opened (errno \(errno))."))
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
            (st.st_mode & S_IFMT) == S_IFREG,
            (!requireRootOwnership || st.st_uid == 0),
            (!forbidGroupOtherWrite || (st.st_mode & (S_IWGRP | S_IWOTH)) == 0)
        else {
            return .failure(.untrusted("File failed descriptor ownership check."))
        }

        if (!allowEmpty && st.st_size <= 0) || st.st_size < 0 || st.st_size > off_t(maxBytes) {
            return .failure(
                .corruptOrOutOfBounds("File is empty or exceeds maximum size (\(maxBytes) bytes)."))
        }
        let size = Int(st.st_size)
        if size == 0 { return .success((Data(), st)) }

        var buffer = Data(count: size)
        var offset = 0
        let readOK: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while offset < size {
                let n = Darwin.read(fd, base.advanced(by: offset), size - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { break }
                offset += n
            }
            return offset == size
        }
        guard readOK else {
            return .failure(.corruptOrOutOfBounds("Failed reading complete file payload."))
        }
        return .success((buffer, st))
    }

    public static func readRegularFile(
        atPath path: String,
        maxBytes: Int,
        allowEmpty: Bool = false,
        requireRootOwnership: Bool = false,
        forbidGroupOtherWrite: Bool = false
    ) -> Result<Data, SafeFileReadError> {
        readRegularFileWithStat(
            atPath: path,
            maxBytes: maxBytes,
            allowEmpty: allowEmpty,
            requireRootOwnership: requireRootOwnership,
            forbidGroupOtherWrite: forbidGroupOtherWrite
        ).map(\.data)
    }

    public static func readTrimmedUTF8(
        atPath path: String,
        maxBytes: Int = 4096,
        requireRootOwnership: Bool = false,
        forbidGroupOtherWrite: Bool = false
    ) -> String? {
        guard
            case .success(let data) = readRegularFile(
                atPath: path,
                maxBytes: maxBytes,
                allowEmpty: false,
                requireRootOwnership: requireRootOwnership,
                forbidGroupOtherWrite: forbidGroupOtherWrite),
            let raw = String(data: data, encoding: .utf8)
        else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
