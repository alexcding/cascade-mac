import AppKit
import Darwin
import Foundation
import WebKit
import os

/// What the Simulator page reaches the backend for: Synara's device RPC, the live touch lane, and
/// the frame socket of a device.
protocol DevicePageBackend: Sendable {
    /// Synara's `device.*` method with Synara's input; Synara's result.
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue
    /// One step of a drag, `{udid, phase, x, y}`.
    func touch(_ params: JSONValue) async throws
    /// The Unix socket that streams `udid`'s frames.
    func framesSocket(udid: String) async throws -> String
}

struct APIDevicePageBackend: DevicePageBackend {
    let api: APIClient

    private func post(_ path: String, _ body: JSONValue) async throws -> JSONValue {
        let (data, status) = try await api.post(path, json: body.encoded())
        let reply = try? JSONDecoder().decode(JSONValue.self, from: data)
        guard (200..<300).contains(status) else {
            if let message = reply?["error"]?.string ?? reply?["error"]?["message"]?.string { throw ChatRPCError(message: message) }
            throw BackendError.http(status)
        }
        return reply ?? .null
    }

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        try await post(Routes.DEVICE_RPC, ["method": .string(method), "params": params])
    }

    func touch(_ params: JSONValue) async throws {
        _ = try await post(Routes.DEVICE_TOUCH, params)
    }

    func framesSocket(udid: String) async throws -> String {
        guard let path = try await post(Routes.DEVICE_FRAMES, ["udid": .string(udid)])["socketPath"]?.string else {
            throw BackendError.incompatible
        }
        return path
    }
}

/// The owner a folder names, as the backend keys it (`device::service::normalize_owner`): trimmed,
/// without a trailing slash, and with its symlinks resolved when it exists, since a terminal's
/// agent reports `pwd -P` while the session knows its worktree by the path it was stored under.
/// `realpath(3)`, as Rust's `canonicalize` is: `URL.resolvingSymlinksInPath` strips `/private`.
func deviceOwner(_ folder: String) -> String {
    let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
    var stripped = Substring(trimmed)
    while stripped.hasSuffix("/") { stripped = stripped.dropLast() }
    let plain = stripped.isEmpty && trimmed.hasPrefix("/") ? "/" : String(stripped)
    guard plain.hasPrefix("/"), let resolved = realpath(plain, nil) else { return plain }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Synara's spelling of what the backend pushes: an owner is a `threadId`, and what Cascade booted
/// Synara calls its own. The backend spells its RPC answers the same way (`device/rpc.rs` `synara`).
enum DeviceSpelling {
    static func synara(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            var spelled: [String: JSONValue] = [:]
            for (key, value) in object {
                let name = key == "owner" ? "threadId" : key == "cascadeBooted" ? "synaraBooted" : key
                spelled[name] = name == "bootSource" && value == .string("cascade") ? .string("synara") : synara(value)
            }
            return .object(spelled)
        case .array(let items):
            return .array(items.map(synara))
        default:
            return value
        }
    }
}

/// One frame stream the page reads: the device's frame socket, its bytes handed on as they come.
/// It reads on a thread of its own, since a socket read blocks; after `stop` it hands on nothing.
final class DeviceFrameRelay: @unchecked Sendable {
    static let resyncLine = Data("{\"type\":\"device.frame.resync\"}\n".utf8)

    private let path: String
    private let received: @MainActor @Sendable (Data) -> Void
    private let ended: @MainActor @Sendable (String?) -> Void
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false
    /// A keyframe asked for before the socket was connected, sent once it is.
    private var resyncWanted = false

    init(path: String, received: @escaping @MainActor @Sendable (Data) -> Void, ended: @escaping @MainActor @Sendable (String?) -> Void) {
        self.path = path; self.received = received; self.ended = ended
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "cascade.device-frames"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    /// Asks the backend to rebuild the stream from a fresh keyframe, without waiting: a backend
    /// that stopped reading costs a lost ask, never a blocked main thread.
    func requestKeyframe() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        guard fd >= 0 else { resyncWanted = true; return }
        Self.send(resyncTo: fd)
    }

    private static func send(resyncTo socket: Int32) {
        resyncLine.withUnsafeBytes { _ = Darwin.send(socket, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    }

    /// On the main queue, in the order handed: unlike tasks, a dispatch queue keeps its order, and
    /// a chunk out of order would break the stream's record framing.
    private static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

    private func run() {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return finish(String(cString: strerror(errno))) }
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(socket); return finish(String(localized: "The frame socket's path is too long."))
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes); raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let message = String(cString: strerror(errno))
            Darwin.close(socket); return finish(message)
        }
        lock.lock()
        if stopped { lock.unlock(); Darwin.close(socket); return }
        fd = socket
        if resyncWanted { resyncWanted = false; Self.send(resyncTo: socket) }
        lock.unlock()

        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var failure: String?
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(socket, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                failure = String(cString: strerror(errno)); break
            }
            lock.lock(); let gone = stopped; lock.unlock()
            if gone { break }
            let chunk = Data(buffer[0..<count]), received = received
            Self.onMain { received(chunk) }
        }
        lock.lock()
        fd = -1
        lock.unlock()
        Darwin.close(socket)
        finish(failure)
    }

    private func finish(_ message: String?) {
        lock.lock(); let wasStopped = stopped; lock.unlock()
        guard !wasStopped else { return }
        let ended = ended
        Self.onMain { ended(message) }
    }
}

/// Serves the Simulator page (`Resources/ChatPage/DevicePage.*`, built from `macos/web/chat`) and
/// its frame streams on `cascade-chat://page/`: a `device-frames/<udid>?stream=<id>` request is
/// answered with the device's frame socket as it reads, length-prefixed records and all, for as
/// long as the socket and the request last. The page's origin is the same, so no network and no
/// cross-origin rule is involved.
@MainActor final class DevicePageAssets: NSObject, WKURLSchemeHandler {
    nonisolated static let pageURL = URL(string: "\(ChatPageAssets.scheme)://page/DevicePage.html")!
    /// Set by the model: where a stream's socket is asked for.
    var backend: (any DevicePageBackend)?
    /// The streams WebKit has not stopped, by task, with the page's id for each.
    private var streams: [ObjectIdentifier: (id: String, relay: DeviceFrameRelay?)] = [:]
    /// Made a relay for tests, rather than a socket.
    var makeRelay: (String, @escaping @MainActor @Sendable (Data) -> Void, @escaping @MainActor @Sendable (String?) -> Void) -> DeviceFrameRelay = {
        DeviceFrameRelay(path: $0, received: $1, ended: $2)
    }

    /// The device and stream a frames URL names: `cascade-chat://page/device-frames/<udid>?stream=<id>`,
    /// the udid as the backend takes one and the id letters, digits and `-`.
    nonisolated static func frames(for url: URL) -> (udid: String, stream: String)? {
        let prefix = "/device-frames/"
        let path = url.path(percentEncoded: true)
        guard url.scheme == ChatPageAssets.scheme, url.host == "page", path.hasPrefix(prefix),
              let udid = String(path.dropFirst(prefix.count)).removingPercentEncoding,
              !udid.isEmpty, udid.count <= 128,
              udid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".:_-".contains($0)) }),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let stream = items.first(where: { $0.name == "stream" })?.value,
              !stream.isEmpty, stream.count <= 128,
              stream.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return (udid, stream)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        if let (data, type) = ChatPageAssets.data(for: url) {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "\(type); charset=utf-8", "Cache-Control": "no-store"])!
            task.didReceive(response); task.didReceive(data); task.didFinish()
            return
        }
        guard let (udid, stream) = Self.frames(for: url), let backend else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let key = ObjectIdentifier(task)
        streams[key] = (stream, nil)
        Task { [weak self] in
            let path: String
            do { path = try await backend.framesSocket(udid: udid) } catch {
                guard let self, streams.removeValue(forKey: key) != nil else { return }
                task.didFailWithError(error); return
            }
            // A task WebKit stopped meanwhile must not be answered.
            guard let self, streams[key] != nil else { return }
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                            headerFields: ["Content-Type": "application/octet-stream", "Cache-Control": "no-store"])!)
            let relay = makeRelay(path, { [weak self] chunk in
                guard self?.streams[key] != nil else { return }
                task.didReceive(chunk)
            }, { [weak self] failure in
                guard let self, streams.removeValue(forKey: key) != nil else { return }
                if let failure { task.didFailWithError(NSError(domain: "DeviceFrames", code: 1, userInfo: [NSLocalizedDescriptionKey: failure])) }
                else { task.didFinish() }
            })
            streams[key] = (stream, relay)
            relay.start()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        streams.removeValue(forKey: ObjectIdentifier(task))?.relay?.stop()
    }

    /// The page asks a keyframe of the stream it opened as `stream`.
    func requestKeyframe(stream: String) {
        for entry in streams.values where entry.id == stream { entry.relay?.requestKeyframe() }
    }

    /// Ends every stream, for a page that goes.
    func stopAll() {
        for entry in streams.values { entry.relay?.stop() }
        streams.removeAll()
    }

    var openStreams: Int { streams.count }
}

/// What the page asks of the app beyond requests.
enum DevicePageEvent: Equatable {
    case openLink(URL)
    case closePanel
}

/// A session's Simulator tab: Synara's own device panel in a page (`macos/web/chat`, the device
/// entry), keyed by the session's worktree, the owner the backend's device layer keys its pane by.
/// It owns its web view; a view only attaches it. The page asks Synara's device RPC through the
/// app, which forwards it to the backend as is, reads its frames from the backend's socket through
/// the page's own scheme, and is pushed the owner's state as the backend reports it. Retired is
/// terminal: a retired model sends nothing and answers nothing.
@MainActor @Observable final class DevicePageModel {
    /// The session's worktree, as the backend keys it.
    let owner: String
    private(set) var retired = false
    /// The last error the page reported, or a failure to reach it.
    private(set) var failure: String?
    /// The tab is in the window, as its view says.
    var shown = false { didSet { if shown != oldValue { pushContext() } } }
    /// The workspace showing the tab is on screen.
    var active = false { didSet { if active != oldValue { pushContext() } } }
    var visible: Bool { shown && active }
    @ObservationIgnored var onEvent: (DevicePageEvent) -> Void = { _ in }
    @ObservationIgnored private(set) var webView: WKWebView?
    @ObservationIgnored let assets: DevicePageAssets
    @ObservationIgnored private let backend: any DevicePageBackend
    @ObservationIgnored private var output: (ChatPageOutput) -> Void = { _ in }
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var appearance: (name: String, surface: String?) = ("light", nil)
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var host: DevicePageHost?
    @ObservationIgnored fileprivate static let log = Logger(subsystem: "com.cascade.app", category: "device-page")

    /// `output` takes what would go to a web view, and no web view is made: for tests.
    /// `owner` is taken as the backend keys it, so the page's thread and the states pushed to it
    /// name the same owner.
    init(owner: String, backend: any DevicePageBackend, output: ((ChatPageOutput) -> Void)? = nil) {
        self.owner = deviceOwner(owner)
        self.backend = backend
        assets = DevicePageAssets()
        assets.backend = backend
        if let output {
            self.output = output
        } else {
            let host = DevicePageHost(assets: assets)
            self.host = host
            webView = host.webView
            host.model = self
            self.output = { [weak host] value in host?.send(value) }
            appearanceObservation = host.webView.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    self?.setAppearance(dark ? "dark" : "light", surface: ChatPageContext.surface(in: view.effectiveAppearance))
                }
            }
            host.load()
        }
    }

    var context: JSONValue {
        var context: [String: JSONValue] = [
            "threadId": .string(owner), "appearance": .string(appearance.name),
            "locale": .string(Locale.current.identifier(.bcp47)), "visible": .bool(visible),
        ]
        if let surface = appearance.surface { context["surface"] = .string(surface) }
        return .object(context)
    }

    private func setAppearance(_ name: String, surface: String?) {
        guard !retired, appearance.name != name || appearance.surface != surface else { return }
        appearance = (name, surface)
        pushContext()
    }

    private func pushContext() {
        guard !retired, ready else { return }
        output(.push(channel: "context", context))
    }

    // MARK: Page → native

    /// A message the page posted to `webkit.messageHandlers.chat`.
    func receive(message: JSONValue) {
        guard !retired else { return }
        switch message["kind"]?.string {
        case "request":
            guard let id = message["id"]?.string, let method = message["method"]?.string else { return }
            request(id: id, method: method, params: message["params"] ?? [:])
        case "event":
            guard let name = message["name"]?.string else { return }
            event(name, payload: message["payload"] ?? [:])
        default: break
        }
    }

    private static let inputMethods: Set<String> = [
        "device.frames.touch", "device.tap", "device.swipe", "device.typeText", "device.keyEvent", "device.pressButton",
    ]
    @ObservationIgnored private var lastInput: Task<Void, Never>?

    private func request(id: String, method: String, params: JSONValue) {
        if method == "device.frames.resync" {
            if let stream = params["stream"]?.string { assets.requestKeyframe(stream: stream) }
            output(.reply(id: id, ["ok": true, "result": .null]))
            return
        }
        guard method.hasPrefix("device.") else {
            output(.reply(id: id, ChatRPCError(message: "Unknown method: \(method)", code: "unavailable").reply))
            return
        }
        let backend = backend
        // The person's input goes one at a time, in the order it came, as over Synara's socket: a
        // drag's move after its release, or a key's release before its press, would leave it held.
        let previous = Self.inputMethods.contains(method) ? lastInput : nil
        requests[id]?.cancel()
        let task = Task { [weak self] in
            await previous?.value
            let reply: JSONValue
            do {
                let result: JSONValue
                if method == "device.frames.touch" { try await backend.touch(params); result = .null }
                else { result = try await backend.rpc(method, params: params) }
                reply = ["ok": true, "result": result]
            } catch let error as ChatRPCError {
                reply = error.reply
            } catch {
                reply = ChatRPCError(message: error.localizedDescription).reply
            }
            guard let self, !Task.isCancelled, !retired else { return }
            requests[id] = nil
            output(.reply(id: id, reply))
        }
        requests[id] = task
        if Self.inputMethods.contains(method) { lastInput = task }
    }

    private func event(_ name: String, payload: JSONValue) {
        switch name {
        case "ready":
            ready = true
            failure = nil
            pushContext()
        case "openLink":
            guard let text = payload["url"]?.string, let url = URL(string: text),
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return }
            onEvent(.openLink(url))
        case "closePanel":
            onEvent(.closePanel)
        case "error":
            let message = payload["message"]?.string ?? "unknown error"
            Self.log.error("device page error: \(message, privacy: .public)")
            failure = message
        case "log":
            Self.log.info("device page: \(payload["message"]?.string ?? "", privacy: .public)")
        default: break
        }
    }

    // MARK: Backend → page

    /// The device the owner's state last named, for the pane to offer its tab by.
    private(set) var attachedDeviceUdid: String?

    /// The owner's new state, as the backend's `device` event carries it.
    func receive(state: JSONValue) {
        guard !retired else { return }
        attachedDeviceUdid = state["attachedDeviceUdid"]?.string
        guard ready else { return }
        output(.push(channel: "device", ["type": "device.thread-state", "state": DeviceSpelling.synara(state)]))
    }

    /// Reads the owner's state once, for the device the tab is offered by: the page reads its own
    /// when it opens, and the events that follow keep both current.
    func load() {
        guard !retired else { return }
        let backend = backend, owner = owner
        Task { [weak self] in
            guard let state = try? await backend.rpc("device.getThreadState", params: ["threadId": .string(owner)]),
                  let self, !retired, attachedDeviceUdid == nil else { return }
            attachedDeviceUdid = state["attachedDeviceUdid"]?.string
        }
    }

    /// An agent drove `udid` and asked for the pane (`device-open-pane`).
    func agentOpened(udid: String, reason: String?) {
        guard !retired, ready else { return }
        output(.push(channel: "device", ["type": "device.open-pane-requested", "threadId": .string(owner),
                                         "udid": .string(udid), "reason": .string(reason ?? "agent-tool")]))
    }

    /// A Run on a simulator: the pane follows the device it runs on, and the device manager boots it
    /// while the app builds (the Run's install waits for it). Past the boot limit it is attached all
    /// the same, and the Run boots it. The state that results reaches the page as an event.
    func run(udid: String) {
        guard !retired, !udid.isEmpty else { return }
        let backend = backend, owner = owner
        Task { [weak self] in
            do {
                _ = try await backend.rpc("device.boot", params: ["udid": .string(udid)])
            } catch {
                Self.log.info("run's simulator not booted here: \(error.localizedDescription, privacy: .public)")
            }
            guard let self, !retired else { return }
            do {
                let state = try await backend.rpc("device.attach", params: ["threadId": .string(owner), "udid": .string(udid)])
                guard !retired, ready else { return }
                output(.push(channel: "device", ["type": "device.thread-state", "state": state]))
            } catch {
                Self.log.error("run's simulator not attached: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    fileprivate func pageFailed(_ message: String) {
        guard !retired else { return }
        Self.log.error("device page failed: \(message, privacy: .public)")
        failure = message
        ready = false
    }

    func retire() {
        guard !retired else { return }
        retired = true
        for task in requests.values { task.cancel() }
        requests = [:]
        lastInput = nil
        assets.stopAll()
        appearanceObservation?.invalidate(); appearanceObservation = nil
        onEvent = { _ in }
        output = { _ in }
        host?.close()
        host = nil
        webView = nil
    }
}

/// The page's web view and its delegates.
@MainActor private final class DevicePageHost: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    weak var model: DevicePageModel?
    private var closed = false

    init(assets: DevicePageAssets) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(assets, forURLScheme: ChatPageAssets.scheme)
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        // Through a weak proxy: the controller holds its handlers strongly.
        config.userContentController.add(DevicePageMessageProxy(host: self), name: "chat")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Neither the page nor the view draws a ground: the native surface behind shows.
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("device-page")
    }

    func load() {
        guard !closed else { return }
        webView.load(URLRequest(url: DevicePageAssets.pageURL))
    }

    func receive(_ body: Any) {
        guard let message = JSONValue(foundation: body) else { return }
        model?.receive(message: message)
    }

    func send(_ value: ChatPageOutput) {
        guard !closed else { return }
        webView.evaluateJavaScript(value.script) { [weak model] _, error in
            guard let error else { return }
            let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            model?.pageFailed(message)
        }
    }

    func close() {
        closed = true
        webView.stopLoading(); webView.navigationDelegate = nil; webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
        webView.removeFromSuperview()
    }

    /// The page itself, and nothing else: a link goes out through `openLink`.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url == DevicePageAssets.pageURL && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        model?.pageFailed(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        model?.pageFailed(error.localizedDescription)
    }

    /// A page that went away (its process ended) is loaded again; it asks for its state anew.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        model?.pageFailed(String(localized: "The Simulator page stopped."))
        load()
    }
}

@MainActor private final class DevicePageMessageProxy: NSObject, WKScriptMessageHandler {
    weak var host: DevicePageHost?
    init(host: DevicePageHost) { self.host = host }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.receive(message.body)
    }
}
