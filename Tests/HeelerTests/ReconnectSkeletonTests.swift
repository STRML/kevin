import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Invisible reconnect grace and skeletons")
struct ReconnectSkeletonTests {
    @Test func graceStaysQuietDuringShortRecoveryThenResetsToIdle() async throws {
        let grace = ReconnectVisibilityGrace(quietDuration: .milliseconds(120))
        #expect(grace.phase == .idle)
        #expect(!grace.isActive)

        grace.update(isRecovering: true)
        #expect(grace.phase == .quiet)
        #expect(grace.isQuiet)
        #expect(!grace.isExtended)

        // Recovery completing inside the quiet window never escalates to extended chrome.
        try await Task.sleep(for: .milliseconds(35))
        grace.update(isRecovering: false)
        #expect(grace.phase == .idle)

        // Waiting past the original deadline must not spuriously escalate after reset.
        try await Task.sleep(for: .milliseconds(120))
        #expect(grace.phase == .idle)
    }

    @Test func graceEscalatesToExtendedWhenRecoveryOutlastsQuietWindow() async throws {
        let grace = ReconnectVisibilityGrace(quietDuration: .milliseconds(50))

        grace.update(isRecovering: true)
        #expect(grace.isQuiet)

        // Repeated true updates during quiet window do not restart the timer.
        try await Task.sleep(for: .milliseconds(25))
        grace.update(isRecovering: true)
        try await Task.sleep(for: .milliseconds(60))
        #expect(grace.phase == .extended)
        #expect(grace.isExtended)

        grace.update(isRecovering: false)
        #expect(grace.phase == .idle)
    }

    @Test func snapshotHostBoxCapturesNothingWhenDetachedFromWindow() {
        let box = TerminalSnapshotHostBox()
        #expect(box.captureSnapshot() == nil)

        let unattached = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        box.containerView = unattached
        #expect(box.captureSnapshot() == nil)
    }

    @Test func skeletonViewsLayoutCleanlyInUIHostingController() {
        let palette = TerminalThemeOption.followSystem.palette(for: .dark)
        let views: [AnyView] = [
            AnyView(ReconnectShimmerHairline(tint: palette.foreground)),
            AnyView(TerminalReconnectSkeleton(palette: palette)),
            AnyView(ChatConversationSkeleton(caption: "Looking for the conversation…")),
            AnyView(ConsoleListSkeleton(caption: "Connecting to Dunkin' Idaho…")),
        ]
        for view in views {
            let host = UIHostingController(rootView: view)
            host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            #expect(host.view.bounds.width == 390)
            #expect(host.view.bounds.height == 640)
        }
    }
}
