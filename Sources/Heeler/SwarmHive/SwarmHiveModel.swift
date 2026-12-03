import CoreGraphics
import Foundation

/// What a member is doing, as the swarm CLI's hive colors it.
enum SwarmHiveStatus: Sendable, Equatable {
    case working
    case blocked
    case waiting
    case gone
    case retired

    init(_ member: SwarmRoomMember) {
        if member.state == "retired" {
            self = .retired
        } else if !member.present {
            self = .gone
        } else if member.state == "blocked" {
            self = .blocked
        } else if member.state == "working" {
            self = .working
        } else {
            self = .waiting
        }
    }
}

struct SwarmHiveBee: Identifiable, Sendable, Equatable {
    let member: SwarmRoomMember
    let status: SwarmHiveStatus
    let isQueen: Bool
    var id: String { member.id }
}

struct SwarmHiveGroup: Identifiable, Sendable, Equatable {
    let title: String
    /// A track the coordinator named, rather than members grouped by role.
    let isTrack: Bool
    let bees: [SwarmHiveBee]
    var id: String { (isTrack ? "track:" : "role:") + title }
}

/// A room's members as the CLI's hive groups them: the coordinator as queen, then one cluster
/// for each track, then one for each role of the members who have no track. A retired member
/// stays only once verified.
struct SwarmHive: Sendable, Equatable {
    let queen: SwarmHiveBee?
    let groups: [SwarmHiveGroup]

    var isEmpty: Bool { queen == nil && groups.isEmpty }

    var bees: [SwarmHiveBee] { (queen.map { [$0] } ?? []) + groups.flatMap(\.bees) }

    func contains(_ member: String) -> Bool { bees.contains { $0.id == member } }

    init(members: [SwarmRoomMember]) {
        let shown = members.filter { $0.state != "retired" || $0.verified }
        let queenMember = shown.first { $0.role == "coordinator" }
        func bee(_ member: SwarmRoomMember) -> SwarmHiveBee {
            SwarmHiveBee(member: member, status: SwarmHiveStatus(member), isQueen: member.id == queenMember?.id)
        }
        queen = queenMember.map(bee)
        var tracked: [String: [SwarmHiveBee]] = [:]
        var roles: [String: [SwarmHiveBee]] = [:]
        for member in shown where member.id != queenMember?.id {
            if let track = member.track, !track.isEmpty {
                tracked[track, default: []].append(bee(member))
            } else {
                roles[member.role.flatMap { $0.isEmpty ? nil : $0 } ?? "guests", default: []].append(bee(member))
            }
        }
        groups = tracked.keys.sorted().map { SwarmHiveGroup(title: $0, isTrack: true, bees: tracked[$0] ?? []) }
            + roles.keys.sorted().map { SwarmHiveGroup(title: $0, isTrack: false, bees: roles[$0] ?? []) }
    }
}

/// Pointy-top hexagons in offset rows. The radius keeps every hexagon at least as wide and as
/// tall as a fingertip target.
struct SwarmHexGrid: Sendable, Equatable {
    static let fingertip: CGFloat = 44
    static let defaultRadius: CGFloat = 36

    let radius: CGFloat
    let columns: Int

    var hexWidth: CGFloat { radius * 3.0.squareRoot() }
    var hexHeight: CGFloat { radius * 2 }

    /// The most hexagons that fit across `width`, at least one. A radius too small to touch with a
    /// finger is raised to the smallest that is not.
    init(width: CGFloat, radius: CGFloat = SwarmHexGrid.defaultRadius) {
        let minimum = max(SwarmHexGrid.fingertip / 2, SwarmHexGrid.fingertip / 3.0.squareRoot())
        self.radius = max(radius, minimum)
        let pitch = self.radius * 3.0.squareRoot()
        columns = max(1, Int(((width - pitch / 2) / pitch).rounded(.down)))
    }

    func rows(for count: Int) -> Int { count == 0 ? 0 : (count + columns - 1) / columns }

    func size(for count: Int) -> CGSize {
        let rows = rows(for: count)
        guard rows > 0 else { return .zero }
        let across = min(count, columns)
        let offset: CGFloat = rows > 1 && count > columns ? hexWidth / 2 : 0
        return CGSize(width: CGFloat(across) * hexWidth + offset, height: CGFloat(rows - 1) * radius * 1.5 + hexHeight)
    }

    /// The center of the `index`th hexagon, from the top-left of `size(for:)`.
    func center(of index: Int) -> CGPoint {
        let row = index / columns
        let column = index % columns
        let shift = row.isMultiple(of: 2) ? 0 : hexWidth / 2
        return CGPoint(x: CGFloat(column) * hexWidth + shift + hexWidth / 2, y: CGFloat(row) * radius * 1.5 + radius)
    }
}
