import SwiftUI

/// The device a task has open on its Mac: its own screen and nothing around it, as its encoder made it, and
/// worked by touch. `Panel` is the tab as the Mac draws it, for a Mac too old to pass the screen on and while no
/// device is open.
struct SimulatorScreen<Panel: View>: View {
    let task: String
    let line: RemoteLine.Open
    @ViewBuilder let panel: Panel
    @State private var model = SimulatorModel()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            if model.refused { panel } else {
                SimulatorSurface(model: model).opacity(model.ready ? 1 : 0)
                    .accessibilityElement().accessibilityLabel("Simulator").accessibilityAddTraits(.allowsDirectInteraction)
                if !model.ready { ProgressView() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A swipe up from the device's foot is the device's.
        .defersSystemGestures(on: .bottom)
        .task(id: phase == .background) { if phase != .background { await model.follow(task: task, open: line) } }
    }
}

private struct SimulatorSurface: UIViewRepresentable {
    let model: SimulatorModel

    func makeUIView(context: Context) -> Glass { Glass(model) }
    func updateUIView(_ view: Glass, context: Context) {}

    /// One finger, told as it moves.
    final class Glass: UIView {
        private let model: SimulatorModel
        private var last: CGPoint?

        init(_ model: SimulatorModel) {
            self.model = model
            super.init(frame: .zero)
            layer.addSublayer(model.layer)
        }
        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            model.layer.frame = bounds
            CATransaction.commit()
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard last == nil, let point = touches.first.flatMap({ model.place($0.location(in: self), in: bounds.size, beginning: true) }) else { return }
            last = point
            model.touch("down", at: point)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard last != nil, let point = touches.first.flatMap({ model.place($0.location(in: self), in: bounds.size, beginning: false) }), point != last else { return }
            last = point
            model.touch("move", at: point)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }
        private func lift(_ touches: Set<UITouch>) {
            guard let last else { return }
            model.touch("up", at: touches.first.flatMap { model.place($0.location(in: self), in: bounds.size, beginning: false) } ?? last)
            self.last = nil
        }
    }
}
