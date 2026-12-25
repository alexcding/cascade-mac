import QuartzCore
import CoreImage
import SwiftUI
import Network

@MainActor @Observable final class RemoteBrowserModel {
    let display = BrowserVideoRenderer()
    @ObservationIgnored var present: (@MainActor (CIImage, @escaping @MainActor @Sendable () -> Void) throws -> Void)?
    private var presentation = UUID()
    private(set) var presentedCursor: String?
    private var interactive = false
    private(set) var tabs = [RemoteBrowserFrame.Tab]()
    private(set) var tab: String?
    private(set) var error: String?
    private(set) var ready = false
    var size = CGSize.zero
    private(set) var cursor: String?
    private var document: String?
    var acceptsInput: Bool { interactive && presentedCursor != nil && presentedCursor == cursor }
    var viewOnly: Bool { ready && !interactive }
    var missedTap: String?
    private var rendered = CGSize.zero
    private var pending: (cursor: String, input: RemoteBrowserRequest.Input)?
    private var pause: Task<Void, Never>?
    var lowData = false
    var retry = 0
    private var generation = 0

    func select(_ id: String) {
        guard id != tab else { return }
        if error != nil { retry += 1 }
        pause?.cancel()
        reset()
        tab = id
    }

    func gesture(at point: CGPoint, scroll: CGFloat?) {
        guard ready, acceptsInput, let cursor, pending == nil, size == rendered, size.width > 0, size.height > 0 else { return }
        let x = point.x / size.width, y = point.y / size.height
        guard (0..<1).contains(x), (0..<1).contains(y) else { return }
        pending = (cursor, .init(x: x, y: y, scroll: scroll.map { min(2, max(-2, $0 / size.height)) }))
        pause?.cancel()
    }

    private func reset() {
        pending = nil
        cursor = nil
        document = nil
        interactive = false
        presentation = UUID()
        presentedCursor = nil
        ready = false
        missedTap = nil
        error = nil
    }

    func stream(task: String, read: @escaping RemoteBrowserRead) async {
        generation += 1
        let started = generation
        let stream = UUID().uuidString
        var lastRequest: RemoteBrowserRequest?
        defer {
            if var close = lastRequest {
                close.input = nil
                close.cursor = nil
                close.close = true
                // SwiftUI cancels this task when the viewer leaves. Finish the
                // lease independently of that cancellation.
                Task { [close] in _ = try? await read(close) }
            }
        }
        var decoder = BrowserVideoDecoder()
        var still = 0
        var openingFailures = 0
        var presentationFailures = 0
        var submittedAt = ContinuousClock.now
        reset()
        do {
            while !Task.isCancelled, started == generation {
                let viewport = RemoteBrowserRequest.viewport(size)
                guard viewport != .zero else {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                if size != rendered { reset() }
                let asked = size
                let input = pending?.cursor == cursor ? pending?.input : nil
                let request = RemoteBrowserRequest(task: task, tab: tab, width: Int(viewport.width),
                    height: Int(viewport.height), cursor: cursor, input: input, lowData: lowData, stream: stream)
                lastRequest = request
                if input != nil { presentedCursor = nil }
                pending = nil
                let frame: RemoteBrowserFrame
                do {
                    frame = try await read(request)
                    openingFailures = 0
                } catch {
                    // The previous stream's outstanding frame or close can hold
                    // the single client slot for up to six seconds. Only repeat
                    // an opening read, never a gesture or a dependent HEVC sample.
                    guard request.cursor == nil, request.input == nil, openingFailures < 6,
                          started == generation, !Task.isCancelled else { throw error }
                    let delay = 100 << openingFailures
                    openingFailures += 1
                    try await Task.sleep(for: .milliseconds(delay))
                    continue
                }
                guard !Task.isCancelled, started == generation else { return }
                guard asked == size, request.tab == tab else { reset(); continue }
                guard request.tab == nil || request.tab == frame.tab else { throw CocoaError(.coderReadCorrupt) }
                if frame.unchanged == true {
                    guard ready, frame.cursor == cursor, frame.document == document, input == nil,
                          frame.packet == nil else { throw CocoaError(.coderReadCorrupt) }
                    if presentedCursor == cursor {
                        presentationFailures = 0
                    } else if submittedAt.duration(to: .now) >= .milliseconds(650) {
                        // No new pixels will arrive for a static page. Invalidate
                        // late callbacks and ask for an independent keyframe.
                        guard presentationFailures < 2 else { throw CocoaError(.coderReadCorrupt) }
                        presentationFailures += 1
                        reset()
                        continue
                    }
                    still = min(4, still + 1)
                } else {
                    presentedCursor = nil
                    let token = UUID()
                    presentation = token
                    if request.cursor == nil { decoder = BrowserVideoDecoder() }
                    let image = try await decoder.decode(frame)
                    guard !Task.isCancelled, started == generation else { return }
                    guard presentation == token, asked == size, request.tab == tab else { reset(); continue }
                    let shown: @MainActor @Sendable () -> Void = { [weak self] in
                        guard let self, self.presentation == token, self.generation == started else { return }
                        self.presentedCursor = frame.cursor
                    }
                    submittedAt = .now
                    if let present { try present(image, shown) }
                    else { try display.show(image, presented: shown) }
                    still = 0
                }
                if frame.missedTap == true { missedTap = frame.cursor }
                else if input != nil { missedTap = nil }
                if tabs != frame.tabs { tabs = frame.tabs }
                if tab != frame.tab { tab = frame.tab }
                // Never rebase a tap received during the read onto new pixels.
                if pending?.cursor != frame.cursor || document != frame.document || !frame.acceptsInput { pending = nil }
                document = frame.document
                interactive = frame.acceptsInput
                cursor = frame.cursor
                rendered = asked
                ready = true
                if pending == nil {
                    let delay = min(lowData ? 900 : 500, (lowData ? 165 : 80) << still)
                    let sleeper = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(delay)) }
                    pause = sleeper
                    await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
                    if started == generation { pause = nil }
                }
            }
        } catch {
            guard !Task.isCancelled, started == generation else { return }
            reset()
            tab = nil
            self.error = error.localizedDescription
        }
    }
}

struct RemoteBrowserView: View {
    let task: String
    let read: RemoteBrowserRead
    @State private var model = RemoteBrowserModel()
    @AppStorage("browser.lowData") private var preferLowData = false
    @State private var expensive = false
    @State private var touchCursor: String?
    #if os(iOS)
    @Environment(\.scenePhase) private var phase
    private var active: Bool { phase != .background }
    #else
    // Losing key-window status is not the end of a remote viewing session.
    private let active = true
    #endif

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu {
                    ForEach(model.tabs) { tab in
                        Button { model.select(tab.id) } label: {
                            if tab.id == model.tab { Label(tab.title, systemImage: "checkmark") }
                            else { Text(tab.title) }
                        }
                    }
                } label: {
                    Label(model.tabs.first { $0.id == model.tab }?.title ?? String(localized: "Tabs"), systemImage: "square.on.square")
                        .lineLimit(1).truncationMode(.middle)
                }.disabled(model.tabs.isEmpty)
                Spacer()
                if model.viewOnly { Text("View only").font(.caption).foregroundStyle(.secondary) }
                Button("Scroll up", systemImage: "chevron.up") { scroll(-0.75) }.labelStyle(.iconOnly).disabled(!model.acceptsInput)
                Button("Scroll down", systemImage: "chevron.down") { scroll(0.75) }.labelStyle(.iconOnly).disabled(!model.acceptsInput)
            }.padding(10)
            Divider()
            ZStack {
                BrowserVideoSurface(display: model.display.layer)
                    .opacity(active && model.ready ? 1 : 0)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                        if touchCursor == nil { touchCursor = model.presentedCursor ?? "" }
                    }.onEnded { drag in
                        defer { touchCursor = nil }
                        guard let touchCursor, touchCursor == model.presentedCursor else { return }
                        let dy = drag.translation.height
                        if abs(dy) < 6 && abs(drag.translation.width) >= 6 { return }
                        model.gesture(at: drag.startLocation, scroll: abs(dy) < 6 ? nil : -dy)
                    })
                if let error = model.error {
                    ContentUnavailableView {
                        Label("Tab unavailable", systemImage: "square.on.square")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { model.retry += 1 }
                    }
                } else if !model.ready || !active { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let id = model.missedTap {
                    Text("Page changed. Tap again.").font(.callout)
                        .padding(10).background(.regularMaterial, in: Capsule()).padding()
                        .allowsHitTesting(false)
                        .task(id: id) {
                            do { try await Task.sleep(for: .seconds(2)) } catch { return }
                            if model.missedTap == id { model.missedTap = nil }
                        }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { model.size = $0 }
        }
        .task {
            for await path in NWPathMonitor() {
                expensive = path.isExpensive || path.isConstrained || path.usesInterfaceType(.cellular)
            }
        }
        .onChange(of: expensive || preferLowData, initial: true) { _, value in model.lowData = value }
        .task(id: active ? model.retry : -1) {
            if active { await model.stream(task: task, read: read) }
        }
    }

    private func scroll(_ pages: CGFloat) {
        model.gesture(at: CGPoint(x: model.size.width / 2, y: model.size.height / 2), scroll: pages * model.size.height)
    }
}

#if os(macOS)
private struct BrowserVideoSurface: NSViewRepresentable {
    let display: CALayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = display
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
#else
private struct BrowserVideoSurface: UIViewRepresentable {
    let display: CALayer
    final class Host: UIView {
        var display: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            display?.frame = bounds
        }
    }
    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.display = display
        view.layer.addSublayer(display)
        return view
    }
    func updateUIView(_ view: Host, context: Context) {}
}
#endif
