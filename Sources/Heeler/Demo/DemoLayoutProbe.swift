#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import UIKit

/// Shared by the demo app and the UI test runner. The runner snapshots XCTest's
/// accessibility tree. The app resolves the same points using UIKit's touch routing.
struct LayoutTarget: Codable {
    let identifier: String
    let label: String
    let frame: CGRect
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    var name: String { identifier.isEmpty ? label : "\(identifier) [\(label)]" }
}

enum LayoutWait: String, Codable { case paneSelected, swarmListed, boardLive }

enum LayoutOrientation: String, Codable {
    case portrait, landscape

    var mask: UIInterfaceOrientationMask { self == .portrait ? .portrait : .landscapeRight }

    func matches(_ orientation: UIInterfaceOrientation, size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        return self == .portrait ? orientation == .portrait && size.height > size.width
                                 : orientation.isLandscape && size.width > size.height
    }
}

struct LayoutRequest: Codable {
    var calibrate: Bool = false
    var wait: LayoutWait? = nil
    var inspectDraft = false
    var orientation: LayoutOrientation? = nil
    var inspectWindows = false
    let run: UUID
    let id: UUID
    let targets: [LayoutTarget]
}

struct LayoutResponse: Codable {
    let id: UUID
    /// Nil when the touch and accessibility receiver identify the requested control.
    let hits: [String?]
    var centerReceiver: String? = nil
    var orientationResult: String? = nil
    var windowTree: String? = nil
    var darkAppearance: Bool? = nil
    var calibrationIssues: [String]? = nil
    var draft: DraftViewport? = nil
}

struct DraftViewport: Codable {
    let firstLineVisible: Bool
    let caretVisible: Bool
    let editorOffset: CGFloat
    let timelineOffset: CGFloat
    let timelineMinimumOffset: CGFloat
    let editorCanScroll: Bool
}

/// SwiftUI exposes a List row as a virtual AX link, while UIKit can deliver the
/// touch to its unlabelled hosting cell. Carry the same row identity into that cell.
struct DemoLayoutRowOwner: ViewModifier {
    let id: String

    private static let active = ProcessInfo.processInfo.environment["KEVIN_LAYOUT_RUN"] != nil

    @ViewBuilder func body(content: Content) -> some View {
        if Self.active {
            content.background { Marker(id: id).frame(width: 0, height: 0).allowsHitTesting(false) }
                .accessibilityIdentifier(id)
        } else {
            content
        }
    }

    final class Owner: UIView { var rowID = "" }

    private struct Marker: UIViewRepresentable {
        let id: String
        func makeUIView(context: Context) -> Owner {
            let marker = Owner()
            marker.isUserInteractionEnabled = false
            marker.accessibilityElementsHidden = true
            return marker
        }
        func updateUIView(_ marker: Owner, context: Context) { marker.rowID = id }
    }
}

@MainActor
enum DemoLayoutProbe {
    static func serve(_ run: UUID, ready: (LayoutWait) -> Bool) async {
        // The Studio runner forwards only these two JSON files between the two
        // simulator application containers. No server or shared entitlement.
        do { try FileManager.default.createDirectory(at: .documentsDirectory, withIntermediateDirectories: true) }
        catch { return }
        let input = URL.documentsDirectory.appendingPathComponent("layout-request.json")
        let output = URL.documentsDirectory.appendingPathComponent("layout-response.json")
        let deadline = ContinuousClock.now + .seconds(300)
        var previous: UUID?
        while !Task.isCancelled && ContinuousClock.now < deadline {
            if let bytes = try? Data(contentsOf: input),
               let request = try? JSONDecoder().decode(LayoutRequest.self, from: bytes),
               request.run == run, request.id != previous, request.wait.map(ready) != false {
                let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .filter { $0.activationState == .foregroundActive }
                    .flatMap { $0.windows.reversed() }
                    .filter { !$0.isHidden && $0.alpha > 0.01 && $0.isUserInteractionEnabled }
                    .sorted { $0.windowLevel.rawValue > $1.windowLevel.rawValue }
                var receiver: String?
                let recordReceiver: ((UIView) -> Void)? = request.targets.count == 1 ? { receiver = describe($0) } : nil
                let hits = request.targets.map { mismatch($0, in: windows, recordReceiver: recordReceiver) }
                var reply = LayoutResponse(id: request.id, hits: hits, centerReceiver: receiver)
                reply.darkAppearance = windows.first(where: \.isKeyWindow).map { $0.traitCollection.userInterfaceStyle == .dark }
                if let orientation = request.orientation {
                    reply.orientationResult = await setOrientation(orientation, window: windows.first(where: \.isKeyWindow))
                }
                if request.inspectWindows { reply.windowTree = windowTree(windows) }
                if request.inspectDraft { reply.draft = draftViewport(in: windows) }
                if request.calibrate { reply.calibrationIssues = calibrate(in: windows) }
                do {
                    try JSONEncoder().encode(reply).write(to: output, options: .atomic)
                    previous = request.id
                } catch { return }
            }
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        }
    }

    private static func windowTree(_ windows: [UIWindow]) -> String {
        var lines: [String] = []
        func visit(_ view: UIView, depth: Int) {
            guard lines.count < 1500, !view.isHidden, view.alpha > 0.01 else { return }
            let frame = UIAccessibility.convertToScreenCoordinates(view.bounds, in: view)
            lines.append("\(String(repeating: " ", count: depth))\(type(of: view)) id=\(identifier(view)) label=\(view.accessibilityLabel ?? "") frame=\(frame) interactive=\(view.isUserInteractionEnabled)")
            for child in view.subviews.reversed() where lines.count < 1500 { visit(child, depth: depth + 1) }
        }
        for window in windows { visit(window, depth: 0) }
        if lines.count == 1500 { lines.append("Visible view dump limited to 1500 entries.") }
        return lines.joined(separator: "\n")
    }

    private static func setOrientation(_ desired: LayoutOrientation, window: UIWindow?) async -> String {
        guard let window, let scene = window.windowScene else { return "Missing foreground key scene" }
        func orientation() -> UIInterfaceOrientation {
            if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
            return scene.interfaceOrientation
        }
        func matches() -> Bool { desired.matches(orientation(), size: window.bounds.size) }
        if matches() { return desired.rawValue }
        var refusal: String?
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: desired.mask)) { refusal = $0.localizedDescription }
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if matches() { return desired.rawValue }
            if refusal != nil { break }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return "Orientation request cancelled" }
        } while ContinuousClock.now < deadline
        return "Wanted \(desired.rawValue), interface orientation \(orientation().rawValue), window \(window.bounds.size): \(refusal ?? "geometry did not settle")"
    }

    private static func draftViewport(in windows: [UIWindow]) -> DraftViewport? {
        var editor: UITextView?
        var timeline: UICollectionView?
        func inspect(_ view: UIView) {
            if let text = view as? UITextView, text.isFirstResponder, text.accessibilityLabel == "Message the Agent" {
                editor = text
            }
            if let list = view as? UICollectionView, list.accessibilityIdentifier == "chat.timeline" {
                timeline = list
            }
            for child in view.subviews where editor == nil || timeline == nil { inspect(child) }
        }
        for window in windows where editor == nil || timeline == nil { inspect(window) }
        guard let editor, let timeline, let selection = editor.selectedTextRange else { return nil }
        let viewport = editor.bounds.inset(by: editor.adjustedContentInset).insetBy(dx: -1, dy: -1)
        func visible(_ position: UITextPosition) -> Bool {
            let rect = editor.caretRect(for: position)
            return !rect.isEmpty && viewport.contains(rect)
        }
        return DraftViewport(firstLineVisible: visible(editor.beginningOfDocument), caretVisible: visible(selection.end),
            editorOffset: editor.contentOffset.y, timelineOffset: timeline.contentOffset.y,
            timelineMinimumOffset: -timeline.adjustedContentInset.top,
            editorCanScroll: editor.isScrollEnabled && editor.panGestureRecognizer.isEnabled)
    }

    static func mismatch(_ target: LayoutTarget, in windows: [UIWindow], recordReceiver: ((UIView) -> Void)? = nil) -> String? {
        for window in windows {
            let local = window.convert(target.center, from: window.screen.coordinateSpace)
            guard let receiver = window.hitTest(local, with: nil) else { continue }
            recordReceiver?(receiver)
            if receiver is UIWindow { return describe(receiver) }
            if let hit = receiver.accessibilityHitTest(target.center, event: nil) as? NSObject,
               belongs(hit, to: receiver), matches(target, hit) { return nil }
            var view: UIView? = receiver
            while let current = view, !(current is UIWindow) {
                if current.isAccessibilityElement || current is UIControl {
                    if matches(target, current) { return nil }
                    if current is UIControl || (current.isAccessibilityElement
                        && (!identifier(current).isEmpty || !(current.accessibilityLabel ?? "").isEmpty)) {
                        return describe(current)
                    }
                }
                if let cell = current as? UICollectionViewCell,
                   rowOwns(receiver, cell: cell, content: cell.contentView, target: target) { return nil }
                if let cell = current as? UITableViewCell,
                   rowOwns(receiver, cell: cell, content: cell.contentView, target: target) { return nil }
                view = current.superview
            }
            // A virtual AX child may be listed by the hosting view without implementing hitTest.
            // Restrict the search to the view that actually received the touch.
            if let children = receiver.accessibilityElements {
                for case let element as NSObject in children where belongs(element, to: receiver) && matches(target, element) { return nil }
            }
            return describe(receiver)
        }
        return "no application window"
    }

    private static func identifier(_ element: NSObject) -> String {
        if let view = element as? UIView { return view.accessibilityIdentifier ?? "" }
        if let item = element as? UIBarItem { return item.accessibilityIdentifier ?? "" }
        if let item = element as? UIAccessibilityElement { return item.accessibilityIdentifier ?? "" }
        return (element as? any UIAccessibilityIdentification)?.accessibilityIdentifier ?? ""
    }

    private static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1
            && abs(a.maxX - b.maxX) < 1 && abs(a.maxY - b.maxY) < 1
    }

    private static func matches(_ wanted: LayoutTarget, _ element: NSObject) -> Bool {
        guard sameFrame(wanted.frame, element.accessibilityFrame) else { return false }
        let id = identifier(element)
        if !id.isEmpty && !wanted.identifier.isEmpty {
            return id == wanted.identifier && (wanted.label.isEmpty || element.accessibilityLabel == wanted.label)
        }
        guard !wanted.label.isEmpty && element.accessibilityLabel == wanted.label else { return false }
        if wanted.identifier.isEmpty { return true }
        // The AX bar item owns the identifier. UIKit delivers touches to its label-bearing wrapper.
        guard let view = element as? UIView else { return false }
        let wrapper = String(describing: type(of: view))
        var ancestor = view.superview
        while let v = ancestor {
            if wrapper == "_UIButtonBarButton" && (v is UINavigationBar || v is UIToolbar) { return true }
            if wrapper == "_UITabButton" && v is UITabBar { return true }
            ancestor = v.superview
        }
        return false
    }

    private static func belongs(_ element: NSObject, to receiver: UIView) -> Bool {
        var object: NSObject? = element
        var seen: Set<ObjectIdentifier> = []
        while let current = object, seen.insert(ObjectIdentifier(current)).inserted {
            if let view = current as? UIView { return view === receiver || view.isDescendant(of: receiver) }
            object = (current as? UIAccessibilityElement)?.accessibilityContainer as? NSObject
        }
        return false
    }

    private static func rowOwns(_ receiver: UIView, cell: UIView, content: UIView, target: LayoutTarget) -> Bool {
        guard target.identifier.hasPrefix("agent.row."),
              UIAccessibility.convertToScreenCoordinates(cell.bounds, in: cell).contains(target.center),
              containsRowOwner(in: content, id: target.identifier) else { return false }
        if receiver === cell || receiver === content { return true }
        // SwiftUI List can expose the row as an AX button while its collection cell's
        // content view takes the touch. Never infer ownership from a different overlay's bounds.
        guard receiver.isDescendant(of: content), containsRowOwner(in: receiver, id: target.identifier),
              receiver is any UIContentView || String(describing: type(of: receiver)).hasPrefix("CellHostingView<")
        else { return false }
        return UIAccessibility.convertToScreenCoordinates(receiver.bounds, in: receiver).contains(target.center)
    }

    private static func containsRowOwner(in view: UIView, id: String) -> Bool {
        if let marker = view as? DemoLayoutRowOwner.Owner { return marker.rowID == id }
        return view.subviews.contains { containsRowOwner(in: $0, id: id) }
    }

    private static func describe(_ element: NSObject) -> String {
        "\(type(of: element)) \(identifier(element)) [\(element.accessibilityLabel ?? "no accessible touch target")] \(element.accessibilityFrame)"
    }

    /// Calibrate in the app's actual foreground window so AX and touch coordinates share a screen.
    private static func calibrate(in windows: [UIWindow]) -> [String] {
        guard let window = windows.first(where: \.isKeyWindow) else { return ["no foreground key window"] }
        let box = UIView(frame: CGRect(x: window.bounds.midX - 60, y: window.bounds.midY - 35, width: 120, height: 70))
        window.addSubview(box)
        defer { box.removeFromSuperview() }
        let button = UIControl(frame: box.bounds.insetBy(dx: 8, dy: 8))
        button.isAccessibilityElement = true
        button.accessibilityIdentifier = "calibration.save"
        box.addSubview(button)
        let target = LayoutTarget(identifier: "calibration.save", label: "",
                                  frame: UIAccessibility.convertToScreenCoordinates(button.bounds, in: button))
        var issues: [String] = []
        if let hit = mismatch(target, in: windows) { issues.append("uncovered button hit \(hit)") }
        let inner = UIView(frame: button.bounds)
        button.addSubview(inner)
        var rawView: UIView?
        let ownedMismatch = mismatch(target, in: windows, recordReceiver: { rawView = $0 })
        if let ownedMismatch { issues.append("owned button content hit \(ownedMismatch)") }
        if rawView !== inner { issues.append("owned button content did not report its actual inner receiver") }
        inner.removeFromSuperview()
        let interceptor = UIControl(frame: button.bounds.insetBy(dx: 4, dy: 4))
        interceptor.isAccessibilityElement = false
        button.addSubview(interceptor)
        let point = window.convert(target.center, from: window.screen.coordinateSpace)
        if window.hitTest(point, with: nil) !== interceptor { issues.append("nested-control fixture missed its intercepting control") }
        if mismatch(target, in: windows)?.contains("UIControl") != true { issues.append("unlabelled nested control escaped detection") }
        interceptor.removeFromSuperview()
        let cover = UIButton(frame: button.frame)
        cover.isAccessibilityElement = true
        cover.accessibilityIdentifier = "calibration.cover"
        box.addSubview(cover)
        if mismatch(target, in: windows)?.contains("calibration.cover") != true { issues.append("named sibling overlay escaped detection") }
        cover.removeFromSuperview()
        box.addSubview(UIView(frame: button.frame))
        if mismatch(target, in: windows) == nil { issues.append("unnamed sibling overlay escaped detection") }
        let cell = UICollectionViewCell(frame: button.frame)
        box.addSubview(cell)
        cell.layoutIfNeeded()
        let marker = DemoLayoutRowOwner.Owner()
        marker.rowID = "agent.row.calibration"
        marker.isUserInteractionEnabled = false
        cell.contentView.addSubview(marker)
        let row = LayoutTarget(identifier: marker.rowID, label: "First Agent",
                               frame: UIAccessibility.convertToScreenCoordinates(cell.bounds.insetBy(dx: 4, dy: 8), in: cell))
        if let hit = mismatch(row, in: windows) { issues.append("owned cell content hit \(hit)") }
        marker.rowID = "agent.row.other"
        if mismatch(row, in: windows) == nil { issues.append("another Agent's cell escaped detection") }
        marker.rowID = row.identifier
        cell.contentView.addSubview(UIView(frame: cell.contentView.bounds))
        if mismatch(row, in: windows) == nil { issues.append("overlay inside the Agent cell escaped detection") }
        return issues
    }
}
#endif
