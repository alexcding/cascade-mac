import AppKit
import SwiftUI

/// The activity bell after the sidebar's toggle in the toolbar, in its capsule: badged while there is activity to
/// read, the latest of it in its tooltip, and the Today menu dropping from it. Opening the menu reads
/// that activity; activity that comes while it is open is read there, as it is listed.
///
/// The bell is the toolbar's own button (`WindowToolbarItem.button`), as the sidebar's toggle beside
/// it is, so AppKit draws it in every state: dimmed while the window is in the background. The menu
/// is a popover hung from it.
@MainActor final class ActivityBell: NSObject, NSPopoverDelegate {
    private weak var viewModel: RootViewModel?
    /// A row with a link, clicked: opened in the session on show's pane.
    private let openLink: (LogEntry) -> Void
    private var popover: NSPopover?

    init(openLink: @escaping (LogEntry) -> Void) {
        self.openLink = openLink
    }

    /// The bell, as the toolbar describes it; read under observation, so a new notice redraws it.
    func item(for viewModel: RootViewModel) -> WindowToolbarItem {
        self.viewModel = viewModel
        let notice = viewModel.shell.notifications.toast
        let line = notice.map { [$0.title, $0.body].filter { !$0.isEmpty }.joined(separator: "\n") }
        return .button("activity", label: String(localized: "Today's activity"),
                       symbol: notice == nil ? "bell" : "bell.badge",
                       help: line ?? String(localized: "Today's activity"), priority: .high) { [weak self] item in
            self?.toggle(from: item)
        }
    }

    var menuShown: Bool { popover?.isShown == true }

    private func toggle(from item: NSToolbarItem) {
        if let popover, popover.isShown { popover.performClose(nil); return }
        guard let viewModel, let today = viewModel.todayActivity else { return }
        let menu = TodayActivityMenu(model: today, open: { [weak self] entry in
            self?.close()
            self?.openLink(entry)
        }, showAllEvents: { [weak self, weak viewModel] in
            self?.close()
            viewModel?.openActivity()
        })
        .frame(width: 320)
        // Activity that comes while the menu is open is read there, as it is listed.
        .onChange(of: viewModel.shell.notifications.toast) { [weak viewModel] _, latest in
            if latest != nil { viewModel?.shell.notifications.dismissToast() }
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: menu)
        popover.delegate = self
        self.popover = popover
        today.setVisible(true)
        viewModel.shell.notifications.dismissToast()
        popover.show(relativeTo: item)
    }

    func close() { popover?.performClose(nil) }

    /// Gone with the window or a click elsewhere: stop refreshing what nobody sees.
    func popoverDidClose(_ notification: Notification) {
        viewModel?.todayActivity?.setVisible(false)
        popover = nil
    }
}
