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
    request.cursor = second.cursor
    request.input = .init(x: 0.5, y: 0.5, scroll: 0.5)
    let scrolled = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    try decodeBrowserFrames([first, changed, second, scrolled])
    #expect(try await web.evaluateJavaScript("scrollY") as? Int == 350)
    request = .init(task: "one", tab: first.tab, width: 700, height: 390, cursor: scrolled.cursor)
    let rotated = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    try decodeBrowserFrames([rotated])
    let size = try #require(try rotated.sample().formatDescription?.dimensions)
    #expect(size.width > size.height)
    #expect(try await web.evaluateJavaScript("innerWidth") as? Int == 700)
    #expect(try await web.evaluateJavaScript("window.taps") as? Int == 1)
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
    #expect(try reduced.sample().formatDescription!.dimensions.width <= 1080)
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
    var presentations = [@MainActor @Sendable () -> Void]()
    model.present = { _, shown in presentations.append(shown) }
    let (commands, sent) = AsyncStream<RemoteBrowserRequest>.makeStream()
    await model.stream(task: "one") { request in
        sent.yield(request)
        if request.close == true { sent.finish(); return first }
        if request.cursor == nil { return first }
        if request.cursor == first.cursor {
            await MainActor.run {
                #expect(!model.acceptsInput)
                model.gesture(at: CGPoint(x: 40, y: 50), scroll: nil)
                presentations[0]()
                #expect(model.acceptsInput)
                model.gesture(at: CGPoint(x: 40, y: 50), scroll: nil)
            }
            return changed
        }
        #expect(request.input == nil)
        await MainActor.run {
            presentations[0]()
            #expect(!model.acceptsInput && model.presentedCursor == nil)
            presentations[1]()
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

    // Reopening can overlap the old stream's close. A dropped presentation
    // on a static page must request another keyframe without enabling input.
    let staticPage = RemoteBrowserModel()
    staticPage.size = model.size
    var attempts = 0
    var drops = 0
    staticPage.present = { _, shown in
        drops += 1
        if drops == 2 { shown() }
    }
    let retrying = Task {
        await staticPage.stream(task: "one") { request in
            try await MainActor.run {
                if request.close == true { return first }
                attempts += 1
                if attempts == 1 { throw URLError(.resourceUnavailable) }
                #expect(request.input == nil)
                if request.cursor == nil { return first }
                if drops == 1 { #expect(!staticPage.acceptsInput) }
                return RemoteBrowserFrame(cursor: first.cursor, tab: first.tab, tabs: first.tabs,
                    document: first.document, acceptsInput: true, unchanged: true)
            }
        }
    }
    defer { retrying.cancel() }
    for _ in 0..<200 where !staticPage.acceptsInput { try await Task.sleep(for: .milliseconds(20)) }
    #expect(staticPage.acceptsInput && drops == 2 && attempts >= 4)
}

@MainActor @Test func browserVideoPreservesTheTopOfThePageForTaps() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 4, height: 4, mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    descriptor.storageMode = .shared
    let texture = try #require(device.makeTexture(descriptor: descriptor))
    let top = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 2, width: 4, height: 2))
    let image = top.composited(over: CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4)))
    BrowserVideoRenderer.render(image, with: CIContext(mtlDevice: device), to: texture, commands: commands)
    commands.commit()
    commands.waitUntilCompleted()
    var pixels = [UInt8](repeating: 0, count: 64)
    texture.getBytes(&pixels, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
    #expect(pixels[2] > pixels[0] && pixels[48] > pixels[50])
}
