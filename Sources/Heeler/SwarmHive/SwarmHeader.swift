import SwiftUI

enum SwarmHeaderLeading {
    case close
    case back
}

/// The capsule header the swarm sheet and the Swarms tab share, in place of a system navigation bar: Close or Back at
/// the leading edge, the room's title between, and a ··· menu at the trailing edge. Both side buttons are one control
/// wide, so the title sits at the centre.
struct SwarmHeader<MenuItems: View>: View {
    let title: String
    let leading: SwarmHeaderLeading
    let onLeading: () -> Void
    var leadingIdentifier = "swarm.header.leading"
    /// False where the menu would hold nothing to do, so no dead button is drawn.
    var showsMenu = true
    @ViewBuilder let menuItems: () -> MenuItems

    private static var controlSize: CGFloat { AgentDetailHeader.controlSize }

    var body: some View {
        HStack(spacing: AgentDetailHeader.rowSpacing) {
            leadingButton
                .accessibilityIdentifier(leadingIdentifier)
            Text(verbatim: title)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, minHeight: Self.controlSize, maxHeight: Self.controlSize)
                .headerGlass(in: .capsule)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            if showsMenu {
                moreMenu
            } else {
                Color.clear.frame(width: Self.controlSize, height: Self.controlSize)
            }
        }
    }

    @ViewBuilder
    private var leadingButton: some View {
        switch leading {
        case .back:
            AgentDetailHeaderBackButton(attentionCount: 0, action: onLeading)
        case .close:
            Button(action: onLeading) {
                Image(systemName: "xmark")
                    .font(AgentDetailHeaderTrailingControls.glyphFont)
                    .frame(width: Self.controlSize, height: Self.controlSize)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .headerGlass(in: .circle)
        }
    }

    private var moreMenu: some View {
        Menu {
            menuItems()
        } label: {
            Image(systemName: "ellipsis")
                .font(AgentDetailHeaderTrailingControls.glyphFont)
                .frame(width: Self.controlSize, height: Self.controlSize)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("More")
        .accessibilityIdentifier("swarm.header.more")
        .headerGlass(in: .circle)
    }
}
