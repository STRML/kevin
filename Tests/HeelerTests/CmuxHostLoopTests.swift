import Foundation
import Testing

@testable import Heeler

@Suite struct CmuxHostLoopTests {
    private func lines(_ names: [String]) throws -> Data {
        var data = Data()
        for name in names {
            data.append(try CmuxWireVectors.data(name))
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    @Test func readsEventsFromPiecesOfAnySize() throws {
        let output = try lines(["connected", "inventory", "grid", "alive"])
        for size in [1, 7, 64, output.count] {
            var reader = CmuxHostLoop.Reader()
            var events: [CmuxEvent] = []
            var offset = 0
            while offset < output.count {
                let end = min(offset + size, output.count)
                events += reader.read(output.subdata(in: offset..<end))
                offset = end
            }
            #expect(events.count == 4, "\(size)")
            #expect(events.last == .alive)
        }
    }

    @Test func keepsTheLatestReadingOfTheHostsClock() throws {
        var reader = CmuxHostLoop.Reader()
        #expect(reader.takeHostTime() == nil)
        _ = reader.read(try lines(["connected", "alive", "inventory"]))
        #expect(reader.takeHostTime() == 500.25)
        #expect(reader.takeHostTime() == nil)
    }

    @Test func skipsWhatAShellPrintsAroundTheEvents() throws {
        var reader = CmuxHostLoop.Reader()
        var output = Data("motd\n".utf8)
        output.append(try lines(["alive"]))
        #expect(reader.read(output) == [.alive])
    }

    @Test func dropsALineTooLongToBeAnEventAndReadsOn() throws {
        var reader = CmuxHostLoop.Reader()
        #expect(reader.read(Data(repeating: UInt8(ascii: "x"), count: CmuxHostLoop.Reader.lineLimit + 1)).isEmpty)
        #expect(reader.read(Data(#"{"t":"alive"}"#.utf8 + [10])).isEmpty)
        #expect(reader.read(try lines(["alive"])) == [.alive])
    }

    @Test func theScriptHandsItsInputToPython() {
        let script = CmuxHostLoop.script(.loop, client: "phone")
        #expect(script.hasPrefix("{\n"))
        #expect(script.hasSuffix("loop 'phone'\n}\n"))
        #expect(script.contains("exec \"$p\" -I -u -c '"))
        #expect(CmuxHostLoop.script(.probe, client: "p").hasSuffix("probe 'p'\n}\n"))
    }

    @Test func theSystemPythonRunsOnlyWithTheDeveloperTools() {
        let script = CmuxHostLoop.script(.loop, client: "phone")
        #expect(script.contains("/usr/bin/xcode-select -p"))
        #expect(!CmuxHostLoop.otherPythons.contains(CmuxHostLoop.systemPython))
    }

    @Test func theProgramNeverWritesASettingOrAStickyViewport() {
        let program = CmuxHostLoop.program
        #expect(!program.contains("socketControlMode"))
        #expect(!program.contains("defaults write"))
        #expect(!program.contains("settings."))
    }

    @Test func theProgramPromotesHelperWorkingStatusWhenCmuxReportsNoneOrIdle() {
        let program = CmuxHostLoop.program
        #expect(program.contains("def is_cmux_attention_state(state):"))
        #expect(program.contains(#"elif (helper_status == "working""#))
    }
}
