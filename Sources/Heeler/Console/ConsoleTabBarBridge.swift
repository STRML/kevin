import SwiftUI
import UIKit

/// What the Console's regular-width tab bar needs from UIKit, which SwiftUI
/// offers no handle for. An iPad beside its sidebar hides the bar, which
/// leaves a wide iPhone's. Lives in a list tab's content, so the
/// tab bar controller it reaches is the Console's own.
///
/// A compact Agent push hides the bar as well. SwiftUI's own hide reaches
/// the pushed detail's bottom safe area only once the push settles, so the
/// detail would lay its input chrome out a bar's height too high and then
/// drop it. Hiding the bar as soon as it is asked keeps that inset out of
/// the detail's first layout.
///
/// A bridge in a tab off screen gets no updates, and one that kept its own
/// last request hid the bar of a list that needs it: a window narrowing
/// from beside the sidebar brought back a tab whose bridge last saw the
/// sidebar. Every bridge reads the latest request from one shared
/// `Request`, and holds the bar to it in both directions.
///
/// A tab shown for the first time after launch is laid out with the
/// floating bar inside its top safe area: its split view starts a bar's
/// height too low, until a later visit or a rotation recomputes it. A change
/// of the bar's visibility recomputes it at once.
///
/// The bar's glass also ignores `toolbarColorScheme(_:for: .tabBar)`, so
/// over a dark terminal it renders a light glass on near-black: a flat gray
/// pill with dark labels. The bar takes the terminal's chrome scheme here
/// instead, as the status bar above it does, and gives it back when the
/// list tab leaves the screen.
struct ConsoleTabBarBridge: UIViewRepresentable {
    /// The scheme the floating bar renders in; nil follows the app.
    let chromeScheme: ColorScheme?
    /// Whether the bar should be hidden.
    let hidesBar: Bool
    /// Shared by the bridges of every tab of one Console.
    let request: Request
    /// Called when the user taps the already-selected Agents tab in the bar.
    var onReselectAgentsTab: (@MainActor () -> Void)? = nil

    /// What the Console last asked of its bar.
    @MainActor
    final class Request {
        fileprivate var chromeScheme: ColorScheme?
        fileprivate var hidesBar = false
        fileprivate var onReselectAgentsTab: (@MainActor () -> Void)?
    }

    func makeUIView(context: Context) -> BridgeView {
        BridgeView(request: request)
    }

    func updateUIView(_ view: BridgeView, context: Context) {
        request.hidesBar = hidesBar
        request.chromeScheme = chromeScheme
        if let onReselectAgentsTab {
            request.onReselectAgentsTab = onReselectAgentsTab
        }
        view.applyRequest()
    }

    final class BridgeView: UIView {
        /// The bridge that last styled each tab bar controller's chrome. A
        /// tab switch can bring the arriving tab's bridge into the window
        /// before the leaving one goes; only the owner resets the style.
        private static let owners =
            NSMapTable<UITabBarController, BridgeView>.weakToWeakObjects()
        private static let tapObservers =
            NSMapTable<UITabBarController, TabReselectObserver>.weakToStrongObjects()

        private let request: Request
        private var hasSettledSafeArea = false
        private weak var styledController: UITabBarController?
        private weak var lastVisibilityController: UITabBarController?
        private weak var lastWindow: UIWindow?
        private var lastAppliedHidden: Bool?
        private var visibilityApplyScheduled = false
        private var lastChromeStyle: UIUserInterfaceStyle?
        private var lastChromeSubviewSignature = 0
        #if DEBUG
        private(set) var visibilityMutationCount = 0
        private(set) var deferredVisibilityScheduleCount = 0
        #endif

        init(request: Request) {
            self.request = request
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is unavailable")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // Leaving for Hosts or Settings, whose bar follows the app.
            guard let window else {
                lastWindow = nil
                return resetChromeScheme()
            }
            let windowTransition = lastWindow !== window
            lastWindow = window
            // A bar hidden after the first layout leaves its height in the
            // split view columns' top insets until the window resizes.
            // Hidden now, it never adds it.
            applyVisibility(fromLayout: false, fromWindowMove: windowTransition)
            applyChromeScheme()
            attachTabReselectObserver()
            // The floating bar is regular width's; a compact bar sits at the
            // bottom, outside the safe area in question.
            guard !hasSettledSafeArea, traitCollection.horizontalSizeClass == .regular
            else { return }
            hasSettledSafeArea = true
            // After the layout pass that attached this tab; toggling during
            // it leaves the stale inset in place.
            Task { @MainActor [weak self] in self?.settleSafeArea() }
        }

        func applyRequest() {
            applyVisibility(fromLayout: false)
            applyChromeScheme()
            attachTabReselectObserver()
        }

        /// Without animation either way: hidden at once for the reasons
        /// above, and shown as SwiftUI shows it. Never mutates synchronously
        /// from `layoutSubviews`; coalesces at most one deferred pass when
        /// state genuinely changed or UIKit flipped visibility back.
        private func applyVisibility(fromLayout: Bool, fromWindowMove: Bool = false) {
            guard window != nil, let controller = tabBarController else { return }
            let desired = request.hidesBar
            let stateChanged = lastVisibilityController !== controller || lastAppliedHidden != desired
            let mismatch = controller.isTabBarHidden != desired || (desired && !controller.tabBar.isHidden)
            guard stateChanged || mismatch else {
                if fromWindowMove, desired {
                    scheduleDeferredVisibilityApply()
                }
                return
            }
            if fromLayout {
                scheduleDeferredVisibilityApply()
                return
            }
            mutateVisibility(controller: controller, desired: desired)
            if desired {
                // UIKit's tab bar controller can restore tabBar visibility on
                // the next run-loop turn after a genuine hide transition.
                scheduleDeferredVisibilityApply()
            }
        }

        private func scheduleDeferredVisibilityApply() {
            guard !visibilityApplyScheduled else { return }
            visibilityApplyScheduled = true
            #if DEBUG
            deferredVisibilityScheduleCount += 1
            #endif
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.visibilityApplyScheduled = false
                self.applyDeferredVisibility()
            }
        }

        private func applyDeferredVisibility() {
            guard window != nil, let controller = tabBarController else { return }
            mutateVisibility(controller: controller, desired: request.hidesBar)
        }

        private func mutateVisibility(controller: UITabBarController, desired: Bool) {
            if controller.isTabBarHidden != desired {
                controller.setTabBarHidden(desired, animated: false)
                #if DEBUG
                visibilityMutationCount += 1
                #endif
            }
            if desired, !controller.tabBar.isHidden {
                controller.tabBar.isHidden = true
                #if DEBUG
                visibilityMutationCount += 1
                #endif
            }
            lastVisibilityController = controller
            lastAppliedHidden = desired
        }

        /// The bar's views can be rebuilt by a rotation, fold, or tab switch.
        override func layoutSubviews() {
            super.layoutSubviews()
            applyVisibility(fromLayout: true)
            applyChromeScheme()
        }

        private var tabBarController: UITabBarController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UITabBarController { return controller }
                responder = current.next
            }
            return nil
        }

        /// Hides and shows the bar within one turn of the run loop, so
        /// nothing renders in between and the visibility ends where it was.
        private func settleSafeArea() {
            guard window != nil, let controller = tabBarController else { return }
            let isHidden = controller.isTabBarHidden
            controller.setTabBarHidden(!isHidden, animated: false)
            controller.setTabBarHidden(isHidden, animated: false)
        }

        /// Every view of the tab bar controller except the one holding the
        /// selected tab's content (this view's own ancestor) is bar chrome.
        /// Only the tab on screen may style it; the others are out of the
        /// window.
        private func applyChromeScheme() {
            guard window != nil, let controller = tabBarController else { return }
            let style: UIUserInterfaceStyle =
                switch request.chromeScheme {
                case .dark: .dark
                case .light: .light
                default: .unspecified
                }
            let subviews = controller.view.subviews
            let signature = subviews.reduce(0) { $0 ^ ObjectIdentifier($1).hashValue }
            if styledController === controller,
                Self.owners.object(forKey: controller) === self,
                lastChromeStyle == style,
                lastChromeSubviewSignature == signature
            {
                return
            }
            for chrome in subviews where !isDescendant(of: chrome) {
                if chrome.overrideUserInterfaceStyle != style {
                    chrome.overrideUserInterfaceStyle = style
                }
            }
            styledController = controller
            lastChromeStyle = style
            lastChromeSubviewSignature = signature
            Self.owners.setObject(self, forKey: controller)
        }

        private func resetChromeScheme() {
            let controller = styledController
            styledController = nil
            lastChromeStyle = nil
            lastChromeSubviewSignature = 0
            guard let controller,
                Self.owners.object(forKey: controller) === self
            else { return }
            for chrome in controller.view.subviews
            where chrome.overrideUserInterfaceStyle != .unspecified {
                chrome.overrideUserInterfaceStyle = .unspecified
            }
            Self.owners.removeObject(forKey: controller)
        }

        private func attachTabReselectObserver() {
            guard window != nil, let controller = tabBarController else { return }
            if let existing = Self.tapObservers.object(forKey: controller) {
                existing.request = request
                return
            }
            let observer = TabReselectObserver(controller: controller, request: request)
            Self.tapObservers.setObject(observer, forKey: controller)
        }
    }

    /// Detects taps on the already-selected Agents tab (index 0) across both
    /// classic `UITabBar` and iOS 26 floating glass tab bars without replacing
    /// SwiftUI's `UITabBarControllerDelegate`.
    @MainActor
    final class TabReselectObserver: NSObject, UIGestureRecognizerDelegate {
        private weak var controller: UITabBarController?
        fileprivate var request: Request
        private var armedOnAgents = false
        private lazy var tapRecognizer: UITapGestureRecognizer = {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            return recognizer
        }()

        init(controller: UITabBarController, request: Request) {
            self.controller = controller
            self.request = request
            super.init()
            controller.view.addGestureRecognizer(tapRecognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            armedOnAgents = false
            guard let controller,
                !controller.isTabBarHidden,
                !controller.tabBar.isHidden,
                controller.selectedIndex == 0,
                let touchView = touch.view
            else { return false }
            // Ignore touches inside the active tab's content hierarchy; only
            // touches on the tab bar chrome itself qualify.
            if let selectedContent = controller.selectedViewController?.view,
                touchView.isDescendant(of: selectedContent)
            {
                return false
            }
            guard let chromeRoot = Self.chromeAncestor(of: touchView, in: controller) else {
                return false
            }
            let pointInChrome = touch.location(in: chromeRoot)
            let itemCount = max(
                1,
                controller.tabBar.items?.count ?? controller.viewControllers?.count ?? 1)
            let hitAgents = Self.isLeadingTabHit(
                point: pointInChrome,
                touchView: touchView,
                in: chromeRoot,
                title: ConsoleTab.agents.title,
                itemCount: itemCount)
            armedOnAgents = hitAgents
            return hitAgents
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, armedOnAgents else { return }
            armedOnAgents = false
            // Defer one run-loop turn so UIKit finishes any tab switch first;
            // only fire when Agents stayed selected.
            DispatchQueue.main.async { [weak self] in
                guard let self, let controller = self.controller, controller.selectedIndex == 0 else {
                    return
                }
                self.request.onReselectAgentsTab?()
            }
        }

        private static func chromeAncestor(of view: UIView, in controller: UITabBarController) -> UIView? {
            if view.isDescendant(of: controller.tabBar) {
                return controller.tabBar
            }
            let selectedContent = controller.selectedViewController?.view
            for subview in controller.view.subviews where subview !== selectedContent {
                if view.isDescendant(of: subview) {
                    return subview
                }
            }
            return nil
        }

        static func isLeadingTabHit(
            point: CGPoint,
            touchView: UIView,
            in chromeRoot: UIView,
            title: String,
            itemCount: Int
        ) -> Bool {
            // Direct accessibility match on the touched control/ancestor.
            var cursor: UIView? = touchView
            while let current = cursor, current !== chromeRoot {
                if current.accessibilityLabel == title { return true }
                cursor = current.superview
            }
            // Match the rendered title label inside the tab bar chrome.
            if let labelFrame = findTitleFrame(title, in: chromeRoot) {
                let hitRect = CGRect(
                    x: labelFrame.minX - 24,
                    y: chromeRoot.bounds.minY,
                    width: labelFrame.width + 48,
                    height: chromeRoot.bounds.height)
                return hitRect.contains(point)
            }
            // Fallback to the leading 1/N slot of the visible tab bar chrome.
            let contentRect = visibleContentBounds(in: chromeRoot)
            guard contentRect.width > 0 else { return false }
            let slotWidth = contentRect.width / CGFloat(max(1, itemCount))
            let isRTL = chromeRoot.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let slotMinX = isRTL ? (contentRect.maxX - slotWidth) : contentRect.minX
            let slotRect = CGRect(
                x: slotMinX, y: contentRect.minY, width: slotWidth, height: contentRect.height)
            return slotRect.contains(point)
        }

        private static func findTitleFrame(_ title: String, in root: UIView) -> CGRect? {
            for subview in root.subviews where !subview.isHidden && subview.alpha > 0.01 {
                if let label = subview as? UILabel, label.text == title, !label.bounds.isEmpty {
                    return label.convert(label.bounds, to: root)
                }
                if let found = findTitleFrame(title, in: subview) {
                    return found
                }
            }
            return nil
        }

        private static func visibleContentBounds(in root: UIView) -> CGRect {
            var union = CGRect.null
            for subview in root.subviews
            where !subview.isHidden && subview.alpha > 0.01 && !subview.frame.isEmpty {
                union = union.union(subview.frame)
            }
            return union.isNull ? root.bounds : union
        }
    }
}
