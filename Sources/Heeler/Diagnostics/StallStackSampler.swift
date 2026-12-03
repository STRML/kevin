import Darwin
import Foundation
import MachO

/// Takes the main thread's stack from another thread: it suspends the main thread, reads its
/// registers, follows the frame pointers through the stack into a buffer made beforehand, and
/// lets it go. Nothing between the suspend and the resume allocates or takes a lock, because the
/// suspended thread may hold the allocator's. Only the arm64 slices (devices and Apple Silicon
/// simulators) can read it: elsewhere there is no sampler.
final class StallStackSampler: @unchecked Sendable {
    static let maxFrames = 128

    /// Whether this build can read a thread's registers: the arm64 slices.
    static var isSupported: Bool {
        #if arch(arm64)
            true
        #else
            false
        #endif
    }

    static let resumeAttempts = 5

    private let thread: mach_port_t
    private let stackLow: UInt
    private let stackHigh: UInt
    private let buffer: UnsafeMutablePointer<UInt>
    /// One sample at a time: the buffer is shared.
    private let turn = NSLock()
    /// Set under `turn` when a suspended thread could not be resumed.
    private var isBroken = false

    /// Made on the main thread, which is the one it samples.
    init?() {
        #if arch(arm64)
            guard pthread_main_np() != 0 else { return nil }
            let main = pthread_self()
            let top = UInt(bitPattern: pthread_get_stackaddr_np(main))
            let size = UInt(pthread_get_stacksize_np(main))
            guard top > size else { return nil }
            thread = pthread_mach_thread_np(main)
            stackHigh = top
            stackLow = top - size
            buffer = .allocate(capacity: Self.maxFrames)
            buffer.initialize(repeating: 0, count: Self.maxFrames)
        #else
            return nil
        #endif
    }

    deinit { buffer.deallocate() }

    /// The addresses the main thread is executing and returning to, innermost first; nil when the
    /// thread could not be stopped or read. Never call it from the main thread.
    func sample() -> [UInt]? {
        #if arch(arm64)
            turn.lock()
            defer { turn.unlock() }
            guard !isBroken, pthread_main_np() == 0, thread_suspend(thread) == KERN_SUCCESS else { return nil }
            let count = captureWhileSuspended()
            guard resumeThread() else { return nil }
            guard count > 0 else { return nil }
            return (0..<count).map { buffer[$0] }
        #else
            return nil
        #endif
    }

    #if arch(arm64)
        /// A thread that cannot be resumed stays stopped: say so once and never suspend it again.
        private func resumeThread() -> Bool {
            for _ in 0..<Self.resumeAttempts where thread_resume(thread) == KERN_SUCCESS { return true }
            isBroken = true
            return false
        }

        /// No allocation, no lock, no call that might either.
        private func captureWhileSuspended() -> Int {
            var state = arm_thread_state64_t()
            var stateCount = mach_msg_type_number_t(
                MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &state) { pointer in
                pointer.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) {
                    thread_get_state(thread, ARM_THREAD_STATE64, $0, &stateCount)
                }
            }
            guard result == KERN_SUCCESS else { return 0 }
            return walk(pc: UInt(state.__pc), lr: UInt(state.__lr), fp: UInt(state.__fp))
        }

        private func isFrame(_ address: UInt) -> Bool {
            address & 0xF == 0 && address >= stackLow && address <= stackHigh - 16
        }

        private func walk(pc: UInt, lr: UInt, fp: UInt) -> Int {
            var count = 0
            buffer[count] = pc
            count += 1
            var frame = fp
            // A function that has not yet built its frame returns through the link register, which
            // the frame chain does not hold.
            let caller = isFrame(frame) ? UnsafePointer<UInt>(bitPattern: frame)?[1] ?? 0 : 0
            if lr != 0, lr != caller {
                buffer[count] = lr
                count += 1
            }
            while count < Self.maxFrames, isFrame(frame), let record = UnsafePointer<UInt>(bitPattern: frame) {
                let returnAddress = record[1]
                guard returnAddress != 0 else { break }
                buffer[count] = returnAddress
                count += 1
                let next = record[0]
                guard next > frame else { break }
                frame = next
            }
            return count
        }
    #endif
}

/// One address of a stack, named by the image it is in and where in it, so a Mac can look it up
/// in that build's dSYM.
struct StallFrame: Equatable, Sendable {
    let address: UInt
    /// The address as the stack held it, where it carried a signature that was stripped.
    let signed: UInt?
    let image: String
    let uuid: String?
    let imageBase: UInt
    /// Mangled, with the offset into it; nil where the image keeps no symbol for the address.
    let symbol: String?

    var json: [String: any Sendable] {
        var json: [String: any Sendable] = [
            "pc": "0x" + String(address, radix: 16),
            "image": image,
            "base": "0x" + String(imageBase, radix: 16),
        ]
        if imageBase != 0 { json["offset"] = Int(clamping: address &- imageBase) }
        if let signed { json["signed"] = "0x" + String(signed, radix: 16) }
        if let uuid { json["uuid"] = uuid }
        if let symbol { json["symbol"] = symbol }
        return json
    }

    /// `image symbol+offset`, or `image +offset` with no symbol: the line the Diagnostics list shows.
    var line: String {
        if let symbol { return "\(image) \(symbol)" }
        return imageBase == 0 ? "? 0x" + String(address, radix: 16) : "\(image) +\(address &- imageBase)"
    }
}

extension StallFrame {
    /// How many low bits of an address a return address of a pointer-authenticated image keeps, from
    /// the widest user address space down: its signature sits above them.
    private static let addressWidths = [47, 40, 39, 38, 37, 36, 35, 34]

    /// Names each address. Allocates, so it runs after the thread is released. An address no image
    /// holds may carry a pointer signature (the system's frames are signed): it is named by the
    /// first stripped form an image does hold, and the signed form stays in the report.
    static func describe(_ addresses: [UInt]) -> [StallFrame] {
        var uuids: [UInt: String?] = [:]
        return addresses.map { address in
            var info = Dl_info()
            guard let found = resolve(address, into: &info), let base = info.dli_fbase else {
                return StallFrame(address: address, signed: nil, image: "?", uuid: nil, imageBase: 0, symbol: nil)
            }
            let imageBase = UInt(bitPattern: base)
            let path = info.dli_fname.map { String(cString: $0) } ?? "?"
            let uuid = uuids[imageBase] ?? imageUUID(at: imageBase)
            uuids[imageBase] = .some(uuid)
            let symbol = info.dli_sname.map {
                "\(String(cString: $0))+\(found &- UInt(bitPattern: info.dli_saddr))"
            }
            return StallFrame(
                address: found, signed: found == address ? nil : address,
                image: path.split(separator: "/").last.map(String.init) ?? path,
                uuid: uuid, imageBase: imageBase, symbol: symbol)
        }
    }

    private static func resolve(_ address: UInt, into info: inout Dl_info) -> UInt? {
        if dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 { return address }
        for width in addressWidths {
            let stripped = address & ((1 << UInt(width)) - 1)
            guard stripped != address, stripped != 0 else { continue }
            if dladdr(UnsafeRawPointer(bitPattern: stripped), &info) != 0 { return stripped }
        }
        return nil
    }

    /// The `LC_UUID` of the Mach-O image loaded at an address.
    private static func imageUUID(at base: UInt) -> String? {
        guard let header = UnsafePointer<mach_header_64>(bitPattern: base),
            header.pointee.magic == MH_MAGIC_64
        else { return nil }
        var command = UnsafeRawPointer(header + 1)
        for _ in 0..<header.pointee.ncmds {
            let load = command.assumingMemoryBound(to: load_command.self).pointee
            if load.cmd == UInt32(LC_UUID) {
                return UUID(uuid: command.assumingMemoryBound(to: uuid_command.self).pointee.uuid).uuidString
            }
            command += Int(load.cmdsize)
        }
        return nil
    }
}

/// The stacks one stall gave: the first, and the one seen most.
struct StallProfile: Sendable {
    private(set) var first: [UInt]?
    private(set) var total = 0
    /// Times the thread could not be stopped or read, so a report says how complete it is.
    private(set) var missed = 0
    private var counts: [[UInt]: Int] = [:]
    /// Each stack in the order it first appeared, so a tie goes to the earlier.
    private var order: [[UInt]] = []

    mutating func miss() { missed += 1 }

    mutating func add(_ stack: [UInt]) {
        total += 1
        if first == nil { first = stack }
        if counts[stack] == nil { order.append(stack) }
        counts[stack, default: 0] += 1
    }

    var top: (stack: [UInt], count: Int)? {
        var best: (stack: [UInt], count: Int)?
        for stack in order {
            let count = counts[stack] ?? 0
            if count > (best?.count ?? 0) { best = (stack, count) }
        }
        return best
    }
}
