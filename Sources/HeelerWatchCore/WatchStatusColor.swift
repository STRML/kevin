import SwiftUI

/// The dark flavour only: the Watch's screen is always dark.
extension WatchAgentStatus {
    /// For text and small solid indicators.
    var mochaInk: Color {
        switch self {
        case .blocked, .error: Self.color(AgentStatusRGB.redInk.mocha)
        case .done: Self.color(AgentStatusRGB.greenInk.mocha)
        case .working: Self.color(AgentStatusRGB.yellowInk.mocha)
        case .idle, .unknown: Self.color(AgentStatusRGB.mutedInk.mocha)
        }
    }

    /// For low-opacity fills.
    var mochaTint: Color {
        switch self {
        case .blocked, .error: Self.color(AgentStatusRGB.red.mocha)
        case .done: Self.color(AgentStatusRGB.green.mocha)
        case .working: Self.color(AgentStatusRGB.yellow.mocha)
        case .idle, .unknown: Self.color(AgentStatusRGB.muted.mocha)
        }
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255)
    }
}
