import CoreImage
import CoreMedia
import Metal
import Testing
import WebKit
import VideoToolbox

private func decodeBrowserFrames(_ frames: [RemoteBrowserFrame]) throws {
    let samples = try frames.map { try $0.sample() }
    let format = try #require(samples.first?.formatDescription)
    var session: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
        decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
    try #require(status == noErr)
    let decoder = try #require(session)
    defer { VTDecompressionSessionInvalidate(decoder) }
    for sample in samples {
        let result = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            code, _, image, _, _ in
            #expect(code == noErr)
            #expect(image != nil)
        }
        #expect(result == noErr)
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func remoteBrowserResizesTheLiveDocumentAndReturnsIt() async throws {
    let store = ViewerStore()
    let context = store.restore(id: "task:one", url: "https://example.test/", title: "Example")
    let page = try #require(context.activePage)
    let web = page.materialize(load: false)
    defer { page.evict() }
    web.frame = CGRect(x: 0, y: 0, width: 780, height: 450)
    web.pageZoom = 1.25
    web.loadHTMLString("""
        <style>body { margin:0; height:3000px; background:teal } button {width:100%;height:200px}</style>
        <button onclick="window.taps++">Hello</button><script>window.taps = 0</script>
        """, baseURL: URL(string: "https://example.test/"))
    for _ in 0..<200 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
    var request = RemoteBrowserRequest(task: "one", width: 390, height: 700)
    let first = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(first.acceptsInput)
    let sample = try first.sample()
    #expect(sample.formatDescription?.mediaSubType == .hevc)
    #expect(try await web.evaluateJavaScript("innerWidth") as? Int == 390)
    await #expect(throws: BackendError.self) {
        _ = try await BrowserViewport.frame(in: context, viewer: "other", request: request)
    }
    // Shown to the phone alone, the page runs as one on screen does: its timers and its animations.
    #expect(web.window?.isVisible == true && web.window?.alphaValue == 0)
    request.tab = first.tab
    request.cursor = first.cursor
    request.input = .init(x: 0.5, y: 0.1)
    // The Mac can alter the target without navigating or polling a new frame.
    _ = try await web.evaluateJavaScript("document.querySelector('button').textContent = 'Changed target'")
    let changed = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(changed.missedTap == true)
    #expect(changed.document == first.document && changed.cursor != first.cursor)
    #expect(try await web.evaluateJavaScript("window.taps") as? Int == 0)
    request.cursor = changed.cursor
    let second = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(try await web.evaluateJavaScript("window.taps") as? Int == 1)
    await #expect(throws: BackendError.self) {
        _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    }
    // Something changing elsewhere on the page is no reason to refuse a tap.
    _ = try await web.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend', '<p style=\"margin-top:200px\">12:01</p>')")
    request.cursor = second.cursor
    request.input = nil
    let settled = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    _ = try await web.evaluateJavaScript("document.querySelector('p').textContent = '12:02'")
    request.cursor = settled.cursor
    request.input = .init(x: 0.5, y: 0.1)
    let elsewhere = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(elsewhere.missedTap != true)
    #expect(try await web.evaluateJavaScript("window.taps") as? Int == 2)
    request.cursor = elsewhere.cursor
    request.input = .init(x: 0.5, y: 0.5, scroll: 0.5)
    let scrolled = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    try decodeBrowserFrames([first, changed, second, settled, elsewhere, scrolled])
    #expect(try await web.evaluateJavaScript("scrollY") as? Int == 350)
    request = .init(task: "one", tab: first.tab, width: 700, height: 390, cursor: scrolled.cursor)
    let rotated = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    try decodeBrowserFrames([rotated])
    let size = try #require(try rotated.sample().formatDescription?.dimensions)
    #expect(size.width > size.height)
    #expect(try await web.evaluateJavaScript("innerWidth") as? Int == 700)
    #expect(try await web.evaluateJavaScript("window.taps") as? Int == 2)
    let panel = try #require(context.remotePanel)
    let local = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
    let window = NSWindow(contentRect: local.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = local
    panel.attach(to: local)
    window.setContentSize(CGSize(width: 310, height: 620))
    #expect(local.documentView === web)
    #expect(web.bounds.size == CGSize(width: 700, height: 390))
    request.cursor = rotated.cursor
    request.lowData = true
    let reduced = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    try decodeBrowserFrames([reduced])
    // Fewer pictures, and no smaller: a page that stands still is sent once, as sharp as on Wi-Fi.
    #expect(try reduced.sample().formatDescription!.dimensions.width == size.width)
    #expect(try await web.evaluateJavaScript("innerWidth") as? Int == 700)
    request.cursor = reduced.cursor
    let still = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(still.unchanged == true && still.cursor == reduced.cursor && still.packet == nil)
    panel.detach(from: local)
    #expect(web.bounds.size == CGSize(width: 700, height: 390))
    panel.end()
    request.cursor = rotated.cursor
    await #expect(throws: BackendError.self) {
        _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    }
    #expect(page.remoteViewport == nil)
    #expect(page.webView === web)
    #expect(web.frame.width == 780 && web.pageZoom == 1.25)

    request.cursor = nil
    request.stream = UUID().uuidString
    _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(web.frame.width == 700 && web.pageZoom == 1)
    // A slow round trip can exceed the original four-second lease.
    #expect(BrowserViewport.disconnectGrace > .seconds(6))
    try await Task.sleep(for: .milliseconds(4200))
    let current = try #require(context.remotePanel)
    var close = request
    close.close = true
    _ = try await BrowserViewport.frame(in: context, viewer: "other", request: close)
    #expect(context.remotePanel === current)
    close.stream = UUID().uuidString
    _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: close)
    #expect(context.remotePanel === current)
    close.stream = request.stream
    _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: close)
    #expect(context.remotePanel == nil && page.remoteViewport == nil)
    #expect(web.frame.width == 780 && web.pageZoom == 1.25)

    // An in-flight read advances the cursor in the same document.
    let model = RemoteBrowserModel()
    model.size = CGSize(width: 390, height: 700)
    var presentations = [BrowserVideoRenderer.Shown]()
    model.present = { _, shown in presentations.append(shown) }
    let (commands, sent) = AsyncStream<RemoteBrowserRequest>.makeStream()
    await model.stream(task: "one") { request in
        sent.yield(request)
        if request.close == true { sent.finish(); return first }
        if request.cursor == nil { return first }
        if request.cursor == first.cursor {
            await MainActor.run {
                #expect(!model.acceptsInput)
                presentations[0](true)
                #expect(model.acceptsInput)
                // On the words that the next picture has changed.
                model.tap(at: CGPoint(x: 195, y: 100), seen: first.cursor)
            }
            return changed
        }
        #expect(request.input == nil)
        await MainActor.run {
            presentations[0](true)
            #expect(!model.acceptsInput && model.presentedCursor == first.cursor && model.missedTap == changed.cursor)
            presentations[1](true)
            #expect(model.acceptsInput && model.presentedCursor == changed.cursor)
        }
        throw CocoaError(.coderReadCorrupt)
    }
    #expect(model.error != nil)
    var messages = commands.makeAsyncIterator()
    let opened = await messages.next()
    #expect(opened?.stream != nil)
    _ = await messages.next()
    _ = await messages.next()
    let closed = await messages.next()
    #expect(closed?.close == true && closed?.stream == opened?.stream)
    #expect(closed?.input == nil && closed?.cursor == nil)
    model.select(first.tab)
    #expect(model.error == nil && model.retry == 1)

    // Where both pictures are the same, the tap is of the new one too: made during the read, or after it.
    for late in [false, true] {
        let moving = RemoteBrowserModel()
        moving.size = model.size
        moving.present = { _, shown in Task { @MainActor in shown(true) } }
        let tapped = await withCheckedContinuation { (done: CheckedContinuation<RemoteBrowserRequest, Never>) in
            Task {
                await moving.stream(task: "one") { request in
                    if request.close == true || request.cursor == nil { return first }
                    if request.input != nil { done.resume(returning: request); throw CancellationError() }
                    let next = request.cursor == first.cursor
                    let tap = { @MainActor in moving.tap(at: CGPoint(x: 40, y: 50), seen: first.cursor) }
                    if !late, next { await tap() }
                    if late, !next { await tap() }
                    return next ? changed : RemoteBrowserFrame(cursor: changed.cursor, tab: first.tab, tabs: first.tabs,
                        document: first.document, acceptsInput: true, unchanged: true)
                }
            }
        }
        #expect(tapped.cursor == changed.cursor && tapped.input?.scroll == nil)
        moving.select("another")
    }

    // With an address or a shell asked for in the pictures' place none come, and the tabs are as that Mac reports them.
    do {
        let session = WorkspaceSession(id: "s1", projectId: "p", workspace: "/r", worktree: "/r-s1", title: "Build", branch: "b", url: "", createdAt: nil)
        let remote = RemoteTerminalModel(peer: "ab", session: session, macName: "Mac mini", terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
        defer { remote.retire() }
        var state = RemoteSessionStatus(live: true)
        (state.hasTabs, state.tabs, state.opens) = (true, first.tabs, ["page", "terminal"])
        remote.agentState = { state }
        remote.tabCommand = { _, _ in .null }
        remote.browserRead = { _ in throw CancellationError() }
        remote.setPaneShown(true)
        remote.browser.size = model.size
        remote.browser.present = { _, shown in shown(true) }
        let watching = Task { await remote.browser.stream(task: "one") { request in
            if request.cursor != nil { try await Task.sleep(for: .seconds(60)) }
            return first
        } }
        try await settle { remote.browser.ready }
        watching.cancel()
        let later = RemoteBrowserFrame.Tab(id: "later", title: "Later", kind: "page")
        state.tabs = first.tabs + [later]
        #expect(remote.browser.ready && !remote.tabs.contains(later), "as its pictures say")
        remote.showKind(.terminal)
        #expect(remote.asking == .terminal && remote.tabs.contains(later))
        remote.setNewPage(true)
        #expect(remote.tabs.contains(later))
    }

    // Reopening can overlap the old stream's close. A picture of a static page that the screen
    // dropped is drawn again, however often, and takes no input before it is shown.
    let staticPage = RemoteBrowserModel()
    staticPage.size = model.size
    var attempts = 0
    var drops = 0
    staticPage.present = { _, shown in
        drops += 1
        let made = drops == 5
        Task { @MainActor in shown(made) }
    }
    let retrying = Task {
        await staticPage.stream(task: "one") { request in
            try await MainActor.run {
                if request.close == true { return first }
                attempts += 1
                if attempts == 1 { throw URLError(.resourceUnavailable) }
                #expect(request.input == nil)
                if request.cursor == nil { return first }
                if drops < 5 { #expect(!staticPage.acceptsInput) }
                return RemoteBrowserFrame(cursor: first.cursor, tab: first.tab, tabs: first.tabs,
                    document: first.document, acceptsInput: true, unchanged: true)
            }
        }
    }
    defer { retrying.cancel() }
    for _ in 0..<200 where !staticPage.acceptsInput { try await Task.sleep(for: .milliseconds(20)) }
    #expect(staticPage.acceptsInput && staticPage.error == nil && drops == 5 && attempts >= 2)
}

@MainActor @Test func browserVideoPreservesTheTopOfThePageForTaps() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    // A drawable, as the viewer has: Core Image turns the picture for one, and for no other texture.
    let layer = CAMetalLayer()
    layer.device = device
    layer.framebufferOnly = false
    layer.drawableSize = CGSize(width: 64, height: 64)
    let texture = try #require(layer.nextDrawable()).texture
    let top = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 32, width: 64, height: 32))
    let image = top.composited(over: CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)))
    BrowserVideoRenderer.render(image, with: CIContext(mtlDevice: device), to: texture, commands: commands)
    let shown = try #require(device.makeBuffer(length: 64 * 256, options: .storageModeShared))
    let copy = try #require(commands.makeBlitCommandEncoder())
    copy.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: 64, height: 64, depth: 1),
              to: shown, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 64 * 256)
    copy.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    let pixels = shown.contents().assumingMemoryBound(to: UInt8.self)
    let last = 63 * 256
    #expect(pixels[2] > pixels[0] && pixels[last] > pixels[last + 2])
}

@MainActor @Test(.timeLimit(.minutes(1))) func scrollingGoesOutAsTheFingerMovesAndOutlivesALostPicture() async throws {
    let bitmap = try #require(CGContext(data: nil, width: 400, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    bitmap.setFillColor(.white)
    bitmap.fill(CGRect(x: 0, y: 0, width: 400, height: 800))
    let picture = try #require(bitmap.makeImage())
    let encoder = BrowserEncoder()
    let model = RemoteBrowserModel()
    model.size = CGSize(width: 400, height: 800)
    // Never shown, as a picture still on its way to the screen: a tap waits for it, a scroll does not.
    model.present = { _, _ in }
    let point = CGPoint(x: 200, y: 400)
    var asked = [RemoteBrowserRequest]()
    let stream = Task { @MainActor in
        await model.stream(task: "one") { request in
            guard request.close != true else { return RemoteBrowserFrame(cursor: "", tab: "", tabs: []) }
            let packet = try await encoder.encode(picture, reset: request.cursor == nil, lowData: false, skipIdentical: false)
            return try await MainActor.run {
                asked.append(request)
                if asked.count == 2 {
                    // While this one is away: both go with the next.
                    model.scroll(at: point, by: 80)
                    model.scroll(at: point, by: 40)
                }
                if asked.count == 3 { throw CocoaError(.coderReadCorrupt) }
                return RemoteBrowserFrame(cursor: "\(asked.count)", tab: "page", tabs: [], document: "page", acceptsInput: true,
                                          packet: packet?.data, parameters: packet?.parameters)
            }
        }
    }
    for _ in 0..<500 where asked.count < 5 { try await Task.sleep(for: .milliseconds(10)) }
    stream.cancel()
    await stream.value
    try #require(asked.count >= 5)
    #expect(asked[0].input == nil && asked[1].input == nil)
    #expect(abs((asked[2].input?.scroll ?? 0) - 0.15) < 0.001, "all of it, in one")
    #expect(asked[3].cursor == nil && asked[3].input == nil, "begun again, and the scroll is not sent twice")
    #expect(asked[4].cursor == "4" && model.error == nil)
}

@MainActor @Test func aTaskSaysWhetherAPairedDeviceWouldFindATab() throws {
    let store = ViewerStore()
    #expect(store.sharedTabs(id: "task:new", url: "https://example.test/") == [])
    #expect(store.sharedTabs(id: "task:none", url: "") == nil)
    let context = store.restore(id: "task:one", url: "https://example.test/", title: "Example")
    let page = try #require(context.activePage)
    #expect(store.sharedTabs(id: "task:one", url: "") == [.init(id: page.id, title: "Example", kind: "page")])
    context.close(page)
    #expect(store.sharedTabs(id: "task:one", url: "https://example.test/") == nil, "a New Tab is nothing to show")
}

/// A task's tabs are told before it is opened as they are once it is: the same ones, by the same ids and in the same order.
@MainActor @Test func aTasksTabsAreToldFromWhatWasSaved() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "page-tabs.json")
    let snapshot = ContextSnapshot(pages: [.init(id: "a", url: "https://example.test/", title: "Example"), .init(id: "b", url: "https://other.test/x", title: "")],
                                   documents: [.init(id: "c", path: "/work/main.rs")], tabOrder: ["b", "tool:files:2", "c", "a"], tools: ["files:2", "terminal"])
    let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
    try JSONSerialization.data(withJSONObject: ["snapshots": ["task:one": saved], "pending": []]).write(to: file)
    let store = ViewerStore(cacheURL: file)
    let tool = WorkspaceToolTab(.files, number: 2)
    let told = try #require(store.sharedTabs(id: "task:one", url: ""))
    #expect(Set(told.map(\.id)) == ["a", "b", "c", tool.id])
    #expect(told.first { $0.id == "b" }?.title == "other.test")
    #expect(told.first { $0.id == "c" }?.title == "main.rs")
    #expect(Dictionary(uniqueKeysWithValues: told.map { ($0.id, $0.symbol) }) == ["a": "globe", "b": "globe", "c": "doc.text", tool.id: "doc.text"])
    // A Mac that names no kind: its tools go by their ids.
    #expect(RemoteBrowserFrame.Tab(id: "tool:simulator", title: "").symbol == "iphone")
    let context = store.restore(id: "task:one", url: "", title: "")
    #expect(told.map(\.id) == context.tabs.map(\.id).filter { $0 != WorkspaceTool.terminal.id })
}

/// Pushed its pictures: the phone says what it looks at once, that each was drawn, and where the finger was on which.
@MainActor @Test(.timeLimit(.minutes(1))) func aPushedTabIsDrawnAndWorkedWithoutAskingForEachPicture() async throws {
    let encoder = BrowserEncoder()
    func picture(_ gray: CGFloat, _ cursor: String, first: Bool, tab: String = "one") async throws -> RemoteBrowserFrame {
        let bitmap = try #require(CGContext(data: nil, width: 400, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor(gray: gray, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 400, height: 800))
        let packet = try await encoder.encode(#require(bitmap.makeImage()), as: cursor, reset: first, lowData: false, live: true, skipIdentical: false)
        return .init(cursor: cursor, tab: tab, tabs: [.init(id: "one", title: "One"), .init(id: "two", title: "Two")], document: "d",
                     acceptsInput: true, packet: packet?.data, parameters: packet?.parameters)
    }
    let model = RemoteBrowserModel()
    model.size = CGSize(width: 200, height: 400)
    var drawn = 0
    model.present = { _, shown in drawn += 1; shown(true) }
    let (told, tells) = AsyncThrowingStream<RemoteLive, Error>.makeStream()
    var words = [RemoteLiveWord](), opened = 0, ended = false
    let watching = Task {
        await model.stream(task: "one", line: { task, show in
            #expect(task == "one" && show == .tabs)
            opened += 1
            return RemoteLine(told: told, say: { words.append($0) }, end: { ended = true })
        }) { _ in Issue.record("asked for a picture"); throw CancellationError() }
    }
    func until(_ met: () -> Bool) async throws { for _ in 0..<500 where !met() { try await Task.sleep(for: .milliseconds(10)) }; try #require(met()) }
    try await until { !words.isEmpty }
    let number = try #require(words[0].view?.number)
    #expect(words[0].view == .init(number: number, tab: nil, width: 200, height: 400, lowData: false))
    for (at, cursor) in ["a", "b", "c"].enumerated() {
        tells.yield(.init(view: number, picture: try await picture(CGFloat(at) / 4, cursor, first: at == 0)))
    }
    try await until { model.presentedCursor == "c" }
    #expect(drawn == 3 && words.compactMap(\.shown) == ["a", "b", "c"] && model.tab == "one" && model.ready)
    #expect(words.compactMap(\.view).count == 1, "the Mac's own choice is no other view")
    // A tap names the picture under the finger, though others came since.
    model.touch(true)
    model.tap(at: CGPoint(x: 50, y: 100), seen: "a")
    model.touch(false)
    model.scroll(at: CGPoint(x: 100, y: 100), by: 40)
    let tail = words.suffix(4)
    #expect(tail.map(\.hold) == [true, nil, false, nil])
    #expect(tail.compactMap(\.input).map(\.x) == [0.25, 0.5] && tail.compactMap(\.seen) == ["a"])
    #expect(tail.last?.input?.scroll == 0.1)
    // Another tab: what still comes of the one before is not drawn.
    model.select("two")
    #expect(words.last?.view?.number == number + 1 && words.last?.view?.tab == "two")
    tells.yield(.init(view: number, picture: try await picture(0.9, "late", first: false)))
    tells.yield(.init(view: number + 1, picture: try await picture(0.1, "d", first: true, tab: "two")))
    try await until { model.presentedCursor == "d" }
    #expect(drawn == 4 && opened == 1)
    watching.cancel()
    await watching.value
    try await until { ended }

    // A Mac without such a line is asked for each picture, as before.
    let old = RemoteBrowserModel()
    old.size = model.size
    old.present = { _, shown in shown(true) }
    let first = try await picture(0.5, "old", first: true)
    let (refusals, refuses) = AsyncThrowingStream<RemoteLive, Error>.makeStream()
    refuses.yield(.init(refused: 404))
    let asking = Task { await old.stream(task: "one", line: { _, _ in RemoteLine(told: refusals, say: { _ in }) }) { _ in first } }
    try await until { old.presentedCursor == "old" }
    asking.cancel()
}

/// A tap is of the picture it was made on, though the Mac has made others since.
/// Moving noise is more than the encoder's share: it leaves pictures out, and none of them is a failure.
@Test func aPageTooBusyForItsShareLosesPicturesAndNotTheStream() async throws {
    let encoder = BrowserEncoder()
    var random = SystemRandomNumberGenerator(), sent = 0
    for at in 0..<40 {
        let noise = Data((0..<(1200 * 1200 / 2)).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } })
        let provider = try #require(CGDataProvider(data: noise as CFData))
        let image = try #require(CGImage(width: 1200, height: 1200, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4800,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        if try await encoder.encode(image, as: "\(at)", reset: at == 0, lowData: false, live: true, skipIdentical: false) != nil { sent += 1 }
    }
    #expect(sent > 1)
}

@Test func theEncoderKnowsThePicturesAPhoneMayStillShow() async throws {
    func image(_ gray: CGFloat) throws -> CGImage {
        let bitmap = try #require(CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        bitmap.setFillColor(CGColor(gray: gray, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 64, height: 128))
        return try #require(bitmap.makeImage())
    }
    let encoder = BrowserEncoder()
    for at in 0..<16 { _ = try await encoder.encode(image(CGFloat(at) / 20), as: "\(at)", reset: at == 0, lowData: false, live: true, skipIdentical: false) }
    let now = try image(0.9), moved = CGPoint(x: 0.2, y: 0.5), still = CGPoint(x: 0.8, y: 0.5)
    #expect(try await encoder.stillShows(now, near: still, within: 10, seen: "8"))
    #expect(try await !encoder.stillShows(now, near: moved, within: 10, seen: "8"))
    #expect(try await !encoder.stillShows(now, near: still, within: 10, seen: "2"), "too long ago to know")
    #expect(try await encoder.stillShows(now, near: still, within: 10, seen: "3"), "as many as may be on their way")
}

/// A pinch on the viewer zooms the page itself, about the fingers, and a drag then moves it both ways.
@MainActor @Test(.timeLimit(.minutes(1))) func aPinchZoomsThePageOnItsMacAndADragMovesIt() async throws {
    let store = ViewerStore()
    defer { withExtendedLifetime(store) {} }
    let context = store.restore(id: "task:zoom", url: "https://example.test/", title: "Example")
    let page = try #require(context.activePage)
    let web = page.materialize(load: false)
    defer { page.evict() }
    web.frame = CGRect(x: 0, y: 0, width: 780, height: 450)
    web.loadHTMLString("""
        <style>body { margin:0; height:3000px } button { position:absolute; left:250px; top:300px; width:60px; height:60px }</style>
        <button onclick="window.taps++">Hi</button><script>window.taps = 0</script>
        """, baseURL: URL(string: "https://example.test/"))
    for _ in 0..<200 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
    var request = RemoteBrowserRequest(task: "zoom", width: 400, height: 700)
    var frame = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(frame.zooms == true)
    func send(_ input: RemoteBrowserRequest.Input) async throws {
        request.tab = frame.tab
        request.cursor = frame.cursor
        request.input = input
        frame = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    }
    func number(_ script: String) async throws -> Double { try #require(try await web.evaluateJavaScript(script) as? Double) }
    // About the button's middle, which stays where it was in the view.
    let x = 280.0 / 400, y = 330.0 / 700
    try await send(.init(x: x, y: y, scroll: 0, zoom: 2))
    #expect(web.magnification == 2)
    #expect(try await number("window.taps") == 0, "a pinch is no click")
    #expect(abs(try await number("(280 - scrollX) / innerWidth") - x) < 0.01)
    #expect(abs(try await number("(330 - scrollY) / innerHeight") - y) < 0.01)
    // Without the pinch the page has nowhere to go sideways.
    let before = (try await number("scrollX"), try await number("scrollY"))
    try await send(.init(x: 0.5, y: 0.5, scroll: 0.1, scrollX: -0.1))
    #expect(abs(try await number("scrollX") - before.0 + 20) < 1.5)
    #expect(abs(try await number("scrollY") - before.1 - 35) < 1.5)
    try await send(.init(x: 0.5, y: 0.5, scroll: -0.1, scrollX: 0.1))
    try await send(.init(x: x, y: y))
    #expect(try await number("window.taps") == 1, "a tap lands where the zoomed page shows it")
    // No further in than four times, nor out past the page as it is laid out.
    try await send(.init(x: 0.5, y: 0.5, zoom: 10))
    #expect(web.magnification == 4)
    try await send(.init(x: 0.5, y: 0.5, zoom: 0.1))
    #expect(web.magnification == 1)
    try await send(.init(x: 0.5, y: 0.5, zoom: 3))
    try await send(.init(x: 0.5, y: 0.5, scroll: 1))
    let top = try await number("scrollY")
    #expect(top > 0)
    context.remotePanel?.end()
    #expect(web.magnification == 1, "this Mac has its page back at once, whatever the page is doing")
    try await Task.sleep(for: .milliseconds(200))
    #expect(abs(try await number("scrollY") - top) < 1.5, "and where it was")
}

/// An older Mac refuses an input it does not know: it is sent what it always was.
@MainActor @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aPinchIsSentOnlyToAMacThatZooms(zooms: Bool) async throws {
    let bitmap = try #require(CGContext(data: nil, width: 400, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let picture = try #require(bitmap.makeImage())
    let encoder = BrowserEncoder()
    let model = RemoteBrowserModel()
    model.size = CGSize(width: 400, height: 800)
    model.present = { _, _ in }
    var asked = [RemoteBrowserRequest]()
    let stream = Task { @MainActor in
        await model.stream(task: "one") { request in
            guard request.close != true else { return RemoteBrowserFrame(cursor: "", tab: "", tabs: []) }
            let packet = try await encoder.encode(picture, reset: request.cursor == nil, lowData: false, skipIdentical: false)
            return await MainActor.run {
                asked.append(request)
                if asked.count == 2 {
                    model.move(at: CGPoint(x: 100, y: 200), by: .zero, zoom: 1.5)
                    model.move(at: CGPoint(x: 200, y: 400), by: CGSize(width: 40, height: 80), zoom: 2)
                }
                return RemoteBrowserFrame(cursor: "\(asked.count)", tab: "page", tabs: [], document: "page", acceptsInput: true,
                                          packet: packet?.data, parameters: packet?.parameters, zooms: zooms ? true : nil)
            }
        }
    }
    for _ in 0..<500 where asked.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    stream.cancel()
    await stream.value
    try #require(asked.count >= 3)
    let input = try #require(asked[2].input)
    #expect(abs((input.scroll ?? 0) - 0.1) < 0.001)
    #expect(input.zoom == (zooms ? 3 : nil) && input.scrollX == (zooms ? 0.1 : nil))
}

/// A trackpad over the picture: two fingers move the page the way they would a web view here, and a pinch zooms about the pointer.
@MainActor @Test func aTrackpadMovesAndPinchesThePictureUnderThePointer() {
    final class Fingers: NSEvent {
        override var locationInWindow: NSPoint { NSPoint(x: 30, y: 180) }
        override var hasPreciseScrollingDeltas: Bool { true }
        override var scrollingDeltaX: CGFloat { -4 }
        override var scrollingDeltaY: CGFloat { -10 }
        override var magnification: CGFloat { 0.25 }
    }
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let view = RemoteBrowserView.Surface(frame: CGRect(x: 0, y: 0, width: 100, height: 200))
    window.contentView = view
    var told = [(CGPoint, CGSize, CGFloat)]()
    view.move = { told.append(($0, $1, $2)) }
    view.scrollWheel(with: Fingers())
    view.magnify(with: Fingers())
    #expect(told.map(\.0) == [CGPoint(x: 30, y: 20), CGPoint(x: 30, y: 20)], "from the top")
    #expect(told.map(\.1) == [CGSize(width: 4, height: 10), .zero])
    #expect(told.map(\.2) == [1, 1.25])
}

/// Typed on a paired Mac into a page here: its words and keys go to the field that was clicked, in order, and to a page
/// with keys of its own when none was.
@MainActor @Test(.timeLimit(.minutes(1))) func whatIsTypedOnAPairedMacGoesIntoThePage() async throws {
    let store = ViewerStore()
    defer { withExtendedLifetime(store) {} }
    let context = store.restore(id: "task:type", url: "https://example.test/", title: "Example")
    let page = try #require(context.activePage)
    let web = page.materialize(load: false)
    defer { page.evict() }
    web.loadHTMLString("""
        <style>body { margin:0 } input, textarea { position:absolute; left:0; width:400px; height:100px } textarea { top:200px }</style>
        <form onsubmit="window.sent = field.value; return false"><input id=field></form><textarea id=area></textarea>
        <script>window.sent = ''; window.keys = ''; addEventListener('keydown', e => { if (e.target === document.body) keys += e.key })</script>
        """, baseURL: URL(string: "https://example.test/"))
    for _ in 0..<200 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
    var request = RemoteBrowserRequest(task: "type", width: 400, height: 700)
    var frame = try await BrowserViewport.frame(in: context, viewer: "mac", request: request)
    #expect(frame.types == true && frame.page?.address == "https://example.test/" && frame.page?.loading == false)
    func send(_ input: RemoteBrowserRequest.Input) async throws {
        request.tab = frame.tab
        request.cursor = frame.cursor
        request.input = input
        frame = try await BrowserViewport.frame(in: context, viewer: "mac", request: request)
    }
    func type(_ strokes: RemoteStroke...) async throws { try await send(.init(x: 0.5, y: 0.5, typed: strokes)) }
    func says(_ script: String, _ wanted: String) async throws -> Bool {
        var said: String?
        for _ in 0..<100 {
            said = try await web.evaluateJavaScript(script) as? String
            if said == wanted { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("\(script) is \(said ?? "nothing"), not \(wanted)")
        return false
    }
    try await type(.words("j/"))
    #expect(try await says("keys", "j/"), "a page's own keys")
    try await send(.init(x: 0.5, y: 0.07))
    #expect(try await says("document.activeElement.id", "field"))
    try await type(.words("héllo 你好!"), .key(.delete), .key(.left, [.shift]), .key(.delete))
    #expect(try await says("field.value", "héllo 你"))
    try await type(.letter("a", [.command]), .words("go"), .key(.enter))
    #expect(try await says("sent", "go"))
    try await type(.key(.tab), .words("one\ntwo"), .key(.enter), .words("three"))
    #expect(try await says("area.value", "one\ntwo\nthree"))
    #expect(try await says("keys", "j/"), "what is typed in a field is the field's")
    #expect(web.window?.isKeyWindow == false, "this Mac's keyboard stayed where it was")
}

/// What is typed goes in the order it was made with a tap, once, and only to a Mac that says it takes it.
@MainActor @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func typingGoesInOrderAndOnlyToAMacThatTakesIt(types: Bool) async throws {
    let bitmap = try #require(CGContext(data: nil, width: 400, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let picture = try #require(bitmap.makeImage())
    let encoder = BrowserEncoder(), model = RemoteBrowserModel()
    model.hasKeyboard = true
    model.size = CGSize(width: 400, height: 800)
    model.present = { _, shown in shown(true) }
    var asked = [RemoteBrowserRequest]()
    let stream = Task { @MainActor in
        await model.stream(task: "one") { request in
            guard request.close != true else { return RemoteBrowserFrame(cursor: "", tab: "", tabs: []) }
            let packet = try await encoder.encode(picture, reset: request.cursor == nil, lowData: false, skipIdentical: false)
            return try await MainActor.run {
                asked.append(request)
                if asked.count == 2 {
                    model.type([.words("be")])
                    model.type([.words("fore"), .key(.tab)])
                    model.tap(at: CGPoint(x: 100, y: 200), seen: "1")
                    model.type([.words("af")])
                    model.type([.words("ter")])
                }
                // Lost on its way: it is not typed again, nor what was to follow it.
                if types, asked.count == 5 {
                    model.type([.words("rest")])
                    throw CocoaError(.coderReadCorrupt)
                }
                return RemoteBrowserFrame(cursor: "\(asked.count)", tab: "page", tabs: [], document: "page", acceptsInput: true,
                                          packet: packet?.data, parameters: packet?.parameters, types: types ? true : nil)
            }
        }
    }
    for _ in 0..<500 where asked.count < 8 { try await Task.sleep(for: .milliseconds(10)) }
    stream.cancel()
    await stream.value
    try #require(asked.count >= 8)
    let typed = asked.map { $0.input?.typed }
    if types {
        #expect(typed[2] == [.words("before"), .key(.tab)])
        #expect(asked[3].input?.isTap == true)
        #expect(typed[4] == [.words("after")])
        #expect(typed[5...].allSatisfy { $0 == nil } && asked[5].cursor == nil && model.lostTyping == 1)
    } else {
        #expect(typed.allSatisfy { $0 == nil } && asked[2].input?.isTap == true && model.lostTyping == 0)
    }
}

/// What follows a tap that was not made is not typed into whatever has the page's focus: not by a tap the other Mac refused,
/// nor one given up here, and nothing more until a tap is made.
@MainActor @Test(.timeLimit(.minutes(1)), arguments: ["there", "here", "elsewhere"]) func nothingIsTypedAfterATapThatMissed(missed: String) async throws {
    let bitmap = try #require(CGContext(data: nil, width: 400, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let picture = try #require(bitmap.makeImage())
    let encoder = BrowserEncoder(), model = RemoteBrowserModel()
    model.hasKeyboard = true
    model.size = CGSize(width: 400, height: 800)
    model.present = { _, shown in shown(true) }
    let place = CGPoint(x: 100, y: 200)
    var asked = [RemoteBrowserRequest]()
    let stream = Task { @MainActor in
        await model.stream(task: "one") { request in
            guard request.close != true else { return RemoteBrowserFrame(cursor: "", tab: "", tabs: []) }
            let packet = try await encoder.encode(picture, reset: request.cursor == nil, lowData: false, skipIdentical: false)
            return try await MainActor.run {
                asked.append(request)
                let count = asked.count
                if count == 2 {
                    model.type([.words("before")])
                    // A picture no longer kept cannot be told to be the same.
                    model.tap(at: place, seen: missed == "here" ? "gone" : "1")
                    if missed == "elsewhere" { model.tap(at: CGPoint(x: 300, y: 700), seen: "1") }
                    if missed != "there" { model.type([.words("secret"), .key(.enter)]) }
                }
                // As the tap is on its way.
                if missed == "there", count == 4 { model.type([.words("secret"), .key(.enter)]) }
                if count == 6 { model.type([.words("more"), .key(.enter)]) }
                if count == 8 {
                    model.tap(at: place, seen: "7")
                    model.tap(at: place, seen: "7")
                    model.type([.words("after")])
                }
                return RemoteBrowserFrame(cursor: "\(count)", tab: "page", tabs: [], document: "page", acceptsInput: true, packet: packet?.data,
                                          parameters: packet?.parameters, missedTap: missed == "there" && count == 4 ? true : nil, types: true)
            }
        }
    }
    for _ in 0..<500 where asked.count < 12 { try await Task.sleep(for: .milliseconds(10)) }
    stream.cancel()
    await stream.value
    try #require(asked.count >= 12)
    #expect(asked.compactMap { $0.input?.typed } == [[.words("before")], [.words("after")]])
    #expect(asked.filter { $0.input?.isTap == true }.count == (missed == "here" ? 1 : 2))
    #expect(model.lostTyping == 2)
}

/// Keys go by their names and words as they are written, an input method's once they are chosen.
@MainActor @Test func theKeyboardOverAPictureIsToldInWordsAndKeys() throws {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let view = RemoteBrowserView.Surface(frame: CGRect(x: 0, y: 0, width: 100, height: 200))
    window.contentView = view
    #expect(!view.acceptsFirstResponder, "a tab that takes no typing leaves the keyboard where it is")
    func event(_ code: UInt16, _ characters: String, plain: String? = nil, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: plain ?? characters, isARepeat: false, keyCode: code))
    }
    #expect(RemoteStroke(try event(36, "\r")) == .key(.enter))
    #expect(RemoteStroke(try event(76, "\u{3}", .numericPad)) == .key(.enter), "the keypad's")
    #expect(RemoteStroke(try event(123, "\u{F702}", [.shift, .option, .numericPad, .function])) == .key(.left, [.shift, .option]))
    #expect(RemoteStroke(try event(8, "\u{3}", plain: "c", .control)) == .letter("c", [.control]))
    for words in [try event(0, "a"), try event(0, "å", plain: "a", .option), try event(8, "c", .command)] { #expect(RemoteStroke(words) == nil) }
    var told = [RemoteStroke]()
    view.type = { told += $0 }
    view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(view.hasMarkedText() && told.isEmpty)
    view.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(!view.hasMarkedText() && told == [.words("你")])
    #expect(RemoteStroke.words(from: "a\r\nb\u{1b}[A\tc") == [.words("a\nb[A\tc")], "a pasted escape is no key")
    let long = RemoteStroke.words(from: String(repeating: "é", count: 20_000))
    #expect(long.count == 3 && long.allSatisfy { $0.text!.utf8.count <= RemoteStroke.mostWords } && long.compactMap(\.text).joined().count == 20_000)
}
