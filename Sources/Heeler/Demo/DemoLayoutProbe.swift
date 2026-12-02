#if DEBUG && targetEnvironment(simulator)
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

enum LayoutWait: String, Codable { case swarmListed, boardLive }

struct LayoutRequest: Codable {
    var wait: LayoutWait? = nil
    let run: UUID
    let id: UUID
    let targets: [LayoutTarget]
}

struct LayoutResponse: Codable {
    let id: UUID
    /// Nil when the touch and accessibility receiver identify the requested control.
    let hits: [String?]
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
                let reply = LayoutResponse(id: request.id, hits: request.targets.map { mismatch($0, in: windows) })
                do {
                    try JSONEncoder().encode(reply).write(to: output, options: .atomic)
                    previous = request.id
                } catch { return }
            }
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        }
    }

    static func mismatch(_ target: LayoutTarget, in windows: [UIWindow]) -> String? {
        for window in windows {
            let local = window.convert(target.center, from: window.screen.coordinateSpace)
            guard let receiver = window.hitTest(local, with: nil) else { continue }
            var view: UIView? = receiver
            while let current = view {
                if current.isAccessibilityElement {
                    return mismatch(target, with: current)
                }
                // Resolve virtual SwiftUI controls inside the actual touch receiver.
                // A sibling overlay must never fall through to the window's AX tree.
                if let hit = current.accessibilityHitTest(target.center, event: nil) as? NSObject,
                   hit.isAccessibilityElement { return mismatch(target, with: hit) }
                // UIKit may deliver the touch to a label/image inside a control.
                // Only search upward inside that control, never across siblings.
                guard let parent = current.superview, parent is UIControl || parent.isAccessibilityElement else { break }
                view = parent
            }
            return "\(type(of: receiver)) [no accessible touch target]"
        }
        return "no application window"
    }

    private static func mismatch(_ target: LayoutTarget, with hit: NSObject) -> String? {
        let id = (hit as? any UIAccessibilityIdentification)?.accessibilityIdentifier ?? ""
        let label = hit.accessibilityLabel ?? ""
        let frame = hit.accessibilityFrame
        let sameName = target.identifier.isEmpty ? (!target.label.isEmpty && label == target.label) : id == target.identifier
        let sameFrame = abs(target.frame.minX - frame.minX) < 1 && abs(target.frame.minY - frame.minY) < 1
            && abs(target.frame.maxX - frame.maxX) < 1 && abs(target.frame.maxY - frame.maxY) < 1
        if sameName && sameFrame { return nil }
        return "\(type(of: hit)) \(id) [\(label)] \(frame)"
    }
}
#endif
