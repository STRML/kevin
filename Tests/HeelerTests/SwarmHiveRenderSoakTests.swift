#if DEBUG
import Darwin
import Foundation
import HeelerSSH
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// the user's phone janked and was killed around the Swarms tab and the Chat swarm sheet. The Chat sheet has its own soak
/// (`SwarmSheetSoakTests`); this mounts the native hive and the room picker over a fake Host that serves a roster of
/// 60 members (and 600 at ten times) and a board of 430 posts, lets their own refresh loops run, switches between
/// rooms, and reads a member's posts the way a tap on a bee does. A display link and a main-actor heartbeat record the
/// longest gaps and the footprint is sampled throughout. The bee detail sheet itself is private to the view and is not
/// mounted: only the read behind it is timed.
@MainActor
@Suite("Swarm hive and room picker render soak", .serialized)
struct SwarmHiveRenderSoakTests {
    private final class Host: @unchecked Sendable {
        let members: Int
        private let roster: String
        private let tail: String
        private let rooms: String
        private let lock = NSLock()
        private var asked: [String: Int] = [:]

        init(members: Int, rooms: Int) {
            self.members = members
            let tracks = ["kernel", "router", "cache", "verify", "docs", "bench"]
            roster = "[" + (0..<members).map { index in
                let name = index == 0 ? "coordinator" : "worker-\(index)"
                let role = index == 0 ? "coordinator" : "worker"
                return #"{"agent":"\#(name)","present":\#(index % 7 != 3),"state":"\#(index % 3 == 0 ? "working" : "waiting")","role":"\#(role)","track":"\#(tracks[index % tracks.count])","doing":"Working on item \#(index) of the kernel sweep","model":"claude-sonnet-5-5","harness":"claude"}"#
            }.joined(separator: ",") + "]"
            tail = (1...100).map { seq in
                let post: [String: Any] = [
                    "id": "\(seq)-0", "from": seq % members == 0 ? "coordinator" : "worker-\(seq % members)",
                    "to": "coordinator,worker-\((seq + 1) % members)",
                    "body": SwarmPerfFixture.body(bytes: 800, seed: seq, citing: seq > 1 ? seq - 1 : nil),
                ]
                let data = (try? JSONSerialization.data(withJSONObject: post)) ?? Data()
                return String(decoding: data, as: UTF8.self)
            }.joined(separator: "\n") + "\n"
            self.rooms = "[" + (0..<rooms).map { index in
                #"{"room":"room-\#(index)","title":"Room \#(index)","messages":\#(429 + index),"last_activity_ms":\#(900 - index),"present":\#(members),"working":\#(members / 3),"blocked":\#(index % 2),"stalled":false}"#
            }.joined(separator: ",") + "]"
        }

        var calls: [String: Int] { lock.withLock { asked } }

        var client: SwarmRoomsClient {
            SwarmRoomsClient(
                execute: { command, _, _ in
                    let (text, key) = self.lock.withLock { () -> (String, String) in
                        let pick: (String, String)
                        if command.contains("--archived") {
                            pick = ("[]", "archived")
                        } else if command.contains("--json rooms") {
                            pick = (self.rooms, "rooms")
                        } else if command.contains("--json roster") {
                            pick = (self.roster, "roster")
                        } else if command.contains("--json tail") {
                            pick = (self.tail, "tail")
                        } else {
                            pick = ("[]", "other")
                        }
                        self.asked[pick.1, default: 0] += 1
                        return pick
                    }
                    return SSHExecResult(stdout: Data(text.utf8), stderr: Data(), exitStatus: 0, reachedEOF: true)
                },
                openWatch: { _ in throw SwarmRoomsError.notStarted })
        }
    }

    private static func footprintMB() -> Double {
        malloc_zone_pressure_relief(nil, 0)
        guard let sample = try? ProcessMemorySample.current() else {
            Issue.record("The process footprint could not be read")
            return .nan
        }
        return Double(sample.footprintBytes) / 1_048_576
    }

    private static func ms(_ start: CFTimeInterval) -> Double { (CACurrentMediaTime() - start) * 1000 }

    private func waitFor(_ what: String, seconds: Int = 30, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<(seconds * 100) {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    private func soak(members: Int, seconds: Int) async throws {
        let label = "x\(members)"
        let host = Host(members: members, rooms: 12)
        let client = host.client
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let probe = AgyMountedFrameTests.FrameProbe()
        probe.start()
        defer { probe.stop() }
        let heartbeat = AgyMountedFrameTests.Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }
        var worstStall = 0.0
        var footprints: [Double] = [Self.footprintMB()]

        func step(_ name: String, since start: CFTimeInterval) {
            worstStall = max(worstStall, heartbeat.longestStallMs)
            print(
                "PERF swarm.render step=\(name) scale=\(label) toDoneMs=\(String(format: "%.1f", Self.ms(start))) "
                    + "mainActorStallMs=\(String(format: "%.1f", heartbeat.longestStallMs)) "
                    + "frameGapMs=\(String(format: "%.1f", probe.longestGapMs)) hitches=\(probe.hitches) "
                    + "footprintMB=\(String(format: "%.1f", Self.footprintMB()))")
            heartbeat.reset()
            probe.resetGaps()
        }

        let hive = SwarmHiveStore(room: "room-0", client: { client })
        var start = CACurrentMediaTime()
        window.rootViewController = UIHostingController(rootView: SwarmNativeHiveView(store: hive, showTerminalHive: {}))
        await waitFor("the hive") { hive.hive != nil }
        step("openHive", since: start)

        start = CACurrentMediaTime()
        var detail = 0.0
        for index in 1...50 {
            let begin = CACurrentMediaTime()
            _ = try await hive.posts(of: "worker-\(index % max(1, members - 1) + 1)")
            detail = max(detail, Self.ms(begin))
        }
        step("readMemberPosts50", since: start)
        print("PERF swarm.render memberPostsWorstMs=\(String(format: "%.1f", detail)) scale=\(label)")

        let picker = SwarmRoomPickerStore(client: { client })
        start = CACurrentMediaTime()
        window.rootViewController = UIHostingController(rootView: SwarmRoomPickerView(store: picker, open: { _ in }))
        await waitFor("the room list") { picker.rooms != nil }
        step("openRoomPicker", since: start)

        for round in 1...10 {
            start = CACurrentMediaTime()
            let next = SwarmHiveStore(room: "room-\(round % 12)", client: { client })
            window.rootViewController = UIHostingController(rootView: SwarmNativeHiveView(store: next, showTerminalHive: {}))
            await waitFor("room \(round)'s hive") { next.hive != nil }
            step("switchRoom\(round)", since: start)
            start = CACurrentMediaTime()
            window.rootViewController = UIHostingController(rootView: SwarmRoomPickerView(store: picker, open: { _ in }))
            await picker.refresh()
            step("backToPicker\(round)", since: start)
        }

        start = CACurrentMediaTime()
        window.rootViewController = UIHostingController(rootView: SwarmNativeHiveView(store: hive, showTerminalHive: {}))
        for sample in 1...(seconds / 10) {
            try await Task.sleep(for: .seconds(10))
            footprints.append(Self.footprintMB())
            step("hiveRefreshLoop\(sample * 10)s", since: start)
            start = CACurrentMediaTime()
        }
        window.isHidden = true
        window.rootViewController = nil
        try await Task.sleep(for: .seconds(5))
        let after = Self.footprintMB()
        let first = footprints.first ?? .nan
        let last = footprints.last ?? .nan
        print(
            "PERF swarm.render.summary scale=\(label) footprintStartMB=\(String(format: "%.1f", first)) "
                + "footprintEndMB=\(String(format: "%.1f", last)) afterCloseMB=\(String(format: "%.1f", after)) "
                + "worstMainActorStallMs=\(String(format: "%.1f", worstStall)) frameWaitTimeouts=\(probe.timeouts) "
                + "hostCalls=\(host.calls)")
        #expect(worstStall < 250, "the main actor stalled \(worstStall) ms (\(label)); a 250 ms diagnostic bar")
        #expect(last - first < 40, "the footprint grew \(last - first) MB (\(label)); a 40 MB diagnostic bar")
        #expect((host.calls["roster"] ?? 0) > 10, "the hive's refresh loop never ran (\(label)): \(host.calls)")
        #expect(!footprints.contains(where: \.isNaN) && !after.isNaN, "a footprint reading was unavailable (\(label))")
    }

    @Test(.timeLimit(.minutes(4))) func theHiveAndRoomPickerOverSixtyMembersStayFlatAsRoomsSwitch() async throws {
        try await soak(members: 60, seconds: max(10, ProcessInfo.processInfo.environment["HEELER_SOAK_SECONDS"].flatMap(Int.init) ?? 60))
    }

    @Test(.timeLimit(.minutes(4))) func theHiveAndRoomPickerOverSixHundredMembersStayFlatAsRoomsSwitch() async throws {
        try await soak(members: 600, seconds: max(10, ProcessInfo.processInfo.environment["HEELER_SOAK_SECONDS"].flatMap(Int.init) ?? 60))
    }
}
#endif
