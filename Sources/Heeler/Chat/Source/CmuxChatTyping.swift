import Foundation

struct CmuxChatHolder: Equatable, Sendable {
    let surfaceID: String
    let connectionID: UUID
    let pid: Int
    let program: ChatProgram
    let start: String
}

struct CmuxChatSnapshot: Sendable {
    let holder: CmuxChatHolder
    let screen: ANSIScreen
    let bracketedPaste: Bool
    let blocked: Bool
}

/// A size-less lease on one surface and connection. A write returns after its
/// acknowledgement. Losing an acknowledgement ends the operation on this lease.
struct CmuxChatAttach: Sendable {
    let read: @MainActor @Sendable () async throws -> CmuxChatSnapshot
    let write: @MainActor @Sendable (BlockedScreenIO.Typing) async throws -> Void
    let close: @MainActor @Sendable () async -> Void
}

@MainActor
final class CmuxChatTyping: CheckedChatTyping, CheckedComposerSend {
    private typealias Refusal = HerdrCoreChatTyping.Refusal
    private let open: @MainActor () async throws -> CmuxChatAttach
    private var writing = false
    private var screenHolder: CmuxChatHolder?
    private var holderChangedAtRead = false

    init(open: @escaping @MainActor () async throws -> CmuxChatAttach) {
        self.open = open
    }

    var blockedScreen: BlockedScreenIO {
        var io = BlockedScreenIO.unavailable
        io.readOpensAttach = true
        io.holdsDialogsWhileUnknown = true
        io.checksTrustWithStaleWorkingReport = true
        io.readScreen = { try await self.readScreen() }
        io.typeWhileShowing = { input, check in try await self.type(input, whileShowing: check) }
        return io
    }

    private func withAttach<T>(_ body: @MainActor (CmuxChatAttach) async throws -> T) async throws -> T {
        let attach = try await open()
        do {
            let result = try await body(attach)
            await attach.close()
            return result
        } catch {
            await attach.close()
            throw error
        }
    }

    func readScreen() async throws -> ANSIScreen {
        let sample = try await withAttach { try await $0.read() }
        holderChangedAtRead = screenHolder != nil && sample.holder != screenHolder
        screenHolder = sample.holder
        return sample.screen
    }

    func paste(_ text: String) async throws { try await type(.paste(text)) }
    func press(_ keys: [String]) async throws { try await type(.keys(keys)) }

    private func type(
        _ input: BlockedScreenIO.Typing,
        whileShowing check: (@Sendable (ANSIScreen) async -> Bool)? = nil
    ) async throws {
        guard !writing else { throw Refusal(message: Self.busy) }
        writing = true
        defer { writing = false }
        let expected = screenHolder
        let changed = holderChangedAtRead
        try await withAttach { attach in
            let sample = try await attach.read()
            if let check {
                guard !changed, sample.holder == expected, await check(sample.screen) else {
                    throw Refusal(message: BlockedCardStore.changedMessage)
                }
            }
            if case .paste(let text) = input, text.contains(where: \.isNewline), !sample.bracketedPaste {
                throw Refusal(message: ComposerRefusal.programNotAcceptingPaste.message)
            }
            try Task.checkCancellation()
            try await attach.write(input)
        }
    }

    func send(
        _ text: String, route: ComposerRoute, attach: AgentAttachStore?, verifying: ComposerWriteVerification? = nil
    ) async -> CheckedSendOutcome {
        guard !writing else { return .refused(.inputNotReady(Self.busy)) }
        writing = true
        defer { writing = false }
        let expected = route == .chat ? screenHolder : nil
        do {
            return try await withAttach { lease in
                if let refusal = await verifying?.refusal() { return .refused(refusal) }
                let before = try await lease.read()
                if let expected, expected != before.holder { return .refused(.inputNotReady(Self.agentChanged)) }
                guard !before.blocked else { return .refused(.agentBlocked) }
                guard before.bracketedPaste else { return .refused(.programNotAcceptingPaste) }
                try Task.checkCancellation()
                do {
                    try await lease.write(.paste(text))
                } catch is TerminalAttachInputError {
                    return .failed(Self.disconnected)
                } catch {
                    return .outcomeUnknown
                }
                if let refusal = await verifying?.refusal(staged: text) { return .refused(refusal) }
                guard let after = try? await lease.read(), after.holder == before.holder,
                      !after.blocked, after.bracketedPaste, !Task.isCancelled else {
                    return .refused(.notSubmitted(Self.pastedOnly))
                }
                do {
                    try await lease.write(.keys(["enter"]))
                    return .submitted
                } catch is TerminalAttachInputError {
                    return .refused(.notSubmitted(Self.pastedOnly))
                } catch {
                    return .outcomeUnknown
                }
            }
        } catch {
            return .failed(Self.disconnected)
        }
    }

    private static let busy = String(localized: "Another input is still being sent to this terminal.")
    private static let agentChanged = String(localized: "The foreground Agent changed. Reopen Chat before sending.")
    private static let disconnected = String(localized: "The cmux terminal is unavailable. Check the connection and try again.")
    private static let pastedOnly = String(localized: "The draft was pasted. Check the terminal before pressing Enter.")
}
