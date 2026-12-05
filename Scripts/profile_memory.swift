import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard (2...4).contains(arguments.count), let pid = pid_t(arguments[0]), pid > 0,
    let samples = Int(arguments.count > 2 ? arguments[2] : "1"), samples > 0,
    let interval = TimeInterval(arguments.count > 3 ? arguments[3] : "1"), interval.isFinite, interval > 0
else {
    fail("Usage: swift Scripts/profile_memory.swift PID CHECKPOINT [SAMPLES [INTERVAL_SECONDS]]")
}

let checkpoint = arguments[1]
guard !checkpoint.isEmpty, !checkpoint.contains(","), !checkpoint.contains("\""),
    checkpoint.rangeOfCharacter(from: .newlines) == nil
else { fail("CHECKPOINT must be a nonempty CSV field without a comma, quote, or line break.") }

var path = [UInt8](repeating: 0, count: 4 * Int(PATH_MAX))
let pathLength = path.withUnsafeMutableBytes { buffer in
    proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
}
let executable = String(decoding: path.prefix(while: { $0 != 0 }), as: UTF8.self)
guard pathLength > 0, URL(fileURLWithPath: executable).lastPathComponent == "ClashYuer" else {
    fail("PID \(pid) must identify the ClashYuer main process.")
}

var startTime: UInt64?
let timestamp = ISO8601DateFormatter()
timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
print("time,checkpoint,pid,footprint_bytes,peak_footprint_bytes,user_cpu_ns,system_cpu_ns")
for index in 0..<samples {
    if index > 0 { Thread.sleep(forTimeInterval: interval) }
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard result == 0, startTime == nil || startTime == usage.ri_proc_start_abstime else {
        fail("ClashYuer process \(pid) exited, restarted, or could not be sampled.")
    }
    startTime = usage.ri_proc_start_abstime
    print(
        "\(timestamp.string(from: Date())),\(checkpoint),\(pid),\(usage.ri_phys_footprint),"
            + "\(usage.ri_lifetime_max_phys_footprint),\(usage.ri_user_time),\(usage.ri_system_time)")
    fflush(nil)
}
