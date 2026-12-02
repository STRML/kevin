import Foundation
import Testing

@testable import Heeler

@Suite("Swarm board launch")
struct SwarmBoardCommandTests {
    private static let launch = SwarmBoardLaunch(source: .live(room: "room"), mode: .board)!

    @Test func theExecLineIsOneShellProgramInOnePairOfQuotes() {
        let line = SwarmBoardCommand.execLine(for: Self.launch)
        #expect(line.hasPrefix("/bin/sh -c '"))
        #expect(line.hasSuffix("'"))
        #expect(!line.contains("\n"))
        // A quote inside would end the program early on the Host.
        #expect(line.filter { $0 == "'" }.count == 2)
    }

    @Test func itFindsTheCLIOnPATHThenInLocalBinAndSaysSoWhenItIsAbsent() {
        let line = SwarmBoardCommand.execLine(for: Self.launch)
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
        let line = SwarmBoardCommand.execLine(for: Self.launch)
        let handshake = line.range(of: "printf \"\(AttachBootstrapHandshake.markerPrintfFormat)\"")
        let run = line.range(of: "exec \"$swarm\" --room=room board --bell")
        #expect(handshake != nil && run != nil)
        if let handshake, let run { #expect(handshake.upperBound <= run.lowerBound) }
        // The not-installed message comes before the handshake, so it is the startup
        // diagnostic the attach hands back when the channel ends.
        if let missing = line.range(of: "swarm is not installed"), let handshake {
            #expect(missing.upperBound <= handshake.lowerBound)
        }
    }

    @Test func theBoardIsAskedToRingTheBellAndToUseColor() {
        let line = SwarmBoardCommand.execLine(for: Self.launch)
        #expect(line.contains("board --bell"))
        #expect(line.contains("COLORTERM=truecolor"))
    }

    @Test func theAttachTargetForItHasItsOwnKeyAndNeverMeetsAPane() {
        let target = TerminalAttachTarget.swarmBoard(Self.launch)
        #expect(target.identifier.hasPrefix("swarm-board"))
        #expect(target != .agentPane(target.identifier))
        #expect(target != .terminal(target.identifier))
    }

    @Test func eachRoomAndModeIsItsOwnAttachTargetSoOneCannotBlockAnother() {
        let hive = SwarmBoardLaunch(source: .live(room: "room"), mode: .hive)!
        #expect(TerminalAttachTarget.swarmBoard(hive) != .swarmBoard(Self.launch))
        #expect(TerminalAttachTarget.swarmBoard(hive).identifier != TerminalAttachTarget.swarmBoard(Self.launch).identifier)
    }

    @Test func eachModeAndRoomKindRunsTheSubcommandThatShowsIt() {
        func arguments(_ source: SwarmRoomSource, _ mode: SwarmViewMode) -> String? {
            SwarmBoardLaunch(source: source, mode: mode)?.arguments
        }
        #expect(arguments(.live(room: "heeler-cmux"), .hive) == "--room=heeler-cmux view hive --bell")
        #expect(arguments(.live(room: "heeler-cmux"), .cards) == "--room=heeler-cmux view cards --bell")
        #expect(arguments(.live(room: "heeler-cmux"), .board) == "--room=heeler-cmux board --bell")
        #expect(arguments(.archived(id: "widget-api:1796172779692"), .hive)
            == "view hive --archive=widget-api:1796172779692 --bell")
        #expect(arguments(.archived(id: "widget-api:1796172779692"), .board)
            == "board --archive=widget-api:1796172779692 --bell")
    }

    @Test func aLaunchNeedsNamesThatHoldNothingTheShellWouldReadAndTheLineKeepsItsTwoQuotes() {
        #expect(SwarmBoardLaunch(source: .live(room: "a b"), mode: .hive) == nil)
        #expect(SwarmBoardLaunch(source: .live(room: "a'b"), mode: .hive) == nil)
        #expect(SwarmBoardLaunch(source: .live(room: ".."), mode: .hive) == nil)
        #expect(SwarmBoardLaunch(source: .live(room: ""), mode: .hive) == nil)
        #expect(SwarmBoardLaunch(source: .archived(id: "room"), mode: .hive) == nil)
        #expect(SwarmBoardLaunch(source: .archived(id: "room:12x"), mode: .hive) == nil)
        #expect(SwarmBoardLaunch(source: .archived(id: "room:1:2"), mode: .hive) == nil)
        let line = SwarmBoardCommand.execLine(for: SwarmBoardLaunch(source: .archived(id: "r.o-o_m:1"), mode: .cards)!)
        #expect(line.filter { $0 == "'" }.count == 2)
    }
}
