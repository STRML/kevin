import Foundation

/// Normalizes developer, terminal, and Kevin-specific vocabulary before text is
/// handed to TTS (Kokoro CoreML, Studio TTS, or Apple Speech) so acronyms and
/// tool names are spoken naturally (for example `omp` -> "O M P", `cmux` -> "C mux")
/// without mutating the visible chat transcript.
enum CoordinatorSpeechPronunciation {
    private struct Rule {
        let regex: NSRegularExpression
        let replacement: String
    }

    /// Compiled once for zero-allocation hot-path normalization per spoken sentence.
    private static let rules: [Rule] = {
        let pairs: [(pattern: String, replacement: String, caseSensitive: Bool)] = [
            // Expand hyphenated harness aliases first so `agy-sigint` -> `agy sigint` -> `A G Y sigint`.
            (#"\b(claude|codex|agy|omp)-([a-zA-Z0-9]+)\b"#, "$1 $2", false),
            (#"(?<![A-Za-z0-9])#([0-9]+)\b"#, "number $1", false),

            // Compound acronyms & slash pairs first
            (#"\bCI/CD\b"#, "C I C D", false),
            (#"\bUI/UX\b"#, "U I U X", false),
            (#"\bI/O\b"#, "I O", false),
            (#"\bR/W\b"#, "read write", false),
            (#"\bPRs\b"#, "P R's", false),
            (#"\bPR\b"#, "P R", true),
            (#"\bAPIs\b"#, "A P I's", false),
            (#"\bAPI\b"#, "A P I", false),
            (#"\bLLMs\b"#, "L L M's", false),
            (#"\bLLM\b"#, "L L M", false),
            (#"\bGPUs\b"#, "G P U's", false),
            (#"\bGPU\b"#, "G P U", false),
            (#"\bCPUs\b"#, "C P U's", false),
            (#"\bCPU\b"#, "C P U", false),
            (#"\bURLs\b"#, "U R L's", false),
            (#"\bURL\b"#, "U R L", false),
            (#"\bPIDs\b"#, "P I D's", false),
            (#"\bPID\b"#, "P I D", false),
            (#"\bSHAs\b"#, "shahs", false),
            (#"\bSHA\b"#, "shah", false),

            // Harnesses, multiplexers, and Kevin ecosystem
            (#"\bomp\b"#, "O M P", false),
            (#"\bcmux\b"#, "C mux", false),
            (#"\btmux\b"#, "T mux", false),
            (#"\bherdr\b"#, "herder", false),
            (#"\bagy\b"#, "A G Y", false),
            (#"\bthebees\b"#, "the bees", false),
            (#"\bmlx\b"#, "M L X", false),
            (#"\bCoreML\b"#, "Core M L", false),
            (#"\bTestFlight\b"#, "Test Flight", false),
            (#"\bBitMEX\b"#, "Bit Mex", false),
            (#"\bAeron\b"#, "air-on", false),
            (#"\bGitHub\b"#, "Git Hub", false),
            (#"\bKokoro\b"#, "koh-koh-roh", false),

            // Protocols, voice, and systems terms
            (#"\bSSH\b"#, "S S H", false),
            (#"\bCLI\b"#, "C L I", false),
            (#"\bRPC\b"#, "R P C", false),
            (#"\bMCP\b"#, "M C P", false),
            (#"\bTTS\b"#, "T T S", false),
            (#"\bSTT\b"#, "S T T", false),
            (#"\bVAD\b"#, "V A D", false),
            (#"\bHFP\b"#, "H F P", false),
            (#"\bA2DP\b"#, "A 2 D P", false),
            (#"\bAEC\b"#, "A E C", true),
            (#"\bHTTP\b"#, "H T T P", false),
            (#"\bHTTPS\b"#, "H T T P S", false),
            (#"\bNDJSON\b"#, "N D jay-son", false),
            (#"\bJSON\b"#, "jay-son", false),
            (#"\bYAML\b"#, "yammel", false),
            (#"\bYML\b"#, "yammel", false),
            (#"\bTOML\b"#, "tommel", false),
            (#"\bSQLite\b"#, "sequel lite", false),
            (#"\bSQL\b"#, "sequel", false),
            (#"\bFTS5\b"#, "F T S 5", false),
            (#"\bFTS\b"#, "F T S", false),
            (#"\bUUID\b"#, "U U I D", false),
            (#"\bJWT\b"#, "J W T", false),
            (#"\bOAuth\b"#, "O Auth", false),
            (#"\bEOF\b"#, "E O F", false),
            (#"\bTTY\b"#, "T T Y", false),
            (#"\bPTY\b"#, "P T Y", false),
            (#"\bCWD\b"#, "working directory", false),
            (#"\bCI\b"#, "C I", true),
            (#"\bCD\b"#, "C D", true),
            (#"\bUI\b"#, "U I", true),
            (#"\bUX\b"#, "U X", true),
            (#"\bQA\b"#, "Q A", true),
            (#"\bOS\b"#, "O S", true),
            (#"\biOS\b"#, "I O S", false),
            (#"\bmacOS\b"#, "mac O S", false),
            (#"\biPadOS\b"#, "iPad O S", false),
            (#"\bIPA\b"#, "I P A", true),
            (#"\bXCFramework\b"#, "X C framework", false),
            (#"\bxcodeproj\b"#, "X code project", false),
            (#"\bkubectl\b"#, "kube control", false),
            (#"\bnvim\b"#, "neo vim", false),
            (#"\bzsh\b"#, "Z shell", false),
        ]

        return pairs.compactMap { entry in
            let options: NSRegularExpression.Options = entry.caseSensitive ? [] : [.caseInsensitive]
            guard let regex = try? NSRegularExpression(pattern: entry.pattern, options: options) else {
                return nil
            }
            return Rule(regex: regex, replacement: entry.replacement)
        }
    }()

    /// Rewrites developer jargon and acronyms into speakable phonetic forms.
    /// Safe to run on every sentence sent to TTS; leaves ordinary prose untouched.
    static func normalizeForSpeech(_ text: String) -> String {
        let trimmed = stripScreenOnlyMarkdown(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        var output = trimmed
        // Strip inline markdown ticks so TTS reads identifiers cleanly.
        output = output.replacingOccurrences(of: "`", with: "")
        for rule in rules {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = rule.regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: rule.replacement)
        }
        return output
    }

    /// Drops lines that only make sense on screen (fenced code, Markdown tables,
    /// unified diff headers) in one linear pass. An unclosed fence hides the rest of the text.
    static func stripScreenOnlyMarkdown(_ text: String) -> String {
        var kept: [Substring] = []
        var insideFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let marker = fenceMarker(trimmedLine) {
                if !trimmedLine.dropFirst(marker.count).contains(marker) {
                    insideFence.toggle()
                }
                continue
            }
            if insideFence || isTableLine(trimmedLine) || isDiffHeaderLine(trimmedLine) { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    private static func fenceMarker(_ line: String) -> String? {
        ["```", "~~~"].first { line.hasPrefix($0) }
    }

    private static func isTableLine(_ line: String) -> Bool {
        if line.hasPrefix("|") { return true }
        let separatorCharacters: Set<Character> = ["|", ":", "-", " "]
        return line.contains("|") && line.contains("---") && line.allSatisfy(separatorCharacters.contains)
    }

    private static let diffHeaderPrefixes = ["@@", "diff --git ", "+++ ", "--- "]

    private static func isDiffHeaderLine(_ line: String) -> Bool {
        diffHeaderPrefixes.contains { line.hasPrefix($0) }
    }
}
