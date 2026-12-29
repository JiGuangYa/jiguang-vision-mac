import Foundation

/// Opt-in local measurements for the camera regression tests. No file names,
/// image content or metadata are included. Never mix them with CLI stdout.
enum PhotoPerformance {
    private static let enabled = ProcessInfo.processInfo.environment["JGV_PHOTO_PROFILE"] == "1"

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func record(_ stage: String, since start: TimeInterval) {
        record(stage, seconds: now - start)
    }

    static func record(_ stage: String, seconds: TimeInterval) {
        guard enabled else { return }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = status == KERN_SUCCESS ? info.phys_footprint : 0
        let rss = status == KERN_SUCCESS ? info.resident_size : 0
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let line = "JGV_PROFILE \(stage) \(seconds) \(rss) \(footprint) \(usage.ru_maxrss)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
