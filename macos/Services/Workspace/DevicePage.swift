import AppKit
import Foundation
import WebKit
import os

/// What the Simulator page reaches the backend for: Synara's device RPC, and where Synara's frame
/// socket is. The page opens that socket itself (`/ws/device-frames`), as Synara's does.
protocol DevicePageBackend: Sendable {
    /// Synara's `device.*` method with Synara's input; Synara's result.
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue
    /// The frame socket's origin (`ws://127.0.0.1:<port>`) and the token that admits one.
    func frameSocket() async throws -> DeviceFrameSocket
}

/// Where the page opens Synara's frame socket, as its context carries it (`frameSocket`).
struct DeviceFrameSocket: Equatable, Sendable {
    let origin: String
    let token: String

    var json: JSONValue { ["origin": .string(origin), "token": .string(token)] }
}

struct APIDevicePageBackend: DevicePageBackend {
    let api: APIClient

    private func post(_ path: String, _ body: JSONValue) async throws -> JSONValue {
        try await api.postRPC(path, body) ?? .null
    }

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        try await post(Routes.DEVICE_RPC, ["method": .string(method), "params": params])
    }

    func frameSocket() async throws -> DeviceFrameSocket {
        let reply = try await post(Routes.DEVICE_FRAMES, [:])
        guard let origin = reply["origin"]?.string, let token = reply["token"]?.string else { throw BackendError.incompatible }
        return DeviceFrameSocket(origin: origin, token: token)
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

/// Serves the Simulator page (`Resources/ChatPage/DevicePage.*`, built from `macos/web/chat`) on
/// `cascade-chat://page/`. Its video is not served here: the page opens Synara's frame socket on
/// the backend's loopback port, as Synara's page opens it on its server.
@MainActor final class DevicePageAssets: NSObject, WKURLSchemeHandler {
    nonisolated static let pageURL = URL(string: "\(PageAssets.scheme)://page/DevicePage.html")!

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let (data, type) = PageAssets.data(for: url) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "\(type); charset=utf-8", "Cache-Control": "no-store"])!
        task.didReceive(response); task.didReceive(data); task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// What the page asks of the app beyond requests.
enum DevicePageEvent: Equatable {
    case openLink(URL)
    case closePanel
}

/// A session's Simulator tab: Synara's own device panel in a page (`macos/web/chat`, the device
/// entry), keyed by the session's worktree, the owner the backend's device layer keys its pane by.
/// It owns its web view; a view only attaches it. The page asks Synara's device RPC through the
/// app, which forwards it to the backend as is, opens Synara's frame socket on the backend's
/// loopback port itself, with the origin and token the app gives it in its context, and is pushed
/// the owner's state as the backend reports it. Retired is
/// terminal: a retired model sends nothing and answers nothing.
@MainActor @Observable final class DevicePageModel {
    /// The session's worktree, as the backend keys it.
    let owner: String
    private(set) var retired = false
    /// The last error the page reported, or a failure to reach it.
    private(set) var failure: String?
    /// The tab is in the window, as its view says. The page is made the first time it is: a session
    /// whose Simulator tab is never opened costs no web view.
    var shown = false {
        didSet {
            guard shown != oldValue else { return }
            if shown { startPage() } else { dropPage() }
            pushContext()
        }
    }
    /// The workspace showing the tab is on screen.
    var active = false { didSet { if active != oldValue { pushContext() } } }
    /// A pinned Simulator remains visible to the peer while its WebKit
    /// document is hidden locally. Restore WebKit's policy on release.
    var remoteCapture = false {
        didSet {
            guard !retired, remoteCapture != oldValue else { return }
            if remoteCapture { startPage() }
            if let preferences = webView?.configuration.preferences {
                if remoteCapture {
                    schedulingBeforeCapture = preferences.inactiveSchedulingPolicy
                    preferences.inactiveSchedulingPolicy = .none
                } else if let schedulingBeforeCapture {
                    preferences.inactiveSchedulingPolicy = schedulingBeforeCapture
                    self.schedulingBeforeCapture = nil
                }
            }
            if !remoteCapture { dropPage() }
            pushContext()
        }
    }
    @ObservationIgnored private var schedulingBeforeCapture: WKPreferences.InactiveSchedulingPolicy?
    var visible: Bool { (shown && active) || remoteCapture }
    @ObservationIgnored var onEvent: (DevicePageEvent) -> Void = { _ in }
    /// Made when the tab is first shown (`startPage`).
    private(set) var webView: WKWebView?
    @ObservationIgnored private let makesPage: Bool
    @ObservationIgnored let assets: DevicePageAssets
    @ObservationIgnored private let backend: any DevicePageBackend
    @ObservationIgnored private var output: (PageOutput) -> Void = { _ in }
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var appearance: (name: String, surface: String?) = ("light", nil)
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var host: DevicePageHost?
    @ObservationIgnored fileprivate static let log = Logger(subsystem: "com.cascade.app", category: "device-page")

    /// `output` takes what would go to a web view, and no web view is made: for tests.
    /// `owner` is taken as the backend keys it, so the page's thread and the states pushed to it
    /// name the same owner.
    init(owner: String, backend: any DevicePageBackend, output: ((PageOutput) -> Void)? = nil) {
        self.owner = deviceOwner(owner)
        self.backend = backend
        assets = DevicePageAssets()
        makesPage = output == nil
        if let output { self.output = output }
    }

    /// Makes the page and loads it, once.
    private func startPage() {
        guard !retired, makesPage, host == nil else { return }
        let host = DevicePageHost(assets: assets)
        self.host = host
        webView = host.webView
        host.model = self
        output = { [weak host] value in host?.send(value) }
        appearanceObservation = host.webView.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                self?.setAppearance(dark ? "dark" : "light", surface: PageAssets.surface(in: view.effectiveAppearance))
            }
        }
        host.load()
    }

    /// With its tab at the empty page and nobody watching, the page has nothing to show: its web process is let go. Shown again, it is made again.
    private func dropPage() {
        guard let host, isEmpty, !shown, !remoteCapture else { return }
        requests.values.forEach { $0.cancel() }
        requests = [:]
        appearanceObservation?.invalidate(); appearanceObservation = nil
        output = { _ in }
        ready = false
        host.close()
        self.host = nil
        webView = nil
        schedulingBeforeCapture = nil
    }

    var context: JSONValue {
        var context: [String: JSONValue] = [
            "threadId": .string(owner), "appearance": .string(appearance.name),
            "locale": .string(Locale.current.identifier(.bcp47)), "visible": .bool(visible),
        ]
        if remoteCapture { context["remoteCapture"] = .bool(true) }
        if let surface = appearance.surface { context["surface"] = .string(surface) }
        if let frameSocket { context["frameSocket"] = frameSocket.json }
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
        "device.tap", "device.swipe", "device.typeText", "device.keyEvent", "device.pressButton",
    ]
    @ObservationIgnored private var lastInput: Task<Void, Never>?

    private func request(id: String, method: String, params: JSONValue) {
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
                let result = try await backend.rpc(method, params: params)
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
            askFrameSocket()
            if let ask = pendingOpen {
                pendingOpen = nil
                output(.push(channel: "device", ask))
            }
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
    /// The panel was asked for (to choose a device, by a Run, by an agent) or closed, since its device last came or went.
    private var wanted: Bool?
    /// Its tab shows the empty page, not Synara's panel: there is no device and none on its way, or it was closed.
    var isEmpty: Bool { !(wanted ?? (attachedDeviceUdid != nil)) }
    /// Shows Synara's panel, to choose a device in.
    func choose() {
        guard !retired else { return }
        wanted = true
        if shown { startPage() }
    }
    /// Back to the empty page. A device in it is left as it is: an agent may be using it.
    func putAway() {
        guard !retired else { return }
        wanted = false
        dropPage()
    }

    /// The newest state's `version`: an older one, such as an answer outrun by an event, names
    /// nothing any more.
    /// The backend counts versions per owner from 0, again after its owner state is dropped or the
    /// backend restarts: the app retires the model then (session removal, backend stop), and a
    /// model kept across either would ignore every state after it.
    @ObservationIgnored private var stateVersion = -Double.infinity

    /// Takes `state` if it is not older than the last; whether it was.
    private func record(_ state: JSONValue) -> Bool {
        let version = state["version"]?.number ?? stateVersion
        guard version >= stateVersion else { return false }
        stateVersion = version
        let next = state["attachedDeviceUdid"]?.string
        // One came where there was none, or was let go.
        if (attachedDeviceUdid == nil) != (next == nil) { wanted = nil }
        attachedDeviceUdid = next
        dropPage()
        return true
    }

    /// The owner's new state, as the backend's `device` event carries it.
    func receive(state: JSONValue) {
        guard !retired, record(state) else { return }
        guard ready else { return }
        output(.push(channel: "device", ["type": "device.thread-state", "state": DeviceSpelling.synara(state)]))
    }

    /// Where the page opens Synara's frame socket; known once the backend has said.
    @ObservationIgnored private(set) var frameSocket: DeviceFrameSocket?
    @ObservationIgnored private var askingFrameSocket = false

    /// Asks the backend where its frame socket is, and tells the page. A failed ask is tried again,
    /// a second later and then less often, up to half a minute apart: without it the page has no
    /// socket to open, and its picture stays blank.
    private func askFrameSocket() {
        guard !retired, frameSocket == nil, !askingFrameSocket else { return }
        askingFrameSocket = true
        let backend = backend
        Task { [weak self] in
            var wait = Duration.seconds(1)
            while true {
                do {
                    let socket = try await backend.frameSocket()
                    guard let self, !retired else { return }
                    askingFrameSocket = false
                    frameSocket = socket
                    pushContext()
                    return
                } catch {
                    guard let self, !retired else { return }
                    Self.log.error("frame socket not known: \(error.localizedDescription, privacy: .public)")
                }
                try? await Task.sleep(for: wait)
                wait = min(wait * 2, .seconds(30))
            }
        }
    }

    /// Reads the owner's state once, for the device the tab is offered by: the page reads its own
    /// when it opens, and the events that follow keep both current. Asks where the frame socket is.
    func load() {
        guard !retired else { return }
        askFrameSocket()
        let backend = backend, owner = owner
        Task { [weak self] in
            guard let state = try? await backend.rpc("device.getThreadState", params: ["threadId": .string(owner)]),
                  let self, !retired else { return }
            _ = record(state)
        }
    }

    /// An agent drove `udid` and asked for the pane (`device-open-pane`). A page not made or not
    /// ready yet (the tab opens with this ask) is told once it is.
    func agentOpened(udid: String, reason: String?) {
        guard !retired else { return }
        wanted = true
        let ask: JSONValue = ["type": "device.open-pane-requested", "threadId": .string(owner),
                              "udid": .string(udid), "reason": .string(reason ?? "agent-tool")]
        guard ready else { pendingOpen = ask; return }
        output(.push(channel: "device", ask))
    }
    @ObservationIgnored private var pendingOpen: JSONValue?

    /// A Run on a simulator: the pane follows the device it runs on at once, showing it connecting,
    /// and the device manager boots it while the app builds (the Run's install waits for it). The
    /// attachment waits out a device that is not booted yet, and it is attached again once the boot
    /// returns, so a boot slower than the attachment's wait still ends in a picture rather than its
    /// time-out. Past the boot limit it stays attached, and the Run boots it. The state that results
    /// reaches the page as an event.
    func run(udid: String) {
        guard !retired, !udid.isEmpty else { return }
        wanted = true
        let backend = backend, owner = owner
        Task { [weak self] in
            do {
                let state = try await backend.rpc("device.attach", params: ["threadId": .string(owner), "udid": .string(udid)])
                if let self, !retired, record(state), ready {
                    output(.push(channel: "device", ["type": "device.thread-state", "state": state]))
                }
            } catch {
                Self.log.error("run's simulator not attached: \(error.localizedDescription, privacy: .public)")
            }
            guard let self, !retired else { return }
            do {
                _ = try await backend.rpc("device.boot", params: ["udid": .string(udid)])
            } catch {
                Self.log.info("run's simulator not booted here: \(error.localizedDescription, privacy: .public)")
                return
            }
            // Booted: attach again, which is nothing more for a stream already up, and starts it
            // afresh for an attachment that gave up waiting. Only while the device is still the
            // one attached: a person who detached it or picked another during the boot is not undone.
            guard !retired, attachedDeviceUdid == udid else { return }
            _ = try? await backend.rpc("device.attach", params: ["threadId": .string(owner), "udid": .string(udid)])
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
        config.setURLSchemeHandler(assets, forURLScheme: PageAssets.scheme)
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

    func send(_ value: PageOutput) {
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
