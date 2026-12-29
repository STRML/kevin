/// The status colours as 24-bit RGB, in the two Catppuccin flavours herdr
/// ships: Mocha on dark, Latte on light. `AgentStatusPalette` says why each
/// role and ink has its value.
///
/// Stands alone: the iOS widget extension compiles only this file of the
/// Watch core.
enum AgentStatusRGB {
    static let green: (mocha: UInt32, latte: UInt32) = (0xA6E3A1, 0x40A02B)
    static let yellow: (mocha: UInt32, latte: UInt32) = (0xF9E2AF, 0xDF8E1D)
    static let red: (mocha: UInt32, latte: UInt32) = (0xF38BA8, 0xD20F39)
    static let muted: (mocha: UInt32, latte: UInt32) = (0x7F849C, 0x6C6F85)
    static let greenInk: (mocha: UInt32, latte: UInt32) = (0xA6E3A1, 0x0D7900)
    static let yellowInk: (mocha: UInt32, latte: UInt32) = (0xF9E2AF, 0x9F5300)
    static let redInk: (mocha: UInt32, latte: UInt32) = (0xF38BA8, 0xC70030)
    static let mutedInk: (mocha: UInt32, latte: UInt32) = (0xA6ADC8, 0x5C5F77)
}
