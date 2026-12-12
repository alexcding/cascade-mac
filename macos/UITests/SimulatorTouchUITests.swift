import AppKit
import XCTest

/// Drives the Simulator tab against a real booted simulator through the scenarios that left its
/// touches dead or its picture frozen: switching Mac apps, hiding and minimizing the window,
/// switching the pane's tabs and the sidebar's screen. After each, a click on the picture must
/// reach the device: the test taps the app's tab bar and reads the device's screen to see it move.
///
/// A manual harness, not a CI test: it needs a fixture (a data folder with a project whose IDE is
/// Xcode and one session, or two for the two-session test) and booted simulators showing apps the
/// taps toggle, all named in `TEST_RUNNER_SIMTOUCH_*` variables (see `fixture()` and
/// `testTwoSessionsEachTouchTheirOwnSimulator`), and it switches to Finder and waits out minutes.
/// It is skipped without its fixture, so the shared plan runs it as a no-op.
final class SimulatorTouchUITests: XCTestCase {
    private struct Fixture {
        let data: String, worktrees: String, owner: String, udid: String, root: String, ptyd: String
        /// Two taps, in device points, and a word the device's screen shows after each.
        let first: (point: CGPoint, shows: String), second: (point: CGPoint, shows: String)
    }

    private func fixture() throws -> Fixture {
        let env = ProcessInfo.processInfo.environment
        guard let data = env["SIMTOUCH_DATA"], let worktrees = env["SIMTOUCH_WORKTREES"], let owner = env["SIMTOUCH_OWNER"],
              let udid = env["SIMTOUCH_UDID"], let root = env["SIMTOUCH_ROOT"], let ptyd = env["SIMTOUCH_PTYD"],
              let first = env["SIMTOUCH_FIRST"], let second = env["SIMTOUCH_SECOND"] else {
            throw XCTSkip("Needs the simulator-touch fixture (SIMTOUCH_* variables).")
        }
        func tap(_ spec: String) -> (CGPoint, String) {
            let parts = spec.split(separator: ",", maxSplits: 2).map(String.init)
            return (CGPoint(x: Double(parts[0])!, y: Double(parts[1])!), parts[2])
        }
        return Fixture(data: data, worktrees: worktrees, owner: owner, udid: udid, root: root, ptyd: ptyd,
                       first: tap(first), second: tap(second))
    }

    // MARK: Backend

    private func rpc(_ fx: Fixture, _ method: String, _ params: [String: Any]) throws -> Any? {
        let port = try String(contentsOfFile: fx.data + "/.server-port", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/device/rpc")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        request.timeoutInterval = 30
        var result: Any?
        var failure: Error?
        let done = expectation(description: method)
        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error { failure = error } else if let data { result = try? JSONSerialization.jsonObject(with: data) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 40)
        if let failure { throw failure }
        return result
    }

    /// The device's accessibility tree as text, to look for a word on its screen.
    private func screenText(_ fx: Fixture) -> String {
        guard let tree = try? rpc(fx, "device.describeUi", ["udid": fx.udid]),
              let data = try? JSONSerialization.data(withJSONObject: tree) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func waitForScreen(_ fx: Fixture, showing word: String, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if screenText(fx).contains(word) { return true }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < end
        return false
    }

    // MARK: The picture

    /// The canvas the page draws the device on: an image the page labels "<device> screen".
    private func canvas(_ app: XCUIApplication) -> XCUIElement? {
        let image = app.webViews.images.matching(NSPredicate(format: "label ENDSWITH %@", " screen")).firstMatch
        guard image.exists else { return nil }
        return image.frame.width > 50 ? image : nil
    }

    // MARK: The test

    @MainActor
    func testTouchesSurviveAppTabAndWindowSwitches() throws {
        let fx = try fixture()
        let app = XCUIApplication()
        app.launchArguments = ["--backend-root", fx.root, "--ptyd-path", fx.ptyd, "--data-dir", fx.data,
                               "--pty-socket", fx.data + "/pty.sock",
                               // On the main display, whatever frame the installed app saved: the test clicks there.
                               "-NSWindow Frame CascadeNativeMain", Self.windowFrame]
        app.launchEnvironment["CASCADE_WORKTREES_DIR"] = fx.worktrees
        app.launch()

        // The window may open on another display the test cannot click; drag it onto the main one.
        let window = app.windows["main"].firstMatch
        if window.waitForExistence(timeout: 20), let main = NSScreen.screens.first,
           window.frame.minY + 60 > main.frame.height || window.frame.minY < 0 {
            let bar = window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0)).withOffset(CGVector(dx: 0, dy: 20))
            let target = window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: window.frame.width * 0.6 + (100 - window.frame.minX), dy: 140 - window.frame.minY))
            bar.click(forDuration: 0.3, thenDragTo: target)
        }
        let session = app.outlines["workspace-sidebar"].cells.matching(NSPredicate(format: "label BEGINSWITH %@", "sim-touch,")).firstMatch
        guard session.waitForExistence(timeout: 20) else {
            print("SIMTOUCH TREE\n\(app.debugDescription)\nSIMTOUCH TREE END")
            return XCTFail("the seeded session in the sidebar")
        }
        session.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        _ = try rpc(fx, "device.attach", ["threadId": fx.owner, "udid": fx.udid])
        Thread.sleep(forTimeInterval: 1)
        openSimulatorTab(app)

        var results: [(String, String)] = []
        func record(_ scenario: String, _ outcome: String) {
            results.append((scenario, outcome))
            print("SIMTOUCH STEP \(Self.clock()) \(scenario): \(outcome)")
        }
        var next = fx.first
        func tap(_ scenario: String, settle: TimeInterval = 0) {
            if settle > 0 { Thread.sleep(forTimeInterval: settle) }
            let target = next
            next = (target == fx.first) ? fx.second : fx.first
            guard let picture = canvas(app) else {
                record(scenario, "NO CANVAS"); return
            }
            let size = picture.frame.size
            let before = picture.screenshot().pngRepresentation
            print("SIMTOUCH MARK \(Self.clock()) tapping for: \(scenario)")
            let start = Date()
            // Up to three clicks: the first one alone is what a person expects to work.
            for attempt in 1...3 {
                let offset = CGVector(dx: target.point.x / Double(screenWidth) * size.width,
                                      dy: target.point.y / Double(screenHeight) * size.height)
                picture.coordinate(withNormalizedOffset: .zero).withOffset(offset).click()
                if waitForScreen(fx, showing: target.shows, timeout: 3) {
                    let took = String(format: "%.1fs", Date().timeIntervalSince(start))
                    // The device moved; the picture must follow it, or it is frozen.
                    let shown = Date().addingTimeInterval(3)
                    var moved = false
                    while Date() < shown {
                        if let now = canvas(app)?.screenshot().pngRepresentation, now != before { moved = true; break }
                        Thread.sleep(forTimeInterval: 0.25)
                    }
                    let picture = moved ? "" : ", PICTURE FROZEN"
                    record(scenario, (attempt == 1 ? "ok (\(took))" : "FIRST CLICK LOST, click \(attempt) worked (\(took))") + picture)
                    return
                }
            }
            record(scenario, "DEAD after 3 clicks")
        }

        // Where the screen is: the device's point size, for mapping a device point onto the canvas.
        let geometry = (try? rpc(fx, "device.list", [:])).flatMap { list -> (Double, Double)? in
            let devices = ((list as? [String: Any])?["result"] as? [String: Any])?["devices"] as? [[String: Any]]
                ?? (list as? [String: Any])?["devices"] as? [[String: Any]] ?? []
            guard let device = devices.first(where: { $0["udid"] as? String == fx.udid }),
                  let g = device["geometry"] as? [String: Any],
                  let w = g["pointWidth"] as? Double, let h = g["pointHeight"] as? Double else { return nil }
            return (w, h)
        }
        screenWidth = geometry?.0 ?? 390; screenHeight = geometry?.1 ?? 844

        // Wait for the picture before the first tap.
        let pictureUp = Date().addingTimeInterval(20)
        while canvas(app) == nil && Date() < pictureUp { Thread.sleep(forTimeInterval: 0.5) }
        if canvas(app) == nil {
            print("SIMTOUCH TREE\n\(app.debugDescription)\nSIMTOUCH TREE END")
            return XCTFail("no picture")
        }

        tap("baseline")
        tap("baseline again")

        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        for round in 1...3 {
            print("SIMTOUCH MARK \(Self.clock()) finder"); finder.activate(); Thread.sleep(forTimeInterval: 1.5); print("SIMTOUCH MARK \(Self.clock()) back"); app.activate()
            tap("switch to Finder and back (activate), round \(round)")
        }
        for round in 1...2 {
            finder.activate(); Thread.sleep(forTimeInterval: 1.5)
            tap("switch to Finder, come back by clicking the picture, round \(round)")
        }
        for round in 1...2 {
            finder.activate(); finder.typeKey("n", modifierFlags: .command); Thread.sleep(forTimeInterval: 0.5)
            finder.typeKey("f", modifierFlags: [.command, .control]) // full screen: Cascade's window fully covered
            Thread.sleep(forTimeInterval: 3)
            finder.typeKey("w", modifierFlags: .command); Thread.sleep(forTimeInterval: 1.5)
            app.activate()
            tap("covered by a full-screen Finder window, round \(round)", settle: 0.5)
        }
        for round in 1...2 {
            print("SIMTOUCH MARK \(Self.clock()) hide"); app.typeKey("h", modifierFlags: .command); Thread.sleep(forTimeInterval: 2); print("SIMTOUCH MARK \(Self.clock()) back"); app.activate()
            tap("hide (⌘H) and back, round \(round)", settle: 0.5)
        }
        for round in 1...2 {
            print("SIMTOUCH MARK \(Self.clock()) finder 30s"); finder.activate(); Thread.sleep(forTimeInterval: 30); print("SIMTOUCH MARK \(Self.clock()) back"); app.activate()
            tap("away in Finder for 30 s, round \(round)")
        }
        for round in 1...5 {
            finder.activate(); Thread.sleep(forTimeInterval: 0.3); app.activate()
            tap("quick app switch, round \(round)")
        }
        let report = results.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
        print("SIMTOUCH REPORT\n\(report)\nSIMTOUCH END")
        let attachment = XCTAttachment(string: report); attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertFalse(results.contains { !$0.1.hasPrefix("ok") }, report)
    }

    /// Two sessions, each with a simulator of its own running a different app, as a person with
    /// two projects open works: switching between the sessions and tapping each one's simulator
    /// while something else reads the other (run a reader beside the test for that). Every tap must
    /// land on its own session's simulator, and its picture must follow.
    @MainActor
    func testTwoSessionsEachTouchTheirOwnSimulator() throws {
        let fx = try fixture()
        let env = ProcessInfo.processInfo.environment
        guard let owner2 = env["SIMTOUCH_OWNER2"], let udid2 = env["SIMTOUCH_UDID2"],
              let first2 = env["SIMTOUCH_B_FIRST"], let second2 = env["SIMTOUCH_B_SECOND"],
              let size2 = env["SIMTOUCH_B_SIZE"] else {
            throw XCTSkip("Needs the second session's fixture (SIMTOUCH_OWNER2, SIMTOUCH_UDID2, SIMTOUCH_B_*).")
        }
        func spec(_ text: String) -> (CGPoint, String) {
            let parts = text.split(separator: ",", maxSplits: 2).map(String.init)
            return (CGPoint(x: Double(parts[0])!, y: Double(parts[1])!), parts[2])
        }
        let sizeParts = size2.split(separator: ",").map { Double($0)! }
        struct Target { let udid: String; let row: String; let size: CGSize; let taps: [(CGPoint, String)]; var next = 0 }
        var targets = [
            Target(udid: fx.udid, row: "sim-touch,", size: CGSize(width: 390, height: 844), taps: [fx.first, fx.second].map { ($0.point, $0.shows) }),
            Target(udid: udid2, row: "sim-touch-2,", size: CGSize(width: sizeParts[0], height: sizeParts[1]), taps: [spec(first2), spec(second2)]),
        ]

        let app = XCUIApplication()
        app.launchArguments = ["--backend-root", fx.root, "--ptyd-path", fx.ptyd, "--data-dir", fx.data,
                               "--pty-socket", fx.data + "/pty.sock",
                               "-NSWindow Frame CascadeNativeMain", Self.windowFrame]
        app.launchEnvironment["CASCADE_WORKTREES_DIR"] = fx.worktrees
        app.launch()
        XCTAssertTrue(app.outlines["workspace-sidebar"].waitForExistence(timeout: 20))
        _ = try rpc(fx, "device.attach", ["threadId": fx.owner, "udid": fx.udid])
        _ = try rpc(fx, "device.attach", ["threadId": owner2, "udid": udid2])
        Thread.sleep(forTimeInterval: 1)

        var failures: [String] = []
        func select(_ index: Int) {
            let row = app.outlines["workspace-sidebar"].cells.matching(NSPredicate(format: "label BEGINSWITH %@", targets[index].row)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "session row \(targets[index].row)")
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            Thread.sleep(forTimeInterval: 0.5)
            if canvas(app) == nil { openSimulatorTab(app) }
            let up = Date().addingTimeInterval(15)
            while canvas(app) == nil && Date() < up { Thread.sleep(forTimeInterval: 0.3) }
        }
        func tap(_ index: Int, _ scenario: String) {
            let target = targets[index].taps[targets[index].next % 2]
            targets[index].next += 1
            guard let picture = canvas(app) else {
                failures.append("\(scenario): NO CANVAS"); print("SIMTOUCH STEP \(Self.clock()) \(scenario): NO CANVAS"); return
            }
            let before = picture.screenshot().pngRepresentation
            let deviceBefore = deviceShot(fx, targets[index].udid)
            let size = picture.frame.size
            let offset = CGVector(dx: target.0.x / targets[index].size.width * size.width,
                                  dy: target.0.y / targets[index].size.height * size.height)
            picture.coordinate(withNormalizedOffset: .zero).withOffset(offset).click()
            var outcome: String
            if waitForScreen(fx, udid: targets[index].udid, showing: target.1, timeout: 4)
                || deviceChanged(fx, targets[index].udid, from: deviceBefore) {
                let shown = Date().addingTimeInterval(3)
                var moved = false
                while Date() < shown {
                    if let now = canvas(app)?.screenshot().pngRepresentation, now != before { moved = true; break }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                outcome = moved ? "ok" : "PICTURE FROZEN"
            } else {
                outcome = "TAP LOST (\(targets[index].udid) never showed \(target.1))"
            }
            if outcome != "ok" { failures.append("\(scenario): \(outcome)") }
            print("SIMTOUCH STEP \(Self.clock()) \(scenario): \(outcome)")
        }

        for round in 1...4 {
            select(0); tap(0, "round \(round): session 1"); tap(0, "round \(round): session 1 again")
            select(1); tap(1, "round \(round): session 2"); tap(1, "round \(round): session 2 again")
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    private func waitForScreen(_ fx: Fixture, udid: String, showing word: String, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if let tree = try? rpc(fx, "device.describeUi", ["udid": udid]),
               let data = try? JSONSerialization.data(withJSONObject: tree),
               String(decoding: data, as: UTF8.self).contains(word) { return true }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < end
        return false
    }

    /// The simulator's own screen, read from the backend.
    private func deviceShot(_ fx: Fixture, _ udid: String) -> String? {
        (try? rpc(fx, "device.screenshot", ["udid": udid])).flatMap { ($0 as? [String: Any])?["bytesBase64"] as? String }
    }

    /// Whether the simulator's own screen moved off `before`, for a simulator whose accessibility
    /// is not answering (a fresh boot's sometimes never does): a tap sent to another simulator
    /// leaves this one as it was.
    private func deviceChanged(_ fx: Fixture, _ udid: String, from before: String?) -> Bool {
        guard let before else { return false }
        let end = Date().addingTimeInterval(3)
        repeat {
            if let now = deviceShot(fx, udid), now != before { return true }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < end
        return false
    }

    /// Where the window opens: wide enough for the sidebar, the session and its pane, at the main
    /// display's top left, the only display the test can click. `SIMTOUCH_WINDOW_FRAME` overrides it.
    private static var windowFrame: String {
        ProcessInfo.processInfo.environment["SIMTOUCH_WINDOW_FRAME"] ?? "80 120 1600 900 0 0 1920 1050 "
    }

    private static func clock() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: Date())
    }

    private var screenWidth: Double = 390
    private var screenHeight: Double = 844

    private func openSimulatorTab(_ app: XCUIApplication) { openTool(app, "simulator") }

    /// Opens a tool's tab: its tab in the strip when there is one, otherwise from the start page.
    private func openTool(_ app: XCUIApplication, _ tool: String) {
        let title = tool == "simulator" ? "Simulator" : "Files"
        let tab = app.buttons[title].firstMatch
        if tab.exists && tab.isHittable { tab.click(); return }
        let start = app.descendants(matching: .any)["start-tool-\(tool)"].firstMatch
        if start.waitForExistence(timeout: 3) { start.click(); return }
        // No start page: a new tab shows one.
        app.typeKey("t", modifierFlags: .command)
        if start.waitForExistence(timeout: 5) { start.click(); return }
        XCTFail("Could not open the \(title) tab:\n\(app.debugDescription)")
    }
}
