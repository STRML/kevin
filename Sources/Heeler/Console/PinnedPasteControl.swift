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
///
/// When the pasteboard has no text (empty or non-text), UIKit disables
/// `UIPasteControl` and iOS 26/27 dark mode renders its secure remote slot
/// glyph blank. Keep a dimmed `doc.on.clipboard` fallback visible whenever
/// `UIPasteboard.general.hasStrings` is false without ever reading `.string`.
struct PinnedPasteControl: UIViewRepresentable {
    /// Painted opaque by the control behind its glyph.
    let backgroundColor: UIColor
    var keyMetrics: TerminalKeyMetrics?
    let paste: (String) -> Void
    var pasteImage: ((ClipboardImageSelection) -> Void)? = nil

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
            keyMetrics: keyMetrics,
            hasPasteableImage: pasteImage != nil ? { UIPasteboard.general.hasImages } : nil,
            paste: paste,
            pasteImage: pasteImage)
    }

    func updateUIView(_ view: PinnedPasteView, context: Context) {
        view.onPaste = paste
        view.onPasteImage = pasteImage
        view.hasPasteableImage = pasteImage != nil ? { UIPasteboard.general.hasImages } : nil
        view.keyMetrics = keyMetrics
        view.refreshPasteAvailability()
    }
}

final class PinnedPasteView: UIView {
    static let disabledGlyphAlpha: CGFloat = 0.35

    var onPaste: (String) -> Void
    var onPasteImage: ((ClipboardImageSelection) -> Void)? {
        didSet { updatePasteConfiguration() }
    }
    private let control: ObservedPasteControl
    private let disabledFaceView = UIView()
    private let disabledGlyphView = UIImageView()
    private let hasPasteableText: () -> Bool
    var hasPasteableImage: (() -> Bool)?
    private var isManuallyEnabled = false
    var keyMetrics: TerminalKeyMetrics? {
        didSet {
            guard keyMetrics != oldValue else { return }
            updateDisabledGlyphConfiguration()
            setNeedsLayout()
        }
    }

    var isShowingFallbackGlyphForTesting: Bool { !disabledFaceView.isHidden && control.isHidden }
    var disabledGlyphImageForTesting: UIImage? { disabledGlyphView.image }

    init(
        backgroundColor: UIColor, foregroundColor: UIColor, keyMetrics: TerminalKeyMetrics?,
        hasPasteableText: @escaping () -> Bool = { UIPasteboard.general.hasStrings },
        hasPasteableImage: (() -> Bool)? = nil,
        paste: @escaping (String) -> Void,
        pasteImage: ((ClipboardImageSelection) -> Void)? = nil
    ) {
        onPaste = paste
        onPasteImage = pasteImage
        self.keyMetrics = keyMetrics
        self.hasPasteableText = hasPasteableText
        self.hasPasteableImage = hasPasteableImage

        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.baseForegroundColor = foregroundColor
        configuration.baseBackgroundColor = backgroundColor
        if let keyMetrics {
            configuration.cornerStyle = .fixed
            configuration.cornerRadius = keyMetrics.radius / keyMetrics.pasteSymbolScale
        } else {
            configuration.cornerStyle = .capsule
        }
        control = ObservedPasteControl(configuration: configuration)
        control.expandsHitTargetToSuperview = keyMetrics != nil
        super.init(frame: .zero)

        updatePasteConfiguration()
        control.target = self
        control.onEnabledSet = { [weak self] enabled in
            self?.handleControlEnabledSet(enabled)
        }

        disabledFaceView.isUserInteractionEnabled = false
        disabledFaceView.backgroundColor = backgroundColor
        disabledFaceView.layer.cornerCurve = .continuous

        disabledGlyphView.contentMode = .center
        disabledGlyphView.isUserInteractionEnabled = false
        disabledGlyphView.tintColor = UIColor { traits in
            foregroundColor.resolvedColor(with: traits).withAlphaComponent(Self.disabledGlyphAlpha)
        }
        disabledFaceView.addSubview(disabledGlyphView)

        addSubview(disabledFaceView)
        addSubview(control)

        updateDisabledGlyphConfiguration()
        observePasteboardChanges()
        refreshPasteAvailability()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            refreshPasteAvailability()
        }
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

        disabledFaceView.bounds = CGRect(origin: .zero, size: size)
        disabledFaceView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        disabledFaceView.layer.cornerRadius = keyMetrics?.radius ?? min(size.width, size.height) / 2
        disabledGlyphView.frame = disabledFaceView.bounds
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) }) {
            _ = provider.loadObject(ofClass: String.self) { [weak self] text, _ in
                guard let text, !text.isEmpty else { return }
                Task { @MainActor in self?.onPaste(text) }
            }
            return
        }
        guard onPasteImage != nil,
              let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: UIImage.self) })
        else { return }
        _ = provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage, let data = image.pngData() else { return }
            Task { @MainActor [weak self] in
                self?.onPasteImage?(ClipboardImageSelection(content: .image(data)))
            }
        }
    }

    private func updatePasteConfiguration() {
        let configuration = UIPasteConfiguration(forAccepting: NSString.self)
        if onPasteImage != nil {
            configuration.addTypeIdentifiers(forAccepting: UIImage.self)
        }
        pasteConfiguration = configuration
    }

    private var hasPasteableContent: Bool {
        hasPasteableText() || (hasPasteableImage?() ?? false)
    }

    func refreshPasteAvailability() {
        if hasPasteableContent {
            isManuallyEnabled = false
        }
        updateVisibility()
    }

    private func observePasteboardChanges() {
        let center = NotificationCenter.default
        for name in [
            UIPasteboard.changedNotification,
            UIPasteboard.removedNotification,
            UIApplication.didBecomeActiveNotification,
        ] {
            center.addObserver(
                self, selector: #selector(pasteboardStateDidChange), name: name, object: nil)
        }
    }

    @objc private func pasteboardStateDidChange() {
        isManuallyEnabled = false
        refreshPasteAvailability()
    }

    private func handleControlEnabledSet(_ enabled: Bool) {
        isManuallyEnabled = enabled
        updateVisibility()
    }

    private func updateVisibility() {
        let showsPasteControl = hasPasteableContent || isManuallyEnabled
        control.isHidden = !showsPasteControl
        disabledFaceView.isHidden = showsPasteControl
        isAccessibilityElement = !showsPasteControl
        if !showsPasteControl {
            accessibilityLabel = String(localized: "Paste")
            accessibilityTraits = [.button, .notEnabled]
        } else {
            accessibilityLabel = nil
            accessibilityTraits = []
        }
    }

    private func updateDisabledGlyphConfiguration() {
        let pointSize = keyMetrics?.symbol ?? defaultPasteSymbolPointSize
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        disabledGlyphView.image = UIImage(systemName: "doc.on.clipboard", withConfiguration: symbolConfig)
    }
}

private let defaultPasteSymbolPointSize: CGFloat = 17

private extension TerminalKeyMetrics {
    var pasteSymbolScale: CGFloat { symbol / defaultPasteSymbolPointSize }
}

/// Captures `isEnabled` updates and, when inside the quick-key row, expands the
/// touch target to the surrounding key slot.
private final class ObservedPasteControl: UIPasteControl {
    var expandsHitTargetToSuperview = false
    var onEnabledSet: ((Bool) -> Void)?

    override var isEnabled: Bool {
        didSet { onEnabledSet?(isEnabled) }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        guard expandsHitTargetToSuperview, let slot = superview else { return false }
        return slot.bounds.contains(convert(point, to: slot))
    }
}
