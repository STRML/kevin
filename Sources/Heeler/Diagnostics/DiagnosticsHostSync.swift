import Foundation

/// Copies the diagnostics a Host has not been sent to that Mac, over the connection it
/// already has, so a crash can be read there without pulling it off the phone.
@MainActor
final class DiagnosticsHostSync {
    static let folderPath = ["Library", "Logs", "Kevin", "diagnostics"]
    /// A file macOS has and no other system does.
    static let macMarker = "/System/Library/CoreServices/SystemVersion.plist"

    enum Outcome: Equatable {
        case nothingPending
        case notAMac
        /// The Host's system could not be told yet.
        case unknownPlatform
        /// How many went across, and whether the rest still wait on a failure.
        case sent(Int, failed: Bool)

        var needsRetry: Bool {
            if case .sent(_, failed: true) = self { return true }
            return false
        }
    }

    /// What a Host was when it was set aside: asked again when either changes.
    private struct Evidence: Equatable {
        let generation: UInt64
        let kernel: String?
    }

    private enum Destination {
        case folder(String)
        case skip(Outcome)
    }

    private let store: DiagnosticsStore
    private var inFlight: Set<String> = []
    private var setAside: [String: Evidence] = [:]

    init(store: DiagnosticsStore) {
        self.store = store
    }

    /// Whether to try this Host now: it has reports it has not been sent, no copy is running,
    /// and it was not set aside as a non-Mac on this connection with this much known of it.
    func shouldAttempt(hostKey: String, generation: UInt64, kernel: String?) -> Bool {
        !inFlight.contains(hostKey)
            && setAside[hostKey] != Evidence(generation: generation, kernel: kernel)
            && !store.pending(for: hostKey).isEmpty
    }

    /// Writes each pending report to `~/Library/Logs/Kevin/diagnostics/` once, and goes on until
    /// nothing is pending, so a report that lands during the copy is not left for a reconnect.
    /// `kernel` reads what the Host's connection has reported so far. With none, the Host is asked for a
    /// file only macOS has, and one that cannot say is left alone, unless a kernel arrived while it was
    /// being asked. A failure stops the copy and leaves the rest pending.
    @discardableResult
    func copyPending(
        hostKey: String, generation: UInt64, kernel: @MainActor () -> String?, services: any HostServices
    ) async -> Outcome {
        guard inFlight.insert(hostKey).inserted else { return .sent(0, failed: false) }
        defer { inFlight.remove(hostKey) }
        var folder: String?
        var sent = 0
        while true {
            let pending = store.pending(for: hostKey)
            if pending.isEmpty { return sent == 0 ? .nothingPending : .sent(sent, failed: false) }
            if folder == nil {
                let evidence = kernel()
                switch await destination(kernel: evidence, services: services) {
                case .folder(let path): folder = path
                case .skip(let outcome):
                    if outcome.needsRetry { return outcome }
                    if kernel() != evidence { continue }
                    setAside[hostKey] = Evidence(generation: generation, kernel: evidence)
                    return outcome
                }
            }
            guard let folder else { return .sent(sent, failed: true) }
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
        }
    }

    private func destination(kernel: String?, services: any HostServices) async -> Destination {
        do {
            switch try await isMac(kernel: kernel, services: services) {
            case .some(true): break
            case .some(false): return .skip(.notAMac)
            case .none: return .skip(.unknownPlatform)
            }
        } catch {
            return .skip(.sent(0, failed: true))
        }
        guard let home = try? await services.hostHomeDirectory() else { return .skip(.sent(0, failed: true)) }
        var folder = home
        do {
            for component in Self.folderPath {
                folder += "/\(component)"
                try await services.createHostFolder(path: folder)
            }
        } catch {
            return .skip(.sent(0, failed: true))
        }
        return .folder(folder)
    }

    /// Nil when the Host cannot say. A link that fails is not an answer, and throws.
    private func isMac(kernel: String?, services: any HostServices) async throws -> Bool? {
        if let kernel { return kernel == HerdrCoreLocator.macOSKernel }
        do {
            return try await services.fileStatus(atPath: Self.macMarker) != nil
        } catch TransportError.hostFeatureUnavailable {
            return nil
        }
    }
}
