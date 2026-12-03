import Foundation
import os

/// What the app was showing and holding, kept where the watchdog's thread can read it while the
/// main thread is stuck: the surface, the Chat's program and how much of its transcript is held.
enum DiagnosticsBreadcrumbs {
    struct Chat: Equatable, Sendable {
        /// The Agent the Chat is of, so a Chat that goes away clears only its own mark.
        let owner: String
        let program: String
        let entries: Int
        /// How far into the transcript has been read, in bytes.
        let bytesRead: UInt64
    }

    private struct State {
        var chat: Chat?
        var terminal: String?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func setChat(_ chat: Chat) {
        state.withLock { $0.chat = chat }
    }

    static func clearChat(owner: String) {
        state.withLock { if $0.chat?.owner == owner { $0.chat = nil } }
    }

    static func setTerminal(_ owner: String) {
        state.withLock { $0.terminal = owner }
    }

    static func clearTerminal(owner: String) {
        state.withLock { if $0.terminal == owner { $0.terminal = nil } }
    }

    static var chat: Chat? { state.withLock { $0.chat } }

    /// "Chat" or "Terminal", whichever was shown last; "" with neither.
    static var surface: String {
        state.withLock { $0.chat != nil ? "Chat" : ($0.terminal != nil ? "Terminal" : "") }
    }
}

/// The last few spans and marks, kept with the trace off. Spans only reach it while the trace is
/// on; marks (a connection, a Chat's open stages) always do.
enum RecentSpans {
    struct Entry: Equatable, Sendable {
        let name: String
        let milliseconds: Double?
        /// Seconds since 1970.
        let at: Double
    }

    static let capacity = 20

    private static let ring = OSAllocatedUnfairLock(initialState: [Entry]())

    static func note(_ name: String, milliseconds: Double? = nil) {
        let entry = Entry(name: name, milliseconds: milliseconds, at: Date().timeIntervalSince1970)
        ring.withLock { ring in
            ring.append(entry)
            if ring.count > capacity { ring.removeFirst(ring.count - capacity) }
        }
    }

    /// Oldest first.
    static var entries: [Entry] { ring.withLock { $0 } }

    static func removeAll() { ring.withLock { $0.removeAll() } }
}

/// How much memory the app holds and how much more it may.
enum MemoryReading {
    struct Sample: Equatable, Sendable {
        let footprint: UInt64
        /// What the system will still let the app take; 0 where it does not say.
        let available: UInt64

        /// The share of the limit in use, nil where the limit is unknown.
        var share: Double? {
            available == 0 ? nil : Double(footprint) / Double(footprint + available)
        }

        var footprintMB: Double { Double(footprint) / 1_048_576 }
        var availableMB: Double { Double(available) / 1_048_576 }
    }

    static func read() -> Sample {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? info.phys_footprint : 0
        return Sample(footprint: footprint, available: UInt64(max(0, os_proc_available_memory())))
    }
}

/// Everything a stall or memory report says about where the app was, as JSON values.
enum DiagnosticsContext {
    static func snapshot(memory: MemoryReading.Sample = MemoryReading.read()) -> [String: any Sendable] {
        var json: [String: any Sendable] = [
            "app": appInfo,
            "screen": HangContext.get(),
            "surface": DiagnosticsBreadcrumbs.surface,
            "footprintMB": (memory.footprintMB * 10).rounded() / 10,
            "availableMB": (memory.availableMB * 10).rounded() / 10,
            "recentSpans": RecentSpans.entries.map(spanJSON),
        ]
        if let chat = DiagnosticsBreadcrumbs.chat {
            json["program"] = chat.program
            let transcript: [String: Int] = ["entries": chat.entries, "bytesRead": Int(clamping: chat.bytesRead)]
            json["transcript"] = transcript
        }
        return json
    }

    private static let appInfo: [String: String] = {
        let bundle = Bundle.main
        return [
            "version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
        ]
    }()

    private static func spanJSON(_ entry: RecentSpans.Entry) -> [String: any Sendable] {
        var json: [String: any Sendable] = ["name": entry.name, "at": entry.at]
        if let milliseconds = entry.milliseconds { json["ms"] = milliseconds }
        return json
    }
}
