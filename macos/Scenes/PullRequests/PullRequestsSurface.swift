import AppKit
import SwiftUI
import WebKit

/// Attaches the model's page, Synara's, and under it the open pull request (`PullRequestPage`), in the gap its tab leaves.
/// Synara's draws no ground there, so it shows through, and a menu of Synara's opens over it.
@MainActor struct PullRequestsSurface: NSViewRepresentable {
    let page: WKWebView?
    let pull: PullRequestPage?
    let gap: PullRequestsViewModel.Gap?

    func makeNSView(context: Context) -> PullRequestsPagesView {
        let view = PullRequestsPagesView()
        view.show(page: page, pull: pull, gap: gap)
        return view
    }

    func updateNSView(_ view: PullRequestsPagesView, context: Context) {
        view.show(page: page, pull: pull, gap: gap)
    }
}

final class PullRequestsPagesView: NSView {
    private weak var page: WKWebView?
    /// Where the open pull request is, while one is.
    let pull = ChatSurfaceHost()
    private var gap: PullRequestsViewModel.Gap?

    /// The page says where the gap is from its top left.
    override var isFlipped: Bool { true }

    func show(page: WKWebView?, pull: PullRequestPage?, gap: PullRequestsViewModel.Gap?) {
        self.gap = gap
        self.page = page
        for view in subviews where view !== page && view !== self.pull { view.removeFromSuperview() }
        if let page, page.superview !== self {
            page.translatesAutoresizingMaskIntoConstraints = true
            addSubview(page, positioned: .above, relativeTo: nil)
        }
        if self.pull.superview !== self { addSubview(self.pull, positioned: .below, relativeTo: page) }
        needsLayout = true
        layoutSubtreeIfNeeded()
        // With no pull request open it is in no window, and draws nothing.
        let shown = gap == nil ? nil : pull
        if self.pull.transcript !== shown { self.pull.show(shown) }
    }

    override func layout() {
        super.layout()
        // A new one has no size yet when the page comes back to it. Laid out in none, the page would put the list away
        // and tell of a gap across the whole width, then of the right one.
        guard !bounds.isEmpty else { return }
        if let page, page.frame != bounds { page.frame = bounds }
        if let gap, pull.frame != gap.frame { pull.frame = gap.frame }
        pull.isHidden = gap == nil
    }

    /// Over the gap the pointer is the pull request's, unless something of Synara's page is open over it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let inside = convert(point, from: superview)
        if let gap, !gap.covered, gap.frame.contains(inside), !pull.isHidden { return pull.hitTest(inside) }
        return super.hitTest(point)
    }
}
