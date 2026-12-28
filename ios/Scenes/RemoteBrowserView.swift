import SwiftUI
import Network

struct RemoteBrowserView: View {
    let task: String
    let read: RemoteBrowserRead
    let line: RemoteLine.Open?
    @State private var model: RemoteBrowserModel
    @AppStorage("browser.lowData") private var preferLowData = false
    @State private var expensive = false
    @GestureState private var pressing = false
    @State private var touchCursor: String?
    /// How far the drag went that was scrolled already; nil while it may still be a tap.
    @State private var dragged: CGSize?
    /// Two fingers are, or were, on the picture: the drag SwiftUI makes of the first is no scroll and no tap.
    @State private var pinched = false
    @Environment(\.scenePhase) private var phase
    private var active: Bool { phase != .background }

    /// `model`: kept by what it is shown in, which picks the tab.
    init(task: String, model: RemoteBrowserModel, line: RemoteLine.Open? = nil, read: @escaping RemoteBrowserRead) {
        self.task = task
        self.line = line
        self.read = read
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                BrowserVideoSurface(display: model.display.layer, pinching: {
                    pinched = true
                    model.touch(false)
                }, move: { model.move(at: $0, by: $1, zoom: $2) })
                    .opacity(active && model.ready ? 1 : 0)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($pressing) { _, pressing, _ in pressing = true }.onChanged { drag in
                        if touchCursor == nil {
                            touchCursor = model.presentedCursor ?? ""
                            pinched = false
                            model.touch(true)
                        }
                        let to = drag.translation
                        guard !pinched, dragged != nil || hypot(to.width, to.height) >= 6 else { return }
                        model.touch(false)
                        model.move(at: drag.startLocation, by: Self.way(from: to, to: dragged ?? .zero))
                        dragged = to
                    }.onEnded { drag in
                        defer { touchCursor = nil; dragged = nil; pinched = false }
                        model.touch(false)
                        if pinched { return }
                        if let dragged {
                            model.move(at: drag.startLocation, by: Self.way(from: drag.translation, to: dragged))
                            model.coast(at: drag.startLocation, by: Self.way(from: drag.predictedEndTranslation, to: drag.translation))
                        } else if let touchCursor {
                            model.tap(at: drag.startLocation, seen: touchCursor)
                        }
                    })
                    // After `onEnded`, and alone when the system took the touch away.
                    .onChange(of: pressing) { _, pressing in
                        if !pressing { touchCursor = nil; dragged = nil; pinched = false; model.touch(false) }
                    }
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
            if active { await model.stream(task: task, line: line, read: read) }
        }
    }

    /// The page goes the other way than the finger.
    private static func way(from finger: CGSize, to before: CGSize) -> CGSize {
        CGSize(width: before.width - finger.width, height: before.height - finger.height)
    }
}

/// The picture. Two fingers pinch the page and move it with them.
private struct BrowserVideoSurface: UIViewRepresentable {
    let display: CALayer
    let pinching: () -> Void
    let move: RemoteBrowserMove

    final class Host: UIView, UIGestureRecognizerDelegate {
        var display: CALayer?
        var pinching: () -> Void = {}
        var move: RemoteBrowserMove = { _, _, _ in }
        /// Between the fingers, as last told; nil once one is lifted, as the middle then jumps to the other.
        private var middle: CGPoint?

        override func layoutSubviews() {
            super.layoutSubviews()
            display?.frame = bounds
        }
        @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { pinching() }
            guard gesture.state == .began || gesture.state == .changed, gesture.numberOfTouches >= 2 else { middle = nil; return }
            let now = gesture.location(in: self)
            if let middle {
                move(middle, CGSize(width: middle.x - now.x, height: middle.y - now.y), gesture.scale)
            }
            middle = now
            gesture.scale = 1
        }
        // Beside the drag, which takes the first finger as it goes down.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.display = display
        view.layer.addSublayer(display)
        view.isMultipleTouchEnabled = true
        let pinch = UIPinchGestureRecognizer(target: view, action: #selector(Host.pinched(_:)))
        pinch.delegate = view
        view.addGestureRecognizer(pinch)
        return view
    }
    func updateUIView(_ view: Host, context: Context) {
        view.pinching = pinching
        view.move = move
    }
}
