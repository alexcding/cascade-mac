import AppKit
import SwiftUI
import WebKit

/// Attaches the model's pages: Synara's, and under it GitHub's own, the one shown in the gap the open
/// pull request's tab leaves. Ours draws no ground, so GitHub's shows through it, and a menu of ours
/// opens over both.
@MainActor struct PullRequestsSurface: NSViewRepresentable {
    let page: WKWebView?
    /// GitHub's page in the gap, and every one kept, itself included.
    let gitHub: WKWebView?
    let kept: [WKWebView]
    let gap: PullRequestsViewModel.Gap?

    func makeNSView(context: Context) -> PullRequestsPagesView {
        let view = PullRequestsPagesView()
        view.show(page: page, gitHub: gitHub, kept: kept, gap: gap)
        return view
    }

    func updateNSView(_ view: PullRequestsPagesView, context: Context) {
        view.show(page: page, gitHub: gitHub, kept: kept, gap: gap)
    }
}

final class PullRequestsPagesView: NSView {
    private weak var page: WKWebView?
    private weak var gitHub: WKWebView?
    private var gap: PullRequestsViewModel.Gap?

    /// The page says where the gap is from its top left.
    override var isFlipped: Bool { true }

    func show(page: WKWebView?, gitHub: WKWebView?, kept: [WKWebView], gap: PullRequestsViewModel.Gap?) {
        self.gap = gap
        self.page = page
        self.gitHub = gitHub
        for view in subviews where view !== page && !kept.contains(where: { $0 === view }) { view.removeFromSuperview() }
        if let page, page.superview !== self {
            page.translatesAutoresizingMaskIntoConstraints = true
            addSubview(page, positioned: .above, relativeTo: nil)
        }
        for view in kept where view.superview !== self {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.isHidden = true
            addSubview(view, positioned: .below, relativeTo: page)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        if let page, page.frame != bounds { page.frame = bounds }
        for view in subviews where view !== page {
            // One not on screen is laid out at the size it will have, or about that before any was.
            let frame = gap?.frame ?? (view.frame.isEmpty ? bounds : view.frame)
            if view.frame != frame { view.frame = frame }
            view.isHidden = gap == nil || view !== gitHub
        }
    }

    /// Over the gap the pointer is GitHub's, unless something of ours is open over it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let gitHub, let gap, !gap.covered, !gitHub.isHidden, gap.frame.contains(convert(point, from: superview)) {
            return gitHub.hitTest(convert(point, from: superview))
        }
        return super.hitTest(point)
    }
}
