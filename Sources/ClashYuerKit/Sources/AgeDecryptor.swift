import CryptoKit
import Darwin
import Foundation

/// Streaming `age-encryption.org/v1` (X25519 + HKDF-SHA256 + STREAM ChaCha20-Poly1305) decryptor (`[3.3]`).
/// Pulls 4 KB Base64 batches and 64 KB ChaCha20-Poly1305 chunks incrementally without allocating an intermediate
/// decoded binary payload copy.
public enum AgeDecryptor {
    private static let v1HeaderBytes: [UInt8] = Array("age-encryption.org/v1\n".utf8)
    private static let armorBeginBytes: [UInt8] = Array("-----BEGIN AGE ENCRYPTED FILE-----".utf8)
    private static let armorEndBytes: [UInt8] = Array("-----END AGE ENCRYPTED FILE-----".utf8)
    private static let streamChunkSize = 64 * 1024
    private static let maxDecryptedBytes = 16 * 1024 * 1024
    private static let maxStanzaBodyBase64Bytes = 16 * 1024
    private static let maxHeaderBytes = 64 * 1024
    private static let maxRecipientStanzas = 64

    public static func isEncrypted(_ data: Data) -> Bool {
        if data.starts(with: v1HeaderBytes) {
            return true
        }
        guard let trimmed = stripLeadingBOMAndASCIIWhitespace(data) else {
            return false
        }
        return trimmed.starts(with: armorBeginBytes)
    }

    public static func decryptIfNeeded(_ data: Data, identityKey: String?) throws -> String {
        guard isEncrypted(data) else {
            guard let text = String(data: data, encoding: .utf8) else {
                throw AppError.decryption("Subscription payload is not valid UTF-8.")
            }
            return text
        }
        guard let identityKey = identityKey?.trimmingCharacters(in: .whitespacesAndNewlines),
            !identityKey.isEmpty
        else {
            throw AppError.decryption(
                "This subscription is encrypted with age and requires a private identity key.")
        }

        let identities = try parseX25519Identities(from: identityKey)
        var plaintext = Data()
        plaintext.reserveCapacity(min(maxDecryptedBytes, max(256, (data.count * 3) / 4)))
        try streamDecryptV1(data, identities: identities) { chunk in
            plaintext.append(chunk)
        }
        guard let text = String(data: plaintext, encoding: .utf8) else {
            throw AppError.decryption("Decrypted subscription is not valid UTF-8.")
        }
        return text
    }

    /// Streams 64 KB authenticated chunks directly to an atomic private `0o600` file on disk (`[3.3]`).
    public static func decryptToFileIfNeeded(
        _ data: Data,
        identityKey: String?,
        to destinationURL: URL
    ) throws {
        guard isEncrypted(data) else {
            guard String(data: data, encoding: .utf8) != nil else {
                throw AppError.decryption("Subscription payload is not valid UTF-8.")
            }
            try AppStorage.writePrivateAtomically(data, to: destinationURL)
            return
        }
        guard let identityKey = identityKey?.trimmingCharacters(in: .whitespacesAndNewlines),
            !identityKey.isEmpty
        else {
            throw AppError.decryption(
                "This subscription is encrypted with age and requires a private identity key.")
        }
        let identities = try parseX25519Identities(from: identityKey)
        let dir = destinationURL.deletingLastPathComponent()
        if Darwin.access(dir.path, F_OK) != 0 {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = Darwin.chmod(dir.path, 0o700)
        }
        let tmpURL = dir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AppError.storage(
                "Failed to create private file at \(destinationURL.lastPathComponent) (errno \(errno)).")
        }
        var closed = false
        var renamed = false
        defer {
            if !closed { Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tmpURL.path) }
        }

        var utf8Validator = UTF8StreamValidator()

        try streamDecryptV1(data, identities: identities) { chunk in
            let isValidChunk = chunk.withUnsafeBytes { raw in
                utf8Validator.feed(raw.bindMemory(to: UInt8.self))
            }
            guard isValidChunk else {
                throw AppError.decryption("Decrypted subscription is not valid UTF-8.")
            }
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw AppError.storage("Failed writing decrypted subscription (errno \(errno)).")
                    }
                    written += n
                }
            }
        }

        guard utf8Validator.isComplete else {
            throw AppError.decryption("Decrypted subscription is not valid UTF-8.")
        }
        if Darwin.fchmod(fd, 0o600) != 0 || Darwin.fsync(fd) != 0 {
            throw AppError.storage("Failed syncing decrypted subscription (errno \(errno)).")
        }
        let closeRC = Darwin.close(fd)
        closed = true
        guard closeRC == 0 else {
            throw AppError.storage("Failed closing decrypted subscription (errno \(errno)).")
        }
        guard Darwin.rename(tmpURL.path, destinationURL.path) == 0 else {
            throw AppError.storage("Failed replacing subscription file (errno \(errno)).")
        }
        renamed = true
    }

    private struct UTF8StreamValidator {
        private var expectedRemaining: UInt8 = 0
        private var firstContMin: UInt8 = 0x80
        private var firstContMax: UInt8 = 0xBF

        var isComplete: Bool { expectedRemaining == 0 }

        mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            for b in bytes {
                if expectedRemaining == 0 {
                    if b < 0x80 { continue }
                    switch b {
                    case 0xC2...0xDF:
                        expectedRemaining = 1
                        firstContMin = 0x80
                        firstContMax = 0xBF
                    case 0xE0:
                        expectedRemaining = 2
                        firstContMin = 0xA0
                        firstContMax = 0xBF
                    case 0xE1...0xEC, 0xEE...0xEF:
                        expectedRemaining = 2
                        firstContMin = 0x80
                        firstContMax = 0xBF
                    case 0xED:
                        expectedRemaining = 2
                        firstContMin = 0x80
                        firstContMax = 0x9F
                    case 0xF0:
                        expectedRemaining = 3
                        firstContMin = 0x90
                        firstContMax = 0xBF
                    case 0xF1...0xF3:
                        expectedRemaining = 3
                        firstContMin = 0x80
                        firstContMax = 0xBF
                    case 0xF4:
                        expectedRemaining = 3
                        firstContMin = 0x80
                        firstContMax = 0x8F
                    default:
                        return false
                    }
                } else {
                    guard b >= firstContMin && b <= firstContMax else { return false }
                    firstContMin = 0x80
                    firstContMax = 0xBF
                    expectedRemaining -= 1
                }
            }
            return true
        }
    }

    // MARK: - Incremental Binary / Armor Byte Source

    private static func stripLeadingBOMAndASCIIWhitespace(_ data: Data) -> Data.SubSequence? {
        var start = data.startIndex
        if data.count >= 3,
            data[start] == 0xEF,
            data[data.index(start, offsetBy: 1)] == 0xBB,
            data[data.index(start, offsetBy: 2)] == 0xBF
        {
            start = data.index(start, offsetBy: 3)
        }
        while start < data.endIndex {
            let b = data[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                start = data.index(after: start)
            } else {
                break
            }
        }
        return start < data.endIndex ? data[start...] : nil
    }

    private static func isStrictBase64Byte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x2B
            || b == 0x2F
            || b == 0x3D
    }

    /// Pull-based reader over either raw binary age bytes or RFC 7468 64-col ASCII armor,
    /// keeping at most ~72 KB of decoded ciphertext buffered at any instant (`[3.3]`).
    private final class AgeByteStream {
        private let source: Data
        private let isArmored: Bool
        private var rawCursor: Int
        private let rawEnd: Int

        private var buffer = Data()
        private var bufferReadOffset = 0
        private var batchB64 = Data()
        private var sawFooter = false
        private var sawShortBodyLine = false
        private var bodyLineCount = 0

        init(data: Data) throws {
            if data.starts(with: AgeDecryptor.v1HeaderBytes) {
                self.source = data
                self.isArmored = false
                self.rawCursor = data.startIndex
                self.rawEnd = data.endIndex
            } else {
                guard let slice = AgeDecryptor.stripLeadingBOMAndASCIIWhitespace(data),
                    slice.starts(with: AgeDecryptor.armorBeginBytes)
                else {
                    throw AppError.decryption("Malformed age header or ASCII armor.")
                }
                self.source = data
                self.isArmored = true
                var cur = slice.startIndex + AgeDecryptor.armorBeginBytes.count
                if cur < data.endIndex, data[cur] == 0x0D { cur += 1 }
                guard cur < data.endIndex, data[cur] == 0x0A else {
                    throw AppError.decryption("Malformed age header or ASCII armor.")
                }
                self.rawCursor = cur + 1
                self.rawEnd = data.endIndex
                self.buffer.reserveCapacity(72 * 1024)
                self.batchB64.reserveCapacity(4096)
            }
        }

        private var bufferedCount: Int { buffer.count - bufferReadOffset }

        private func compactBufferIfNeeded() {
            if bufferReadOffset > 0 {
                if bufferReadOffset == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    bufferReadOffset = 0
                } else if bufferReadOffset >= 32 * 1024 {
                    buffer.removeSubrange(0..<bufferReadOffset)
                    bufferReadOffset = 0
                }
            }
        }

        private func pumpArmorIfNeeded(minBuffered: Int) throws {
            guard isArmored else { return }
            while bufferedCount < minBuffered && !sawFooter {
                try source.withUnsafeBytes { rawBuf in
                    let bytes = rawBuf.bindMemory(to: UInt8.self)
                    while bufferedCount < minBuffered && !sawFooter {
                        guard rawCursor < rawEnd else {
                            throw AppError.decryption("Incomplete ASCII-armored age block.")
                        }
                        var lineEnd = rawCursor
                        while lineEnd < rawEnd, bytes[lineEnd] != 0x0A {
                            lineEnd += 1
                        }
                        var contentEnd = lineEnd
                        if contentEnd > rawCursor, bytes[contentEnd - 1] == 0x0D {
                            contentEnd -= 1
                        }
                        let lineLen = contentEnd - rawCursor

                        if lineLen == AgeDecryptor.armorEndBytes.count,
                            UnsafeBufferPointer(rebasing: bytes[rawCursor..<contentEnd])
                                .elementsEqual(AgeDecryptor.armorEndBytes)
                        {
                            sawFooter = true
                            rawCursor = lineEnd < rawEnd ? lineEnd + 1 : rawEnd
                            guard bodyLineCount > 0 else {
                                throw AppError.decryption("Empty ASCII-armored age body.")
                            }
                            while rawCursor < rawEnd {
                                let b = bytes[rawCursor]
                                if b != 0x20 && b != 0x09 && b != 0x0D && b != 0x0A {
                                    throw AppError.decryption(
                                        "Unexpected trailing data after age armor footer.")
                                }
                                rawCursor += 1
                            }
                            try flushB64Batch()
                            break
                        }

                        if sawShortBodyLine || lineLen == 0 || lineLen > 64 || lineLen % 4 != 0 {
                            throw AppError.decryption(
                                "Invalid line length inside ASCII-armored age payload.")
                        }
                        for pos in rawCursor..<contentEnd {
                            let b = bytes[pos]
                            guard AgeDecryptor.isStrictBase64Byte(b) else {
                                throw AppError.decryption(
                                    "Invalid Base64 character in ASCII-armored age payload.")
                            }
                            if b == 0x3D && pos < contentEnd - 2 {
                                throw AppError.decryption(
                                    "Misplaced Base64 padding in ASCII-armored age payload.")
                            }
                        }
                        if lineLen < 64 || bytes[contentEnd - 1] == 0x3D {
                            sawShortBodyLine = true
                        }
                        if let base = bytes.baseAddress {
                            batchB64.append(base.advanced(by: rawCursor), count: lineLen)
                        }
                        bodyLineCount += 1
                        guard lineEnd < rawEnd else {
                            throw AppError.decryption("Incomplete ASCII-armored age block.")
                        }
                        rawCursor = lineEnd + 1
                        if batchB64.count >= 4096 {
                            try flushB64Batch()
                        }
                    }
                }
            }
        }

        private func flushB64Batch() throws {
            guard !batchB64.isEmpty else { return }
            guard batchB64.count % 4 == 0,
                let chunk = Data(base64Encoded: batchB64)
            else {
                throw AppError.decryption("Invalid Base64 in ASCII-armored age payload.")
            }
            compactBufferIfNeeded()
            buffer.append(chunk)
            batchB64.removeAll(keepingCapacity: true)
        }

        func readUpTo(_ maxBytes: Int) throws -> Data {
            if !isArmored {
                let avail = rawEnd - rawCursor
                let take = min(maxBytes, max(0, avail))
                let slice = source[rawCursor..<(rawCursor + take)]
                rawCursor += take
                return Data(slice)
            }
            try pumpArmorIfNeeded(minBuffered: maxBytes)
            let take = min(maxBytes, bufferedCount)
            let out = Data(buffer[bufferReadOffset..<(bufferReadOffset + take)])
            bufferReadOffset += take
            compactBufferIfNeeded()
            return out
        }

        func readHeaderLine(into transcript: inout Data) throws -> String {
            if !isArmored {
                let searchLimit = min(rawEnd, rawCursor + AgeDecryptor.maxHeaderBytes)
                guard let lf = source[rawCursor..<searchLimit].firstIndex(of: 0x0A) else {
                    if searchLimit < rawEnd {
                        throw AppError.decryption("age header exceeds maximum allowed size.")
                    }
                    throw AppError.decryption("Truncated age header.")
                }
                let lineLen = (lf - rawCursor) + 1
                guard transcript.count + lineLen <= AgeDecryptor.maxHeaderBytes else {
                    throw AppError.decryption("age header exceeds maximum allowed size.")
                }
                let lineSlice = source[rawCursor..<lf]
                if lineSlice.contains(0x0D) {
                    throw AppError.decryption("Invalid CRLF in binary age header.")
                }
                guard lineSlice.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
                    let line = String(data: Data(lineSlice), encoding: .ascii)
                else {
                    throw AppError.decryption("Non-ASCII byte in age header.")
                }
                transcript.append(source[rawCursor...lf])
                rawCursor = lf + 1
                return line
            }

            while true {
                if let lf = buffer[bufferReadOffset..<buffer.count].firstIndex(of: 0x0A) {
                    let lineLen = (lf - bufferReadOffset) + 1
                    guard transcript.count + lineLen <= AgeDecryptor.maxHeaderBytes else {
                        throw AppError.decryption("age header exceeds maximum allowed size.")
                    }
                    let lineSlice = buffer[bufferReadOffset..<lf]
                    if lineSlice.contains(0x0D) {
                        throw AppError.decryption("Invalid CRLF in binary age header.")
                    }
                    guard lineSlice.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
                        let line = String(data: Data(lineSlice), encoding: .ascii)
                    else {
                        throw AppError.decryption("Non-ASCII byte in age header.")
                    }
                    transcript.append(buffer[bufferReadOffset...lf])
                    bufferReadOffset = lf + 1
                    compactBufferIfNeeded()
                    return line
                }
                if bufferedCount > AgeDecryptor.maxHeaderBytes {
                    throw AppError.decryption("age header exceeds maximum allowed size.")
                }
                if sawFooter {
                    throw AppError.decryption("Truncated age header.")
                }
                let before = bufferedCount
                try pumpArmorIfNeeded(minBuffered: before + 256)
                if bufferedCount == before && sawFooter {
                    throw AppError.decryption("Truncated age header.")
                }
            }
        }

        func verifyArmorDrained() throws {
            if isArmored && !sawFooter {
                // Drain remaining whitespace/footer lines so trailing garbage is still caught.
                _ = try readUpTo(1)
                if !sawFooter || bufferedCount > 0 {
                    throw AppError.decryption("Unexpected trailing data after age STREAM final chunk.")
                }
            } else if !isArmored && rawCursor < rawEnd {
                throw AppError.decryption("Unexpected trailing data after age STREAM final chunk.")
            }
        }

        var isAtEOF: Bool {
            get throws {
                if !isArmored {
                    return rawCursor >= rawEnd
                }
                if bufferedCount > 0 { return false }
                if sawFooter { return true }
                try pumpArmorIfNeeded(minBuffered: 1)
                return bufferedCount == 0 && sawFooter
            }
        }
    }

    private static func parseX25519Identities(
        from rawInput: String
    ) throws -> [Curve25519.KeyAgreement.PrivateKey] {
        var keys: [Curve25519.KeyAgreement.PrivateKey] = []
        for rawLine in rawInput.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            var keyBytes = try Bech32.decodeAgeSecretKey(trimmed)
            defer {
                if !keyBytes.isEmpty {
                    keyBytes.resetBytes(in: 0..<keyBytes.count)
                }
            }
            guard keyBytes.count == 32,
                let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keyBytes)
            else {
                throw AppError.decryption("Invalid AGE-SECRET-KEY X25519 scalar.")
            }
            keys.append(priv)
        }
        guard !keys.isEmpty else {
            throw AppError.decryption("No valid AGE-SECRET-KEY-1... entry found in identity key.")
        }
        return keys
    }

    // MARK: - age v1 Header & STREAM Decryption

    private struct Stanza {
        let type: String
        let args: [String]
        let body: Data
    }

    private static func unwrapFileKey(
        from stanzas: [Stanza],
        identities: [Curve25519.KeyAgreement.PrivateKey]
    ) throws -> Data {
        var sawX25519Stanza = false
        for stanza in stanzas where stanza.type == "X25519" {
            sawX25519Stanza = true
            guard stanza.args.count == 1,
                stanza.args[0].utf8.count == 43,
                let shareData = decodeUnpaddedBase64(stanza.args[0]),
                shareData.count == 32,
                stanza.body.count == 32,
                let ephemeralPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: shareData)
            else {
                throw AppError.decryption("Malformed X25519 recipient stanza.")
            }

            for identity in identities {
                guard let sharedSecret = try? identity.sharedSecretFromKeyAgreement(with: ephemeralPub) else {
                    throw AppError.decryption("Invalid low-order X25519 ephemeral share in age stanza.")
                }
                let isAllZero = sharedSecret.withUnsafeBytes { buf in
                    buf.allSatisfy { $0 == 0 }
                }
                if isAllZero {
                    throw AppError.decryption("Invalid all-zero X25519 shared secret in age stanza.")
                }
                var salt = Data(capacity: 64)
                salt.append(shareData)
                salt.append(identity.publicKey.rawRepresentation)
                let wrapKey = sharedSecret.hkdfDerivedSymmetricKey(
                    using: SHA256.self,
                    salt: salt,
                    sharedInfo: Data("age-encryption.org/v1/X25519".utf8),
                    outputByteCount: 32)
                guard let zeroNonce = try? ChaChaPoly.Nonce(data: Data(repeating: 0, count: 12)),
                    let box = try? ChaChaPoly.SealedBox(
                        nonce: zeroNonce,
                        ciphertext: stanza.body.prefix(16),
                        tag: stanza.body.suffix(16)),
                    let candidateKey = try? ChaChaPoly.open(box, using: wrapKey),
                    candidateKey.count == 16
                else {
                    continue
                }
                return candidateKey
            }
        }

        let unsupported = Array(Set(stanzas.map(\.type).filter { $0 != "X25519" })).sorted()
        if !sawX25519Stanza, !unsupported.isEmpty {
            throw AppError.decryption(
                "Unsupported age recipient type (\(unsupported.joined(separator: ", "))); encrypt with a classic X25519 (age1...) recipient."
            )
        }
        if !unsupported.isEmpty {
            throw AppError.decryption(
                "age identity key did not match any X25519 recipient (other stanzas present: \(unsupported.joined(separator: ", ")))."
            )
        }
        throw AppError.decryption("age identity key did not match any recipient.")
    }

    private static func streamDecryptV1(
        _ rawInput: Data,
        identities: [Curve25519.KeyAgreement.PrivateKey],
        onPlaintextChunk: (Data) throws -> Void
    ) throws {
        let stream = try AgeByteStream(data: rawInput)
        var headerTranscript = Data(capacity: 512)
        let magic = try stream.readUpTo(v1HeaderBytes.count)
        guard magic.elementsEqual(v1HeaderBytes) else {
            throw AppError.decryption("Invalid Base64 in ASCII-armored age payload.")
        }
        headerTranscript.append(magic)

        var stanzas: [Stanza] = []
        var macTranscriptLen = 0
        var headerMAC: Data?

        while true {
            let lineStartLen = headerTranscript.count
            let line = try stream.readHeaderLine(into: &headerTranscript)
            if line == "---" || line.hasPrefix("--- ") {
                guard !stanzas.isEmpty else {
                    throw AppError.decryption("age header must contain at least one recipient stanza.")
                }
                guard line.hasPrefix("--- ") else {
                    throw AppError.decryption("Missing age header MAC.")
                }
                let macB64 = String(line.dropFirst(4))
                guard macB64.utf8.count == 43,
                    let decodedMAC = decodeUnpaddedBase64(macB64),
                    decodedMAC.count == 32
                else {
                    throw AppError.decryption("Malformed age header MAC.")
                }
                macTranscriptLen = lineStartLen + 3
                headerMAC = decodedMAC
                break
            }

            guard line.hasPrefix("-> ") else {
                throw AppError.decryption("Expected age recipient stanza ('-> ').")
            }
            guard stanzas.count < maxRecipientStanzas else {
                throw AppError.decryption("age header exceeds maximum recipient stanza count.")
            }
            let parts = line.dropFirst(3).split(separator: " ", omittingEmptySubsequences: false).map(
                String.init)
            guard let stanzaType = parts.first, !stanzaType.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
                throw AppError.decryption("Malformed age stanza arguments.")
            }

            var bodyB64 = ""
            while true {
                let bodyLine = try stream.readHeaderLine(into: &headerTranscript)
                guard bodyLine.utf8.count <= 64 else {
                    throw AppError.decryption("age stanza body line exceeds 64 columns.")
                }
                guard bodyB64.utf8.count + bodyLine.utf8.count <= maxStanzaBodyBase64Bytes else {
                    throw AppError.decryption("age stanza body exceeds maximum header size.")
                }
                bodyB64 += bodyLine
                if bodyLine.utf8.count < 64 {
                    break
                }
            }
            guard let bodyData = decodeUnpaddedBase64(bodyB64) else {
                throw AppError.decryption("Invalid Base64 in age stanza body.")
            }
            stanzas.append(Stanza(type: stanzaType, args: Array(parts.dropFirst()), body: bodyData))
        }

        if stanzas.contains(where: { $0.type == "scrypt" }) && stanzas.count > 1 {
            throw AppError.decryption(
                "Malformed age header: scrypt stanza cannot be combined with other recipient stanzas.")
        }
        guard let expectedMAC = headerMAC else {
            throw AppError.decryption("Missing age header MAC.")
        }

        var fileKey = try unwrapFileKey(from: stanzas, identities: identities)
        defer {
            if !fileKey.isEmpty {
                fileKey.resetBytes(in: 0..<fileKey.count)
            }
        }

        let macKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: fileKey),
            salt: Data(),
            info: Data("header".utf8),
            outputByteCount: 32)
        guard
            HMAC<SHA256>.isValidAuthenticationCode(
                expectedMAC,
                authenticating: headerTranscript.prefix(macTranscriptLen),
                using: macKey)
        else {
            throw AppError.decryption("age header MAC verification failed.")
        }
        headerTranscript.removeAll(keepingCapacity: false)

        let streamNonce = try stream.readUpTo(16)
        guard streamNonce.count == 16 else {
            throw AppError.decryption("Truncated age STREAM payload.")
        }
        let payloadKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: fileKey),
            salt: streamNonce,
            info: Data("payload".utf8),
            outputByteCount: 32)

        let encryptedChunkSize = streamChunkSize + 16
        var totalPlainBytes = 0
        var chunkCounter: UInt64 = 0

        // Read 1 extra byte lookahead so we know whether this chunk is the final STREAM chunk.
        var lookahead = try stream.readUpTo(encryptedChunkSize + 1)
        guard lookahead.count >= 16 else {
            throw AppError.decryption("Truncated age STREAM payload.")
        }

        while true {
            let isFinal = lookahead.count <= encryptedChunkSize
            let takeCount = isFinal ? lookahead.count : encryptedChunkSize
            guard takeCount >= 16 else {
                throw AppError.decryption("Truncated age STREAM authentication tag.")
            }
            let ctLen = takeCount - 16
            if chunkCounter > 0 && isFinal && ctLen == 0 {
                throw AppError.decryption("Invalid empty trailing chunk in age STREAM payload.")
            }
            if totalPlainBytes + ctLen > maxDecryptedBytes {
                throw AppError.decryption("Decrypted subscription exceeds 16 MB safety limit.")
            }

            var nonceBytes = [UInt8](repeating: 0, count: 12)
            var beCounter = chunkCounter.bigEndian
            withUnsafeBytes(of: &beCounter) { raw in
                for i in 0..<8 { nonceBytes[3 + i] = raw[i] }
            }
            nonceBytes[11] = isFinal ? 0x01 : 0x00

            let ctSlice = lookahead.prefix(ctLen)
            let tagSlice = lookahead[ctLen..<takeCount]
            guard let chunkNonce = try? ChaChaPoly.Nonce(data: nonceBytes),
                let sealed = try? ChaChaPoly.SealedBox(
                    nonce: chunkNonce, ciphertext: ctSlice, tag: tagSlice),
                let opened = try? ChaChaPoly.open(sealed, using: payloadKey)
            else {
                throw AppError.decryption("age STREAM payload authentication failed.")
            }
            totalPlainBytes += opened.count
            try onPlaintextChunk(opened)

            if isFinal {
                try stream.verifyArmorDrained()
                break
            }

            let carryByte = lookahead[takeCount]
            var nextChunk = Data(capacity: encryptedChunkSize + 1)
            nextChunk.append(carryByte)
            let rest = try stream.readUpTo(encryptedChunkSize)
            nextChunk.append(rest)
            lookahead = nextChunk

            let (nextCounter, overflow) = chunkCounter.addingReportingOverflow(1)
            guard !overflow else {
                throw AppError.decryption("age STREAM chunk counter overflow.")
            }
            chunkCounter = nextCounter
        }
    }

    private static func decodeUnpaddedBase64(_ text: String) -> Data? {
        if text.isEmpty { return Data() }
        let rem = text.utf8.count % 4
        if rem == 1 { return nil }
        for b in text.utf8 {
            let valid =
                (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || (b >= 0x30 && b <= 0x39)
                || b == 0x2B
                || b == 0x2F
            if !valid { return nil }
        }
        let padded = rem == 0 ? text : text + String(repeating: "=", count: 4 - rem)
        guard let data = Data(base64Encoded: padded) else { return nil }
        let canonical = data.base64EncodedString().replacingOccurrences(of: "=", with: "")
        guard canonical == text else { return nil }
        return data
    }
}

// MARK: - BIP-0173 Bech32 Decoder for `AGE-SECRET-KEY-1...`

private enum Bech32 {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
    private static let reverseTable: [Int8] = {
        var table = [Int8](repeating: -1, count: 128)
        for (i, ch) in charset.enumerated() {
            table[Int(ch)] = Int8(i)
            if ch >= 0x61 && ch <= 0x7A {
                table[Int(ch - 32)] = Int8(i)
            }
        }
        return table
    }()

    static func decodeAgeSecretKey(_ encoded: String) throws -> Data {
        guard encoded.utf8.count <= 90 else {
            throw AppError.decryption("AGE-SECRET-KEY exceeds Bech32 maximum length.")
        }
        var hasLower = false
        var hasUpper = false
        for b in encoded.utf8 {
            guard b >= 33 && b <= 126 else {
                throw AppError.decryption("Invalid character in AGE-SECRET-KEY.")
            }
            if b >= 0x61 && b <= 0x7A { hasLower = true }
            if b >= 0x41 && b <= 0x5A { hasUpper = true }
        }
        guard !(hasLower && hasUpper) else {
            throw AppError.decryption("Mixed-case AGE-SECRET-KEY is invalid.")
        }

        let lowered = encoded.lowercased()
        guard let sepIdx = lowered.lastIndex(of: "1") else {
            throw AppError.decryption("Malformed AGE-SECRET-KEY separator.")
        }
        let hrp = String(lowered[..<sepIdx])
        guard hrp == "age-secret-key-" else {
            throw AppError.decryption("Unsupported age identity prefix (expected AGE-SECRET-KEY-1...).")
        }
        let dataPart = lowered[lowered.index(after: sepIdx)...]
        guard dataPart.utf8.count >= 6 else {
            throw AppError.decryption("AGE-SECRET-KEY checksum is too short.")
        }

        var values: [UInt8] = []
        values.reserveCapacity(dataPart.utf8.count)
        for b in dataPart.utf8 {
            guard b < 128, reverseTable[Int(b)] >= 0 else {
                throw AppError.decryption("Invalid Bech32 character in AGE-SECRET-KEY.")
            }
            values.append(UInt8(reverseTable[Int(b)]))
        }

        guard verifyChecksum(hrp: hrp, values: values) else {
            throw AppError.decryption("AGE-SECRET-KEY Bech32 checksum mismatch.")
        }

        let payload5Bit = values.dropLast(6)
        guard let converted = convertBits(payload5Bit, fromBits: 5, toBits: 8, pad: false) else {
            throw AppError.decryption("Invalid 5-to-8 bit padding in AGE-SECRET-KEY.")
        }
        return Data(converted)
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        let gen: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]
        var chk: UInt32 = 1
        for v in values {
            let top = chk >> 25
            chk = ((chk & 0x01ff_ffff) << 5) ^ UInt32(v)
            for i in 0..<5 where ((top >> i) & 1) != 0 {
                chk ^= gen[i]
            }
        }
        return chk
    }

    private static func verifyChecksum(hrp: String, values: [UInt8]) -> Bool {
        var expanded: [UInt8] = []
        expanded.reserveCapacity(hrp.utf8.count * 2 + 1 + values.count)
        for b in hrp.utf8 { expanded.append(b >> 5) }
        expanded.append(0)
        for b in hrp.utf8 { expanded.append(b & 31) }
        expanded.append(contentsOf: values)
        return polymod(expanded) == 1
    }

    private static func convertBits<S: Sequence>(
        _ data: S, fromBits: Int, toBits: Int, pad: Bool
    ) -> [UInt8]? where S.Element == UInt8 {
        var acc = 0
        var bits = 0
        var result: [UInt8] = []
        let maxv = (1 << toBits) - 1
        for value in data {
            if (Int(value) >> fromBits) != 0 { return nil }
            acc = (acc << fromBits) | Int(value)
            bits += fromBits
            while bits >= toBits {
                bits -= toBits
                result.append(UInt8((acc >> bits) & maxv))
            }
        }
        if pad {
            if bits > 0 {
                result.append(UInt8((acc << (toBits - bits)) & maxv))
            }
        } else if bits >= fromBits || ((acc << (toBits - bits)) & maxv) != 0 {
            return nil
        }
        return result
    }
}
