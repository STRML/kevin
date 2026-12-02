import XCTest

@MainActor
final class LayoutMatrixTests: XCTestCase {
    private let app = XCUIApplication()
    private let center = CGVector(dx: 0.5, dy: 0.5)
    private var run = UUID()

    private func launch(_ scene: String, pane: String? = nil, capture: String? = nil) throws {
        run = UUID()
        app.launchArguments = ["--demo-screenshots", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if scene.hasPrefix("chat-") { app.launchArguments.append("--demo-chat") }
        app.launchEnvironment = ["KEVIN_LAYOUT_RUN": run.uuidString, "KEVIN_LAYOUT_SCENE": scene]
        app.launchEnvironment["KEVIN_LAYOUT_PANE"] = pane
        if let capture {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: capture, withExtension: "ansi"))
            app.launchEnvironment["KEVIN_LAYOUT_ANSI"] = try Data(contentsOf: url).base64EncodedString()
        }
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func ready(_ target: XCUIElement, _ scene: String) throws {
        guard target.waitForExistence(timeout: 5) else {
            throw Failure(message: "\(scene) missing \(target)")
        }
    }

    private func tap(_ target: XCUIElement, _ scene: String) throws {
        try ready(target, scene)
        guard target.isHittable else { throw Failure(message: "\(scene) covered control \(target)") }
        target.coordinate(withNormalizedOffset: center).tap()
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
        let sidebar = app.buttons["Agents"].firstMatch
        try tap(tabs.exists && tabs.isHittable ? tabs : sidebar, name)
        try tap(app.buttons[name].firstMatch, name)
    }

    func testCenterAuditRejectsTouchInterceptingOverlay() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        let button = UIButton(frame: CGRect(x: 20, y: 60, width: 85, height: 44))
        button.isAccessibilityElement = true
        button.accessibilityIdentifier = "calibration.save"
        window.addSubview(button)
        window.isHidden = false
        defer { window.isHidden = true }
        let target = LayoutTarget(identifier: "calibration.save", label: "", frame: button.accessibilityFrame)
        XCTAssertNil(DemoLayoutProbe.mismatch(target, in: [window]))
        let cover = UIView(frame: button.frame.insetBy(dx: 20, dy: 10))
        cover.isAccessibilityElement = true
        cover.accessibilityIdentifier = "calibration.cover"
        window.addSubview(cover)
        let receiver = try XCTUnwrap(DemoLayoutProbe.mismatch(target, in: [window]))
        XCTAssertTrue(receiver.contains("calibration.cover"), receiver)
    }

    func testAgents() throws {
        try launch("agents")
        try both("agents") {
            let row = app.descendants(matching: .any).matching(
                NSPredicate(format: "label MATCHES[c] %@", ".*(Checkout review|Polish the Attach experience|ios-polish|docs-review).*")).firstMatch
            try ready(row, "Agents list with demo Agent rows")
        }
    }

    func testTerminalAndSwitcher() throws {
        for (orientation, name) in orientations {
            XCUIDevice.shared.orientation = orientation
            try launch("terminal", pane: "mobile:p1")
            try ready(app.buttons["Show keyboard"].firstMatch, "Terminal")
            XCTAssertFalse(app.keyboards.firstMatch.exists, "Terminal down still shows the system keyboard")
            try capture("terminal-down", name)
            try keyboardAction("Show keyboard")
            let key = app.keyboards.keys.matching(NSPredicate(format: "label IN %@", ["x", "X"])).firstMatch
            try tap(key, "Native keyboard")
            let text = element("Message the Agent")
            try ready(text, "Native keyboard composer")
            XCTAssertTrue((text.value as? String)?.lowercased().contains("x") == true, "Keyboard center tap must type x")
            try capture("terminal-native", name)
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
    }

    func testHeaderMenuWithNativeKeyboard() throws {
        for (orientation, name) in orientations {
            XCUIDevice.shared.orientation = orientation
            try launch("terminal", pane: "mobile:p1")
            try keyboardAction("Show keyboard")
            try ready(app.keyboards.firstMatch, "Native keyboard in \(name)")
            try tap(app.buttons["More"].firstMatch, "Agent header More in \(name)")
            let menu = app.buttons.matching(NSPredicate(format: "label IN %@", ["Expand", "Collapse"])).firstMatch
            try ready(menu, "Center of Agent header More in \(name) must open its own menu")
        }
    }

    func testHeadsUp() throws {
        try launch("chat-heads-up", pane: "docs:p2", capture: "claude-heads-up-52-short")
        try both("chat-heads-up") { try ready(app.buttons["Learn more"].firstMatch, "Heads up") }
    }

    func testQuestion() throws {
        try launch("chat-question", pane: "checkout:p3", capture: "claude-39-c8-phone-question-titled-rule")
        try both("chat-question") { try ready(element("Which size?"), "Question card") }
    }

    func testSwarms() throws {
        try launch("swarms")
        // Opening the tab menu before the offline capability probe returns leaves
        // an already-presented picker with no Swarms entry.
        _ = try probe([], scene: "Connected fixture board Host", wait: .swarmListed)
        try tab("Swarms")
        try both("swarms") {
            try ready(element("swarms.host"), "Swarms header")
            _ = try probe([], scene: "Live board terminal", wait: .boardLive)
        }
    }

    func testTerminalSettings() throws {
        try launch("settings-keys")
        try tab("Settings")
        let link = element("settings.terminal.keys")
        for _ in 0..<6 {
            if link.exists && link.isHittable { break }
            app.swipeUp()
        }
        try tap(link, "Settings → Terminal → Keys")
        try both("settings-keys") { try ready(element("Navigation at top while typing"), "Keys settings") }
    }

    private var orientations: [(UIDeviceOrientation, String)] { [(.portrait, "portrait"), (.landscapeLeft, "landscape")] }

    private func both(_ scene: String, check: () throws -> Void) throws {
        for (orientation, name) in orientations {
            XCUIDevice.shared.orientation = orientation
            try check()
            try capture(scene, name)
        }
    }

    private func capture(_ scene: String, _ orientation: String) throws {
        let frame = app.frame
        guard (frame.width < frame.height) == (orientation == "portrait") else {
            throw Failure(message: "\(scene) failed to rotate to \(orientation): \(frame)")
        }
        // Publish atomically before checks so failed layouts still appear in the sheet.
        try FileManager.default.createDirectory(at: URL.documentsDirectory, withIntermediateDirectories: true)
        let file = URL.documentsDirectory.appendingPathComponent("layout--\(scene)--\(orientation).png")
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: file, options: .atomic)
        let snapshot = try app.snapshot()
        var controls: [LayoutTarget] = []
        var keyboards: [CGRect] = []
        collect(snapshot, frame: frame, controls: &controls, keyboards: &keyboards)
        XCTAssertFalse(controls.isEmpty, "\(scene) has no visible app controls")
        if scene == "terminal-native" { XCTAssertFalse(keyboards.isEmpty, "\(scene) missing system keyboard") }
        let response = try probe(controls, scene: "\(scene)/\(orientation)")
        XCTAssertEqual(response.hits.count, controls.count, "\(scene) incomplete center hit tests")
        for (i, target) in controls.enumerated() {
            let context = "\(scene)/\(orientation): \(target.name) \(target.frame)"
            XCTAssertTrue(frame.contains(target.frame), "\(context) clipped by screen \(frame)")
            for rect in keyboards where rect.contains(target.center) { XCTFail("\(context) covered by system keyboard \(rect)") }
            if response.hits.indices.contains(i), let mismatch = response.hits[i] {
                XCTFail("\(context) center hit \(mismatch)")
            }
            for other in controls.dropFirst(i + 1) {
                let overlap = target.frame.intersection(other.frame)
                if overlap.width > 0 && overlap.height > 0 {
                    XCTFail("\(context) overlaps \(other.name) \(other.frame)")
                }
            }
        }
    }

    private func probe(_ controls: [LayoutTarget], scene: String, wait: LayoutWait? = nil) throws -> LayoutResponse {
        let request = LayoutRequest(wait: wait, run: run, id: UUID(), targets: controls)
        let documents = URL.documentsDirectory
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: documents.appendingPathComponent("layout-request.json"), options: .atomic)
        let url = documents.appendingPathComponent("layout-response.json")
        let deadline = ContinuousClock.now + .seconds(10)
        var hits: LayoutResponse?
        repeat {
            if let data = try? Data(contentsOf: url), let reply = try? JSONDecoder().decode(LayoutResponse.self, from: data),
               reply.id == request.id { hits = reply; break }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(hits, "\(scene) timed out waiting for app center hit tests")
    }

    private func collect(_ node: any XCUIElementSnapshot, frame: CGRect, controls: inout [LayoutTarget],
                         keyboards: inout [CGRect]) {
        if node.elementType == .keyboard {
            if frame.intersects(node.frame) { keyboards.append(node.frame) }
            return
        }
        let start = controls.count
        for child in node.children { collect(child, frame: frame, controls: &controls, keyboards: &keyboards) }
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
