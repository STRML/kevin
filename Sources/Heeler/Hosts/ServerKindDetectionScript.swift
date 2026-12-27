import Foundation

/// The one script that detects a Host's Server Kind (ADR 0031), and how to read
/// what it prints. Pure, like the locator it wraps: a caller runs the script in
/// one bounded exec.
///
/// `herdrRead` runs first, in a subshell of its own, so its PATH never reaches
/// the locator. The tmux probe follows, in another, through the login shell
/// (ADR 0044), and the Rex probe in a third, which only tests files (ADR 0049).
/// No part starts a server.
enum ServerKindDetectionScript {
    /// What one run printed, before anyone decides what it means.
    struct Output: Equatable, Sendable {
        let herdrStatus: Int32
        let herdrOutput: Data
        /// Nil when hc refuses the session's name, so no locator ran.
        let location: HerdrCoreLocator.Location?
        /// Nil on native Windows, where no probe runs, and when the probe's part
        /// did not read, which says nothing of the other two.
        var tmux: TmuxProbe.Report?
        /// Nil when the Rex part did not read. On native Windows it is the
        /// pipe probe's report.
        var rex: RexProbe.Report?
        var cmux: ServerKindDetection.CmuxFinding = .absent
    }

    static func script(session: String, nonce: String, herdrRead: String) -> Data {
        var script = Data(
            """
            printf '\\n%s herdr-tui begin\\n' '\(nonce)'
            (
            \(herdrRead)
            ) </dev/null 2>/dev/null
            printf '\\n%s herdr-tui status %s\\n' '\(nonce)' "$?"
            (
            \(TmuxProbe.script(.sockets, nonce: nonce))
            )

            """.utf8)
        script.append(Data(cmuxPart(nonce: nonce).utf8))
        script.append(Data(RexProbe.script(nonce: nonce).utf8))
        if let locator = try? HerdrCoreLocator.script(session: session, nonce: nonce) {
            script.append(locator)
        } else {
            script.append(Data("exit 0\n".utf8))
        }
        return script
    }

    /// Asks a Mac that has classic cmux or cmux-next (v2) whether its socket answers.
    static func cmuxPart(nonce: String) -> String {
        """
        if [ "$(uname -s)" = Darwin ] && {
          [ -S "${CMUX_SOCKET_PATH:-$HOME/.local/state/cmux/cmux.sock}" ] \
          || [ -S "$HOME/Library/Application Support/cmux/cmux.sock" ] \
          || [ -S "${CMUX_NEXT_SOCKET_PATH:-$HOME/.local/state/cmux-next/cmux.sock}" ] \
          || [ -S "${CMUX_TUI_SOCKET:-}" ] \
          || [ -S "${CMUX_MUX_SOCKET:-}" ] \
          || ls "$HOME/.local/state/cmux-next/"*.sock >/dev/null 2>&1 \
          || ls "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /tmp)/cmux-tui-$(id -u)/"*.sock >/dev/null 2>&1 \
          || ls "/tmp/cmux-tui-$(id -u)/"*.sock >/dev/null 2>&1 \
          || [ -d /Applications/cmux.app ] || [ -d "$HOME/Applications/cmux.app" ] \
          || [ -d "/Applications/cmux NIGHTLY.app" ] || [ -d "$HOME/Applications/cmux NIGHTLY.app" ] \
          || [ -d "/Applications/cmux NEXT.app" ] || [ -d "$HOME/Applications/cmux NEXT.app" ] \
          || [ -d "/Applications/cmux NEXT Stable.app" ] || [ -d "$HOME/Applications/cmux NEXT Stable.app" ] \
          || [ -d "/Applications/cmux DEV.app" ] || [ -d "$HOME/Applications/cmux DEV.app" ];
        }; then
        printf '\\n%s cmux begin\\n' '\(nonce)'
        (
        \(CmuxProbe.script())
        ) </dev/null | sed -n '/^{"t":"connected",/p; /^{"t":"unavailable",/p'
        printf '\\n%s cmux end\\n' '\(nonce)'
        fi

        """
    }

    /// The same two parts for a native Windows Host, in one PowerShell, printing the
    /// same lines. `herdr session list` only looks there too.
    static func windowsCommand(session: String, nonce: String) -> String {
        var script = HerdrCoreLocator.windowsPrelude + "\n" + """
            say ''
            say \(PowerShellCommand.literal("\(nonce) herdr-tui begin"))
            $c = 127
            if (Get-Command herdr.exe -ErrorAction SilentlyContinue) {
                $o = & herdr.exe session list --json 2>$null
                $c = $LASTEXITCODE
                if ($o) { say ($o -join "`n") }
            }
            say ''
            say (\(PowerShellCommand.literal("\(nonce) herdr-tui status ")) + $c)
            """
        if let locator = try? HerdrCoreLocator.windowsLocatorBody(session: session, nonce: nonce) {
            script += "\n" + locator
        }
        script += "\n" + RexProbe.windowsBody(nonce: nonce)
        return PowerShellCommand.encoded(script + "\nexit 0")
    }

    /// A read that lacks either part was cut short. Whatever the user's shell
    /// printed around the markers is ignored, in any encoding.
    static func parse(
        stdout: Data, session: String, nonce: String, platform: HostPlatform = .posix
    ) throws -> Output {
        let lines = stdout.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        let statusPrefix = Data("\(nonce) herdr-tui status ".utf8)
        guard let begin = lines.firstIndex(where: { $0.elementsEqual("\(nonce) herdr-tui begin".utf8) }),
            let statusLine = lines.lastIndex(where: { $0.starts(with: statusPrefix) }), begin < statusLine,
            let status = Int32(String(decoding: lines[statusLine].dropFirst(statusPrefix.count), as: UTF8.self))
        else { throw HerdrCoreLocator.MalformedOutput() }
        let ranLocator =
            platform == .nativeWindows
            ? HerdrCoreSessionName.windowsRefusal(session) == nil : HerdrCoreSessionName.isValid(session)
        let location =
            ranLocator
            ? try HerdrCoreLocator.parse(stdout: stdout, nonce: nonce) : nil
        return Output(
            herdrStatus: status,
            herdrOutput: Data(lines[(begin + 1)..<statusLine].joined(separator: [UInt8(ascii: "\n")])),
            location: location,
            tmux: platform == .nativeWindows ? nil : try? TmuxProbe.parse(stdout: stdout, nonce: nonce),
            rex: try? RexProbe.parse(stdout: stdout, nonce: nonce),
            cmux: cmuxFinding(lines: lines, nonce: nonce))
    }

    private static func cmuxFinding(lines: [Data.SubSequence], nonce: String) -> ServerKindDetection.CmuxFinding {
        guard let start = lines.lastIndex(where: { $0.elementsEqual("\(nonce) cmux begin".utf8) }),
              let end = lines.lastIndex(where: { $0.elementsEqual("\(nonce) cmux end".utf8) }), start < end else { return .absent }
        var output = Data(lines[(start + 1)..<end].joined(separator: [UInt8(ascii: "\n")]))
        output.append(UInt8(ascii: "\n"))
        do {
            _ = try CmuxProbe.parse(stdout: output)
            return .running
        } catch CmuxFailure.unavailable(let failure) {
            if failure.reason == .notRunning { return .notRunning }
            return .unavailable(failure.message)
        } catch {
            return .unavailable(String(localized: "Could not read the cmux socket response."))
        }
    }
}
