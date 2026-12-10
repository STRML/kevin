import Testing

@testable import Heeler

@Suite("Terminal title glyphs")
struct TerminalTitleGlyphsTests {
    @Test(arguments: [
        ("◑ lockscreen-agent-live-activity", "lockscreen-agent-live-activity"),
        ("⠋ tail the build logs", "tail the build logs"),
        ("✳ Thinking about the diff", "Thinking about the diff"),
        ("● ◑ doubled glyphs", "doubled glyphs"),
        ("  leading whitespace", "leading whitespace"),
        ("refactor transport queue", "refactor transport queue"),
        ("锁屏显示 agent 状态", "锁屏显示 agent 状态"),
        ("◑", ""),
        ("π ⠇ ⚛️ ULTRA: Port DSpark decode op", "π ⚛️ ULTRA: Port DSpark decode op"),
        ("π-work ⠹ build pipeline", "π-work build pipeline"),
        ("π 🐝 AERON: Check bridge listener", "π 🐝 AERON: Check bridge listener"),
        ("π > 💾 CACHE: prompt-cache", "π > 💾 CACHE: prompt-cache"),
        ("OC | ⠋ Investigate race", "OC | Investigate race"),
        ("⠋ OC | Investigate race", "OC | Investigate race"),
        ("◇ Ready", "Ready"),
        ("✦ Thinking", "Thinking"),
        ("◴ Running tests", "Running tests"),
        ("· Idle prompt", "Idle prompt"),
        ("✋ Needs input", "✋ Needs input"),
    ])
    func stripsLeadingStatusGlyphs(_ input: String, _ expected: String) {
        #expect(TerminalTitleGlyphs.strip(input) == expected)
    }

    @Test func keepsGlyphsAfterRealText() {
        #expect(TerminalTitleGlyphs.strip("build ◑ done") == "build ◑ done")
        #expect(TerminalTitleGlyphs.strip("build ⠇ done") == "build ⠇ done")
        #expect(TerminalTitleGlyphs.strip("·not-separated") == "·not-separated")
    }

    @Test(arguments: [
        ("π ⠇ ⚛️ ULTRA: Port DSpark", true),
        ("π-work ⠹ build", true),
        ("OC | ⠋ task", true),
        ("⠋ working", true),
        ("✦ gemini working", true),
        ("◐ claude working", true),
        ("◴ codex working", true),
        ("✳ claude spark", true),
        ("◇ gemini idle", false),
        ("○ idle", false),
        ("● done", false),
        ("· idle", false),
        ("π 🐝 AERON: Check bridge", false),
        ("build ⠇ done", false),
        ("plain title", false),
    ])
    func detectsActiveSpinnersWithoutFalsePositives(_ input: String, _ expected: Bool) {
        #expect(TerminalTitleGlyphs.hasSpinner(input) == expected)
    }
}
