import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("cmux Chat input")
struct CmuxChatTypingTests {
    private final class Pane {
        var connectionID = UUID()
        var pid = 42
        var connected = true
        var paint = "Allow this action?"
        var blocked = false
        var bracketed = true
        var afterWrite: (() -> Void)?
        var loseAnswer = false
        var writes: [String] = []
        var closes = 0

        func open() throws -> CmuxChatAttach {
            guard connected else { throw TransportError.cancelled }
            return CmuxChatAttach(
                read: {
                    guard self.connected else { throw TransportError.cancelled }
                    return CmuxChatSnapshot(
                        holder: CmuxChatHolder(surfaceID: "surface", connectionID: self.connectionID,
                                               pid: self.pid, program: .claude),
                        screen: ANSIScreenDecoder.decode(self.paint), bracketedPaste: self.bracketed, blocked: self.blocked)
                },
                write: { input in
                    switch input {
                    case .keys(let keys): self.writes += keys
                    case .paste(let text): self.writes.append(text)
                    }
                    self.afterWrite?()
                    if self.loseAnswer { throw TransportError.coreMutationOutcomeUnknown }
                },
                close: { self.closes += 1 })
        }
    }

    @Test func aSendPastesOnceAndSubmitsOnlyOnTheOriginalForegroundAndConnection() async throws {
        for change in ["none", "process", "connection", "disconnect", "blocked", "lost acknowledgement"] {
            let pane = Pane()
            let typing = CmuxChatTyping(open: { try pane.open() })
            pane.afterWrite = {
                switch change {
                case "process": pane.pid += 1
                case "connection": pane.connectionID = UUID()
                case "disconnect": pane.connected = false
                case "blocked": pane.blocked = true
                case "lost acknowledgement": pane.loseAnswer = true
                default: break
                }
            }
            let outcome = await typing.send("one\ntwo", route: .chat, attach: nil)
            #expect(pane.writes == (change == "none" ? ["one\ntwo", "enter"] : ["one\ntwo"]), "\(change)")
            #expect((outcome == .submitted) == (change == "none"), "\(change)")
            if change == "lost acknowledgement" { #expect(outcome == .outcomeUnknown) }
            #expect(pane.closes == 1)
            pane.afterWrite = nil
        }
    }

    @Test func disconnectedSendNeverReplaysOnReconnect() async {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        pane.connected = false
        guard case .failed = await typing.send("offline", route: .chat, attach: nil) else {
            Issue.record("A disconnected Send must return a visible failure")
            return
        }
        pane.connected = true
        #expect(await typing.send("online", route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == ["online", "enter"])
    }

    @Test func aCardAnswerRequiresTheSameDialogAndTheSameAgent() async throws {
        for change in ["none", "screen", "process", "connection"] {
            let pane = Pane()
            let typing = CmuxChatTyping(open: { try pane.open() })
            let card = typing.blockedScreen
            _ = try await card.readScreen()
            switch change {
            case "screen": pane.paint = "Another question"
            case "process": pane.pid += 1
            case "connection": pane.connectionID = UUID()
            default: break
            }
            do {
                try await card.type(.keys(["down", "enter"])) { screen in
                    screen.rows.first?.text == "Allow this action?"
                }
                #expect(change == "none")
            } catch {
                #expect(change != "none")
            }
            #expect(pane.writes == (change == "none" ? ["down", "enter"] : []))
        }
    }
}
