import Foundation
import Testing

@testable import Heeler

@Suite("Swarm board launch")
struct SwarmBoardCommandTests {
    @Test func theExecLineIsOneShellProgramInOnePairOfQuotes() {
        let line = SwarmBoardCommand.execLine
        #expect(line.hasPrefix("/bin/sh -c '"))
        #expect(line.hasSuffix("'"))
        #expect(!line.contains("\n"))
        // A quote inside would end the program early on the Host.
        #expect(line.filter { $0 == "'" }.count == 2)
    }

    @Test func itFindsTheCLIOnPATHThenInLocalBinAndSaysSoWhenItIsAbsent() {
        let line = SwarmBoardCommand.execLine
        #expect(line.contains(HerdrHostPath.pathExport))
        let onPath = line.range(of: "command -v swarm")
        let local = line.range(of: "$HOME/.local/bin/swarm")
        let missing = line.range(of: "swarm is not installed on this Host")
        #expect(onPath != nil && local != nil && missing != nil)
        if let onPath, let local, let missing {
            #expect(onPath.lowerBound < local.lowerBound)
            #expect(local.lowerBound < missing.lowerBound)
        }
        #expect(line.contains("exit 127"))
    }

    @Test func theHandshakeIsPrintedLastBeforeTheBoardTakesOverSoOnlyItsOutputShows() {
        let line = SwarmBoardCommand.execLine
        let handshake = line.range(of: "printf \"\(AttachBootstrapHandshake.markerPrintfFormat)\"")
        let run = line.range(of: "exec \"$swarm\" board --bell")
        #expect(handshake != nil && run != nil)
        if let handshake, let run { #expect(handshake.upperBound <= run.lowerBound) }
        // The not-installed message comes before the handshake, so it is the startup
        // diagnostic the attach hands back when the channel ends.
        if let missing = line.range(of: "swarm is not installed"), let handshake {
            #expect(missing.upperBound <= handshake.lowerBound)
        }
    }

    @Test func theBoardIsAskedToRingTheBellAndToUseColor() {
        let line = SwarmBoardCommand.execLine
        #expect(line.contains("board --bell"))
        #expect(line.contains("COLORTERM=truecolor"))
    }

    @Test func theAttachTargetForItHasItsOwnKeyAndNeverMeetsAPane() {
        #expect(TerminalAttachTarget.swarmBoard.identifier == "swarm-board")
        #expect(TerminalAttachTarget.swarmBoard != .agentPane("swarm-board"))
        #expect(TerminalAttachTarget.swarmBoard != .terminal("swarm-board"))
    }
}
