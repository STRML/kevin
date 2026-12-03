#if DEBUG
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// The one capsule header the swarm sheet and the Swarms tab share: a Close or Back button at the leading edge, the
/// room's title in a capsule between, and a ··· menu at the trailing edge, each side button as wide as the other so
/// the title sits at the centre.
@MainActor
@Suite("Swarm header", .serialized)
struct SwarmHeaderTests {
    private static let margin: CGFloat = 16
    private static let slack: CGFloat = 2

    private struct Frames {
        var leading: CGRect
        var title: CGRect
        var menu: CGRect
    }

    /// Accessibility frames are in screen space; these are in the window's.
    static func elements(in window: UIWindow) -> [(label: String, frame: CGRect)] {
        var found: [(String, CGRect)] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if element.isAccessibilityElement, let label = element.accessibilityLabel, !label.isEmpty {
                found.append((label, window.convert(element.accessibilityFrame, from: window.screen.coordinateSpace)))
            }
            if let children = element.accessibilityElements {
                for case let child as NSObject in children { visit(child) }
            } else {
                let count = element.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
            (element as? UIView)?.subviews.forEach(visit)
        }
        visit(window)
        return found
    }

    private func measure(width: CGFloat, leading: SwarmHeaderLeading, leadingLabel: String, title: String) async throws -> Frames {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 300)
        window.rootViewController = UIHostingController(
            rootView: VStack {
                SwarmHeader(title: title, leading: leading, onLeading: {}) { Button("Open in terminal") {} }
                    .padding(.horizontal, Self.margin)
                Spacer()
            })
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        #expect(window.bounds.width == width, "the window is \(window.bounds.width) wide, not \(width)")
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        var previous: [String]?
        for _ in 0..<200 {
            window.layoutIfNeeded()
            let found = Self.elements(in: window)
            let labels = found.map(\.label)
            if labels.contains(leadingLabel), labels.contains(title), labels.contains("More"), labels == previous {
                func frame(_ label: String) -> CGRect { found.first { $0.label == label }?.frame ?? .zero }
                return Frames(leading: frame(leadingLabel), title: frame(title), menu: frame("More"))
            }
            previous = labels
            try await Task.sleep(for: .milliseconds(30))
        }
        Issue.record("the header never showed \(leadingLabel), \(title) and More at \(Int(width)) pt")
        return Frames(leading: .zero, title: .zero, menu: .zero)
    }

    private func check(_ frames: Frames, width: CGFloat) {
        let label = "\(Int(width)) pt"
        #expect(abs(frames.leading.minX - Self.margin) <= Self.slack, "the leading button starts at \(frames.leading.minX) (\(label))")
        #expect(
            abs(frames.menu.maxX - (width - Self.margin)) <= Self.slack, "the menu ends at \(frames.menu.maxX) (\(label))")
        #expect(
            abs(frames.title.midX - width / 2) <= Self.slack, "the title is centred at \(frames.title.midX) (\(label))")
        #expect(frames.title.minX > frames.leading.maxX, "the title overlaps the leading button (\(label))")
        #expect(frames.title.maxX < frames.menu.minX, "the title overlaps the menu (\(label))")
        #expect(frames.leading.height >= 44 - Self.slack && frames.menu.height >= 44 - Self.slack, "a button is under 44 pt tall (\(label))")
    }

    @Test(arguments: [CGFloat(466), CGFloat(390)])
    func closeTitleAndMenuSpanTheWidthAndTheTitleIsCentred(width: CGFloat) async throws {
        let frames = try await measure(width: width, leading: .close, leadingLabel: "Close", title: "Round 5")
        check(frames, width: width)
    }

    @Test func aTitleTooLongForTheRowTruncatesBetweenTheButtons() async throws {
        let title = "A swarm room named for a very long task that would run past both buttons"
        let frames = try await measure(width: 390, leading: .close, leadingLabel: "Close", title: title)
        check(frames, width: 390)
    }

    @Test func backTakesTheLeadingPlaceOnTheTab() async throws {
        let frames = try await measure(width: 466, leading: .back, leadingLabel: "Back", title: "heeler-cmux")
        check(frames, width: 466)
    }
}
#endif
