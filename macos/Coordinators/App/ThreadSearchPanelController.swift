import AppKit
import SwiftUI

/// Floats the sidebar's Search over the main window while the coordinator holds its model: a
/// borderless panel, a child of the window, so it moves with it, with the glass card as its only
/// content. It sits centred near the window's top, its top edge fixed as the list grows and
/// shrinks, and closes when it loses the keyboard, as a popover does.
@MainActor final class ThreadSearchPanelController: NSObject, NSWindowDelegate {
    weak var parent: NSWindow?
    private let coordinator: AppCoordinator
    private var panel: ThreadSearchPanelWindow?
    private var shown: ThreadSearchViewModel?
    private static let topInset: CGFloat = 104
    /// The highest the card's top goes in a short window: just under the toolbar.
    private static let toolbarHeight: CGFloat = 56
    /// The room kept under the card when the window is short.
    private static let bottomMargin: CGFloat = 12

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
        observe()
    }

    private func observe() {
        let model = withObservationTracking { coordinator.search } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        guard model !== shown else { return }
        close()
        shown = model
        if let model { show(model) }
    }

    private func show(_ model: ThreadSearchViewModel) {
        guard let parent else { return }
        let host = NSHostingController(rootView: ThreadSearchPanel(model: model))
        host.sizingOptions = .preferredContentSize
        let panel = ThreadSearchPanelWindow(contentRect: .zero, styleMask: [.borderless, .fullSizeContentView],
                                backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The card draws its own shadow (`ThreadSearchPanel.shadowInset`).
        panel.hasShadow = false
        panel.contentViewController = host
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        panel.delegate = self
        self.panel = panel
        parent.addChildWindow(panel, ordered: .above)
        place()
        panel.makeKeyAndOrderFront(nil)
        // The field takes the cursor once the panel is key and laid out.
        DispatchQueue.main.async { [weak model] in model?.requestFocus() }
    }

    /// The card centred over the window, its top a little under the toolbar; the panel is larger
    /// by the room for the card's shadow. In a window too short for the card at that height it
    /// rises, never above the toolbar; in one shorter still, its bottom runs past the window's.
    private func place() {
        guard let panel, let parent else { return }
        let size = panel.frame.size
        let frame = parent.frame
        let card = size.height - 2 * ThreadSearchPanel.shadowInset
        let inset = min(Self.topInset, max(Self.toolbarHeight, frame.height - card - Self.bottomMargin))
        panel.setFrameTopLeftPoint(NSPoint(x: (frame.midX - size.width / 2).rounded(),
                                           y: frame.maxY - inset + ThreadSearchPanel.shadowInset))
    }

    private func close() {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    // The list's height changes the panel's: its top stays where it was.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize { frameSize }
    func windowDidResize(_ notification: Notification) { place() }

    /// A click anywhere else, or another app, closes it.
    func windowDidResignKey(_ notification: Notification) {
        guard let model = shown, panel != nil else { return }
        model.cancel()
    }
}

/// A borderless panel that takes the keyboard, for the field.
private final class ThreadSearchPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
