import Foundation

/// What a probe of a cmux Host found.
struct CmuxStatus: Equatable, Sendable {
    /// The socket that answered.
    let socket: String
    var inventory: CmuxInventory?
}

/// The host loop's program asked once, in one bounded exec: whether cmux on the
/// Host answers, and what it lists. It changes nothing there.
enum CmuxProbe {
    /// A probe sizes nothing and retires no loop, so every caller shares a name.
    static func script() -> String {
        CmuxHostLoop.script(.probe, client: "probe")
    }

    static func parse(stdout: Data) throws -> CmuxStatus {
        var reader = CmuxHostLoop.Reader()
        var status: CmuxStatus?
        for event in reader.read(stdout) {
            switch event {
            case .connected(_, let socket):
                status = CmuxStatus(socket: socket)
            case .inventory(_, let inventory):
                status?.inventory = inventory
            case .unavailable(let unavailable):
                throw CmuxFailure.unavailable(unavailable)
            case .grid, .detached, .viewportLost, .result, .alive:
                continue
            }
        }
        guard let status else { throw CmuxFailure.malformedResponse }
        return status
    }
}
