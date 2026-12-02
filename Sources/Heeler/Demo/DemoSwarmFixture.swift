#if DEBUG && targetEnvironment(simulator)
    import Foundation
    import HeelerSSH

    /// What the demo Host's swarm CLI answers to the Swarms tab: a picker with live and archived
    /// rooms, and a room whose roster fills the hive. A command it does not know is not answered here.
    enum DemoSwarmFixture {
        static let room = "heeler-cmux"

        static func execute(command: String, now: Date = Date()) -> SSHExecResult? {
            switch command {
            case SwarmRoomsCommand.rooms(): reply(rooms(now: now))
            case SwarmRoomsCommand.archivedRooms(): reply(archived(now: now))
            case SwarmRoomsCommand.roster(room: room): reply(roster(now: now))
            case SwarmRoomsCommand.tail(room: room, count: SwarmRoomsClient.timelineLimit): lines(posts())
            default: nil
            }
        }

        private static func milliseconds(_ now: Date, minutesAgo: Double) -> Int64 {
            Int64((now.timeIntervalSince1970 - minutesAgo * 60) * 1000)
        }

        private static func rooms(now: Date) -> [[String: Any]] {
            [
                ["room": room, "title": "Kevin: cmux-native Heeler fork", "messages": 1180,
                 "last_activity_ms": milliseconds(now, minutesAgo: 1), "present": 9, "working": 6, "blocked": 1,
                 "stalled": false],
                ["room": "perf-stack", "title": "Perf stack", "messages": 42,
                 "last_activity_ms": milliseconds(now, minutesAgo: 17), "present": 6, "working": 0, "blocked": 0,
                 "stalled": false],
                ["room": "ledger-sync", "title": "", "messages": 157,
                 "last_activity_ms": milliseconds(now, minutesAgo: 190), "present": 3, "working": 2, "blocked": 0,
                 "stalled": true],
                ["room": "hive-local", "title": "Hive view, local seats", "messages": 139,
                 "last_activity_ms": milliseconds(now, minutesAgo: 600), "present": 0, "working": 0, "blocked": 0,
                 "stalled": false],
            ]
        }

        private static func archived(now: Date) -> [[String: Any]] {
            [
                ["archive_id": "calibration:1", "room": "calibration", "title": "Calibration sweep", "messages": 979,
                 "archived_ms": milliseconds(now, minutesAgo: 900)],
                ["archive_id": "widget-api:2", "room": "widget-api", "title": "", "messages": 1,
                 "archived_ms": milliseconds(now, minutesAgo: 2_600)],
            ]
        }

        private static func roster(now: Date) -> [[String: Any]] {
            func member(
                _ agent: String, _ role: String, state: String = "working", doing: String, track: String? = nil,
                model: String = "claude-sonnet-5-5", harness: String = "claude", present: Bool = true
            ) -> [String: Any] {
                var fields: [String: Any] = [
                    "agent": agent, "role": role, "state": state, "doing": doing, "model": model,
                    "harness": harness, "present": present,
                ]
                if let track { fields["track"] = track }
                return fields
            }
            return [
                member("coordinator", "coordinator", doing: "Merging the build 48 batch", model: "claude-opus-5-5"),
                member("wiring", "worker", doing: "Prediction on the device", track: "predict", harness: "codex"),
                member("verifier", "verifier", state: "waiting", doing: "Reviewing the trace fix", track: "predict",
                       harness: "codex"),
                member("push", "worker", doing: "Scroll slide probes", track: "scroll", harness: "codex"),
                member("taps", "worker", state: "blocked", doing: "Needs a Studio borrow", track: "scroll"),
                member("notify", "worker", doing: "Room picker and hive", track: "swarm"),
                member("hostloop", "worker", state: "waiting", doing: "Key row under the board", track: "swarm"),
                member("shots", "worker", doing: "Screenshot batch", harness: "codex"),
                member("brand", "worker", state: "waiting", doing: "Offline since the morning", present: false),
            ]
        }

        private static func posts() -> [[String: Any]] {
            [
                ["id": "1-0", "from": "coordinator", "to": "notify,hostloop", "topic": "", "reply_to": "",
                 "kind": "msg", "body": "Build 48 base is the unified head. Run the seven suites on build-host-1."],
                ["id": "2-0", "from": "notify", "to": "coordinator", "topic": "", "reply_to": "", "kind": "msg",
                 "body": "Picker and hive are committed. Waiting on the Studio run and a look on a screen."],
            ]
        }

        private static func reply(_ object: [[String: Any]]) -> SSHExecResult? {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            return SSHExecResult(stdout: data, stderr: Data(), exitStatus: 0, reachedEOF: true)
        }

        private static func lines(_ objects: [[String: Any]]) -> SSHExecResult? {
            let encoded = objects.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
            let data = encoded.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }
            return SSHExecResult(stdout: data, stderr: Data(), exitStatus: 0, reachedEOF: true)
        }
    }
#endif
