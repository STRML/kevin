import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Keys keyboard", .serialized)
struct TerminalKeysKeyboardTests {
    @Test func theShellInputRowStaysAboveTheKeyboardWhenConsoleTabsMove() async throws {
        let suite = "shell-nav-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = TerminalKeyConfiguration()
        preferences.showsNativeRow = false
        preferences.navigationAtTopWhileTyping = false
        defaults.set(preferences.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)

        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center) { $0.height }
        let store = ShellTerminalStore(identity: .init(paneID: "shell", tabID: "tab", terminalID: "term"),
            transportGeneration: nil, isOnStage: { true }, runTerminal: { _, _ in throw CancellationError() })
        let settings = TerminalSettings(themes: .init(defaults: defaults), zoom: .init(defaults: defaults),
            fonts: .init(defaults: defaults), snippets: .init(defaults: defaults))
        let shell = ShellTerminalView(store: store, agentID: .init(hostID: UUID(), paneID: "shell"),
            terminal: settings, activity: AppActivityCoordinator(), isReturning: false, managesLifecycle: false,
            keyboardInsetOverride: inset, onBack: {})
        let host = UIHostingController(rootView: shell.defaultAppStorage(defaults).transaction { $0.animation = nil })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let frame = CGRect(x: 0, y: window.bounds.maxY - 250, width: window.bounds.width, height: 250)
        center.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: frame, UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval.zero])
        try #require(await Self.eventually { inset.height == 250 })
        window.layoutIfNeeded()

        func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews {
                if let match = descendant(type, in: child) { return match }
            }
            return nil
        }
        let surface = try #require(descendant(HeelerTerminalView.self, in: host.view))
        let bottom = try #require(descendant(PinnedPasteView.self, in: host.view))
        let bottomY = bottom.convert(bottom.bounds, to: host.view).midY
        let before = surface.convert(surface.bounds, to: host.view)
        preferences.navigationAtTopWhileTyping = true
        defaults.set(preferences.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(20))
            window.layoutIfNeeded()
            let row = try #require(descendant(PinnedPasteView.self, in: host.view))
            #expect(row === bottom)
            #expect(abs(row.convert(row.bounds, to: host.view).midY - bottomY) <= 1)
            #expect(surface.convert(surface.bounds, to: host.view) == before)
        }
        #expect(before.maxY <= bottomY)
        #expect(bottomY <= frame.minY)
    }

    @Test func movingABottomTabBarRebasesAnAlreadyVisibleKeyboardWithoutAnotherFrame() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        window.rootViewController = owner
        window.isHidden = false
        defer { window.isHidden = true }
        let anchor = UIView()
        owner.view.addSubview(anchor)
        owner.additionalSafeAreaInsets.bottom = 49
        window.layoutIfNeeded()
        let oldEdge = try #require(TerminalKeyboardInset.contentBottomInset(of: anchor, in: window))
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center) { $0.height - oldEdge }
        inset.attach(to: window, contentAnchor: anchor)
        let frame = CGRect(x: 0, y: 300, width: 390, height: 340)
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: frame,
                       UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval.zero])
        try #require(inset.keyboardRideCoverage == frame.height)
        try #require(await Self.eventually { inset.height > 0 })
        let before = inset.height
        owner.additionalSafeAreaInsets.bottom = 0
        window.layoutIfNeeded()
        inset.contentEdgeDidChange()
        #expect(abs(inset.height - before - 49) <= 1)
        #expect(abs(inset.keyboardRideRaise - inset.height) <= 1)
    }

    /// Skills sits right beside the control keys when the agent has a skills
    /// source; without one the tab does not exist at all.
    @Test func skillsTabAppearsOnlyWithASkillsContext() throws {
        let suiteName = "hm-keys-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = TerminalSettings(
            themes: TerminalThemeSettings(defaults: defaults),
            zoom: TerminalZoomSettings(defaults: defaults),
            fonts: TerminalFontSettings(defaults: defaults),
            snippets: SnippetStore(defaults: defaults))

        let plain = TerminalKeysContext(settings: settings, manageSnippets: {})
        #expect(plain.tabs == [.controls, .snippets, .appearance])

        let withSkills = TerminalKeysContext(
            settings: settings,
            skills: TerminalSkillsContext(store: SkillsPaneStore { _ in [] }),
            manageSnippets: {})
        #expect(withSkills.tabs == [.controls, .skills, .snippets, .appearance])
    }

    /// The in-place swap back to Text passes through a transient will-hide
    /// that zeroes the measured inset while the terminal keeps first
    /// responder. Reading hidden off the height alone tore the input row down
    /// for a frame and let it ride back up with the keyboard.
    @Test func aTransientZeroInsetDoesNotHideTheInputRowMidSwap() {
        // The regression: height dipped to zero mid-swap, responder retained.
        #expect(
            ShellTerminalView.keyboardPresentation(
                mode: .text, insetHeight: 0, keyboardIsUp: true) == .system)

        #expect(
            ShellTerminalView.keyboardPresentation(
                mode: .text, insetHeight: 336, keyboardIsUp: true) == .system)
        // A real dismissal resigns first responder before its will-hide.
        #expect(
            ShellTerminalView.keyboardPresentation(
                mode: .text, insetHeight: 0, keyboardIsUp: false) == .hidden)
        // Keys mode is the tools presentation no matter what the inset says.
        #expect(
            ShellTerminalView.keyboardPresentation(
                mode: .controls, insetHeight: 0, keyboardIsUp: true) == .tools)
    }

    /// A hardware keyboard attaching hides the system keyboard while the
    /// shell terminal keeps first responder, so Text stays `.system`. Its
    /// inset must follow the confirmed dismissal to zero instead of keeping a
    /// keyboard-sized band.
    @Test func aConfirmedHardwareKeyboardDismissalReleasesTheShellTextPin() async throws {
        let center = NotificationCenter()
        let clock = ManualClock()
        let inset = Self.makeInset(center: center, clock: clock)
        let text = ShellTerminalView.keyboardPresentation(
            mode: .text, insetHeight: 0, keyboardIsUp: true)
        #expect(text == .system)

        center.post(
            name: UIResponder.keyboardWillShowNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(
                x: 0, y: 500, width: 402, height: 370)])
        try #require(await clock.pass(TerminalKeyboardInset.coalesceDelay))
        try #require(await Self.eventually { inset.height == 336 })
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        #expect(ShellTerminalView.keyboardLayout(
            inset: inset, presentation: text).contentInset == 336)

        try #require(await clock.pass(TerminalKeyboardInset.dismissalConfirmationDelay))
        try #require(await Self.eventually { inset.isSoftwareKeyboardDismissed })
        #expect(ShellTerminalView.keyboardLayout(
            inset: inset, presentation: text).contentInset == 0)
    }

    @Test func shellRowChoiceMigratesWithoutOverwritingNewKeyboardSettings() throws {
        let name = "shell-row-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "shell-terminal.shortcut-row")
        TerminalKeyConfiguration.migrateShellRow(in: defaults)
        let saved = try #require(defaults.string(forKey: TerminalKeyConfiguration.defaultsKey))
        #expect(!TerminalKeyConfiguration(rawValue: saved).showsNativeRow)
        defaults.set(true, forKey: "shell-terminal.shortcut-row")
        TerminalKeyConfiguration.migrateShellRow(in: defaults)
        #expect(defaults.string(forKey: TerminalKeyConfiguration.defaultsKey) == saved)
    }

    /// Keys suppresses the system keyboard, so its will-hide is a real
    /// dismissal and gets confirmed while the dock is up. Switching back to
    /// Text must restore the pre-show pin before UIKit's frame arrives, or
    /// the terminal drops to the bottom and rides back up with the keyboard.
    @Test func keysToTextKeepsThePreShowPinAfterAConfirmedDismissal() async throws {
        let center = NotificationCenter()
        let clock = ManualClock()
        let inset = Self.makeInset(center: center, clock: clock)

        center.post(
            name: UIResponder.keyboardWillShowNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(
                x: 0, y: 500, width: 402, height: 370)])
        try #require(await clock.pass(TerminalKeyboardInset.coalesceDelay))
        try #require(await Self.eventually { inset.height == 336 })

        ShellTerminalView.prepareKeyboardMode(.controls, inset: inset)
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        try #require(await clock.pass(TerminalKeyboardInset.dismissalConfirmationDelay))
        try #require(await Self.eventually { inset.isSoftwareKeyboardDismissed })
        #expect(ShellTerminalView.keyboardLayout(
            inset: inset, presentation: .tools).contentInset == 336)

        ShellTerminalView.prepareKeyboardMode(.text, inset: inset)
        let text = ShellTerminalView.keyboardPresentation(
            mode: .text, insetHeight: inset.height, keyboardIsUp: true)
        #expect(text == .system)
        #expect(!inset.isSoftwareKeyboardDismissed)
        #expect(ShellTerminalView.keyboardLayout(
            inset: inset, presentation: text).contentInset == 336)

        center.post(
            name: UIResponder.keyboardWillShowNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(
                x: 0, y: 500, width: 402, height: 370)])
        #expect(!inset.isConfirmingDismissal)
        try #require(await clock.pass(TerminalKeyboardInset.coalesceDelay))
        try #require(await Self.eventually { inset.height == 336 })
        #expect(ShellTerminalView.keyboardLayout(
            inset: inset, presentation: text).contentInset == 336)
    }

    @Test func everyTabHasItsOwnIconAndLabel() {
        let icons = Set(TerminalKeysTab.allCases.map(\.systemImageName))
        let labels = Set(TerminalKeysTab.allCases.map(\.accessibilityLabel))

        #expect(icons.count == TerminalKeysTab.allCases.count)
        #expect(labels.count == TerminalKeysTab.allCases.count)
        for icon in icons {
            #expect(UIImage(systemName: icon) != nil, "missing SF Symbol \(icon)")
        }
    }

    /// Polls instead of sleeping a fixed time, so a loaded runner cannot
    /// outlast a hard-coded margin.
    private static func eventually(
        timeout: Duration = .seconds(5),
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// A shell terminal's inset, measuring a 336pt keyboard, whose timers
    /// wait on `clock`.
    private static func makeInset(
        center: NotificationCenter, clock: ManualClock
    ) -> TerminalKeyboardInset {
        TerminalKeyboardInset(
            notificationCenter: center, measure: { _ in 336 },
            sleep: clock.parkedSleep(for:), handoffSleep: clock.parkedSleep(for:))
    }
}

@MainActor
@Suite("Keyboard ride", .serialized)
struct KeyboardRideTests {
    private static func post(
        _ name: Notification.Name, on center: NotificationCenter, duration: TimeInterval = 0.25
    ) {
        center.post(
            name: name, object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 500, width: 402, height: 336),
                UIResponder.keyboardAnimationDurationUserInfoKey: duration,
            ])
    }

    @Test func theRideStartsWithThePresentationWhileTheLayoutCoalesces() {
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center, measure: { _ in 336 })
        Self.post(UIResponder.keyboardWillShowNotification, on: center)
        #expect(inset.keyboardRideTarget == 336)
        #expect(inset.height == 0, "the layout folds in the presentation's follow-up frame")
    }

    @Test func theRideFallsWithTheDismissal() {
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center, measure: { _ in 336 })
        Self.post(UIResponder.keyboardWillShowNotification, on: center)
        Self.post(UIResponder.keyboardWillHideNotification, on: center)
        #expect(inset.keyboardRideTarget == 0)
        #expect(inset.height == 0)
    }

    @Test func aHandoffFreezesTheRide() {
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center, measure: { _ in 336 })
        let id = inset.beginResponderHandoff()
        Self.post(UIResponder.keyboardWillShowNotification, on: center)
        #expect(inset.keyboardRideTarget == 0)
        inset.cancelResponderHandoff(id)
    }

    @Test func aKeyboardThatDoesNotAnimateMovesTheRideAtOnce() {
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center, measure: { _ in 336 })
        Self.post(UIResponder.keyboardWillShowNotification, on: center, duration: 0)
        #expect(inset.keyboardRideCoverage == 336)
    }

    @Test func theRideReachesTheKeyboardFrameByFrame() async throws {
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(notificationCenter: center, measure: { _ in 336 })
        Self.post(UIResponder.keyboardWillShowNotification, on: center)
        #expect(inset.keyboardRideCoverage == 0)
        try await Task.sleep(for: .seconds(1))
        #expect(inset.keyboardRideCoverage == 336)
    }

    @Test func theMotionRunsOnTheNotificationsClock() {
        let motion = KeyboardRideMotion(from: 0, target: 335, start: 100, initialVelocity: 0)
        let expected = KeyboardRideMotion.spring.value(target: 335.0, initialVelocity: 0.0, time: 0.1)
        #expect(abs(motion.coverage(at: 100.1) - expected) < 0.01)
        #expect(motion.coverage(at: 100) == 0)
        #expect(motion.isSettled(at: 100 + KeyboardRideMotion.spring.settlingDuration))
    }

    @Test func frameInWindowTracksPresentationAndClearsOnDismiss() async throws {
        let center = NotificationCenter()
        let clock = ManualClock()
        let frame = CGRect(x: 0, y: 611, width: 669, height: 340)
        let inset = TerminalKeyboardInset(
            notificationCenter: center,
            measure: { _ in 320 },
            sleep: clock.parkedSleep(for:),
            handoffSleep: clock.parkedSleep(for:))
        center.post(
            name: UIResponder.keyboardWillShowNotification, object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: frame,
                UIResponder.keyboardAnimationDurationUserInfoKey: 0.25,
            ])
        try #require(await clock.pass(TerminalKeyboardInset.coalesceDelay))
        for _ in 0..<20 where inset.height == 0 {
            await Task.yield()
        }
        #expect(inset.height == 320)
        #expect(inset.frameInWindow == frame)

        center.post(
            name: UIResponder.keyboardWillHideNotification, object: nil,
            userInfo: [UIResponder.keyboardAnimationDurationUserInfoKey: 0.25])
        #expect(inset.height == 0)
        #expect(inset.frameInWindow == .zero)
    }

    @Test func sidebarOcclusionMatchesOverlappingKeyboardAndIgnoresNonOverlappingFloatingKeyboard() {
        // Duo portrait sidebar overlay on the left (380pt wide, 951pt window, 20pt home indicator).
        let sidebar = CGRect(x: 0, y: 0, width: 380, height: 951)
        let dockedDuoKeyboard = CGRect(x: 0, y: 611, width: 669, height: 340)
        #expect(TerminalKeyboardInset.occlusion(
            of: sidebar, safeBottomY: 931, keyboardHeight: 320, keyboardFrame: dockedDuoKeyboard) == 320)

        // Regular-width with a visible 49pt tab bar above the 20pt home indicator (safeBottomY = 882).
        #expect(TerminalKeyboardInset.occlusion(
            of: sidebar, safeBottomY: 882, keyboardHeight: 320, keyboardFrame: dockedDuoKeyboard) == 271)

        // Floating iPad keyboard parked on the detail column to the right does not occlude the sidebar.
        let floatingRightKeyboard = CGRect(x: 420, y: 500, width: 320, height: 280)
        #expect(TerminalKeyboardInset.occlusion(
            of: sidebar, safeBottomY: 931, keyboardHeight: 280, keyboardFrame: floatingRightKeyboard) == 0)

        // Hidden keyboard yields zero occlusion even with a stale frame.
        #expect(TerminalKeyboardInset.occlusion(
            of: sidebar, safeBottomY: 931, keyboardHeight: 0, keyboardFrame: dockedDuoKeyboard) == 0)

        // Unmeasured column frame falls back to keyboardHeight so first layout does not jump.
        #expect(TerminalKeyboardInset.occlusion(
            of: .zero, safeBottomY: 0, keyboardHeight: 320, keyboardFrame: dockedDuoKeyboard) == 320)
    }
}
