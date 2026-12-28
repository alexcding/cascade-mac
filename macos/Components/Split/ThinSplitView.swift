import AppKit

/// A pane's widths. The pane with an `ideal` opens at it and keeps its width when the split is
/// resized; the other takes what is left.
struct ThinSplitPane {
    var min: CGFloat
    var ideal: CGFloat?
    var max: CGFloat?
}

/// Two panes side by side with a divider one pixel of the display wide, in the theme's border colour.
@MainActor final class ThinSplitViewController: NSSplitViewController {
    private let panes: (leading: NSViewController, trailing: NSViewController)
    private let leading: ThinSplitPane
    private let trailing: ThinSplitPane
    /// The divider is put at the ideal width once, when the split first has a width.
    private var placed = false

    init(_ first: NSViewController, _ leading: ThinSplitPane, _ second: NSViewController, _ trailing: ThinSplitPane) {
        panes = (first, second)
        self.leading = leading
        self.trailing = trailing
        super.init(nibName: nil, bundle: nil)
        splitView = RuleSplitView()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addSplitViewItem(item(panes.leading, leading))
        addSplitViewItem(item(panes.trailing, trailing))
    }

    private func item(_ pane: NSViewController, _ widths: ThinSplitPane) -> NSSplitViewItem {
        let item = NSSplitViewItem(viewController: pane)
        item.minimumThickness = widths.min
        item.maximumThickness = widths.max ?? NSSplitViewItem.unspecifiedDimension
        item.canCollapse = false
        item.holdingPriority = widths.ideal == nil ? .defaultLow : .defaultLow + 1
        return item
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !placed, view.bounds.width > 0 else { return }
        placed = true
        if let ideal = leading.ideal {
            splitView.setPosition(ideal, ofDividerAt: 0)
        } else if let ideal = trailing.ideal {
            splitView.setPosition(view.bounds.width - ideal - splitView.dividerThickness, ofDividerAt: 0)
        }
    }
}

/// A side-by-side split view whose divider is one pixel of the display, in the columns' rule colour.
class RuleSplitView: NSSplitView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isVertical = true
        dividerStyle = .thin
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// One pixel of the display, thinner than the theme's one-point hairline; before the view is in
    /// a window, the main screen's pixel.
    override var dividerThickness: CGFloat {
        1 / max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2, 1)
    }

    override var dividerColor: NSColor { Theme.palette.border.nsColor }

    /// Another display has another pixel: the panes are laid out again around the new divider.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        adjustSubviews()
        needsDisplay = true
    }
}

/// Two panes, one above the other, with a divider to drag. The top one starts at `fraction` of the height and keeps its share as
/// the height changes; neither goes under its least height while there is room for both.
final class StackedSplitView: RuleSplitView, NSSplitViewDelegate {
    private var fraction: CGFloat
    private let least: (top: CGFloat, bottom: CGFloat)

    init(top: NSView, bottom: NSView, fraction: CGFloat, minTop: CGFloat, minBottom: CGFloat) {
        self.fraction = fraction
        least = (minTop, minBottom)
        super.init(frame: .zero)
        isVertical = false
        delegate = self
        [top, bottom].forEach(addArrangedSubview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func height(_ proposed: CGFloat) -> CGFloat {
        // Too short for both panes' least heights: share it rather than push the bottom one out.
        guard bounds.height >= least.top + least.bottom else { return max(0, min(proposed, bounds.height)) }
        return max(least.top, min(proposed, bounds.height - least.bottom))
    }
    func splitView(_ splitView: NSSplitView, constrainSplitPosition position: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let height = height(position)
        if bounds.height > 0 { fraction = height / bounds.height }
        return height
    }
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        guard arrangedSubviews.count == 2 else { return }
        let top = height(bounds.height * fraction).rounded()
        arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        arrangedSubviews[1].frame = NSRect(x: 0, y: top + dividerThickness, width: bounds.width, height: max(0, bounds.height - top - dividerThickness))
    }
    /// A thin line, taking the pointer a few points either side.
    func splitView(_ splitView: NSSplitView, effectiveRect proposed: NSRect, forDrawnRect drawn: NSRect, ofDividerAt index: Int) -> NSRect {
        drawn.insetBy(dx: 0, dy: -3)
    }
}

/// A view that needs no controller of its own, where one is asked for.
final class ViewHolder: NSViewController {
    init(_ content: NSView) {
        super.init(nibName: nil, bundle: nil)
        view = content
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
