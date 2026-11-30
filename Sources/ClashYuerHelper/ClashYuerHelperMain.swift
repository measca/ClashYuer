import ClashYuerHelperCore
import ClashYuerHelperProtocol
import Darwin
import Foundation

@main
enum ClashYuerHelperMain {
    private static nonisolated(unsafe) var retainedRuntime:
        (listener: NSXPCListener, delegate: HelperListenerDelegate, termSource: DispatchSourceSignal)?

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        // Balance Foundation's initial sudden-termination counter (1 -> 0) in a bare Mach-O daemon
        // without Info.plist so `beginActivity(.suddenTerminationDisabled)` transitions 0 <-> 1 and
        // marks the process dirty (`PROC_DIRTY_IS_DIRTY`) under launchd `EnablePressuredExit`.
        ProcessInfo.processInfo.enableSuddenTermination()

        let listener = NSXPCListener(machServiceName: HelperProductIdentity.serviceIdentifier)
        let delegate = HelperListenerDelegate()
        listener.delegate = delegate

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler {
            listener.invalidate()
            delegate.shutdownAndRestoreAllSync()
            Darwin._exit(0)
        }
        retainedRuntime = (listener, delegate, termSource)
        termSource.resume()
        listener.resume()
        dispatchMain()
    }
}
