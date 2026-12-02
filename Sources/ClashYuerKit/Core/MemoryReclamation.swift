import Darwin
import Dispatch
import Foundation

/// Lifecycle transition events that trigger transient cache reclamation and allocator page relief.
enum MemoryReclamationTrigger: Equatable, Sendable {
    case popoverClosed
    case windowClosed(allWindowsClosed: Bool)
    case coreStopped
    case shutdown
}

/// Standardized `DispatchIO` factory enforcing explicit `highWater` chunk bounds so `libdispatch`
/// never defaults to pre-allocating 1 MB (`1024 * 1024`) `OS_dispatch_operation` buffers per pipe.
enum BoundedStreamIO {
    static let defaultChunkBytes = 32 * 1024
    static let minChunkBytes = 4 * 1024

    static func makeStreamChannel(
        fileDescriptor: Int32,
        queue: DispatchQueue,
        highWaterBytes: Int = defaultChunkBytes,
        cleanupHandler: @escaping @Sendable (Int32) -> Void
    ) -> DispatchIO {
        let channel = DispatchIO(type: .stream, fileDescriptor: fileDescriptor, queue: queue) { err in
            cleanupHandler(err)
        }
        channel.setLimit(lowWater: 1)
        channel.setLimit(highWater: max(minChunkBytes, highWaterBytes))
        return channel
    }
}

/// Reads the current process's XNU `phys_footprint` (the exact metric shown in Activity Monitor's "Memory" column).
enum MemoryFootprintInspector {
    static func currentPhysicalFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
    }

    /// Returns freed, completely empty `libmalloc` magazine pages to XNU (`MADV_FREE_REUSABLE`)
    /// without touching any live allocations.
    @discardableResult
    static func relieveUnusedMallocPages() -> Int {
        Int(malloc_zone_pressure_relief(nil, 0))
    }
}

/// Centralized coordinator for transient UI/model cache eviction and coalesced `libmalloc` page relief
/// whenever interactive surfaces (`NSPopover`, `FeatureWindow`, core runtime) return to background idle.
@MainActor
final class MemoryReclamation {
    static let shared = MemoryReclamation()

    private var handlers: [String: @MainActor (MemoryReclamationTrigger) -> Void] = [:]
    private var handlerOrder: [String] = []
    private var reliefTask: Task<Void, Never>?
    internal private(set) var reliefInvocationCountForTesting: Int = 0

    init() {}

    /// Registers or replaces a named reclamation hook invoked on UI/core idle transitions.
    func register(
        id: String,
        handler: @escaping @MainActor (MemoryReclamationTrigger) -> Void
    ) {
        if handlers[id] == nil {
            handlerOrder.append(id)
        }
        handlers[id] = handler
    }

    func unregister(id: String) {
        handlers.removeValue(forKey: id)
        handlerOrder.removeAll { $0 == id }
    }

    /// Runs registered reclamation hooks for `trigger` and schedules (or immediately executes)
    /// `malloc_zone_pressure_relief` when entering background idle.
    func notify(
        _ trigger: MemoryReclamationTrigger,
        reliefDelay: Duration = .milliseconds(250)
    ) {
        for id in handlerOrder {
            handlers[id]?(trigger)
        }

        switch trigger {
        case .shutdown:
            reliefTask?.cancel()
            reliefTask = nil
            performZoneReliefNow()
        case .popoverClosed, .coreStopped:
            scheduleCoalescedZoneRelief(after: reliefDelay)
        case .windowClosed(let allWindowsClosed):
            if allWindowsClosed {
                scheduleCoalescedZoneRelief(after: reliefDelay)
            }
        }
    }

    /// Synchronously flushes any pending scheduled relief and returns unused `libmalloc` pages immediately.
    func performZoneReliefNow() {
        reliefTask?.cancel()
        reliefTask = nil
        _ = MemoryFootprintInspector.relieveUnusedMallocPages()
        reliefInvocationCountForTesting &+= 1
    }

    private func scheduleCoalescedZoneRelief(after delay: Duration) {
        reliefTask?.cancel()
        reliefTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.reliefTask = nil
            _ = MemoryFootprintInspector.relieveUnusedMallocPages()
            self.reliefInvocationCountForTesting &+= 1
        }
    }
}
