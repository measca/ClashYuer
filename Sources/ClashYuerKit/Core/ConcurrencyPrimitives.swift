import Foundation
import Synchronization

// MARK: - Mutex-Protected Continuation, Cancellation & Async Serialization Primitives

/// Ensures a `CheckedContinuation` is resumed at most once across racing timeout, cancellation, and callback paths.
final class OnceContinuation<Value: Sendable>: Sendable {
    private let storage: Mutex<CheckedContinuation<Value, Error>?>

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.storage = Mutex(continuation)
    }

    @discardableResult
    func resume(with result: Result<Value, Error>) -> Bool {
        let target = storage.withLock { cont -> CheckedContinuation<Value, Error>? in
            let current = cont
            cont = nil
            return current
        }
        guard let target else { return false }
        target.resume(with: result)
        return true
    }

    @discardableResult
    func resume(returning value: Value) -> Bool {
        resume(with: .success(value))
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        resume(with: .failure(error))
    }
}

/// Coordinates task cancellation with late-registered asynchronous handles (`NSXPCConnection`, `URLSessionTask`, sockets).
final class CancellationHookBox: Sendable {
    private struct State {
        var cancelled = false
        var action: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    /// Registers `handler` if not yet cancelled and returns `true`; if already cancelled, runs `handler` immediately and returns `false`.
    @discardableResult
    func register(_ handler: @escaping @Sendable () -> Void) -> Bool {
        let runNow = state.withLock { s -> Bool in
            if s.cancelled { return true }
            s.action = handler
            return false
        }
        if runNow {
            handler()
            return false
        }
        return true
    }

    func clear() {
        state.withLock { $0.action = nil }
    }

    func cancel() {
        let handler = state.withLock { s -> (@Sendable () -> Void)? in
            guard !s.cancelled else { return nil }
            s.cancelled = true
            let current = s.action
            s.action = nil
            return current
        }
        handler?()
    }
}

/// Cancellation-safe FIFO async gate using `Synchronization.Mutex` (`os_unfair_lock`).
final class AsyncSerialGate: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var isLocked = false
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    func withLock<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async throws -> T {
        try await acquire(cancellable: true)
        defer { release() }
        return try await operation()
    }

    func withLockUncancellable<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async -> T
    ) async -> T {
        try? await acquire(cancellable: false)
        defer { release() }
        return await operation()
    }

    private func acquire(cancellable: Bool) async throws {
        if cancellable {
            try Task.checkCancellation()
        }
        let acquiredImmediately = state.withLock { s -> Bool in
            guard !s.isLocked else { return false }
            s.isLocked = true
            return true
        }
        if acquiredImmediately { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Decision {
                    case enqueue
                    case grantNow
                    case cancelNow
                }
                let decision = state.withLock { s -> Decision in
                    if cancellable && Task.isCancelled {
                        return .cancelNow
                    }
                    if !s.isLocked {
                        s.isLocked = true
                        return .grantNow
                    }
                    s.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return .enqueue
                }
                switch decision {
                case .enqueue:
                    break
                case .grantNow:
                    continuation.resume(returning: ())
                case .cancelNow:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: { [self] in
            guard cancellable else { return }
            let removed = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let index = s.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return s.waiters.remove(at: index).continuation
            }
            removed?.resume(throwing: CancellationError())
        }

        // Guard against a race where `release()` popped and resumed this waiter concurrently with task cancellation.
        if cancellable && Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    private func release() {
        let next = state.withLock { s -> CheckedContinuation<Void, Error>? in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst().continuation
            }
            s.isLocked = false
            return nil
        }
        next?.resume(returning: ())
    }
}

/// Bridges callback-based operations to Swift Concurrency with immediate timer/hook cleanup on completion.
nonisolated(nonsending) func withAsyncTimeoutAndCancellation<Value: Sendable>(
    timeoutSeconds: Double,
    timeoutError: @escaping @Sendable () -> Error,
    onTimeout: (@Sendable () -> Void)? = nil,
    onCancel: (@Sendable () -> Void)? = nil,
    start: (@escaping @Sendable (Result<Value, Error>) -> Bool) -> Void
) async throws -> Value {
    try Task.checkCancellation()
    let cancelHook = CancellationHookBox()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + max(0.05, timeoutSeconds))

            @Sendable func finish(_ result: Result<Value, Error>) -> Bool {
                timer.cancel()
                cancelHook.clear()
                return once.resume(with: result)
            }

            timer.setEventHandler {
                timer.cancel()
                cancelHook.clear()
                if once.resume(throwing: timeoutError()) {
                    onTimeout?()
                }
            }
            timer.resume()

            guard
                cancelHook.register({
                    timer.cancel()
                    if once.resume(throwing: CancellationError()) {
                        onCancel?()
                    }
                })
            else {
                return
            }

            start(finish)
        }
    } onCancel: {
        cancelHook.cancel()
    }
}

// MARK: - Fast Hex Encoding & Zero-Copy UTF-8 Boundary Truncation

enum HexEncoding {
    private static let table: [UInt8] = Array("0123456789abcdef".utf8)

    static func lowercaseHex<S: Sequence>(_ bytes: S, count: Int? = nil) -> String where S.Element == UInt8 {
        let capacity = (count ?? bytes.underestimatedCount) * 2
        var out: [UInt8] = []
        out.reserveCapacity(max(capacity, 64))
        for byte in bytes {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

enum UTF8Truncator {
    /// Truncates `text` to at most `maxBytes` UTF-8 bytes on a valid scalar boundary without allocating `[UInt8]`.
    static func truncate(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while end > utf8.startIndex && (utf8[end] & 0b1100_0000) == 0b1000_0000 {
            end = utf8.index(before: end)
        }
        return String(text[..<end])
    }
}
