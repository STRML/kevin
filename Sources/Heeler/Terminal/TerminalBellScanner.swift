import Foundation

/// Counts the bells in a program's output: a BEL that rings, not one that ends
/// a string (a title or a hyperlink is `ESC ] ... BEL`). It keeps its place
/// between chunks, so a string split across two reads still counts right.
struct TerminalBellScanner: Sendable {
    private enum State {
        case ground
        case escape
        case string
        case stringEscape
    }

    private var state = State.ground

    /// How many bells `data` rings.
    mutating func rings(in data: Data) -> Int {
        var rings = 0
        for byte in data {
            switch state {
            case .ground:
                if byte == 0x07 { rings += 1 } else if byte == 0x1B { state = .escape }
            case .escape:
                rings += escaped(byte)
            case .string:
                switch byte {
                case 0x07, 0x18, 0x1A: state = .ground
                case 0x1B: state = .stringEscape
                default: break
                }
            case .stringEscape:
                if byte == 0x5C {
                    state = .ground
                } else {
                    // Another ESC cuts the string off and starts what follows.
                    rings += escaped(byte)
                }
            }
        }
        return rings
    }

    /// `byte` follows an ESC; returns the bells it rings.
    private mutating func escaped(_ byte: UInt8) -> Int {
        switch byte {
        case 0x07:
            state = .ground
            return 1
        case 0x1B:
            state = .escape
        // OSC, DCS, APC, PM and SOS open a string that ends at BEL or ESC \.
        case 0x5D, 0x50, 0x5F, 0x5E, 0x58:
            state = .string
        default:
            state = .ground
        }
        return 0
    }
}
