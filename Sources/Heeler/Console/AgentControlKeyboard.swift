import SwiftUI
import UIKit

/// The controls tab inside the tools dock: clean 3×3 quick keys without a
/// duplicate custom QWERTY keyboard.
struct AgentControlKeyboard: View {
    let isEnabled: Bool
    let keyboardControl: TerminalKeyboardControl
    let send: (AgentQuickKey) -> Void

    var body: some View {
        GeometryReader { geometry in
            let contentWidth = min(geometry.size.width, InputChromeLayout.maxKeyboardContentWidth)
            AgentQuickKeyPad(isEnabled: isEnabled, customKeyboard: true, send: send)
                .frame(width: contentWidth)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
        }
        .onDisappear {
            keyboardControl.setModifierArmed([.control, .option, .command, .shift], armed: false)
        }
    }
}

/// Esc, Tab, Backspace, the arrows, Shift-Tab and Enter: the tools dock's
/// controls page, and the keys a Blocked card offers for a prompt it can't
/// read.
struct AgentQuickKeyPad: View {
    let isEnabled: Bool
    /// The dock's margins; a card lines the keys up with its own content.
    var insets = EdgeInsets(top: 4, leading: 10, bottom: 8, trailing: 10)
    var customKeyboard = false
    let send: (AgentQuickKey) -> Void

    private nonisolated static let rows: [[AgentQuickKey]] = [
        [.escape, .tab, .backspace],
        [.left, .up, .right],
        [.shiftTab, .down, .enter],
    ]

    var body: some View {
        if customKeyboard {
            CustomKeyboardRows(page: .agent, spacing: 8, insets: insets) { row in
                switch row {
                case .agentEditing: keyRow(Self.rows[0])
                case .agentNavigation: keyRow(Self.rows[1])
                case .agentAnswer: keyRow(Self.rows[2])
                }
            }
        } else {
            // The generic blocked card offers every fallback key independently of keyboard settings.
            VStack(spacing: 8) {
                ForEach(Self.rows.indices, id: \.self) { @Sendable index in
                    MainActorContent { keyRow(Self.rows[index]) }.frame(maxHeight: .infinity)
                }
            }
            .padding(insets)
        }
    }

    private func keyRow(_ keys: [AgentQuickKey]) -> some View {
        HStack(spacing: 8) {
            ForEach(keys, id: \.self) { @Sendable key in
                MainActorContent {
                    if key == .backspace {
                        TerminalBackspaceButton {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            send(key)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        keyButton(key)
                    }
                }
                .disabled(!isEnabled)
                .opacity(isEnabled ? 1 : 0.45)
                .accessibilityLabel(key.accessibilityLabel)
                .accessibilityHint("Sends this key directly to the Agent")
            }
        }
    }

    private func keyButton(_ key: AgentQuickKey) -> some View {
        Button {
            // A cancelled swipe must never confirm a key press.
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            send(key)
        } label: {
            Group {
                if let image = key.systemImageName {
                    Image(systemName: image)
                } else {
                    Text(key.title ?? "")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            .font(.system(size: 13, weight: .medium))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(TerminalKeyboardButtonStyle())
    }
}

/// All row choices remain reachable on a short landscape dock. The disclosure
/// belongs to the keyboard itself, even when every configurable row is folded.
struct CustomKeyboardRows<Content: View>: View {
    let page: CustomKeyboardPage
    let spacing: CGFloat
    let insets: EdgeInsets
    @ViewBuilder var rowContent: (CustomKeyboardRow) -> Content
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var settings = TerminalKeyConfiguration()
    @State private var expanded = false

    private static func rowHeight(count: Int, height: CGFloat, insets: EdgeInsets, spacing: CGFloat) -> CGFloat {
        let available = height - insets.top - insets.bottom - CGFloat(max(0, count - 1)) * spacing
        return max(44, available / CGFloat(max(1, count)))
    }

    var body: some View {
        GeometryReader { geometry in
            let rows = settings.visibleRows(in: page, expanded: expanded)
            let toggle = settings.hasRowToggle(in: page)
            let count = rows.count + (toggle ? 1 : 0)
            let height = Self.rowHeight(count: count, height: geometry.size.height, insets: insets, spacing: spacing)
            ScrollView(.vertical) {
                VStack(spacing: spacing) {
                    ForEach(rows, id: \.self) { @Sendable row in
                        MainActorContent { rowContent(row) }.frame(height: height)
                    }
                    if toggle {
                        Button {
                            expanded.toggle()
                        } label: {
                            Label(expanded ? String(localized: "Fewer rows") : String(localized: "More rows"),
                                  systemImage: expanded ? "chevron.up" : "chevron.down")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(insets)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Immediate press feedback with a short release, without changing layout or
/// installing a gesture that competes with the keyboard's scroll view.
struct TerminalKeyboardButtonStyle: ButtonStyle {
    /// A selection state identifies a toggle key, which keeps its color while held.
    /// Ordinary keys leave this nil to use momentary press feedback.
    var isSelected: Bool? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = isSelected == nil && configuration.isPressed
        return configuration.label
            .foregroundStyle(isSelected == true ? Color.white : .primary)
            .background(
                isPressed ? Color(uiColor: .systemGray3)
                    : (isSelected == true ? Color.accentColor : Color(uiColor: .secondarySystemFill)),
                in: .rect(cornerRadius: 7))
            .scaleEffect(isPressed && !reduceMotion ? 0.97 : 1)
            .animation(
                isSelected != nil || isPressed || reduceMotion ? nil : .easeOut(duration: 0.1),
                value: isPressed)
            .contentShape(.rect)
    }
}
