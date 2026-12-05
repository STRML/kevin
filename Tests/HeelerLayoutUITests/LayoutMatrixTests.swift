#if DEBUG && targetEnvironment(simulator)
import XCTest

@MainActor
final class LayoutMatrixTests: XCTestCase {
    private let app = XCUIApplication()
    private let center = CGVector(dx: 0.5, dy: 0.5)
    private var run = UUID()

    private func launch(_ scene: String, pane: String? = nil, capture: String? = nil) throws {
        XCUIDevice.shared.orientation = .portrait
        run = UUID()
        app.launchArguments = ["--demo-screenshots", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if scene.hasPrefix("chat-") { app.launchArguments.append("--demo-chat") }
        if scene == "swarms" { app.launchArguments += ["-swarmRoomMode", "hive", "-swarmNativeHive", "YES"] }
        app.launchEnvironment = ["KEVIN_LAYOUT_RUN": run.uuidString, "KEVIN_LAYOUT_SCENE": scene]
        if let pane { app.launchEnvironment["KEVIN_LAYOUT_PANE"] = pane }
        if let capture {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: capture, withExtension: "ansi"))
            app.launchEnvironment["KEVIN_LAYOUT_ANSI"] = try Data(contentsOf: url).base64EncodedString()
        }
        app.launch()
        if let pane {
            _ = try probe([], scene: "\(scene) fixture pane \(pane)", wait: .paneSelected)
        }
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func ready(_ target: XCUIElement, _ scene: String) throws {
        guard target.exists || target.waitForExistence(timeout: 5) else {
            throw Failure(message: "\(scene) missing \(target)")
        }
    }

    private func tap(_ target: XCUIElement, _ scene: String) throws {
        try ready(target, scene)
        guard target.isHittable else { throw Failure(message: "\(scene) covered control \(target)") }
        target.coordinate(withNormalizedOffset: center).tap()
    }

    private func agentRow(_ pane: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                                             "agent.row.", ".\(pane)")).firstMatch
    }

    private func revealSidebar(unlessVisible target: XCUIElement, scene: String) throws {
        let deadline = ContinuousClock.now + .seconds(6)
        let reveal = ["Show Agents", "Show Sidebar"].map { app.buttons[$0].firstMatch }
        var didOpen = false
        repeat {
            if target.exists && target.isHittable { return }
            if !didOpen, let button = reveal.first(where: { $0.exists && $0.isHittable }) {
                try tap(button, "\(scene) show sidebar")
                didOpen = true
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        } while ContinuousClock.now < deadline
        throw Failure(message: "\(scene) sidebar did not expose \(target)")
    }

    private func keyboardAction(_ label: String) throws {
        let control = app.buttons[label].firstMatch
        if !control.exists, app.buttons["Keyboard controls"].firstMatch.exists {
            try tap(app.buttons["Keyboard controls"].firstMatch, label)
        }
        try tap(control, label)
    }

    private func tab(_ name: String) throws {
        let direct = app.tabBars.buttons[name].firstMatch
        if direct.exists && direct.isHittable { try tap(direct, name); return }
        let tabs = element("console.tab-menu")
        let sidebar = element("console.sidebar-lists")
        if !tabs.exists || !tabs.isHittable { try revealSidebar(unlessVisible: sidebar, scene: name) }
        try tap(tabs.exists && tabs.isHittable ? tabs : sidebar, name)
        try tap(app.buttons[name].firstMatch, name)
    }

    func testCenterAuditRejectsTouchInterceptingOverlay() throws {
        try launch("agents")
        let response = try probe([], scene: "Center audit calibration", calibrate: true)
        let issues = try XCTUnwrap(response.calibrationIssues)
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
    }

    func testEntirelyOffscreenFixedControlIsReported() {
        let screen = CGRect(x: 0, y: 0, width: 390, height: 844)
        let displaced = CGRect(x: 405, y: 62, width: 44, height: 44)
        let inventory = ["agent.header.more": [displaced]]
        let failures = Self.missingOrClipped([["agent.header.more"]], inventory: inventory, screen: screen)
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.first?.contains("agent.header.more") == true)
        XCTAssertTrue(Self.missingOrClipped([["agent.header.more"]], inventory: ["agent.header.more": [screen]], screen: screen).isEmpty)
    }

    func testKeyboardOverlappingOnlyTheEdgeOfAButtonIsReported() {
        let keyboard = CGRect(x: 0, y: 600, width: 390, height: 244)
        let button = CGRect(x: 10, y: 563, width: 44, height: 44)
        XCTAssertFalse(keyboard.contains(CGPoint(x: button.midX, y: button.midY)))
        XCTAssertTrue(Self.overlaps(button, keyboard))
        XCTAssertFalse(Self.overlaps(button.offsetBy(dx: 0, dy: -7), keyboard))
    }

    func testAgentsFilterSortSurvivesRelaunchAndReordersTheList() throws {
        try launch("agents")
        func choose(_ name: String) throws {
            let filter = app.buttons["Filter Agents"].firstMatch
            try revealSidebar(unlessVisible: filter, scene: "Agents filter")
            try tap(filter, "Filter Agents")
            try tap(element("agents.filter.sort"), "Sort picker")
            for option in ["Recent Activity", "Workspace", "Host", "Name"] {
                try ready(app.buttons[option].firstMatch, "Sort choice \(option)")
            }
            try tap(app.buttons[name].firstMatch, "Choose \(name)")
        }
        func expectAuditBeforePolish(_ expected: Bool) throws {
            app.terminate()
            try launch("agents")
            let audit = agentRow("mobile:p4")
            let polish = agentRow("mobile:p1")
            try revealSidebar(unlessVisible: audit, scene: "Sorted Agents")
            try ready(polish, "Polish the Attach experience")
            XCTAssertEqual(audit.frame.midY < polish.frame.midY, expected)
        }
        try choose("Name")
        try expectAuditBeforePolish(true)
        try choose("Recent Activity")
        try expectAuditBeforePolish(false)
    }

    func testCaptureAgents() throws {
        try launch("agents")
        try both("agents") {
            let row = agentRow("checkout:p3")
            try revealSidebar(unlessVisible: row, scene: "Agents list")
            try ready(row, "Agents list with demo Agent rows")
        }
    }

    func testCaptureQueue() throws {
        try launch("queue")
        try tab("Queue")
        try both("queue") {
            try ready(element("action-queue.tab"), "Action Queue tab")
        }
    }

    func testCapturePortraitTerminalAndSwitcher() throws { try terminalAndSwitcher(.portrait, "portrait") }
    func testCaptureLandscapeTerminalAndSwitcher() throws { try terminalAndSwitcher(.landscapeLeft, "landscape") }

    private func terminalAndSwitcher(_ orientation: UIDeviceOrientation, _ name: String) throws {
        try launch("terminal", pane: "mobile:p1")
        try rotate(orientation, scene: "Terminal")
        try ready(element("agent.header.surface"), "Terminal")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Terminal down still shows the system keyboard")
        try capture("terminal-down", name)
        try keyboardAction("Show keyboard")
        let keyboard = app.keyboards.firstMatch
        try ready(keyboard, "Native keyboard")
        var keyIssues: [String] = []
        do {
            let key = keyboard.keys.matching(NSPredicate(format: "label IN %@", ["x", "X"])).firstMatch
            try ready(key, "Native keyboard X")
            if !key.isHittable { try dismissSlideToTypeIntro() }
            try tap(key, "Native keyboard X")
            let text = element("Message the Agent")
            try ready(text, "Native keyboard composer")
            if (text.value as? String)?.lowercased().contains("x") != true {
                keyIssues.append("Native keyboard X center did not type x in the composer")
            }
        } catch {
            keyIssues.append(error.localizedDescription)
        }
        try capture("terminal-native", name, interactionIssues: keyIssues)
        try keyboardAction("Show tools keyboard")
        try ready(element("Control Keys"), "Custom keys")
        try capture("terminal-keys", name)
        // Exercise the header switcher with a physical touch at a chip's center.
        let current = element("terminal.agent.11111111-1111-4111-8111-111111111111.mobile:p1")
        try ready(current, "Switcher")
        let chips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "terminal.agent."))
        let next = try XCTUnwrap(chips.allElementsBoundByIndex.first { !$0.isSelected && $0.isHittable
            && app.frame.contains($0.frame) }, "No second hittable switcher chip")
        let nextID = next.identifier
        try tap(next, "Switcher")
        let picked = element(nextID)
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: picked)
        guard XCTWaiter.wait(for: [selected], timeout: 5) == .completed else {
            throw Failure(message: "Switcher center hit another control instead of \(nextID)")
        }
        try capture("switcher", name)
    }

    private func dismissSlideToTypeIntro() throws {
        let prompt = NSPredicate(format: "label CONTAINS[c] %@", "sliding your finger across the letters")
        for host in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let explanation = host.descendants(matching: .any).matching(prompt).firstMatch
            let button = host.buttons["Continue"].firstMatch
            if explanation.exists && button.exists && button.isHittable {
                try tap(button, "Slide to Type introduction")
                guard explanation.waitForNonExistence(timeout: 3) else {
                    throw Failure(message: "Slide to Type introduction still covers the keyboard after Continue")
                }
                return
            }
        }
    }

    func testFoldedDuoDragScrollsTheDraftToItsFirstLine() throws {
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
        try XCTSkipUnless(model == "iPhone19,4", "Exercises the folded iPhone Duo")
        try launch("chat-draft", pane: "mobile:p1")
        XCTAssertEqual(app.frame.width, 466, accuracy: 1)
        XCTAssertEqual(app.frame.height, 678, accuracy: 1)
        try ready(element("chat.timeline"), "Chat timeline")
        let editor = element("Message the Agent")
        try tap(editor, "Chat draft")
        let keyboard = app.keyboards.firstMatch
        try ready(keyboard, "Chat keyboard")
        let newline = keyboard.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'Return' OR label ==[c] 'return'")).firstMatch
        for line in 1...12 {
            if line > 1 { try tap(newline, "Software Return for line \(line)") }
            editor.typeText("line \(line)")
        }
        XCTAssertEqual(editor.value as? String, (1...12).map { "line \($0)" }.joined(separator: "\n"))
        func viewport() throws -> DraftViewport {
            let response = try probe([], scene: "Folded Duo draft", inspectDraft: true)
            return try XCTUnwrap(response.draft, "Missing the focused editor or Chat timeline")
        }
        let before = try viewport()
        XCTAssertTrue(before.caretVisible && before.editorCanScroll && !before.firstLineVisible)
        XCTAssertGreaterThan(before.editorOffset, 0)
        XCTAssertGreaterThan(before.timelineOffset, before.timelineMinimumOffset + 1,
                             "The timeline must be able to scroll toward its start for this downward drag")

        let start = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.18))
        let end = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.85))
        var after = before
        for _ in 0..<6 where !after.firstLineVisible {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
            after = try viewport()
            XCTAssertEqual(after.timelineOffset, before.timelineOffset, accuracy: 1, "Dragging the draft scrolled Chat")
        }
        XCTAssertTrue(after.firstLineVisible, "Dragging inside the draft must reveal its first line")
        XCTAssertLessThan(after.editorOffset, before.editorOffset)
    }

    func testHeaderCentersWithNativeKeyboardInTerminalAndChat() throws {
        for (orientation, name) in orientations {
            do { try checkHeaderCenters(orientation, name) }
            catch {
                recordHeaderFailure(orientation: name, error: error)
                XCTFail("Physical header/\(name): \(error.localizedDescription)")
            }
        }
    }

    private func recordHeaderFailure(orientation: String, error: any Error) {
        let scope = "header-\(orientation)"
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "\(scope)-screen"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let ax = XCTAttachment(string: "\(error.localizedDescription)\n\n\(app.debugDescription)")
        ax.name = "\(scope)-accessibility"
        ax.lifetime = .keepAlways
        add(ax)

        let relayReady = URL.documentsDirectory.appendingPathComponent("layout-relay-ready")
        if FileManager.default.fileExists(atPath: relayReady.path),
           let response = try? probe([], scene: scope, inspectWindows: true, responseTimeout: .seconds(2)),
           let tree = response.windowTree {
            let views = XCTAttachment(string: tree)
            views.name = "\(scope)-UIKit-windows"
            views.lifetime = .keepAlways
            add(views)
        }
    }

    private func tapHeader(_ element: XCUIElement, _ context: String) throws {
        try ready(element, context)
        let target = LayoutTarget(identifier: element.identifier, label: element.label, frame: element.frame)
        let response = try probe([target], scene: context)
        guard response.hits.count == 1 else { throw Failure(message: "\(context) missing receiver result") }
        let ownership = response.hits[0].map { "mismatch \($0)" } ?? "matched"
        print("HEADER_CENTER \(context) target=\(target.name) \(target.frame) hitView=\(response.centerReceiver ?? "none") ownership=\(ownership)")
        try tap(element, context)
    }

    private func checkHeaderCenters(_ orientation: UIDeviceOrientation, _ name: String) throws {
        try launch("terminal", pane: "mobile:p1")
        try rotate(orientation, scene: "Physical header")
        try keyboardAction("Show keyboard")
        let keyboard = app.keyboards.firstMatch
        try ready(keyboard, "Terminal keyboard in \(name)")

        let surface = element("agent.header.surface")
        let more = element("agent.header.more")
        let timeline = element("chat.timeline")
        let screen = app.frame
        let menuItems = NSPredicate(format: "elementType == %d AND identifier IN %@",
            XCUIElement.ElementType.button.rawValue,
            ["textformat.size", "arrow.up.and.down.and.arrow.left.and.right",
             "inset.filled.topthird.rectangle", "menubar.arrow.up.rectangle"])
        let menu = app.collectionViews.containing(menuItems).firstMatch
        let action = menu.buttons.matching(NSPredicate(format: "label IN %@", ["Expand", "Collapse"])).firstMatch
        func menuViewport() throws -> CGRect {
            let bottom = keyboard.exists ? min(screen.maxY, keyboard.frame.minY) : screen.maxY
            let aboveKeyboard = CGRect(x: screen.minX, y: screen.minY, width: screen.width,
                                       height: max(0, bottom - screen.minY))
            let viewport = menu.frame.intersection(aboveKeyboard)
            guard !viewport.isEmpty && !viewport.isNull else { throw Failure(message: "No visible header menu viewport") }
            return viewport
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x - screen.minX, dy: y - screen.minY))
        }
        func openMore(_ detail: String) throws {
            let context = "\(detail)/\(name) More center"
            guard !menu.exists else { throw Failure(message: "\(context): header menu was already present") }
            try tapHeader(more, context)
            try ready(menu, "\(context) header menu")
            let initialActions = menu.buttons.matching(NSPredicate(format: "label IN %@",
                ["Display", "Terminals", "Files", "Rename", "Expand", "Collapse"]))
            guard let visible = initialActions.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
                throw Failure(message: "\(context): the menu is present but has no hittable header action")
            }
            print("HEADER_ACTION \(context) opened menu with hittable \(visible.label)")
            for _ in 0..<3 {
                if action.exists && action.isHittable { break }
                let rect = try menuViewport()
                let start = point(rect.midX, rect.minY + rect.height * 0.68)
                let end = point(rect.midX, rect.minY + rect.height * 0.22)
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            guard action.exists && action.isHittable else {
                throw Failure(message: "\(context): menu opened but Expand or Collapse remained unreachable")
            }
            print("HEADER_ACTION \(context) Expand/Collapse reachable")
        }

        try tapHeader(surface, "Terminal/\(name) Show Chat center")
        try ready(timeline, "Terminal/\(name) surface switch must open Chat")
        print("HEADER_ACTION Terminal/\(name) surface opened Chat")
        let editor = element("Message the Agent")
        try tap(editor, "Chat/\(name) composer")
        try ready(keyboard, "Chat keyboard in \(name)")
        try openMore("Chat")
        let viewport = try menuViewport()
        let leftGap = viewport.minX - screen.minX
        let rightGap = screen.maxX - viewport.maxX
        guard max(leftGap, rightGap) > 2 else { throw Failure(message: "No outside point for Chat/\(name) More dismissal") }
        let outsideX = leftGap > rightGap ? screen.minX + leftGap / 2 : screen.maxX - rightGap / 2
        point(outsideX, viewport.midY).tap()
        guard menu.waitForNonExistence(timeout: 3) else { throw Failure(message: "Chat/\(name) More remained open after dismissal") }
        print("HEADER_ACTION Chat/\(name) More dismissed")
        try tap(editor, "Chat/\(name) composer after More dismissal")
        try ready(keyboard, "Chat keyboard before return to Terminal in \(name)")

        try tapHeader(surface, "Chat/\(name) Show Agent Terminal center")
        guard timeline.waitForNonExistence(timeout: 5) else {
            throw Failure(message: "Chat/\(name) surface switch left Chat visible")
        }
        let showChat = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                       "agent.header.surface", "Show Chat")).firstMatch
        try ready(showChat, "Chat/\(name) surface switch must open Terminal")
        print("HEADER_ACTION Chat/\(name) surface opened Terminal")
        if !keyboard.exists { try keyboardAction("Show keyboard") }
        try ready(keyboard, "Terminal keyboard before More in \(name)")
        try openMore("Terminal")
    }

    func testCaptureHeadsUp() throws {
        try launch("chat-heads-up", pane: "docs:p2", capture: "claude-heads-up-52-short")
        try both("chat-heads-up") { try ready(element("chat.heads-up.1"), "Heads up") }
    }

    func testCaptureQuestion() throws {
        try launch("chat-question", pane: "checkout:p3", capture: "claude-39-c8-phone-question-titled-rule")
        try both("chat-question") { try ready(element("chat.blocked.minimize"), "Question card") }
    }

    func testCaptureSwarms() throws {
        try launch("swarms")
        // Opening the tab menu before the offline capability probe returns leaves
        // an already-presented picker with no Swarms entry.
        _ = try probe([], scene: "Connected fixture board Host", wait: .swarmListed)
        try tab("Swarms")
        let room = element("swarms.room.heeler-cmux")
        try both("swarms-picker") { try ready(room, "Swarms picker with fixture rooms") }
        try tap(room, "Open heeler-cmux")
        try both("swarms-hive") {
            try ready(element("swarms.hive.bee.coordinator"), "heeler-cmux native hive with roster")
        }
        try tap(app.segmentedControls["swarms.room.mode"].buttons["Board"], "Open heeler-cmux board")
        try both("swarms-board") { try ready(element("swarms.board.openTerminal"), "heeler-cmux native Board with Open in terminal") }
        try tap(element("swarms.board.openTerminal"), "Open in terminal")
        _ = try probe([], scene: "Live heeler-cmux board terminal", wait: .boardLive)
        try both("swarms") { try ready(element("swarms.keyboard"), "Swarms board keyboard controls") }
        try tap(element("swarms.room.back"), "Back from the terminal board to the Board")
        try ready(element("swarms.board.openTerminal"), "Back returns to the native Board")
        try tap(element("swarms.room.back"), "Back from the Board to Rooms")
        try ready(room, "Back returns to Rooms")
    }

    func testCaptureTerminalSettings() throws {
        try launch("settings-keys")
        try tab("Settings")
        let link = element("settings.terminal.keys")
        let top = element("settings.keys.top-navigation")
        try both("settings-keys") {
            if !top.exists && !(link.exists && link.isHittable) {
                let form = app.collectionViews.containing(.any, identifier: "settings.agentList.fields").firstMatch
                try ready(form, "Settings form")
                let viewport = form.frame.intersection(app.frame)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let start = origin.withOffset(CGVector(dx: viewport.midX, dy: viewport.minY + viewport.height * 0.75))
                let end = origin.withOffset(CGVector(dx: viewport.midX, dy: viewport.minY + viewport.height * 0.3))
                for _ in 0..<6 {
                    if link.exists && link.isHittable { break }
                    start.press(forDuration: 0.05, thenDragTo: end)
                }
            }
            if !top.exists { try tap(link, "Settings → Terminal → Keys") }
            try ready(top, "Keys settings")
        }
    }

    private var orientations: [(UIDeviceOrientation, String)] { [(.portrait, "portrait"), (.landscapeLeft, "landscape")] }

    private func rotate(_ orientation: UIDeviceOrientation, scene: String) throws {
        if XCUIDevice.shared.orientation != orientation { XCUIDevice.shared.orientation = orientation }
        guard ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4" else { return }
        let window = app.frame.size
        if orientation == .portrait && window == CGSize(width: 466, height: 678) {
            print("DUO_GEOMETRY \(scene) portrait appWindow=\(window)")
            return
        }
        let desired: LayoutOrientation = orientation == .portrait ? .portrait : .landscape
        let reply = try probe([], scene: scene, orientation: desired)
        print("DUO_GEOMETRY \(scene) \(desired.rawValue) appWindow=\(app.frame.size) sceneResult=\(reply.orientationResult ?? "missing")")
        guard reply.orientationResult == desired.rawValue else {
            throw Failure(message: "\(scene) Duo rotation: \(reply.orientationResult ?? "missing scene evidence")")
        }
    }

    func testLandscapeRequiresWideBoundsAndAnOrientedInterface() {
        let narrow = CGSize(width: 466, height: 678)
        let wide = CGSize(width: 678, height: 466)
        XCTAssertFalse(LayoutOrientation.landscape.matches(.landscapeRight, size: narrow))
        XCTAssertFalse(LayoutOrientation.landscape.matches(.portrait, size: wide))
        XCTAssertTrue(LayoutOrientation.landscape.matches(.landscapeRight, size: wide))
        XCTAssertTrue(LayoutOrientation.portrait.matches(.portrait, size: narrow))
    }

    private func both(_ scene: String, check: () throws -> Void) throws {
        for (orientation, name) in orientations {
            do {
                try rotate(orientation, scene: scene)
                try check()
                try capture(scene, name)
            } catch {
                XCTFail("\(scene)/\(name): \(error.localizedDescription)")
            }
        }
    }

    private func capture(_ scene: String, _ orientation: String, interactionIssues: [String] = []) throws {
        let frame = app.frame
        if ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4" {
            let expected = orientation == "portrait" ? CGSize(width: 466, height: 678) : CGSize(width: 678, height: 466)
            guard frame.size == expected else {
                throw Failure(message: "\(scene)/\(orientation) Duo app is on \(frame.size), expected outer window \(expected)")
            }
        }
        guard XCUIDevice.shared.orientation == (orientation == "portrait" ? .portrait : .landscapeLeft),
              (frame.width < frame.height) == (orientation == "portrait") else {
            throw Failure(message: "\(scene) failed to rotate to \(orientation): \(frame)")
        }
        // Publish atomically before checks so failed layouts still appear in the sheet.
        try FileManager.default.createDirectory(at: URL.documentsDirectory, withIntermediateDirectories: true)
        let file = URL.documentsDirectory.appendingPathComponent("layout--\(scene)--\(orientation).png")
        let screenshot = try Self.uprightScreenshot(XCUIScreen.main.screenshot().image,
                                                   orientation: XCUIDevice.shared.orientation, window: frame.size)
        guard let image = screenshot.cgImage, Self.hasVisibleContent(image) else {
            throw Failure(message: "\(scene)/\(orientation) captured a blank display")
        }
        let png = try XCTUnwrap(screenshot.pngData(), "Could not encode the screenshot")
        try png.write(to: file, options: .atomic)
        let snapshot = try app.snapshot()
        var controls: [LayoutTarget] = []
        var keyboards: [CGRect] = []
        var inventory: [String: [CGRect]] = [:]
        collect(snapshot, frame: frame, controls: &controls, keyboards: &keyboards, inventory: &inventory)
        let sceneName = "\(scene)/\(orientation)"
        var issues = interactionIssues + Self.missingOrClipped(try requiredControls(scene), inventory: inventory, screen: frame)
        if scene == "swarms-picker" || scene == "swarms-hive" || scene == "swarms-board" {
            for id in ["swarms.keyboard", "swarms.keys.expand"] where inventory[id] != nil {
                issues.append("unexpected terminal control \(id)")
            }
        }
        if scene == "swarms" && !controls.contains(where: { $0.label == "Left Arrow" && frame.contains($0.frame) }) {
            issues.append("shared key row is missing its visible Left Arrow")
        }
        if controls.isEmpty { issues.append("no visible app controls") }
        if scene == "terminal-native" && keyboards.isEmpty { issues.append("missing system keyboard") }
        let response = try probe(controls, scene: sceneName)
        if response.darkAppearance != true { issues.append("foreground app window did not confirm dark appearance") }
        if response.hits.count != controls.count { issues.append("incomplete center hit tests") }
        for (i, target) in controls.enumerated() {
            let name = "\(target.name) \(target.frame)"
            if !frame.contains(target.frame) { issues.append("\(name) clipped by screen \(frame)") }
            for rect in keyboards where Self.overlaps(target.frame, rect) {
                issues.append("\(name) overlaps system keyboard \(rect)")
            }
            if response.hits.indices.contains(i), let mismatch = response.hits[i] {
                issues.append("\(name) center hit \(mismatch)")
            }
            for other in controls.dropFirst(i + 1) where Self.overlaps(target.frame, other.frame) {
                issues.append("\(name) overlaps \(other.name) \(other.frame)")
            }
        }
        if let first = issues.first {
            let report = issues.map { "\(sceneName): \($0)" }.joined(separator: "\n")
            try report.write(to: file.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
            XCTFail("\(sceneName): \(issues.count) layout issues. First: \(first)")
        }
    }

    // XCTest can return the physical portrait bitmap for a landscape screen. Apply
    // its orientation to the pixels before encoding a PNG for a browser.
    private static func uprightScreenshot(_ image: UIImage, orientation: UIDeviceOrientation, window: CGSize) throws -> UIImage {
        guard let raw = image.cgImage else { throw Failure(message: "Screenshot has no image data") }
        var rotation = image.imageOrientation
        if rotation == .up && raw.width < raw.height && window.width > window.height {
            switch orientation {
            case .landscapeLeft: rotation = .left
            case .landscapeRight: rotation = .right
            default: throw Failure(message: "Landscape window with unexpected device orientation \(orientation.rawValue)")
            }
        }
        let quarterTurn = [.left, .right, .leftMirrored, .rightMirrored].contains(rotation)
        let size = CGSize(width: quarterTurn ? raw.height : raw.width, height: quarterTurn ? raw.width : raw.height)
        guard window.width > 0, window.height > 0,
              abs(size.width - window.width * size.height / window.height) <= 2 else {
            throw Failure(message: "Screenshot \(size) disagrees with window \(window)")
        }
        let oriented = UIImage(cgImage: raw, scale: 1, orientation: rotation)
        if rotation == .up { return oriented }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            oriented.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func testLandscapePNGAppliesScreenshotRotationToThePixels() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let source = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 4), format: format).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 4))
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let raw = try XCTUnwrap(source.cgImage)
        for (metadata, whiteOnLeft) in [(UIImage.Orientation.up, true), (.right, false)] {
            let tagged = UIImage(cgImage: raw, scale: 1, orientation: metadata)
            let upright = try Self.uprightScreenshot(tagged, orientation: .landscapeLeft, window: CGSize(width: 4, height: 2))
            let png = try XCTUnwrap(upright.pngData())
            let decoded = try XCTUnwrap(UIImage(data: png)?.cgImage)
            XCTAssertEqual(decoded.width, 4)
            XCTAssertEqual(decoded.height, 2)
            let left = try XCTUnwrap(decoded.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)))
            let right = try XCTUnwrap(decoded.cropping(to: CGRect(x: 3, y: 0, width: 1, height: 1)))
            XCTAssertEqual(Self.hasVisibleContent(left), whiteOnLeft)
            XCTAssertEqual(Self.hasVisibleContent(right), !whiteOnLeft)
        }
    }

    // On a headless Duo a panel can return a correctly sized but entirely black image.
    private static func hasVisibleContent(_ image: CGImage) -> Bool {
        let side = 32
        guard let sample = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = sample.data else { return false }
        sample.setFillColor(gray: 0, alpha: 1)
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        sample.fill(rect)
        sample.draw(image, in: rect)
        return UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: side * side)
            .contains { $0 > 0 }
    }

    private func probe(_ controls: [LayoutTarget], scene: String, wait: LayoutWait? = nil,
                       calibrate: Bool = false, inspectDraft: Bool = false, orientation: LayoutOrientation? = nil,
                       inspectWindows: Bool = false, responseTimeout: Duration = .seconds(10)) throws -> LayoutResponse {
        let request = LayoutRequest(calibrate: calibrate, wait: wait, inspectDraft: inspectDraft,
                                    orientation: orientation, inspectWindows: inspectWindows, run: run, id: UUID(), targets: controls)
        let documents = URL.documentsDirectory
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: documents.appendingPathComponent("layout-request.json"), options: .atomic)
        let ready = documents.appendingPathComponent("layout-relay-ready")
        let startupDeadline = ContinuousClock.now + .seconds(95)
        while !FileManager.default.fileExists(atPath: ready.path) {
            guard ContinuousClock.now < startupDeadline else {
                throw Failure(message: "\(scene) timed out waiting for the Studio runner to locate the app containers")
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        let url = documents.appendingPathComponent("layout-response.json")
        let deadline = ContinuousClock.now + responseTimeout
        var hits: LayoutResponse?
        repeat {
            if let data = try? Data(contentsOf: url), let reply = try? JSONDecoder().decode(LayoutResponse.self, from: data),
               reply.id == request.id { hits = reply; break }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(hits, "\(scene) timed out waiting for app center hit tests")
    }

    /// Each group is one required slot. The Agents list and switcher use
    /// different controls in compact, tab-bar and sidebar navigation.
    private func requiredControls(_ scene: String) throws -> [[String]] {
        let header = [["agent.header.more"], ["agent.header.surface"]]
        let keyboard = ["switcher.keyboard", "switcher.keyboard-menu"]
        switch scene {
        case "agents": return [["console.sidebar-lists", "console.tab-menu", "native-tab.agents"]]
        case "queue": return [["action-queue.tab.triage"]]
        case "terminal-down", "terminal-native", "terminal-keys": return header + [keyboard]
        case "switcher": return [["agent.header.more"], keyboard]
        case "chat-heads-up": return header + [["chat.heads-up.1"], ["chat.heads-up.2"], ["chat.heads-up.0"]]
        case "chat-question": return header + [["chat.blocked.minimize"]]
        case "swarms-picker": return [["swarms.host"], ["swarms.room.heeler-cmux"]]
        case "swarms-hive": return [["swarms.host"], ["swarms.room.back"], ["swarms.room.mode"], ["swarms.room.nativeToggle"]]
        case "swarms-board": return [["swarms.host"], ["swarms.room.back"], ["swarms.room.mode"], ["swarms.board.openTerminal"]]
        case "swarms": return [["swarms.host"], ["swarms.room.back"], ["swarms.room.mode"], ["swarms.keyboard"], ["swarms.keys.expand"]]
        case "settings-keys": return [["settings.keys.native-row"], ["settings.keys.top-navigation"]]
        default: throw Failure(message: "No required controls for \(scene)")
        }
    }

    private static func missingOrClipped(_ slots: [[String]], inventory: [String: [CGRect]], screen: CGRect) -> [String] {
        slots.compactMap { ids in
            let frames = ids.flatMap { inventory[$0] ?? [] }
            let name = ids.joined(separator: " or ")
            if frames.isEmpty { return "required control \(name) is missing from the screen" }
            if frames.contains(where: { !$0.isEmpty && screen.contains($0) }) { return nil }
            return "required control \(name) is clipped by screen \(screen), frames \(frames)"
        }
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = a.intersection(b)
        // Adjacent fractional-point row edges can differ by a few floating-point ULPs.
        return !overlap.isNull && overlap.width > 0.000001 && overlap.height > 0.000001
    }

    private func collect(_ node: any XCUIElementSnapshot, frame: CGRect, controls: inout [LayoutTarget],
                         keyboards: inout [CGRect], inventory: inout [String: [CGRect]], inTabBar: Bool = false) {
        // Keep fixed controls even when the entire frame has moved offscreen.
        if !node.identifier.isEmpty { inventory[node.identifier, default: []].append(node.frame) }
        if inTabBar && [.button, .tab].contains(node.elementType) && node.label == "Agents" {
            inventory["native-tab.agents", default: []].append(node.frame)
        }
        if node.elementType == .button && node.label == "Keyboard controls" {
            inventory["switcher.keyboard-menu", default: []].append(node.frame)
        }
        if node.elementType == .keyboard {
            if frame.intersects(node.frame) { keyboards.append(node.frame) }
            return
        }
        let start = controls.count
        for child in node.children {
            collect(child, frame: frame, controls: &controls, keyboards: &keyboards,
                    inventory: &inventory, inTabBar: inTabBar || node.elementType == .tabBar)
        }
        let types: Set<XCUIElement.ElementType> = [.button, .toggle, .switch, .link, .textField, .secureTextField,
            .textView, .searchField, .slider, .stepper, .menuItem, .popUpButton, .pickerWheel, .key, .checkBox,
            .radioButton, .disclosureTriangle, .colorWell, .menuButton, .toolbarButton, .tab, .comboBox,
            .incrementArrow, .decrementArrow, .datePicker, .pageIndicator, .menuBarItem, .handle]
        let compound: Set<XCUIElement.ElementType> = [.cell, .segmentedControl, .picker, .tableRow, .outlineRow]
        let isControl = types.contains(node.elementType) || (compound.contains(node.elementType) && controls.count == start)
        guard isControl, node.isEnabled, !node.frame.isEmpty, frame.intersects(node.frame) else { return }
        // UIKit sometimes publishes a wrapper and its child for one switch.
        if controls[start...].contains(where: { $0.frame == node.frame && ($0.label == node.label || node.label.isEmpty) }) { return }
        controls.append(LayoutTarget(identifier: node.identifier, label: node.label, frame: node.frame))
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
#endif
