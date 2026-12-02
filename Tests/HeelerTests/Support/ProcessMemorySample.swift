#if DEBUG && targetEnvironment(simulator)
import Darwin
import Foundation

/// Memory charged to the calling process, in bytes. Hosted tests run inside the app process.
struct ProcessMemorySample {
    let footprintBytes: UInt64
    let residentBytes: UInt64

    static func current() throws -> Self {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw MachError(MachError.Code(rawValue: status) ?? .failure) }
        return Self(footprintBytes: info.phys_footprint, residentBytes: info.resident_size)
    }
}
#endif
