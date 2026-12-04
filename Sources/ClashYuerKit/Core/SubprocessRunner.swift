import Darwin
import Dispatch
import Foundation
import Synchronization

enum POSIXSpawn {
    static func waitpidNoEINTR(_ pid: pid_t, _ status: inout Int32, _ options: Int32) -> pid_t {
        while true {
            let rc = waitpid(pid, &status, options)
            if rc < 0 && errno == EINTR { continue }
            return rc
        }
    }

    static func decodeWaitStatus(_ rawStatus: Int32) -> Int32 {
        let signal = rawStatus & 0x7f
        return signal == 0 ? ((rawStatus >> 8) & 0xff) : -signal
    }

    static func launch(
        executable: URL,
        arguments: [String],
        workDir: URL?,
        environment: [String: String],
        stdinFD: Int32,
        stdoutFD: Int32,
        stderrFD: Int32,
        extraDup2: [(sourceFD: Int32, targetFD: Int32)] = []
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw AppError.coreProcessFailed("posix_spawn_file_actions_init failed.")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else {
            throw AppError.coreProcessFailed("posix_spawnattr_init failed.")
        }
        defer { posix_spawnattr_destroy(&attrs) }

        guard
            posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
            posix_spawnattr_setpgroup(&attrs, 0) == 0
        else {
            throw AppError.coreProcessFailed("posix_spawnattr configuration failed.")
        }

        if stdinFD >= 0 {
            guard posix_spawn_file_actions_adddup2(&actions, stdinFD, STDIN_FILENO) == 0 else {
                throw AppError.coreProcessFailed("Failed to configure child stdin.")
            }
        }
        guard posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, stderrFD, STDERR_FILENO) == 0
        else {
            throw AppError.coreProcessFailed("Failed to configure child stdout/stderr.")
        }
        for pair in extraDup2 {
            guard posix_spawn_file_actions_adddup2(&actions, pair.sourceFD, pair.targetFD) == 0 else {
                throw AppError.coreProcessFailed("Failed to configure child inherited descriptor.")
            }
        }
        if let workDir {
            let chdirStatus: Int32 =
                if #available(macOS 26.0, *) {
                    posix_spawn_file_actions_addchdir(&actions, workDir.path)
                } else {
                    posix_spawn_file_actions_addchdir_np(&actions, workDir.path)
                }
            guard chdirStatus == 0 else {
                throw AppError.coreProcessFailed("Failed to set child working directory.")
            }
        }

        let argvStrings = [executable.path] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = []
        argv.reserveCapacity(argvStrings.count + 1)
        var envp: [UnsafeMutablePointer<CChar>?] = []
        envp.reserveCapacity(envStrings.count + 1)
        defer {
            for ptr in argv { if let ptr { free(ptr) } }
            for ptr in envp { if let ptr { free(ptr) } }
        }
        for s in argvStrings {
            guard let dup = strdup(s) else { throw AppError.coreProcessFailed("Out of memory.") }
            argv.append(dup)
        }
        argv.append(nil)
        for s in envStrings {
            guard let dup = strdup(s) else { throw AppError.coreProcessFailed("Out of memory.") }
            envp.append(dup)
        }
        envp.append(nil)

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable.path, &actions, &attrs, &argv, &envp)
        guard rc == 0 else {
            throw AppError.coreProcessFailed(
                "Failed to launch \(executable.lastPathComponent) (errno \(rc)).")
        }
        return pid
    }

    /// A tracked child that is no longer our child has already been reaped. A recycled PID must not be signaled.
    static func hasExited(pid: pid_t, trackedChild: Bool) -> Bool {
        var status: Int32 = 0
        let reaped = waitpidNoEINTR(pid, &status, WNOHANG)
        if reaped == pid || (trackedChild && reaped == -1 && errno == ECHILD) { return true }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    /// Watches the process while waiting for proof of exit, including after the final SIGKILL deadline.
    static func terminateEventDriven(
        pid: pid_t,
        termTimeoutSeconds: Double = 3.0,
        killTimeoutSeconds: Double = 1.0,
        verifyOwnership: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard pid > 1 else { return false }
        let trackedChild = verifyOwnership == nil
        if hasExited(pid: pid, trackedChild: trackedChild) { return true }

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let queue = DispatchQueue(label: "com.clashyuer.core.reap.\(pid)", qos: .userInitiated)
            final class ReapState: Sendable {
                struct Inner {
                    var finished = false
                    var procSource: DispatchSourceProcess?
                    var timers: [DispatchSourceTimer] = []
                }
                let inner = Mutex(Inner())
                let continuation: CheckedContinuation<Bool, Never>
                init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
                func complete(_ exited: Bool) {
                    let shouldResume = inner.withLock { s -> Bool in
                        guard !s.finished else { return false }
                        s.finished = true
                        s.procSource?.cancel()
                        s.procSource = nil
                        for t in s.timers { t.cancel() }
                        s.timers.removeAll()
                        return true
                    }
                    if shouldResume { continuation.resume(returning: exited) }
                }
            }

            let reapState = ReapState(continuation)
            @Sendable func checkExited() -> Bool { hasExited(pid: pid, trackedChild: trackedChild) }
            @Sendable func signalOwnedProcess(_ signal: Int32) {
                if checkExited() {
                    reapState.complete(true)
                } else if verifyOwnership?() == false {
                    reapState.complete(checkExited())
                } else {
                    let target = getpgid(pid) == pid ? -pid : pid
                    _ = Darwin.kill(target, signal)
                }
            }

            queue.async {
                if checkExited() {
                    reapState.complete(true)
                    return
                }
                let procSource = DispatchSource.makeProcessSource(
                    identifier: pid, eventMask: .exit, queue: queue)
                procSource.setEventHandler { if checkExited() { reapState.complete(true) } }

                let pollTimer = DispatchSource.makeTimerSource(queue: queue)
                pollTimer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
                pollTimer.setEventHandler { if checkExited() { reapState.complete(true) } }

                let killTimer = DispatchSource.makeTimerSource(queue: queue)
                killTimer.schedule(deadline: .now() + termTimeoutSeconds)
                killTimer.setEventHandler { signalOwnedProcess(SIGKILL) }

                let finalTimer = DispatchSource.makeTimerSource(queue: queue)
                finalTimer.schedule(deadline: .now() + termTimeoutSeconds + killTimeoutSeconds)
                finalTimer.setEventHandler { reapState.complete(checkExited()) }

                reapState.inner.withLock { s in
                    s.procSource = procSource
                    s.timers = [pollTimer, killTimer, finalTimer]
                }
                procSource.resume()
                pollTimer.resume()
                killTimer.resume()
                finalTimer.resume()

                signalOwnedProcess(SIGTERM)
                if checkExited() { reapState.complete(true) }
            }
        }
    }
}

/// Non-blocking bounded 16 KB ring capture of merged core `stdout + stderr`.
final class CoreOutputRingCapture: Sendable {
    private static let capacity = 16 * 1024

    private struct State {
        var ring = [UInt8](repeating: 0, count: capacity)
        var head = 0
        var count = 0
        var didWrap = false
        var isDone = false
        var channel: DispatchIO?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.clashyuer.core.output", qos: .utility)

    init(readFD: Int32) {
        let ch = BoundedStreamIO.makeStreamChannel(
            fileDescriptor: readFD,
            queue: queue,
            highWaterBytes: Self.capacity
        ) { _ in
            Darwin.close(readFD)
        }
        state.withLock { $0.channel = ch }
        ch.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, _ in
            guard let self else { return }
            if let data, !data.isEmpty { self.append(data) }
            if done { self.finishDrainAndClose(stopImmediately: false) }
        }
    }

    private func append(_ data: DispatchData) {
        state.withLock { s in
            for region in data.regions {
                region.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0
                    else {
                        return
                    }
                    let n = raw.count
                    if n >= Self.capacity {
                        let start = n - Self.capacity
                        s.ring.withUnsafeMutableBufferPointer { dst in
                            dst.baseAddress?.update(from: base.advanced(by: start), count: Self.capacity)
                        }
                        s.head = 0
                        s.count = Self.capacity
                        s.didWrap = true
                    } else {
                        let writeStart = (s.head + s.count) % Self.capacity
                        let firstChunk = min(n, Self.capacity - writeStart)
                        let secondChunk = n - firstChunk
                        s.ring.withUnsafeMutableBufferPointer { dst in
                            guard let dstBase = dst.baseAddress else { return }
                            dstBase.advanced(by: writeStart).update(from: base, count: firstChunk)
                            if secondChunk > 0 {
                                dstBase.update(from: base.advanced(by: firstChunk), count: secondChunk)
                            }
                        }
                        if s.count + n <= Self.capacity {
                            s.count += n
                        } else {
                            s.head = (s.head + (s.count + n - Self.capacity)) % Self.capacity
                            s.count = Self.capacity
                            s.didWrap = true
                        }
                    }
                }
            }
        }
    }

    func recentText(maxLines: Int = 6) -> String {
        let (bytes, wrapped): ([UInt8], Bool) = state.withLock { s in
            guard s.count > 0 else { return ([], false) }
            var out: [UInt8] = []
            out.reserveCapacity(s.count)
            let firstLen = min(s.count, Self.capacity - s.head)
            out.append(contentsOf: s.ring[s.head..<(s.head + firstLen)])
            if s.count > firstLen {
                out.append(contentsOf: s.ring[0..<(s.count - firstLen)])
            }
            if s.didWrap {
                var dropCount = 0
                while dropCount < out.count && (out[dropCount] & 0b1100_0000) == 0b1000_0000 {
                    dropCount += 1
                }
                if dropCount > 0 { out.removeFirst(dropCount) }
            }
            return (out, s.didWrap)
        }
        guard !bytes.isEmpty else { return "" }
        var lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        if wrapped && lines.count > 1 { lines.removeFirst() }
        return
            lines
            .filter { !$0.hasPrefix("=== [") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(maxLines)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func drainAndClose(timeoutMs: Int = 60) async {
        if state.withLock({ $0.isDone || $0.channel == nil }) {
            close()
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(max(5, timeoutMs)))
            timer.setEventHandler { [weak self] in
                timer.cancel()
                self?.finishDrainAndClose(stopImmediately: true)
            }
            let waitNow = state.withLock { s -> Bool in
                guard !s.isDone, s.channel != nil else { return false }
                s.drainWaiters.append(continuation)
                return true
            }
            if waitNow {
                timer.resume()
            } else {
                timer.cancel()
                continuation.resume()
            }
        }
    }

    func close() {
        finishDrainAndClose(stopImmediately: true)
    }

    private func finishDrainAndClose(stopImmediately: Bool) {
        let (ch, waiters) = state.withLock { s -> (DispatchIO?, [CheckedContinuation<Void, Never>]) in
            s.isDone = true
            let current = s.channel
            s.channel = nil
            let pending = s.drainWaiters
            s.drainWaiters.removeAll()
            return (current, pending)
        }
        if stopImmediately { ch?.close(flags: .stop) } else { ch?.close() }
        for waiter in waiters { waiter.resume() }
    }
}

/// Event-driven, process-group isolated, zero-blocking-thread subprocess runner for short-lived CLI tools.
enum SubprocessRunner {
    static let defaultMaxOutputBytes = 2 * 1024 * 1024

    struct Output: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    private enum TerminationCause: Sendable {
        case normal, cancelled, timedOut
    }

    static func sanitizedEnvironment() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
        ]
        for key in ["USER", "LOGNAME", "__CF_USER_TEXT_ENCODING"] {
            if let val = inherited[key], !val.isEmpty { env[key] = val }
        }
        return env
    }

    static func run(
        executable: URL,
        arguments: [String],
        workDir: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        mergeStderrIntoStdout: Bool = false,
        timeoutSeconds: Double? = 15,
        maxOutputBytes: Int = SubprocessRunner.defaultMaxOutputBytes
    ) async throws -> Output {
        try Task.checkCancellation()
        let effectiveEnv = environment ?? sanitizedEnvironment()
        let session = RunSession(
            executableName: executable.lastPathComponent,
            timeoutSeconds: timeoutSeconds,
            maxBytes: max(4096, maxOutputBytes),
            hasSeparateStderr: !mergeStderrIntoStdout)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                session.start(
                    executable: executable,
                    arguments: arguments,
                    workDir: workDir,
                    environment: effectiveEnv,
                    stdinData: stdinData,
                    mergeStderrIntoStdout: mergeStderrIntoStdout,
                    continuation: continuation)
            }
        } onCancel: {
            session.abort(reason: .cancelled)
        }
    }

    private final class RunSession: Sendable {
        private struct State {
            var pid: pid_t = 0
            var reaped = false
            var exitCode: Int32 = -1
            var cause: TerminationCause = .normal
            var stdout = Data()
            var stderr = Data()
            var stdoutDone = false
            var stderrDone = false
            var exitPollRetries = 0
            var outIO: DispatchIO?
            var errIO: DispatchIO?
            var inIO: DispatchIO?
            var procSource: DispatchSourceProcess?
            var timeoutTimer: DispatchSourceTimer?
            var killTimer: DispatchSourceTimer?
            var finalReapTimer: DispatchSourceTimer?
            var drainGraceTimer: DispatchSourceTimer?
            var continuation: CheckedContinuation<Output, Error>?
        }

        private let executableName: String
        private let timeoutSeconds: Double?
        private let maxBytes: Int
        private let state: Mutex<State>
        private let ioQueue = DispatchQueue(label: "com.clashyuer.subprocess.io", qos: .userInitiated)

        init(executableName: String, timeoutSeconds: Double?, maxBytes: Int, hasSeparateStderr: Bool) {
            self.executableName = executableName
            self.timeoutSeconds = timeoutSeconds
            self.maxBytes = maxBytes
            var initial = State()
            initial.stderrDone = !hasSeparateStderr
            self.state = Mutex(initial)
        }

        func start(
            executable: URL,
            arguments: [String],
            workDir: URL?,
            environment: [String: String],
            stdinData: Data?,
            mergeStderrIntoStdout: Bool,
            continuation: CheckedContinuation<Output, Error>
        ) {
            let alreadyAborted = state.withLock { s -> Bool in
                if s.cause != .normal { return true }
                s.continuation = continuation
                return false
            }
            if alreadyAborted {
                continuation.resume(throwing: CancellationError())
                return
            }

            var outFDs: [Int32] = [-1, -1]
            guard Self.makePipe(&outFDs) else {
                finishImmediately(throwing: AppError.coreProcessFailed("Failed to allocate stdout pipe."))
                return
            }
            var errFDs: [Int32] = [-1, -1]
            if !mergeStderrIntoStdout, !Self.makePipe(&errFDs) {
                Self.closePair(&outFDs)
                finishImmediately(throwing: AppError.coreProcessFailed("Failed to allocate stderr pipe."))
                return
            }
            var inFDs: [Int32] = [-1, -1]
            var devNull: Int32 = -1
            if stdinData != nil {
                guard Self.makePipe(&inFDs) else {
                    Self.closePair(&outFDs)
                    Self.closePair(&errFDs)
                    finishImmediately(throwing: AppError.coreProcessFailed("Failed to allocate stdin pipe."))
                    return
                }
                _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
            } else {
                devNull = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
                guard devNull >= 0 else {
                    Self.closePair(&outFDs)
                    Self.closePair(&errFDs)
                    finishImmediately(
                        throwing: AppError.coreProcessFailed("Failed to open /dev/null (errno \(errno))."))
                    return
                }
            }

            let spawnedPID: pid_t
            do {
                spawnedPID = try POSIXSpawn.launch(
                    executable: executable,
                    arguments: arguments,
                    workDir: workDir,
                    environment: environment,
                    stdinFD: stdinData != nil ? inFDs[0] : devNull,
                    stdoutFD: outFDs[1],
                    stderrFD: mergeStderrIntoStdout ? outFDs[1] : errFDs[1])
            } catch {
                Self.closePair(&outFDs)
                Self.closePair(&errFDs)
                Self.closePair(&inFDs)
                if devNull >= 0 { Darwin.close(devNull) }
                finishImmediately(throwing: error)
                return
            }

            Darwin.close(outFDs[1])
            if !mergeStderrIntoStdout { Darwin.close(errFDs[1]) }
            if stdinData != nil { Darwin.close(inFDs[0]) } else if devNull >= 0 { Darwin.close(devNull) }

            let chunkCap = min(maxBytes, BoundedStreamIO.defaultChunkBytes)
            let outReadFD = outFDs[0]
            let outChannel = BoundedStreamIO.makeStreamChannel(
                fileDescriptor: outReadFD, queue: ioQueue, highWaterBytes: chunkCap
            ) { _ in Darwin.close(outReadFD) }

            var errChannel: DispatchIO?
            if !mergeStderrIntoStdout {
                let errReadFD = errFDs[0]
                errChannel = BoundedStreamIO.makeStreamChannel(
                    fileDescriptor: errReadFD, queue: ioQueue, highWaterBytes: chunkCap
                ) { _ in Darwin.close(errReadFD) }
            }

            var inChannel: DispatchIO?
            if stdinData != nil {
                let inWriteFD = inFDs[1]
                inChannel = BoundedStreamIO.makeStreamChannel(
                    fileDescriptor: inWriteFD, queue: ioQueue, highWaterBytes: chunkCap
                ) { _ in Darwin.close(inWriteFD) }
            }

            let procSource = DispatchSource.makeProcessSource(
                identifier: spawnedPID, eventMask: .exit, queue: ioQueue)
            procSource.setEventHandler { [self] in pollExitIfNeeded(fromExitEvent: true) }

            var timer: DispatchSourceTimer?
            if let timeoutSeconds {
                let t = DispatchSource.makeTimerSource(queue: ioQueue)
                t.schedule(deadline: .now() + max(0.01, timeoutSeconds))
                t.setEventHandler { [self] in abort(reason: .timedOut) }
                timer = t
            }

            let racedAbort = state.withLock { s -> TerminationCause? in
                s.pid = spawnedPID
                s.outIO = outChannel
                s.errIO = errChannel
                s.inIO = inChannel
                s.procSource = procSource
                s.timeoutTimer = timer
                return s.cause == .normal ? nil : s.cause
            }

            outChannel.read(offset: 0, length: Int.max, queue: ioQueue) { [self] done, data, _ in
                handleReadChunk(isStderr: false, done: done, data: data)
            }
            if let errChannel {
                errChannel.read(offset: 0, length: Int.max, queue: ioQueue) { [self] done, data, _ in
                    handleReadChunk(isStderr: true, done: done, data: data)
                }
            }
            if let inChannel, let stdinData {
                let dispatchData = stdinData.withUnsafeBytes { DispatchData(bytes: $0) }
                inChannel.write(offset: 0, data: dispatchData, queue: ioQueue) { [self] done, _, error in
                    if done || error != 0 {
                        let ch = state.withLock { s -> DispatchIO? in
                            let current = s.inIO
                            s.inIO = nil
                            return current
                        }
                        ch?.close()
                    }
                }
            }

            procSource.resume()
            timer?.resume()
            ioQueue.async { [self] in pollExitIfNeeded() }
            if let racedAbort { abort(reason: racedAbort) }
        }

        func abort(reason: TerminationCause) {
            let (pidToSignal, inCh) = state.withLock { s -> (pid_t, DispatchIO?) in
                if s.cause == .normal { s.cause = reason }
                let input = s.inIO
                s.inIO = nil
                guard !s.reaped, s.pid > 1 else { return (0, input) }
                return (s.pid, input)
            }
            inCh?.close(flags: .stop)
            guard pidToSignal > 1 else { return }

            if getpgid(pidToSignal) == pidToSignal { _ = Darwin.kill(-pidToSignal, SIGTERM) }
            _ = Darwin.kill(pidToSignal, SIGTERM)

            let killTimer = DispatchSource.makeTimerSource(queue: ioQueue)
            killTimer.schedule(deadline: .now() + .milliseconds(400))
            killTimer.setEventHandler { [self] in
                let targetPID = state.withLock { s -> pid_t in
                    s.killTimer?.cancel()
                    s.killTimer = nil
                    return (!s.reaped && s.pid > 1) ? s.pid : 0
                }
                if targetPID > 1 {
                    if getpgid(targetPID) == targetPID { _ = Darwin.kill(-targetPID, SIGKILL) }
                    _ = Darwin.kill(targetPID, SIGKILL)
                }
                stopChannelsAndCheckCompletion()
                pollExitIfNeeded(fromExitEvent: true)
                let finalTimer = DispatchSource.makeTimerSource(queue: ioQueue)
                finalTimer.schedule(deadline: .now() + .milliseconds(250))
                finalTimer.setEventHandler { [self] in
                    let pid = state.withLock { s -> pid_t in
                        s.finalReapTimer?.cancel()
                        s.finalReapTimer = nil
                        return (!s.reaped && s.pid > 1) ? s.pid : 0
                    }
                    if pid > 1 {
                        var st: Int32 = 0
                        _ = waitpid(pid, &st, WNOHANG)
                    }
                    state.withLock { s in
                        if !s.reaped {
                            s.reaped = true
                            s.exitCode = -Int32(SIGKILL)
                        }
                    }
                    stopChannelsAndCheckCompletion()
                }
                let armFinal = state.withLock { s -> Bool in
                    guard !s.reaped, s.finalReapTimer == nil else { return false }
                    s.finalReapTimer = finalTimer
                    return true
                }
                if armFinal { finalTimer.resume() } else { finalTimer.cancel() }
            }
            let installTimer = state.withLock { s -> Bool in
                guard !s.reaped, s.killTimer == nil else { return false }
                s.killTimer = killTimer
                return true
            }
            if installTimer { killTimer.resume() } else { killTimer.cancel() }
        }

        private func appendBounded(_ buffer: inout Data, from data: DispatchData) {
            guard buffer.count < maxBytes else { return }
            for region in data.regions {
                let take = min(region.count, maxBytes - buffer.count)
                if take <= 0 { break }
                region.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        buffer.append(base.assumingMemoryBound(to: UInt8.self), count: take)
                    }
                }
            }
        }

        private func handleReadChunk(isStderr: Bool, done: Bool, data: DispatchData?) {
            var closeChannel: DispatchIO?
            state.withLock { s in
                if let data, !data.isEmpty {
                    if isStderr {
                        appendBounded(&s.stderr, from: data)
                        if s.stderr.count >= maxBytes, s.reaped { closeChannel = s.errIO }
                    } else {
                        appendBounded(&s.stdout, from: data)
                        if s.stdout.count >= maxBytes, s.reaped { closeChannel = s.outIO }
                    }
                }
                if done {
                    if isStderr { s.stderrDone = true } else { s.stdoutDone = true }
                }
            }
            closeChannel?.close(flags: .stop)
            checkCompletion()
        }

        private func pollExitIfNeeded(fromExitEvent: Bool = false) {
            let pid = state.withLock { $0.reaped ? 0 : $0.pid }
            guard pid > 1 else { return }
            var rawStatus: Int32 = 0
            let rc = POSIXSpawn.waitpidNoEINTR(pid, &rawStatus, WNOHANG)
            if rc == 0 {
                if fromExitEvent {
                    let shouldRetry = state.withLock { s -> Bool in
                        guard !s.reaped, s.exitPollRetries < 40 else { return false }
                        s.exitPollRetries += 1
                        return true
                    }
                    if shouldRetry {
                        ioQueue.asyncAfter(deadline: .now() + .milliseconds(5)) { [self] in
                            pollExitIfNeeded(fromExitEvent: true)
                        }
                    }
                }
                return
            }
            guard rc == pid || (rc < 0 && errno == ECHILD) else { return }
            let decoded: Int32 = rc == pid ? POSIXSpawn.decodeWaitStatus(rawStatus) : -1

            let (needsDrainGrace, wasAborted) = state.withLock { s -> (Bool, Bool) in
                guard !s.reaped else { return (false, s.cause != .normal) }
                s.reaped = true
                s.exitCode = decoded
                s.timeoutTimer?.cancel()
                s.timeoutTimer = nil
                s.killTimer?.cancel()
                s.killTimer = nil
                s.finalReapTimer?.cancel()
                s.finalReapTimer = nil
                s.procSource?.cancel()
                s.procSource = nil
                let aborted = s.cause != .normal
                return (!aborted && !(s.stdoutDone && s.stderrDone), aborted)
            }
            if wasAborted {
                stopChannelsAndCheckCompletion()
                return
            }
            if needsDrainGrace {
                let grace = DispatchSource.makeTimerSource(queue: ioQueue)
                grace.schedule(deadline: .now() + .milliseconds(150))
                grace.setEventHandler { [self] in stopChannelsAndCheckCompletion() }
                let armed = state.withLock { s -> Bool in
                    guard !(s.stdoutDone && s.stderrDone), s.drainGraceTimer == nil else { return false }
                    s.drainGraceTimer = grace
                    return true
                }
                if armed { grace.resume() } else { grace.cancel() }
            }
            checkCompletion()
        }

        private func stopChannelsAndCheckCompletion() {
            let (outCh, errCh, inCh) = state.withLock { s -> (DispatchIO?, DispatchIO?, DispatchIO?) in
                let channels = (s.outIO, s.errIO, s.inIO)
                s.outIO = nil
                s.errIO = nil
                s.inIO = nil
                s.stdoutDone = true
                s.stderrDone = true
                return channels
            }
            inCh?.close(flags: .stop)
            outCh?.close(flags: .stop)
            errCh?.close(flags: .stop)
            checkCompletion()
        }

        private func checkCompletion() {
            let finished = state.withLock {
                s -> (
                    CheckedContinuation<Output, Error>, TerminationCause, Int32, Data, Data,
                    DispatchIO?, DispatchIO?, DispatchIO?
                )? in
                guard s.reaped, s.stdoutDone, s.stderrDone, let cont = s.continuation else { return nil }
                s.continuation = nil
                s.timeoutTimer?.cancel()
                s.timeoutTimer = nil
                s.killTimer?.cancel()
                s.killTimer = nil
                s.finalReapTimer?.cancel()
                s.finalReapTimer = nil
                s.drainGraceTimer?.cancel()
                s.drainGraceTimer = nil
                s.procSource?.cancel()
                s.procSource = nil
                let channels = (s.outIO, s.errIO, s.inIO)
                s.outIO = nil
                s.errIO = nil
                s.inIO = nil
                let outData = s.stdout
                let errData = s.stderr
                s.stdout = Data()
                s.stderr = Data()
                return (cont, s.cause, s.exitCode, outData, errData, channels.0, channels.1, channels.2)
            }
            guard let (cont, cause, code, outData, errData, o, e, i) = finished else { return }
            i?.close()
            o?.close()
            e?.close()

            switch cause {
            case .cancelled:
                cont.resume(throwing: CancellationError())
            case .timedOut:
                let secs = timeoutSeconds ?? 15
                let label = secs.rounded() == secs ? "\(Int(secs))s" : String(format: "%.2gs", secs)
                cont.resume(
                    throwing: AppError.coreProcessFailed("\(executableName) timed out after \(label)."))
            case .normal:
                cont.resume(returning: Output(exitCode: code, stdout: outData, stderr: errData))
            }
        }

        private func finishImmediately(throwing error: Error) {
            let cont = state.withLock { s -> CheckedContinuation<Output, Error>? in
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume(throwing: error)
        }

        private static func makePipe(_ fds: inout [Int32]) -> Bool {
            guard Darwin.pipe(&fds) == 0 else { return false }
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
            return true
        }

        private static func closePair(_ fds: inout [Int32]) {
            if fds[0] >= 0 {
                Darwin.close(fds[0])
                fds[0] = -1
            }
            if fds[1] >= 0 {
                Darwin.close(fds[1])
                fds[1] = -1
            }
        }
    }
}
