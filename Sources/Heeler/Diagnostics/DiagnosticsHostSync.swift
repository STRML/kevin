import Foundation

/// Copies the diagnostics a Host has not been sent to that Mac, over the connection it
/// already has, so a crash can be read there without pulling it off the phone.
@MainActor
final class DiagnosticsHostSync {
    static let folderPath = ["Library", "Logs", "Kevin", "diagnostics"]

    private let store: DiagnosticsStore
    private var inFlight: Set<String> = []

    init(store: DiagnosticsStore) {
        self.store = store
    }

    /// Whether the Host has anything left to be sent.
    func hasPending(for hostKey: String) -> Bool {
        !store.pending(for: hostKey).isEmpty
    }

    /// Writes each pending report to `~/Library/Logs/Kevin/diagnostics/` once, and returns how many
    /// it has now sent. A Host that is not a Mac gets nothing. A failure leaves the rest for the next try.
    @discardableResult
    func copyPending(hostKey: String, services: any HostServices) async -> Int {
        guard inFlight.insert(hostKey).inserted else { return 0 }
        defer { inFlight.remove(hostKey) }
        let pending = store.pending(for: hostKey)
        guard !pending.isEmpty,
            let home = try? await services.hostHomeDirectory(), home.hasPrefix("/Users/")
        else { return 0 }
        var folder = home
        do {
            for component in Self.folderPath {
                folder += "/\(component)"
                try await services.createHostFolder(path: folder)
            }
        } catch {
            return 0
        }
        var sent = 0
        for report in pending {
            do {
                try await services.replaceHostTextFile(
                    path: "\(folder)/\(report.hostFileName)", expected: nil, contents: report.file)
            } catch HostTextFileError.changedSinceRead {
            } catch {
                return sent
            }
            store.markCopied(report, to: hostKey)
            sent += 1
        }
        return sent
    }
}
