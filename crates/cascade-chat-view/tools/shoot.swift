import AppKit
import WebKit
setvbuf(stdout, nil, _IOLBF, 0)
let turns = Int(ProcessInfo.processInfo.environment["TURNS"] ?? "") ?? 60
let page = CommandLine.arguments[1], fixture = CommandLine.arguments[2], js = CommandLine.arguments[3]
final class Assets: NSObject, WKURLSchemeHandler {
    func webView(_ w: WKWebView, start t: WKURLSchemeTask) {
        let name = t.request.url!.lastPathComponent
        guard let d = FileManager.default.contents(atPath: page + "/" + name) else { t.didFailWithError(URLError(.fileDoesNotExist)); return }
        let mime = ["html": "text/html", "js": "text/javascript", "css": "text/css", "woff2": "font/woff2", "json": "application/json", "svg": "image/svg+xml"][(name as NSString).pathExtension] ?? "application/octet-stream"
        t.didReceive(HTTPURLResponse(url: t.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": mime, "Access-Control-Allow-Origin": "*"])!); t.didReceive(d); t.didFinish()
    }
    func webView(_ w: WKWebView, stop t: WKURLSchemeTask) {}
}
func cpu(_ p: pid_t) -> Double { var r = rusage_info_v4(); _ = withUnsafeMutablePointer(to: &r) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(p, RUSAGE_INFO_V4, $0) } }
    var tb = mach_timebase_info(); mach_timebase_info(&tb); return Double(r.ri_user_time + r.ri_system_time) * Double(tb.numer) / Double(tb.denom) / 1e6 }
func foot(_ p: pid_t) -> Double { var r = rusage_info_v4(); _ = withUnsafeMutablePointer(to: &r) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(p, RUSAGE_INFO_V4, $0) } }; return Double(r.ri_phys_footprint) / 1048576 }
@MainActor final class Bench: NSObject, WKScriptMessageHandler {
    var web: WKWebView!, win: NSWindow!, t0 = Date(), ready: CheckedContinuation<Void, Never>?
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let b = m.body as? [String: Any] else { return }
        if b["kind"] as? String == "event" { let n = b["name"] as? String; if n == "ready" { ready?.resume(); ready = nil } else if n == "error" || n == "log" { print("page:", String(describing: b["payload"]!).prefix(300)) } }
        let d = try! JSONSerialization.data(withJSONObject: b); web.evaluateJavaScript("__b.onPost(\(String(data: d, encoding: .utf8)!))")
    }
    var pids: [(String, pid_t)] { [("host", getpid()), ("web", (web.value(forKey: "_webProcessIdentifier") as? Int32) ?? 0), ("gpu", (web.value(forKey: "_gpuProcessIdentifier") as? Int32) ?? 0)] }
    func call(_ s: String) async -> Any? { do { return try await web.callAsyncJavaScript("return await (\(s))", contentWorld: .page) } catch { print("JS error", error); exit(1) } }
    func mem(_ n: String) { print("mem", n, pids.map { "\($0.0) \(Int(foot($0.1)))" }.joined(separator: " "), "MB total", Int(pids.map { foot($0.1) }.reduce(0, +))) }
    func phase(_ n: String, _ f: () async -> Any?) async { let a = pids.map { cpu($0.1) }, t = Date(); let r = await f(); let w = Date().timeIntervalSince(t) * 1000; let b = pids.map { cpu($0.1) }; let d = zip(a, b).map { $1 - $0 }
        print(String(format: "%@ wall %.2fs cpu %.0f%% of a core (host %.0f web %.0f gpu %.0f ms)", n, w / 1000, 100 * d.reduce(0, +) / w, d[0], d[1], d[2]), r.map { "\($0)".replacingOccurrences(of: "\n", with: " ") } ?? "") }
    func run() async {
        let env = ProcessInfo.processInfo.environment
        let dark = env["DARK"] != nil, W = Double(env["W"] ?? "402")!, H = Double(env["H"] ?? "2300")!
        let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent(); c.setURLSchemeHandler(Assets(), forURLScheme: "cascade-chat")
        c.userContentController.add(self, name: "chat")
        c.userContentController.addUserScript(WKUserScript(source: "window.__fixture=\(try! String(contentsOfFile: fixture, encoding: .utf8));\n" + (try! String(contentsOfFile: js, encoding: .utf8)), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: W, height: H), configuration: c)
        win = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let scr = NSScreen.screens.first { $0 != NSScreen.screens[0] } ?? NSScreen.screens[0]
        win.contentView = web; win.level = .normal; win.setFrameTopLeftPoint(NSPoint(x: scr.frame.minX + 4, y: scr.frame.maxY - 30)); win.orderFrontRegardless()
        web.load(URLRequest(url: URL(string: "cascade-chat://page/ChatPage.html")!))
        await withCheckedContinuation { ready = $0 }
        let md = try! String(contentsOfFile: CommandLine.arguments[4], encoding: .utf8)
        let r = try! await web.callAsyncJavaScript(try! String(contentsOfFile: CommandLine.arguments[6], encoding: .utf8), arguments: ["md": md, "dark": dark], contentWorld: .page)
        print(r as? String ?? "\(r ?? "nil")")
        let shot = WKSnapshotConfiguration(); shot.snapshotWidth = NSNumber(value: W)
        let img = try! await web.takeSnapshot(configuration: shot)
        try! NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[5]))
        exit(0)
    }
}
let app = NSApplication.shared; app.setActivationPolicy(.accessory)
let bench = MainActor.assumeIsolated { Bench() }
Task { @MainActor in await bench.run() }
app.run()
