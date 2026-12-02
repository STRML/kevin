import Foundation

/// Copies the diagnostics a Host has not been sent to that Mac, over the connection it
/// already has, so a crash can be read there without pulling it off the phone.
@MainActor
final class DiagnosticsHostSync {
    static let folderPath = ["Library", "Logs", "Kevin", "diagnostics"]

    enum Outcome: Equatable {
        case nothingPending
        case notAMac
        /// How many went across, and whether the rest still wait on a failure.
        case sent(Int, failed: Bool)

        var needsRetry: Bool {
            if case .sent(_, failed: true) = self { return true }
            return false
        }
    }

    private let store: DiagnosticsStore
    private var inFlight: Set<String> = []
    private var notAMac: [String: UInt64] = [:]

    init(store: DiagnosticsStore) {
        self.store = store
    }

    /// Whether to try this Host now: it has reports it has not been sent, no copy is running,
    /// and it was not found to be something other than a Mac on this connection.
    func shouldAttempt(hostKey: String, generation: UInt64) -> Bool {
        !inFlight.contains(hostKey) && notAMac[hostKey] != generation && !store.pending(for: hostKey).isEmpty
    }

    /// Writes each pending report to `~/Library/Logs/Kevin/diagnostics/` once. `kernel` is what
    /// the Host's connection reported (`uname -s`); with none, a home under `/Users/` says a Mac.
    /// A failure stops the copy and leaves the rest pending for the next try.
    @discardableResult
    func copyPending(
        hostKey: String, generation: UInt64, kernel: String?, services: any HostServices
    ) async -> Outcome {
        guard inFlight.insert(hostKey).inserted else { return .sent(0, failed: false) }
        defer { inFlight.remove(hostKey) }
        let pending = store.pending(for: hostKey)
        guard !pending.isEmpty else { return .nothingPending }
        guard let home = try? await services.hostHomeDirectory() else { return .sent(0, failed: true) }
        guard Self.isMac(kernel: kernel, home: home) else {
            notAMac[hostKey] = generation
            return .notAMac
        }
        var folder = home
        do {
            for component in Self.folderPath {
                folder += "/\(component)"
                try await services.createHostFolder(path: folder)
            }
        } catch {
            return .sent(0, failed: true)
        }
        var sent = 0
        for report in pending {
            do {
                try await services.replaceHostTextFile(
                    path: "\(folder)/\(report.hostFileName)", expected: nil, contents: report.file)
            } catch HostTextFileError.changedSinceRead {
            } catch {
                return .sent(sent, failed: true)
            }
            store.markCopied(report, to: hostKey)
            sent += 1
        }
        return .sent(sent, failed: false)
    }

    static func isMac(kernel: String?, home: String) -> Bool {
        guard let kernel else { return home.hasPrefix("/Users/") }
        return kernel == HerdrCoreLocator.macOSKernel
    }
}
