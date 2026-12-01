import Foundation
import Network
import Testing

@testable import Heeler

/// Explicit opt-in only: the cmux Console over real SSH against a running cmux
/// DEV app. A disposable sshd on this Mac runs the host loop, and the app's
/// own transport and projection type into panes and size them. It never runs in
/// the HeelerTests target or in CI, and fails rather than skips when selected
/// without its configuration.
///
/// Each test creates one workspace named `heeler-spike-live-*`, acts only on
/// panes listed in it, and closes it. It calls cmux's socket directly for
/// `workspace.create`, `workspace.close`, `mobile.workspace.list`,
/// `mobile.terminal.replay` (a pane's size and who views it) and
/// `terminal.participant.disconnect` (the Mac's Disconnect). It refuses every
/// socket not named `cmux-debug*.sock`, the everyday cmux's among them.
///
/// The DEV window must be larger than 80x24, which the tests fit panes inside.
///
/// `HEELER_CMUX_LIVE_SOCKET` is the DEV app's socket and `HEELER_CMUX_LIVE_SSH`
/// the configuration `scripts/fixtures/cmux-ssh.py start` writes, whose header
/// has the commands.
@Suite("cmux over SSH to a DEV app", .serialized, .timeLimit(.minutes(5)))
@MainActor
struct CmuxLiveTests {
    @Test(arguments: [
        "/Users/someone/.local/state/cmux/cmux.sock", "/Users/someone/Library/Application Support/cmux/cmux.sock",
        "/tmp/cmux.sock", "/tmp/cmux-debug", "",
    ])
    func onlyADevAppsSocketIsAccepted(path: String) {
        #expect(Configuration.refusal(ofSocket: path) != nil)
    }

    @Test func listsAttachesAndTypesWhatTheProgramReads() async throws {
        try await withLab { lab in
            let console = try await lab.console()
            defer { console.end() }
            let listed = try #require(console.inventory?.workspaces.first(where: { $0.id == lab.workspace }))
            #expect(listed.title == lab.title)
            #expect(listed.terminals.map(\.id) == [lab.pane])
            let desktop = try await lab.desktopSize()

            let terminal = try await lab.attach(console, to: lab.pane)
            try await terminal.type("hello")
            try await terminal.type("\r")
            try await lab.bytes.expect("hello\r")
            try await terminal.type("\u{1B}")
            try await lab.bytes.expect("\u{1B}")
            try await terminal.type("\u{03}")
            try await lab.bytes.expect("\u{03}")
            for arrow in ["\u{1B}[A", "\u{1B}[B", "\u{1B}[C", "\u{1B}[D"] {
                try await terminal.type(arrow)
                try await lab.bytes.expect(arrow)
            }
            let paster = try #require(terminal.session.paster)
            paster.paste("one\ntwo")
            try await lab.bytes.expect("\u{1B}[200~one\ntwo\u{1B}[201~")
            // A submitted paste would add a Return.
            try await lab.bytes.expectNothingMore(for: .seconds(2))

            try await terminal.takeSize()
            terminal.session.resize(cols: 50, rows: 20)
            try await lab.waitForSize(GridSize(columns: 50, rows: 20), of: lab.pane)
            let ownership = try #require(terminal.session.sizeOwnership)
            ownership.viewerLeft()
            try await lab.waitForSize(desktop, of: lab.pane, within: Self.beforeALeaseLapses)
            try await terminal.end()
        }
    }

    /// The app's own terminal store, so nothing here taps or takes the size.
    @Test func openingFitsThePaneAndLeavingGivesItBack() async throws {
        try await withLab { lab in
            let console = try await lab.console()
            defer { console.end() }
            let desktop = try await lab.desktopSize()
            let fitted = GridSize(columns: 50, rows: 20)
            try await lab.requireOwn(lab.pane)
            let store = AttachTerminalStore(target: .terminal(lab.pane), runTerminal: console.terminalRunner())
            do {
                store.viewDidResize(cols: fitted.columns, rows: fitted.rows)
                try await lab.waitForSize(fitted, of: lab.pane)
                store.setViewed(false)
                try await lab.waitForSize(desktop, of: lab.pane, within: Self.beforeALeaseLapses)
                store.setViewed(true)
                try await lab.waitForSize(fitted, of: lab.pane)
                await store.stop()
                try await lab.waitForSize(desktop, of: lab.pane, within: Self.beforeALeaseLapses)
            } catch {
                await store.stop()
                throw error
            }
        }
    }

    /// cmux restores a size nobody renews about 9 s after the last renewal, so
    /// only a pane back sooner was given back by Kevin.
    private static let beforeALeaseLapses = Duration.seconds(5)

    enum Loss: CaseIterable {
        /// The connection resets, and the Host sees it end.
        case reset
        /// Nothing arrives any more and nothing says so.
        case silence
    }

    @Test(arguments: Loss.allCases)
    func aLostSSHConnectionGivesThePaneBack(loss: Loss) async throws {
        try await withLab { lab in
            let desktop = try await lab.desktopSize()
            let relay = try Relay(to: lab.configuration.port)
            defer { relay.cut() }
            let console = try await lab.console(port: try await relay.start())
            defer { console.end() }
            let terminal = try await lab.attach(console, to: lab.pane, columns: 50, rows: 20)
            try await terminal.takeSize()
            try await lab.waitForSize(GridSize(columns: 50, rows: 20), of: lab.pane)

            let lost = ContinuousClock.now
            switch loss {
            case .reset:
                relay.cut()
                try await lab.waitForSize(desktop, of: lab.pane, within: Self.beforeALeaseLapses)
            case .silence:
                // The loop gives up on a silent link after 30 s, long after cmux's
                // own lease. This checks the outcome and cannot say which did it.
                relay.goSilent()
                try await lab.waitForSize(desktop, of: lab.pane, within: .seconds(75))
            }
            print("cmux live: \(loss), the pane was back after \(ContinuousClock.now - lost)")
        }
    }

    @Test func aDisconnectFromTheMacStaysUntilTheUserReopens() async throws {
        try await withLab { lab in
            let client = "live-\(lab.suffix)"
            let console = try await lab.console(client: client)
            defer { console.end() }
            let desktop = try await lab.desktopSize()
            let terminal = try await lab.attach(console, to: lab.pane, columns: 50, rows: 20)
            // cmux lists a device to disconnect once it has sized the pane.
            try await terminal.takeSize()
            try await lab.waitForSize(GridSize(columns: 50, rows: 20), of: lab.pane)

            try await lab.disconnectFromTheMac(client: client, pane: lab.pane)
            await #expect(throws: CmuxConsoleProjection.disconnectedOnTheMac) { try await terminal.run.value }
            try await lab.waitForSize(desktop, of: lab.pane)
            await #expect(throws: CmuxConsoleProjection.disconnectedOnTheMac) {
                _ = try await lab.attach(console, to: lab.pane)
            }

            // A relaunched app, with a new SSH connection and the same client.
            console.end()
            let relaunched = try await lab.console(client: client)
            defer { relaunched.end() }
            await #expect(throws: CmuxConsoleProjection.disconnectedOnTheMac) {
                _ = try await lab.attach(relaunched, to: lab.pane)
            }
            try await lab.bytes.expectNothingMore(for: .seconds(1))
            let reopened = try await lab.attach(relaunched, to: lab.pane, askingAgain: true)
            try await reopened.type("back")
            try await lab.bytes.expect("back")
            try await reopened.end()
        }
    }

    @Test func newTerminalRunsAShellAndCloseRemovesIt() async throws {
        try await withLab { lab in
            let console = try await lab.console()
            defer { console.end() }
            let created = try await console.createShellTerminal(
                .init(workspaceID: lab.workspace, cwd: lab.directory.path))
            try await eventually("the new terminal is listed") {
                console.inventory?.workspaces.first { $0.id == lab.workspace }?
                    .terminals.contains { $0.id == created.paneID } == true
            }

            let terminal = try await lab.attach(console, to: created.paneID)
            let proof = lab.directory.appendingPathComponent("new-terminal")
            try await terminal.type("echo ran > \(proof.path)\r")
            try await eventually("the new shell ran the command") {
                (try? String(contentsOf: proof, encoding: .utf8)) == "ran\n"
            }
            try await terminal.end()

            try await lab.requireOwn(created.paneID)
            try await console.closePane(created.paneID)
            try await eventually("the closed terminal left the list") {
                console.terminalsByPane[created.paneID] == nil && console.terminalsByPane[lab.pane] != nil
            }
        }
    }

    // MARK: The lab

    private func withLab(_ body: @MainActor (Lab) async throws -> Void) async throws {
        let lab = try await Lab.open()
        do {
            try await body(lab)
        } catch {
            try? await lab.close()
            throw error
        }
        try await lab.close()
    }
}

private struct LiveFailure: Error, CustomStringConvertible {
    let description: String
}

private struct GridSize: Equatable {
    let columns: Int
    let rows: Int
}

@MainActor
private func eventually(
    _ what: String, within limit: Duration = .seconds(30), _ condition: @MainActor () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + limit
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw LiveFailure(description: "Timed out: \(what)") }
        try await Task.sleep(for: .milliseconds(200))
    }
}

private struct Configuration: Decodable {
    let host: String
    let port: Int
    let username: String
    let deviceKeySeed: String
    let socketPath: String

    /// Why a test must not touch the socket at `path`, nil when it may.
    static func refusal(ofSocket path: String) -> String? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        for name in [(path as NSString).lastPathComponent, resolved.lastPathComponent] {
            guard name.hasPrefix("cmux-debug"), name.hasSuffix(".sock") else {
                return "\(path) is not a cmux DEV app's socket (cmux-debug*.sock)"
            }
        }
        return nil
    }

    static func read() throws -> Configuration {
        func variable(_ name: String) throws -> String {
            try #require(ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }, "\(name) is unset")
        }
        let socket = try variable("HEELER_CMUX_LIVE_SOCKET")
        if let refusal = refusal(ofSocket: socket) { throw LiveFailure(description: refusal) }
        let encoded = try variable("HEELER_CMUX_LIVE_SSH")
        let data = try #require(Data(base64Encoded: encoded), "HEELER_CMUX_LIVE_SSH is not base64")
        let configuration = try JSONDecoder().decode(Configuration.self, from: data)
        guard configuration.socketPath == socket, configuration.host == "127.0.0.1" else {
            throw LiveFailure(description: "The sshd fixture is for another socket or another machine")
        }
        return configuration
    }

    func settings(port: Int? = nil) throws -> SSHTransportSettings {
        var settings = SSHTransportSettings(
            host: host, port: port ?? self.port, username: username,
            credentials: .ed25519(try RealSSHFixture.deviceKey(seed: deviceKeySeed)),
            hostKeyPolicy: HostKeyPolicy(knownHosts: InMemoryKnownHostsStore()) { _ in true },
            socket: .absolutePath("/nonexistent/herdr.sock"), jump: nil)
        settings.serverKind = .cmux
        return settings
    }
}

/// One workspace of the test's own, its byte reader, and cmux's socket.
@MainActor
private final class Lab {
    private static let prefix = "heeler-spike-live-"

    private static let reader = """
        import os, sys, tty
        out = open(sys.argv[1], "ab", buffering=0)
        tty.setraw(0)
        os.write(1, b"\\x1b[?2004hREADY\\r\\n")
        open(sys.argv[1] + ".ready", "w").close()
        while True:
            data = os.read(0, 4096)
            if not data:
                break
            out.write(data)
        """

    let configuration: Configuration
    let suffix: String
    let title: String
    let directory: URL
    let bytes: ByteLog
    private(set) var workspace = ""
    private(set) var pane = ""
    private let control: Control

    private init(configuration: Configuration) throws {
        self.configuration = configuration
        suffix = String(UUID().uuidString.prefix(8)).lowercased()
        title = Self.prefix + suffix
        directory = URL(fileURLWithPath: "/tmp/\(Self.prefix)\(suffix)", isDirectory: true)
        bytes = ByteLog(url: directory.appendingPathComponent("bytes"))
        control = try Control(path: configuration.socketPath)
    }

    static func open() async throws -> Lab {
        let configuration = try Configuration.read()
        // The loop must follow the same socket, so a probe asks before any loop starts.
        let probe = try await SSHTransportConnector().connectCmux(
            settings: try configuration.settings(), viewports: CmuxViewportLedger(client: "live-probe"))
        let status: CmuxStatus
        do {
            status = try await probe.status()
        } catch {
            try? await probe.close()
            throw error
        }
        try await probe.close()
        guard status.socket == configuration.socketPath else {
            throw LiveFailure(description: "The Host loop would follow \(status.socket)")
        }

        let lab = try Lab(configuration: configuration)
        try FileManager.default.createDirectory(at: lab.directory, withIntermediateDirectories: false)
        let script = lab.directory.appendingPathComponent("reader.py")
        try Data(reader.utf8).write(to: script)
        let created = try await lab.control.call("workspace.create", [
            "title": lab.title, "cwd": lab.directory.path, "focus": false, "eager_load_terminal": true,
            "initial_command": "/usr/bin/python3 -I \(script.path) \(lab.bytes.url.path)",
        ])
        lab.workspace = try #require(created["workspace_id"] as? String)
        // From here a failure closes the workspace, which `close` first checks
        // is listed under this test's title.
        do {
            lab.pane = try #require(created["surface_id"] as? String)
            try await lab.requireOwn(lab.pane)
            try await eventually("the byte reader started") {
                FileManager.default.fileExists(atPath: lab.bytes.url.path + ".ready")
            }
            lab.bytes.startHere()
        } catch {
            try? await lab.close()
            throw error
        }
        return lab
    }

    func close() async throws {
        try await requireOwnWorkspace()
        _ = try await control.call("workspace.close", ["workspace_id": workspace, "force": true])
        try FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func requireOwnWorkspace() async throws -> [String] {
        let listed = try await control.call("mobile.workspace.list")
        let workspaces = listed["workspaces"] as? [[String: Any]] ?? []
        guard let own = workspaces.first(where: { $0["id"] as? String == workspace }),
              own["title"] as? String == title else {
            throw LiveFailure(description: "\(title) is not listed; nothing was touched")
        }
        return (own["terminals"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    func requireOwn(_ pane: String) async throws {
        try await eventually("the pane is listed in \(title)") {
            try await requireOwnWorkspace().contains(pane)
        }
    }

    /// The app's projection over its own SSH connection, listed and connected.
    func console(port: Int? = nil, client: String? = nil) async throws -> CmuxConsoleProjection {
        let settings = try configuration.settings(port: port)
        let viewports = CmuxViewportLedger(client: client ?? "live-\(UUID().uuidString.prefix(8).lowercased())")
        let console = CmuxConsoleProjection(
            host: Host(address: configuration.host, username: configuration.username, serverKind: .cmux),
            connect: { try await SSHTransportConnector().connectCmux(settings: settings, viewports: viewports) },
            onChange: {})
        console.start(isActive: true)
        do {
            try await eventually("the Console lists \(title)") {
                console.status == .connected && console.terminalsByPane[pane] != nil
            }
        } catch {
            console.end()
            throw error
        }
        return console
    }

    func attach(
        _ console: CmuxConsoleProjection, to pane: String, askingAgain: Bool = false,
        columns: Int = 80, rows: Int = 24
    ) async throws -> Terminal {
        try await requireOwn(pane)
        var asked = TerminalAttachRequest(target: .terminal(pane), cols: columns, rows: rows)
        asked.userAskedAgain = askingAgain
        let request = asked
        let (opened, feed) = AsyncStream.makeStream(of: TerminalAttachSession.self)
        let handler = TerminalSessionHandler { session in
            feed.yield(session)
            for try await _ in session.output {}
        }
        let runner = console.terminalRunner()
        let run = Task {
            defer { feed.finish() }
            try await runner(request, handler)
        }
        var sessions = opened.makeAsyncIterator()
        guard let session = await sessions.next() else {
            try await run.value
            throw LiveFailure(description: "The attach ended before it opened")
        }
        return Terminal(session: session, run: run)
    }

    func size(of pane: String) async throws -> GridSize {
        var found: GridSize?
        try await eventually("cmux paints the pane") {
            let reply = try await control.call("mobile.terminal.replay", ["surface_id": pane])
            guard let grid = reply["render_grid"] as? [String: Any], let columns = grid["columns"] as? Int,
                  let rows = grid["rows"] as? Int else { return false }
            found = GridSize(columns: columns, rows: rows)
            return true
        }
        return try #require(found)
    }

    /// The pane's size before a phone touches it, larger than any the tests ask for.
    func desktopSize() async throws -> GridSize {
        let desktop = try await size(of: pane)
        try #require(desktop.columns > 80 && desktop.rows > 24, "Widen the DEV window past 80x24: \(desktop)")
        return desktop
    }

    func waitForSize(_ expected: GridSize, of pane: String, within limit: Duration = .seconds(30)) async throws {
        var last: GridSize?
        do {
            try await eventually("the pane is \(expected)", within: limit) {
                last = try await size(of: pane)
                return last == expected
            }
        } catch {
            throw LiveFailure(description: "The pane stayed \(String(describing: last)), not \(expected)")
        }
    }

    /// What the Mac's Disconnect does, for this test's client alone.
    func disconnectFromTheMac(client: String, pane: String) async throws {
        try await requireOwn(pane)
        let prefix = "mobile:kevin-\(client)-"
        var participant: String?
        try await eventually("cmux lists this phone on the pane") {
            let reply = try await control.call("mobile.terminal.replay", ["surface_id": pane])
            let state = reply["size_state"] as? [String: Any]
            participant = (state?["participants"] as? [[String: Any]] ?? [])
                .compactMap { $0["id"] as? String }.first { $0.hasPrefix(prefix) }
            return participant != nil
        }
        let phone = try #require(participant)
        _ = try await control.call("terminal.participant.disconnect", ["surface_id": pane, "participant_id": phone])
    }
}

@MainActor
private struct Terminal {
    let session: TerminalAttachSession
    let run: Task<Void, any Error>

    func type(_ text: String) async throws {
        try await session.sendAcknowledged(Data(text.utf8))
    }

    func takeSize() async throws {
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
    }

    func end() async throws {
        await session.end()
        try await run.value
    }
}

/// What the byte reader has read, checked in order and without gaps.
@MainActor
private final class ByteLog {
    let url: URL
    private var checked = 0

    init(url: URL) {
        self.url = url
    }

    private var received: Data { (try? Data(contentsOf: url)) ?? Data() }

    /// Checks only what arrives from now on.
    func startHere() {
        checked = received.count
    }

    func expect(_ text: String) async throws {
        let expected = Data(text.utf8)
        let end = checked + expected.count
        do {
            try await eventually("the program read \(expected.count) bytes") { received.count >= end }
        } catch {
            throw LiveFailure(description: "Wanted \(Array(expected)), read \(Array(received.dropFirst(checked)))")
        }
        let found = Data(received.dropFirst(checked).prefix(expected.count))
        checked = end
        guard found == expected else {
            throw LiveFailure(description: "Wanted \(Array(expected)), read \(Array(found))")
        }
    }

    func expectNothingMore(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
        #expect(Array(received.dropFirst(checked)) == [])
    }
}

/// cmux's control socket: one request a line, one reply a line.
@MainActor
private final class Control {
    private let channel: UnixDomainSocketChannel
    private var buffer = Data()
    private var count = 0

    init(path: String) throws {
        channel = try UnixDomainSocketChannel(path: path)
    }

    func call(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        count += 1
        let id = "live\(count)"
        var line = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        line.append(0x0A)
        try await channel.write(line, timeout: .seconds(5))
        while true {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let reply = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
                      object["id"] as? String == id else { continue }
                guard object["ok"] as? Bool == true else {
                    throw LiveFailure(description: "cmux refused \(method): \(String(describing: object["error"]))")
                }
                return object["result"] as? [String: Any] ?? [:]
            }
            guard let bytes = try await channel.read(maximumBytes: 1 << 16, timeout: .seconds(10)) else {
                throw LiveFailure(description: "cmux closed the socket during \(method)")
            }
            buffer.append(bytes)
        }
    }
}

/// A TCP relay to the fixture's sshd, so a test can lose the connection.
/// Everything it changes happens on its queue.
private final class Relay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "heeler.cmux-live-relay")
    private let listener: NWListener
    private let target: NWEndpoint
    private var links: [NWConnection] = []
    private var isSilent = false

    init(to port: Int) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        target = .hostPort(
            host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: UInt16(clamping: port))))
    }

    func start() async throws -> Int {
        listener.newConnectionHandler = { [self] incoming in
            let outgoing = NWConnection(to: target, using: .tcp)
            links += [incoming, outgoing]
            incoming.start(queue: queue)
            outgoing.start(queue: queue)
            pump(incoming, into: outgoing)
            pump(outgoing, into: incoming)
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func pump(_ source: NWConnection, into sink: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, isDone, error in
            guard !isSilent else { return }
            if let data { sink.send(content: data, completion: .idempotent) }
            if isDone || error != nil { return sink.cancel() }
            pump(source, into: sink)
        }
    }

    /// Keeps every connection open and passes nothing more, new dials included.
    func goSilent() {
        queue.sync {
            isSilent = true
            listener.cancel()
        }
    }

    func cut() {
        queue.sync {
            listener.cancel()
            for link in links { link.forceCancel() }
            links = []
        }
    }
}
