import Darwin
import Dispatch
import Foundation
import Synchronization

enum POSIXSpawn {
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
            posix_spawnattr_setflags(
                &attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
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
            let chdirStatus: Int32
            if #available(macOS 26.0, *) {
                chdirStatus = posix_spawn_file_actions_addchdir(&actions, workDir.path)
            } else {
                chdirStatus = posix_spawn_file_actions_addchdir_np(&actions, workDir.path)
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
}

/// Event-driven, process-group isolated, zero-blocking-thread subprocess runner for short-lived CLI tools.
/// Eliminates GCD thread starvation and grandchild inherited-pipe deadlocks (`[2.12]`, `[5.6]`, `[7.3]`).
enum SubprocessRunner {
    static let defaultMaxOutputBytes = 2 * 1024 * 1024

    struct Output: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    private enum TerminationCause: Sendable {
        case normal
        case cancelled
        case timedOut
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
            if let val = inherited[key], !val.isEmpty {
                env[key] = val
            }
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
        let cap = max(4096, maxOutputBytes)
        let session = RunSession(
            executableName: executable.lastPathComponent,
            timeoutSeconds: timeoutSeconds,
            maxBytes: cap,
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

        init(
            executableName: String,
            timeoutSeconds: Double?,
            maxBytes: Int,
            hasSeparateStderr: Bool
        ) {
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
                if s.cause != .normal {
                    return true
                }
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
            if !mergeStderrIntoStdout {
                guard Self.makePipe(&errFDs) else {
                    Darwin.close(outFDs[0])
                    Darwin.close(outFDs[1])
                    finishImmediately(throwing: AppError.coreProcessFailed("Failed to allocate stderr pipe."))
                    return
                }
            }
            var inFDs: [Int32] = [-1, -1]
            var devNull: Int32 = -1
            if stdinData != nil {
                guard Self.makePipe(&inFDs) else {
                    Darwin.close(outFDs[0])
                    Darwin.close(outFDs[1])
                    if !mergeStderrIntoStdout {
                        Darwin.close(errFDs[0])
                        Darwin.close(errFDs[1])
                    }
                    finishImmediately(throwing: AppError.coreProcessFailed("Failed to allocate stdin pipe."))
                    return
                }
                _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
            } else {
                devNull = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
                guard devNull >= 0 else {
                    Darwin.close(outFDs[0])
                    Darwin.close(outFDs[1])
                    if !mergeStderrIntoStdout {
                        Darwin.close(errFDs[0])
                        Darwin.close(errFDs[1])
                    }
                    finishImmediately(
                        throwing: AppError.coreProcessFailed("Failed to open /dev/null (errno \(errno))."))
                    return
                }
            }

            let spawnedPID: pid_t
            do {
                spawnedPID = try Self.spawnIsolated(
                    executable: executable,
                    arguments: arguments,
                    workDir: workDir,
                    environment: environment,
                    stdinFD: stdinData != nil ? inFDs[0] : devNull,
                    stdoutFD: outFDs[1],
                    stderrFD: mergeStderrIntoStdout ? outFDs[1] : errFDs[1])
            } catch {
                Darwin.close(outFDs[0])
                Darwin.close(outFDs[1])
                if !mergeStderrIntoStdout {
                    Darwin.close(errFDs[0])
                    Darwin.close(errFDs[1])
                }
                if stdinData != nil {
                    Darwin.close(inFDs[0])
                    Darwin.close(inFDs[1])
                } else if devNull >= 0 {
                    Darwin.close(devNull)
                }
                finishImmediately(throwing: error)
                return
            }

            // Close child-side ends in parent immediately.
            Darwin.close(outFDs[1])
            if !mergeStderrIntoStdout { Darwin.close(errFDs[1]) }
            if stdinData != nil {
                Darwin.close(inFDs[0])
            } else if devNull >= 0 {
                Darwin.close(devNull)
            }

            let outChannel = DispatchIO(type: .stream, fileDescriptor: outFDs[0], queue: ioQueue) { _ in
                Darwin.close(outFDs[0])
            }

            var errChannel: DispatchIO?
            if !mergeStderrIntoStdout {
                let ch = DispatchIO(type: .stream, fileDescriptor: errFDs[0], queue: ioQueue) { _ in
                    Darwin.close(errFDs[0])
                }
                errChannel = ch
            }

            var inChannel: DispatchIO?
            if stdinData != nil {
                inChannel = DispatchIO(type: .stream, fileDescriptor: inFDs[1], queue: ioQueue) { _ in
                    Darwin.close(inFDs[1])
                }
            }

            let procSource = DispatchSource.makeProcessSource(
                identifier: spawnedPID, eventMask: .exit, queue: ioQueue)
            procSource.setEventHandler { [self] in
                handleProcessExitEvent()
            }

            var timer: DispatchSourceTimer?
            if let timeoutSeconds {
                let t = DispatchSource.makeTimerSource(queue: ioQueue)
                t.schedule(deadline: .now() + max(0.01, timeoutSeconds))
                t.setEventHandler { [self] in
                    abort(reason: .timedOut)
                }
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
            // Guard against ultra-fast processes that exited before `procSource.resume()`.
            ioQueue.async { [self] in
                pollExitIfNeeded()
            }

            if let racedAbort {
                abort(reason: racedAbort)
            }
        }

        func abort(reason: TerminationCause) {
            let (pidToSignal, inCh) = state.withLock { s -> (pid_t, DispatchIO?) in
                if s.cause == .normal {
                    s.cause = reason
                }
                let input = s.inIO
                s.inIO = nil
                guard !s.reaped, s.pid > 1 else { return (0, input) }
                return (s.pid, input)
            }
            inCh?.close(flags: .stop)
            guard pidToSignal > 1 else { return }

            if getpgid(pidToSignal) == pidToSignal {
                _ = Darwin.kill(-pidToSignal, SIGTERM)
            }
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
                    if getpgid(targetPID) == targetPID {
                        _ = Darwin.kill(-targetPID, SIGKILL)
                    }
                    _ = Darwin.kill(targetPID, SIGKILL)
                }
                // Force-stop inherited pipes if any grandchild survived outside the process group,
                // and schedule a final reap safeguard so `continuation` can never hang even if XNU
                // delays `SZOMB` under `ReportCrash` (`[4.2]`).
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
                if armFinal {
                    finalTimer.resume()
                } else {
                    finalTimer.cancel()
                }
            }
            let installTimer = state.withLock { s -> Bool in
                guard !s.reaped, s.killTimer == nil else { return false }
                s.killTimer = killTimer
                return true
            }
            if installTimer {
                killTimer.resume()
            } else {
                killTimer.cancel()
            }
        }

        private func handleReadChunk(isStderr: Bool, done: Bool, data: DispatchData?) {
            var closeChannel: DispatchIO?
            state.withLock { s in
                if let data, !data.isEmpty {
                    if isStderr {
                        let rem = maxBytes - s.stderr.count
                        if rem > 0 {
                            for region in data.regions {
                                let take = min(region.count, maxBytes - s.stderr.count)
                                if take <= 0 { break }
                                region.withUnsafeBytes { raw in
                                    if let base = raw.baseAddress {
                                        s.stderr.append(base.assumingMemoryBound(to: UInt8.self), count: take)
                                    }
                                }
                            }
                        }
                        if s.stderr.count >= maxBytes, s.reaped {
                            closeChannel = s.errIO
                        }
                    } else {
                        let rem = maxBytes - s.stdout.count
                        if rem > 0 {
                            for region in data.regions {
                                let take = min(region.count, maxBytes - s.stdout.count)
                                if take <= 0 { break }
                                region.withUnsafeBytes { raw in
                                    if let base = raw.baseAddress {
                                        s.stdout.append(base.assumingMemoryBound(to: UInt8.self), count: take)
                                    }
                                }
                            }
                        }
                        if s.stdout.count >= maxBytes, s.reaped {
                            closeChannel = s.outIO
                        }
                    }
                }
                if done {
                    if isStderr {
                        s.stderrDone = true
                    } else {
                        s.stdoutDone = true
                    }
                }
            }
            closeChannel?.close(flags: .stop)
            checkCompletion()
        }

        private func handleProcessExitEvent() {
            pollExitIfNeeded(fromExitEvent: true)
        }

        private func pollExitIfNeeded(fromExitEvent: Bool = false) {
            let pid = state.withLock { s -> pid_t in
                s.reaped ? 0 : s.pid
            }
            guard pid > 1 else { return }
            var rawStatus: Int32 = 0
            var rc: pid_t = 0
            repeat {
                rc = waitpid(pid, &rawStatus, WNOHANG)
            } while rc < 0 && errno == EINTR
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

            let decoded: Int32
            if rc == pid {
                let sig = rawStatus & 0x7f
                decoded = sig == 0 ? ((rawStatus >> 8) & 0xff) : -sig
            } else {
                decoded = -1
            }

            let needsDrainGrace = state.withLock { s -> Bool in
                guard !s.reaped else { return false }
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
                if s.cause != .normal {
                    return false
                }
                return !(s.stdoutDone && s.stderrDone)
            }

            let wasAborted = state.withLock { $0.cause != .normal }
            if wasAborted {
                stopChannelsAndCheckCompletion()
                return
            }

            if needsDrainGrace {
                // Prevent indefinite hang if a grandchild process inherited stdout/stderr after parent exited (`[2.12]`).
                let grace = DispatchSource.makeTimerSource(queue: ioQueue)
                grace.schedule(deadline: .now() + .milliseconds(150))
                grace.setEventHandler { [self] in
                    stopChannelsAndCheckCompletion()
                }
                let armed = state.withLock { s -> Bool in
                    guard !(s.stdoutDone && s.stderrDone), s.drainGraceTimer == nil else { return false }
                    s.drainGraceTimer = grace
                    return true
                }
                if armed {
                    grace.resume()
                } else {
                    grace.cancel()
                }
            }
            checkCompletion()
        }

        private func stopChannelsAndCheckCompletion() {
            let (outCh, errCh, inCh) = state.withLock {
                s -> (DispatchIO?, DispatchIO?, DispatchIO?) in
                let o = s.outIO
                let e = s.errIO
                let i = s.inIO
                s.outIO = nil
                s.errIO = nil
                s.inIO = nil
                s.stdoutDone = true
                s.stderrDone = true
                return (o, e, i)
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
                guard s.reaped, s.stdoutDone, s.stderrDone, let cont = s.continuation else {
                    return nil
                }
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
                let o = s.outIO
                let e = s.errIO
                let i = s.inIO
                s.outIO = nil
                s.errIO = nil
                s.inIO = nil
                let outData = s.stdout
                let errData = s.stderr
                s.stdout = Data()
                s.stderr = Data()
                return (cont, s.cause, s.exitCode, outData, errData, o, e, i)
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
                let label =
                    secs.rounded() == secs ? "\(Int(secs))s" : String(format: "%.2gs", secs)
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

        private static func spawnIsolated(
            executable: URL,
            arguments: [String],
            workDir: URL?,
            environment: [String: String],
            stdinFD: Int32,
            stdoutFD: Int32,
            stderrFD: Int32
        ) throws -> pid_t {
            try POSIXSpawn.launch(
                executable: executable,
                arguments: arguments,
                workDir: workDir,
                environment: environment,
                stdinFD: stdinFD,
                stdoutFD: stdoutFD,
                stderrFD: stderrFD)
        }
    }
}
