import Foundation
import Testing

@testable import Heeler

@Suite struct CmuxWireProbeTests {
    private func output(_ names: [String]) throws -> Data {
        var data = Data()
        for name in names {
            data.append(try CmuxWireVectors.data(name))
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    @Test func theProbeIsTheProgramAskedOnce() {
        #expect(CmuxProbe.script() == CmuxHostLoop.script(.probe, client: "probe"))
    }

    @Test func aCmuxThatAnswersReportsItsSocketAndInventory() throws {
        let status = try CmuxProbe.parse(stdout: output(["connected", "inventory"]))
        #expect(status.socket == "/Users/example/.local/state/cmux/cmux.sock")
        #expect(status.inventory?.workspaces.count == 1)
    }

    @Test(arguments: [
        ("notRunning", CmuxUnavailable.Reason.notRunning),
        ("refused", .refused),
        ("pythonMissing", .pythonMissing),
    ])
    func anUnavailableCmuxSaysWhy(name: String, reason: CmuxUnavailable.Reason) throws {
        let stdout = try output([name])
        let failure = #expect(throws: CmuxFailure.self) { try CmuxProbe.parse(stdout: stdout) }
        guard case .unavailable(let unavailable) = failure else {
            Issue.record("\(String(describing: failure))")
            return
        }
        #expect(unavailable.reason == reason)
    }

    @Test func outputWithoutAnAnswerIsMalformed() {
        let failure = #expect(throws: CmuxFailure.self) { try CmuxProbe.parse(stdout: Data("oops\n".utf8)) }
        #expect(failure == .malformedResponse)
    }
}
