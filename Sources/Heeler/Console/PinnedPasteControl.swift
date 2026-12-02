import SwiftUI
import UIKit

/// UIKit's paste control, centered inside a plain view that
/// takes SwiftUI's frame. SwiftUI's `PasteButton` sizes its control from the
/// control's own measurement, which can come back 0×0 when it is first laid
/// out, leaving a blank slot where the glyph belongs. Pinned, the control is
/// sized to the supplied key face or the full slot, and follows that frame if it
/// changes. Its colors are set here too: `PasteButton`'s glyph is always
/// white, and in light mode iOS darkens a light tint behind it.
///
/// The control draws dynamic colors in the system's appearance, not in the
/// window's override that draws Heeler in its terminal theme's (see
/// `SceneAppearance`), so a dark theme under a light system got a light
/// capsule. Its colors are resolved here, once, against SwiftUI's color
/// scheme, and callers rebuild it when that changes.
struct PinnedPasteControl: UIViewRepresentable {
    /// Painted opaque by the control behind its glyph.
    let backgroundColor: UIColor
    var keyMetrics: TerminalKeyMetrics?
    let paste: (String) -> Void

    /// The Direct Input key caps' translucent `secondarySystemFill`
    /// flattened onto the row's `secondarySystemBackground`, because the
    /// control paints its background opaque.
    static let keyCapFill = UIColor { traits in
        let fill = UIColor.secondarySystemFill.resolvedColor(with: traits)
        let base = UIColor.secondarySystemBackground.resolvedColor(with: traits)
        var (fillRed, fillGreen, fillBlue, fillAlpha): (CGFloat, CGFloat, CGFloat, CGFloat) =
            (0, 0, 0, 0)
        var (baseRed, baseGreen, baseBlue, baseAlpha): (CGFloat, CGFloat, CGFloat, CGFloat) =
            (0, 0, 0, 0)
        fill.getRed(&fillRed, green: &fillGreen, blue: &fillBlue, alpha: &fillAlpha)
        base.getRed(&baseRed, green: &baseGreen, blue: &baseBlue, alpha: &baseAlpha)
        let blend = { (top: CGFloat, bottom: CGFloat) in
            top * fillAlpha + bottom * (1 - fillAlpha)
        }
        return UIColor(
            red: blend(fillRed, baseRed),
            green: blend(fillGreen, baseGreen),
            blue: blend(fillBlue, baseBlue),
            alpha: 1)
    }

    func makeUIView(context: Context) -> PinnedPasteView {
        let traits = UITraitCollection(
            userInterfaceStyle: context.environment.colorScheme == .dark ? .dark : .light)
        return PinnedPasteView(
            backgroundColor: backgroundColor.resolvedColor(with: traits),
            foregroundColor: UIColor.label.resolvedColor(with: traits),
            keyMetrics: keyMetrics, paste: paste)
    }

    func updateUIView(_ view: PinnedPasteView, context: Context) {
        view.onPaste = paste
        view.keyMetrics = keyMetrics
    }
}

final class PinnedPasteView: UIView {
    var onPaste: (String) -> Void
    private let control: UIPasteControl
    var keyMetrics: TerminalKeyMetrics? { didSet { if keyMetrics != oldValue { setNeedsLayout() } } }

    init(
        backgroundColor: UIColor, foregroundColor: UIColor, keyMetrics: TerminalKeyMetrics?,
        paste: @escaping (String) -> Void
    ) {
        onPaste = paste
        self.keyMetrics = keyMetrics

        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.baseForegroundColor = foregroundColor
        configuration.baseBackgroundColor = backgroundColor
        if let keyMetrics {
            configuration.cornerStyle = .fixed
            configuration.cornerRadius = keyMetrics.radius / keyMetrics.pasteSymbolScale
            control = RowPasteControl(configuration: configuration)
        } else {
            configuration.cornerStyle = .capsule
            control = UIPasteControl(configuration: configuration)
        }
        super.init(frame: .zero)
        pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        control.target = self
        addSubview(control)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Scale the system glyph with the other legends. UIKit draws the key
        // face at this same scale, including its configured corner radius.
        let symbolScale = keyMetrics?.pasteSymbolScale ?? 1
        let size = keyMetrics.map { CGSize(width: $0.face, height: $0.face) } ?? bounds.size
        control.bounds = CGRect(x: 0, y: 0, width: size.width / symbolScale, height: size.height / symbolScale)
        control.center = CGPoint(x: bounds.midX, y: bounds.midY)
        control.transform = CGAffineTransform(scaleX: symbolScale, y: symbolScale)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) })
        else { return }
        _ = provider.loadObject(ofClass: String.self) { [weak self] text, _ in
            guard let text, !text.isEmpty else { return }
            Task { @MainActor in self?.onPaste(text) }
        }
    }
}

private extension TerminalKeyMetrics {
    var pasteSymbolScale: CGFloat { symbol / 17 }
}

/// The face can be smaller than the row's touch target. Keep the system
/// control as the touch receiver throughout the surrounding slot.
private final class RowPasteControl: UIPasteControl {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        guard let slot = superview else { return false }
        return slot.bounds.contains(convert(point, to: slot))
    }
}
