import AppKit

/// The pane's second row, the same for every kind: its tabs in the address bar's capsule, sharing what the buttons at either end leave
/// of the row. Those are capsules of their own (`BarCluster`). Nothing in it is glass.
final class TabRow: NSView {
    static let height = CompactTabMetrics.rowHeight
    let track = TabTrack(flat: true)
    private let leading: NSView?
    var trailing: NSView? {
        didSet { oldValue?.removeFromSuperview(); trailing.map(addSubview); needsLayout = true }
    }

    init(leading: NSView? = nil) {
        self.leading = leading
        super.init(frame: .zero)
        [leading, track].compactMap { $0 }.forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let side: CGFloat = 12, gap: CGFloat = 8, height = CompactTabMetrics.pillHeight, y = (bounds.height - height) / 2
        var first = side, last = bounds.width - side
        if let leading, !leading.isHidden {
            let width = leading.intrinsicContentSize.width
            leading.frame = NSRect(x: first, y: y, width: width, height: height)
            first += width + gap
        }
        if let trailing, !trailing.isHidden {
            let width = trailing.intrinsicContentSize.width
            trailing.frame = NSRect(x: last - width, y: y, width: width, height: height)
            last -= width + gap
        }
        track.frame = NSRect(x: first, y: 0, width: max(0, last - first), height: bounds.height)
    }
}
