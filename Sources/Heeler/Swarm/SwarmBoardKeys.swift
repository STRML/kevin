/// The keys on the Swarms board's one-line row. Movement and editing keys come first, then the
/// board's own shortcuts, each a key the swarm CLI's board binds on its main screen (`board.py`):
/// Space expands a post, `m` writes a message, `b` opens the room picker, `/` searches and `?`
/// shows help. Archive is `a` in the room picker, but `a` on a board toggles alerts, so it stays on
/// the full keyboard.
enum SwarmBoardKeys {
    static let items: [InputShortcutStripItem] = [
        .key(.left), .key(.up), .key(.down), .key(.right),
        .key(.enter), .key(.escape), .key(.tab), .key(.shiftTab),
        .key(.character(" ")), .key(.character("m")), .key(.character("b")),
        .key(.character("/")), .key(.character("?")),
    ]
}
