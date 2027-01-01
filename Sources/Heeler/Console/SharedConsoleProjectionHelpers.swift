import Foundation

extension HostProcessReader.Variable? {
    /// The Agent's setting of a variable, nil when unset. A harness config
    /// edit cannot proceed on an environment it could not read.
    func requiredForConfigEdit() throws -> String? {
        switch self {
        case .value(let value): value
        case .unset: nil
        case .unavailable, nil: throw HarnessConfigEditError.agentEnvironmentUnavailable
        }
    }
}

/// A link lost while the checkout is read has ended nothing yet, which is what
/// the user needs to hear rather than the transport's own words.
func beforeEndingWorktree<T>(
    isolation: isolated (any Actor)? = #isolation, _ read: () async throws -> T
) async throws -> T {
    do {
        return try await read()
    } catch let error as TransportError where error.isRetryable && error != .cancelled {
        throw WorktreeRemovalError.connectionFailedBeforeEnding
    }
}
