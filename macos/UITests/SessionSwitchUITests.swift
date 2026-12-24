import AppKit
import XCTest

/// Switches between sessions, and between the side pane's tabs, in the real app, and looks at every
/// picture it can take on the way: a terminal shows the session left or the session come to, never
/// an empty column. It needs nothing set up, makes its own project, sessions and shells, and takes
/// the mouse for under a minute. A screenshot takes several frames, so a blank of one frame is for
/// `aHiddenTerminalIsDrawnInTheUpdateThatShowsIt`, which reads each update.
final class SessionSwitchUITests: XCTestCase {
    /// Each session's shell fills its terminal with its own colour. Blue never stops printing.
    private enum Colour: String, CaseIterable { case red, green, blue }

    private var data = ""
    @MainActor private lazy var app = XCUIApplication()

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testSwitchingSessionsAndPaneTabsNeverShowsAnEmptyTerminal() throws {
        try launch()
        for colour in Colour.allCases {
            click(colour)
            XCTAssertTrue(waitFor(colour, in: .column, timeout: 15), "The \(colour) session's terminal fills:\n\(sample(.column))")
        }

        // Every session to every other, some twice, one of them printing all the while.
        var shown = Colour.blue, glitches: [String] = [], pictures = 0
        for next in [Colour.red, .green, .blue, .green, .red, .blue, .red, .green, .blue] {
            click(next)
            let end = Date().addingTimeInterval(0.6)
            repeat {
                // A picture is of the screen: with another app in front, it may be of that one's window.
                let front = app.state == .runningForeground, seen = sample(.column)
                guard front, app.state == .runningForeground else { app.bringToFront(); continue }
                pictures += 1
                if !seen.mostly(next) && !seen.mostly(shown) {
                    glitches.append("\(shown) to \(next): \(seen)")
                    if let picture = seen.picture {
                        let attachment = XCTAttachment(image: picture); attachment.lifetime = .keepAlways; add(attachment)
                    }
                }
            } while Date() < end
            XCTAssertTrue(waitFor(next, in: .column, timeout: 2), "\(next) is shown")
            shown = next
        }

        // The side pane's shell, taken out of the window as another tab shows and put back.
        click(.red)
        openTerminalTab()
        XCTAssertTrue(waitFor(.red, in: .pane, timeout: 15), "The pane's terminal fills:\n\(sample(.pane))")
        app.press("t", .command)
        XCTAssertTrue(app.shows(app.descendants(matching: .any)["start-tool-files"].firstMatch, timeout: 5), "A new tab")
        Thread.sleep(forTimeInterval: 2.5)
        XCTAssertFalse(sample(.pane).mostly(.red), "The pane shows the new tab")
        // By the menu: in a pane this narrow the strip names only the tab it shows.
        app.bringToFront()
        app.menuBars.menuBarItems["Go"].click()
        app.menuBars.menuItems["Previous Tab"].click()
        XCTAssertTrue(waitFor(.red, in: .pane, timeout: 2), "The pane's terminal is back as it was:\n\(sample(.pane))")
        // The pane narrowed it, so each of its rows wraps and only every other line is full.
        let beside = sample(.column)
        XCTAssertGreaterThan(beside.share[.red, default: 0], 0.4, "The session's own terminal beside it: \(beside)")

        let report = "\(pictures) pictures over 9 switches, \(glitches.count) empty\n" + glitches.joined(separator: "\n")
        print("SESSIONSWITCH \(report)")
        let attachment = XCTAttachment(string: report); attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertTrue(glitches.isEmpty, report)
    }

    // MARK: The app, on a project of its own

    @MainActor
    private func launch() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("cascade-ui-\(UUID().uuidString)")
        data = folder.appendingPathComponent("data").path
        for name in ["data", "worktrees", "repo", "zsh"] {
            try files.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        // In place of the person's own shell files, so nothing of theirs runs or is drawn.
        try """
        PS1=''
        case "$PWD" in
          *switch-red*) c='200;30;30' ;; *switch-green*) c='20;150;40' ;; *switch-blue*) c='30;40;200' ;; *) return ;;
        esac
        row() { print -rn -- $'\\e[48;2;'"$c"$'m\\e[38;2;255;255;255mrow '"$1"$'\\e[K\\r\\n' }
        for i in {1..400}; do row $i; done
        # Until the test's folder goes, so shells an app that crashed leaves behind end by themselves.
        while [[ -d '\(folder.path)' ]]; do [[ "$PWD" == *switch-blue* ]] && row $((i++)); sleep 0.05; done
        exit
        """.write(to: folder.appendingPathComponent("zsh/.zshrc"), atomically: true, encoding: .utf8)
        addTeardownBlock { @MainActor [app] in
            // Quit, not ended: that stops the terminals' daemon with it.
            if app.state != .notRunning { app.typeKey("q", modifierFlags: .command) }
            if !app.wait(for: .notRunning, timeout: 10) { app.terminate() }
            try? files.removeItem(at: folder)
        }

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        app.launchArguments = ["--backend-root", root, "--data-dir", data, "-voiceControlEnabled", "NO", "-native.welcomeShown", "YES",
                               // The menus are found by name.
                               "-AppleLanguages", "(en)",
                               // macOS puts a window back where the last run left it, over the frame asked for here.
                               "-ApplePersistenceIgnoreState", "YES",
                               "-NSWindow Frame CascadeNativeMain", "80 120 1600 900 0 0 1920 1050 "] + XCUIApplication.freshSidebar
        app.launchEnvironment = ["CASCADE_WORKTREES_DIR": folder.appendingPathComponent("worktrees").path,
                                 "ZDOTDIR": folder.appendingPathComponent("zsh").path, "SHELL": "/bin/zsh"]
        app.launch()
        XCTAssertTrue(app.shows(app.outlines["workspace-sidebar"], timeout: 20))
        moveToMainDisplay()
        let project = try post("/api/projects", ["name": "Switching", "workspace": folder.appendingPathComponent("repo").path,
                                                 "initGit": true, "forwardWebhooks": false])
        let id = try XCTUnwrap(project["id"] as? String, "\(project)")
        for colour in Colour.allCases {
            let made = try post("/api/sessions", ["projectId": id, "branch": "switch-\(colour)", "createBranch": true, "title": "switch-\(colour)"])
            XCTAssertNotNil(made["worktree"], "\(made)")
        }
    }

    /// The window opens on the display in use, and the test can click only the main one.
    @MainActor
    private func moveToMainDisplay() {
        let window = app.windows["main"].firstMatch, frame = window.frame
        guard let size = NSScreen.screens.first?.frame.size else { return }
        // As far as the test looks and clicks (`Part`); the window's far edge may hang off a small display.
        let reached = { (frame: CGRect) in
            CGRect(origin: .zero, size: size).contains(CGRect(x: frame.minX, y: frame.minY, width: frame.width * 0.96, height: frame.height * 0.85))
        }
        if reached(frame) { return }
        let bar = window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0)).withOffset(CGVector(dx: 0, dy: 20))
        bar.click(forDuration: 0.3, thenDragTo: bar.withOffset(CGVector(dx: min(80, max(0, size.width - frame.width)) - frame.minX, dy: 60 - frame.minY)))
        XCTAssertTrue(reached(window.frame), "On the main display: \(window.frame)")
    }

    private func post(_ path: String, _ body: [String: Any]) throws -> [String: Any] {
        let port = try String(contentsOfFile: data + "/.server-port", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        var answer: [String: Any] = [:], failure: Error?
        let done = expectation(description: path)
        URLSession.shared.dataTask(with: request) { data, _, error in
            failure = error
            if let data { answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? ["answer": String(decoding: data, as: UTF8.self)] }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 40)
        if let failure { throw failure }
        return answer
    }

    @MainActor
    private func click(_ colour: Colour) {
        let row = app.outlines["workspace-sidebar"].cells.matching(NSPredicate(format: "label BEGINSWITH %@", "switch-\(colour)")).firstMatch
        XCTAssertTrue(app.shows(row, timeout: 15), "The \(colour) session in the sidebar")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).click()
    }

    /// A Terminal tab, from the pane's start page.
    @MainActor
    private func openTerminalTab() {
        let start = app.descendants(matching: .any)["start-tool-terminal"].firstMatch
        if !app.shows(start, timeout: 1) { app.press("t", .command) }
        XCTAssertTrue(app.shows(start, timeout: 5), "The start page, among \(buttons)")
        // The pane slides open: a card is clicked once it has stopped.
        var frame = CGRect.zero
        for _ in 0..<20 where app.shows(start, timeout: 5) && frame != start.frame {
            frame = start.frame
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(app.shows(start, timeout: 5), "The start page stays")
        start.click()
        XCTAssertTrue(start.waitForNonExistence(timeout: 5), "The card opens its tab")
    }

    @MainActor private var buttons: [String] { app.windows["main"].buttons.allElementsBoundByIndex.map(\.label) }

    // MARK: What is on screen

    /// Parts of the window, as fractions of it, clear of the sidebar, the toolbar and the divider.
    private enum Part { case column, pane
        var x: ClosedRange<Double> { self == .column ? 0.22...0.42 : 0.80...0.96 }
        var y: ClosedRange<Double> { 0.25...0.85 }
    }

    private struct Sample: CustomStringConvertible {
        var share: [Colour: Double] = [:]
        var picture: NSImage?
        func mostly(_ colour: Colour) -> Bool { share[colour, default: 0] > 0.75 }
        var description: String { Colour.allCases.map { "\($0) \(Int(share[$0, default: 0] * 100))%" }.joined(separator: ", ") }
    }

    /// How much of a part of the window each session's colour fills.
    @MainActor
    private func sample(_ part: Part) -> Sample {
        let picture = app.windows["main"].firstMatch.screenshot().image
        guard let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return Sample() }
        let bitmap = NSBitmapImageRep(cgImage: image)
        var count: [Colour: Int] = [:]
        let steps = 14
        for i in 0..<steps { for j in 0..<steps {
            let fx = part.x.lowerBound + (part.x.upperBound - part.x.lowerBound) * Double(i) / Double(steps - 1)
            let fy = part.y.lowerBound + (part.y.upperBound - part.y.lowerBound) * Double(j) / Double(steps - 1)
            guard let c = bitmap.colorAt(x: Int(fx * Double(bitmap.pixelsWide - 1)), y: Int(fy * Double(bitmap.pixelsHigh - 1)))?
                .usingColorSpace(.sRGB) else { continue }
            let channels: [(Colour, CGFloat)] = [(.red, c.redComponent), (.green, c.greenComponent), (.blue, c.blueComponent)]
            let sorted = channels.sorted { $0.1 > $1.1 }
            if sorted[0].1 > 0.35, sorted[0].1 > sorted[1].1 * 1.6 { count[sorted[0].0, default: 0] += 1 }
        } }
        return Sample(share: count.mapValues { Double($0) / Double(steps * steps) }, picture: picture)
    }

    @MainActor
    private func waitFor(_ colour: Colour, in part: Part, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            app.bringToFront()
            if sample(part).mostly(colour) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < end
        return false
    }
}
