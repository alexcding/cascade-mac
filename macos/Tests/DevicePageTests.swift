import AppKit
import CryptoKit
import Foundation
import Testing
import WebKit
@testable import Cascade

/// What the Simulator page asked of the backend, with answers a test sets.
private final class DeviceBackendFixture: DevicePageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    var answers: [String: JSONValue] = [:]
    var failing: Set<String> = []
    var socketOrigin = "ws://127.0.0.1:1"
    /// How many asks for the frame socket fail before one is answered.
    var socketFailures = 0
    /// How long a boot takes to answer.
    var bootDelay: Duration = .zero
    private func record(_ call: String) { lock.withLock { _calls.append(call) } }

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        record("\(method) \(params.jsonText)")
        if method == "device.boot", bootDelay > .zero { try await Task.sleep(for: bootDelay) }
        if failing.contains(method) { throw ChatRPCError(message: "\(method) failed") }
        return answers[method] ?? .null
    }
    func frameSocket() async throws -> DeviceFrameSocket {
        record("frameSocket")
        if lock.withLock({ () -> Bool in socketFailures -= 1; return socketFailures >= 0 }) {
            throw ChatRPCError(message: "frames failed")
        }
        return DeviceFrameSocket(origin: socketOrigin, token: "t0k")
    }
}

private let owner = "/tmp/device-page-owner"
private let udid = "22222222-2222-2222-2222-222222222222"
private let device: JSONValue = [
    "udid": .string(udid), "platform": "ios-simulator", "name": "iPhone Test Pro", "runtime": "iOS 27.0",
    "state": "booted", "bootSource": "cascade", "geometry": ["pointWidth": 402, "pointHeight": 874, "scale": 3],
]
private func backendState(version: Int, attached: String? = udid, phase: String? = "streaming") -> JSONValue {
    ["owner": .string(owner), "version": .number(Double(version)), "attachedDeviceUdid": attached.map(JSONValue.string) ?? .null,
     "attachPhase": phase.map(JSONValue.string) ?? .null, "devices": [device], "agentActive": false,
     "availability": ["kind": "available"], "lastError": .null]
}

@MainActor private func eventually(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    #expect(condition(), "never: \(what)")
}

// MARK: - The model, without a page

@MainActor @Test func thePageIsToldItsOwnerAndWhetherItIsOnScreen() {
    var sent: [ChatPageOutput] = []
    let model = DevicePageModel(owner: owner + "/", backend: DeviceBackendFixture(), output: { sent.append($0) })
    #expect(model.owner == owner, "keyed as the backend keys it")
    model.shown = true
    #expect(sent.isEmpty, "nothing goes before the page is up")
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    #expect(sent.last == .push(channel: "context", model.context))
    #expect(model.context["threadId"] == .string(owner) && model.context["visible"] == .bool(false))
    model.remoteCapture = true
    model.shown = false
    #expect(model.context["remoteCapture"] == .bool(true) && model.visible)
    model.remoteCapture = false
    #expect(!model.visible)
    model.shown = true
    model.active = true
    #expect(sent.last.map { if case .push("context", let context) = $0 { context["visible"] == .bool(true) } else { false } } == true)
}

@MainActor @Test func thePageIsToldWhereSynarasFrameSocketIs() async {
    var sent: [ChatPageOutput] = []
    let backend = DeviceBackendFixture()
    let model = DevicePageModel(owner: owner, backend: backend, output: { sent.append($0) })
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    await eventually("the socket's origin and token in the context") {
        sent.last.map { if case .push("context", let context) = $0 { context["frameSocket"] == ["origin": "ws://127.0.0.1:1", "token": "t0k"] } else { false } } == true
    }
    model.load()
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    try? await Task.sleep(for: .milliseconds(100))
    #expect(backend.calls.filter { $0 == "frameSocket" }.count == 1, "asked once")
}

@MainActor @Test func theStateIsPushedInSynarasSpellingAndNamesTheTabsDevice() {
    var sent: [ChatPageOutput] = []
    let model = DevicePageModel(owner: owner, backend: DeviceBackendFixture(), output: { sent.append($0) })
    model.receive(state: backendState(version: 1))
    #expect(sent.isEmpty && model.attachedDeviceUdid == udid, "kept, not pushed, before the page is up: the page asks for it")
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    model.receive(state: backendState(version: 2))
    guard case .push("device", let event) = sent.last else { Issue.record("no device push"); return }
    #expect(event["type"] == "device.thread-state")
    #expect(event["state"]?["threadId"] == .string(owner) && event["state"]?["owner"] == nil)
    #expect(event["state"]?["devices"]?.array?.first?["bootSource"] == "synara")
    model.agentOpened(udid: udid, reason: "agent-launch")
    #expect(sent.last == .push(channel: "device", ["type": "device.open-pane-requested", "threadId": .string(owner),
                                                   "udid": .string(udid), "reason": "agent-launch"]))
}

@MainActor @Test func requestsGoToTheBackendAndAreAnsweredByTheirId() async {
    var sent: [ChatPageOutput] = []
    let backend = DeviceBackendFixture()
    backend.answers["device.attach"] = ["threadId": .string(owner), "version": 3]
    backend.failing = ["device.boot"]
    let model = DevicePageModel(owner: owner, backend: backend, output: { sent.append($0) })
    model.receive(message: ["kind": "request", "id": "a-1", "method": "device.attach",
                            "params": ["threadId": .string(owner), "udid": .string(udid)]])
    model.receive(message: ["kind": "request", "id": "a-2", "method": "device.boot", "params": ["udid": .string(udid)]])
    model.receive(message: ["kind": "request", "id": "a-3", "method": "device.tap",
                            "params": ["udid": .string(udid), "x": 10, "y": 20]])
    model.receive(message: ["kind": "request", "id": "a-4", "method": "orchestration.dispatchCommand", "params": [:]])
    await eventually("every reply") { sent.count == 4 }
    #expect(sent.contains(.reply(id: "a-1", ["ok": true, "result": ["threadId": .string(owner), "version": 3]])))
    #expect(sent.contains(.reply(id: "a-2", ["ok": false, "error": ["message": "device.boot failed"]])))
    #expect(sent.contains(.reply(id: "a-3", ["ok": true, "result": .null])))
    #expect(sent.contains(.reply(id: "a-4", ["ok": false, "error": ["message": "Unknown method: orchestration.dispatchCommand", "code": "unavailable"]])),
            "only device methods reach the backend")
    #expect(backend.calls.contains { $0.hasPrefix("device.tap ") } && !backend.calls.contains { $0.hasPrefix("orchestration") })
}

/// A backend whose RPC calls finish in reverse of how they are asked, unless the model
/// waits for each before the next.
private final class SlowFirstBackend: DevicePageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _done: [String] = []
    private var count = 0
    var done: [String] { lock.withLock { _done } }
    private func run(_ name: String) async {
        let index = lock.withLock { count += 1; return count }
        try? await Task.sleep(for: .milliseconds(index == 1 ? 200 : 10))
        lock.withLock { _done.append(name) }
    }
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        await run(params["direction"]?.string.map { "\(method) \($0)" } ?? method); return .null
    }
    func frameSocket() async throws -> DeviceFrameSocket { DeviceFrameSocket(origin: "ws://127.0.0.1:1", token: "") }
}

@MainActor @Test func thePersonsInputReachesTheDeviceInTheOrderItWasMade() async {
    var sent: [ChatPageOutput] = []
    let backend = SlowFirstBackend()
    let model = DevicePageModel(owner: owner, backend: backend, output: { sent.append($0) })
    let steps: [(String, JSONValue)] = [
        ("device.tap", ["udid": .string(udid), "x": 1, "y": 1]),
        ("device.typeText", ["udid": .string(udid), "text": "a"]),
        ("device.keyEvent", ["udid": .string(udid), "keyCode": 4, "direction": "down"]),
        ("device.keyEvent", ["udid": .string(udid), "keyCode": 4, "direction": "up"]),
    ]
    for (index, step) in steps.enumerated() {
        model.receive(message: ["kind": "request", "id": .string("i-\(index)"), "method": .string(step.0), "params": step.1])
    }
    await eventually("every step") { backend.done.count == steps.count }
    #expect(backend.done == ["device.tap", "device.typeText", "device.keyEvent down", "device.keyEvent up"])
}

@MainActor @Test func aFailedAskForTheFrameSocketIsTriedAgain() async {
    var sent: [ChatPageOutput] = []
    let backend = DeviceBackendFixture()
    backend.socketFailures = 1
    let model = DevicePageModel(owner: owner, backend: backend, output: { sent.append($0) })
    defer { model.retire() }
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    await eventually("asked again, and the page told") { model.frameSocket != nil }
    #expect(backend.calls.filter { $0 == "frameSocket" }.count == 2)
    #expect(sent.contains { if case .push("context", let context) = $0 { context["frameSocket"] != nil } else { false } })
}

@MainActor @Test func anAgentsAskForThePaneWaitsForThePage() {
    var sent: [ChatPageOutput] = []
    let model = DevicePageModel(owner: owner, backend: DeviceBackendFixture(), output: { sent.append($0) })
    model.agentOpened(udid: udid, reason: nil)
    #expect(sent.isEmpty, "no page yet")
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    #expect(sent.contains { if case .push("device", let ask) = $0 { ask["type"] == "device.open-pane-requested" } else { false } })
}

@MainActor @Test func aModelLearnsTheAttachedDeviceFromTheBackend() async {
    let backend = DeviceBackendFixture()
    backend.answers["device.getThreadState"] = DeviceSpelling.synara(backendState(version: 1))
    let model = DevicePageModel(owner: owner, backend: backend, output: { _ in })
    model.load()
    await eventually("seeded") { model.attachedDeviceUdid == udid }
}

@MainActor @Test func aRunAttachesItsSimulatorThenBootsIt() async {
    var sent: [ChatPageOutput] = []
    let backend = DeviceBackendFixture()
    backend.answers["device.attach"] = DeviceSpelling.synara(backendState(version: 1))
    let model = DevicePageModel(owner: owner, backend: backend, output: { sent.append($0) })
    model.run(udid: udid)
    await eventually("attach, boot, attach again") { backend.calls.count == 3 }
    // Attached first, so the tab shows the device connecting while it boots; attached again once
    // booted, so a boot slower than the attachment's wait still ends in a picture.
    #expect(backend.calls.map { $0.components(separatedBy: " ")[0] } == ["device.attach", "device.boot", "device.attach"])
    #expect(backend.calls.first?.contains(owner) == true)
    // Past the boot limit (or any refusal) it stays attached: the Run boots it.
    backend.failing = ["device.boot"]
    model.run(udid: udid)
    await eventually("attached anyway") { backend.calls.count == 5 }
    try? await Task.sleep(for: .milliseconds(100))
    #expect(backend.calls.count == 5 && backend.calls[3].hasPrefix("device.attach ") == true)
    // Detached during the boot: the boot's end does not attach it again.
    backend.failing = []
    backend.answers["device.attach"] = DeviceSpelling.synara(backendState(version: 2))
    backend.bootDelay = .milliseconds(500)
    let slow = backend
    model.run(udid: udid)
    // The boot is asked only once the attach's answer is in, so the detach lands while it boots.
    await eventually("booting") { slow.calls.count == 7 }
    model.receive(state: backendState(version: 3, attached: nil, phase: nil))
    try? await Task.sleep(for: .milliseconds(800))
    #expect(slow.calls.count == 7, "a detach during the boot stands: \(slow.calls.suffix(2))")
    // A detach that outruns the attach's own answer: the older answer does not undo it.
    backend.answers["device.attach"] = DeviceSpelling.synara(backendState(version: 4))
    model.receive(state: backendState(version: 5, attached: nil, phase: nil))
    model.run(udid: udid)
    await eventually("booting again") { slow.calls.count == 9 }
    try? await Task.sleep(for: .milliseconds(800))
    #expect(slow.calls.count == 9 && model.attachedDeviceUdid == nil, "an outrun answer names nothing: \(slow.calls.suffix(2))")
}

@MainActor @Test func aClosedPanelAndALinkGoToTheApp() {
    var events: [DevicePageEvent] = []
    let model = DevicePageModel(owner: owner, backend: DeviceBackendFixture(), output: { _ in })
    model.onEvent = { events.append($0) }
    model.receive(message: ["kind": "event", "name": "openLink", "payload": ["url": "https://developer.apple.com/xcode/"]])
    model.receive(message: ["kind": "event", "name": "openLink", "payload": ["url": "file:///etc/passwd"]])
    model.receive(message: ["kind": "event", "name": "closePanel", "payload": [:]])
    #expect(events == [.openLink(URL(string: "https://developer.apple.com/xcode/")!), .closePanel], "only a web link goes out")
}

@MainActor @Test func aRetiredPageModelDoesNothingMore() async {
    var sent: [ChatPageOutput] = []
    let backend = DeviceBackendFixture()
    let model = DevicePageModel(owner: owner, backend: backend, output: { sent.append($0) })
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
    let before = sent.count
    model.retire()
    model.receive(state: backendState(version: 9))
    model.receive(message: ["kind": "request", "id": "r", "method": "device.list", "params": [:]])
    model.run(udid: udid)
    model.shown = true; model.active = true
    try? await Task.sleep(for: .milliseconds(100))
    #expect(sent.count == before && backend.calls.allSatisfy { $0 == "frameSocket" } && model.retired && model.webView == nil)
}

@Test func theSpellingMatchesTheBackends() {
    let spelled = DeviceSpelling.synara(["owner": "/w", "cascadeBooted": [["bootSource": "cascade", "name": "cascade"]]])
    #expect(spelled == ["threadId": "/w", "synaraBooted": [["bootSource": "synara", "name": "cascade"]]])
}

// MARK: - The real page in WebKit

/// A WebSocket server on a loopback port, as the backend serves Synara's frame socket: it answers
/// the upgrade, keeps what each request asked for, and sends `envelopes` as binary messages.
private final class FrameSocketServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var _requests: [String] = []
    var requests: [String] { lock.withLock { _requests } }

    init(envelopes: [Data]) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(fd, 4)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        port = UInt16(bigEndian: bound.sin_port)
        Thread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                var head = Data()
                var byte: UInt8 = 0
                while !head.suffix(4).elementsEqual([13, 10, 13, 10]), read(client, &byte, 1) > 0 { head.append(byte) }
                let text = String(decoding: head, as: UTF8.self)
                lock.withLock { _requests.append(text.components(separatedBy: "\r\n").first ?? "") }
                let key = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
                    .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                _ = reply.withCString { write(client, $0, strlen($0)) }
                for envelope in envelopes {
                    var message = Data([0x82])
                    if envelope.count < 126 { message.append(UInt8(envelope.count)) } else {
                        message.append(126); message.append(UInt8(envelope.count >> 8)); message.append(UInt8(envelope.count & 0xff))
                    }
                    message.append(envelope)
                    message.withUnsafeBytes { _ = write(client, $0.baseAddress, $0.count) }
                }
                // Held open, as a live stream is, until the page lets go.
                while read(client, &byte, 1) > 0 {}
                close(client)
            }
        }.start()
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }

    /// A Synara device-frame envelope.
    static func envelope(sequence: UInt32, keyframe: Bool, config: Bool, payload: [UInt8]) -> Data {
        var envelope = Data([0x46, 0x53, 1, (keyframe ? 1 : 0) | (config ? 2 : 0)])
        withUnsafeBytes(of: sequence.littleEndian) { envelope.append(contentsOf: $0) }
        withUnsafeBytes(of: Double(1).bitPattern.littleEndian) { envelope.append(contentsOf: $0) }
        envelope.append(UInt8(udid.utf8.count)); envelope.append(contentsOf: Array(udid.utf8)); envelope.append(contentsOf: payload)
        return envelope
    }
}

/// The built page, loaded in WebKit through the model: it boots, reads the owner's state through the
/// app, draws Synara's panel for it, and opens Synara's frame socket for the attached device on the
/// loopback origin, with the token, that the app hands it: a `cascade-chat://` page may.
@MainActor @Test func theBuiltPageDrawsSynarasPanelAndOpensItsFrameSocket() async throws {
    ChatPageAssets.useBuiltPage()
    let server = FrameSocketServer(envelopes: [
        FrameSocketServer.envelope(sequence: 1, keyframe: false, config: true, payload: [0, 0, 0, 1, 0x67, 0x42]),
        FrameSocketServer.envelope(sequence: 2, keyframe: true, config: false, payload: [0, 0, 0, 1, 0x65, 0x88]),
    ])
    defer { server.stop() }
    let backend = DeviceBackendFixture()
    backend.socketOrigin = "ws://127.0.0.1:\(server.port)"
    backend.answers["device.getThreadState"] = DeviceSpelling.synara(backendState(version: 1))
    backend.answers["device.list"] = ["devices": [device], "availability": ["kind": "available"]]
    let model = DevicePageModel(owner: owner, backend: backend)
    defer { model.retire() }
    #expect(model.webView == nil, "no page until the tab is shown")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    model.shown = true; model.active = true
    let view = try #require(model.webView)
    view.frame = window.contentView!.bounds
    window.contentView!.addSubview(view)

    await eventually("the panel reads the owner's state") { backend.calls.contains { $0.hasPrefix("device.getThreadState") } }
    #expect(backend.calls.first { $0.hasPrefix("device.getThreadState") }?.contains(owner) == true)
    var drawn = ""
    for _ in 0..<100 {
        drawn = (try? await view.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String) ?? ""
        if drawn.contains("iPhone Test Pro") { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(drawn.contains("iPhone Test Pro"), "the panel names the attached device: \(drawn.prefix(300))")
    // Synara's stream waits while the document is hidden, and a test host's window never counts as
    // on screen to WebKit: say it is, as WebKit does for the pane in a window someone sees.
    _ = try? await view.evaluateJavaScript(
        "Object.defineProperty(document, 'visibilityState', { get: () => 'visible' });"
            + "document.dispatchEvent(new Event('visibilitychange')); 0")
    await eventually("the frame socket is opened") { !server.requests.isEmpty }
    #expect(server.requests.first == "GET /ws/device-frames?token=t0k&udid=\(udid) HTTP/1.1", "\(server.requests)")
    #expect(model.failure == nil, "\(model.failure ?? "")")
    let decodes = try? await view.evaluateJavaScript("window.isSecureContext && typeof VideoDecoder === 'function'") as? Bool
    #expect(decodes == true, "the page's origin may decode video (WebCodecs needs a secure context)")
}
