import AppKit

/// Offline, read-only help. Keeping the articles native makes them searchable and accessible
/// without introducing another bundled web page or requiring the backend to be running.
@MainActor final class HelpController: NSViewController {
    private final class Page: NSStackView { override var isFlipped: Bool { true } }
    private let none = PaneNote(symbol: "magnifyingglass", title: String(localized: "No results"), hint: "")
    /// Each article's words, and the line after it.
    private var parts: [(article: HelpArticle, view: NSView)] = []

    override func loadView() {
        let search = LineField(String(localized: "Search help"), identifier: "help-search") { [weak self] in self?.find($0) }
        let heading = NSTextField.row(String(localized: "Cascade Help"), font: .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .largeTitle).pointSize, weight: .bold))
        parts = HelpArticle.all.map { ($0, Self.view($0)) }
        none.color = nil
        none.isHidden = true
        none.heightAnchor.constraint(equalToConstant: 160).isActive = true
        let page = Page(views: [heading, search, none] + parts.map(\.view))
        page.orientation = .vertical
        page.alignment = .leading
        page.spacing = 24
        page.detachesHiddenViews = true
        page.translatesAutoresizingMaskIntoConstraints = false
        for part in page.arrangedSubviews { part.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true }

        let scroll = NSScrollView(), document = FlippedView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(page)
        let wide = page.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -56)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), wide, page.widthAnchor.constraint(lessThanOrEqualToConstant: 780 - 56),
            page.centerXAnchor.constraint(equalTo: document.centerXAnchor), page.topAnchor.constraint(equalTo: document.topAnchor, constant: 28), page.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -28)])
        let view = PaintedView(.windowBackgroundColor)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 650)
        scroll.fill(view)
        self.view = view
    }

    private static func view(_ article: HelpArticle) -> NSView {
        let title = NSTextField.row(article.title, font: .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .bold)), line = PaintedView(.separatorColor)
        title.setAccessibilitySubrole(.init(rawValue: "AXHeading"))
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let stack = NSStackView(views: [title, NSTextField.row(article.body, selectable: true), line])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(24, after: stack.arrangedSubviews[1])
        for part in stack.arrangedSubviews { part.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    /// Leaves the articles that have what is looked for.
    private func find(_ text: String) {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (article, view) in parts { view.isHidden = !(term.isEmpty || article.title.localizedStandardContains(term) || article.body.localizedStandardContains(term)) }
        none.isHidden = parts.contains { !$0.view.isHidden }
    }
}

/// A scrolled page, laid out from its top.
final class FlippedView: NSView { override var isFlipped: Bool { true } }

struct HelpArticle: Identifiable {
    let id: String
    let title: String
    let body: String

    static let all: [HelpArticle] = [
        .init(id: "start", title: String(localized: "Get started"), body: String(localized: "Add a project and choose its local repository folder. Each project uses one repository. Add GitHub or Jira details if you want pull requests or tickets. Open Settings → Integrations to check your tools or run the setup assistant again. Agents are optional: choose Shell only to use a terminal.")),
        .init(id: "sessions", title: String(localized: "Sessions and worktrees"), body: String(localized: "Choose New Session and enter a branch name, GitHub pull request URL, or Jira ticket URL. Choose a base branch and an agent, or Shell only. A session keeps its terminal and Git worktree together so tasks can run independently. Worktrees created outside Cascade do not appear automatically. Settings → Worktrees controls location, copied files, and optional fetching.")),
        .init(id: "reviews", title: String(localized: "Pull requests and reviews"), body: String(localized: "The dashboard separates your pull requests from your review queue and counts both. Pull Requests in the sidebar lists everyone’s, and opens one to read, comment on, approve or merge. Reviews you have already submitted can remain in that queue. GitHub and Jira refresh in the background; change the intervals in Settings → Integrations. If a refresh fails, the last available data stays visible.")),
        .init(id: "files", title: String(localized: "Files, changes, and commits"), body: String(localized: "Use Files to edit and Diff to inspect working changes. Save your files before Commit and Push. Untracked files are included only when selected. If a push fails after a commit succeeds, the local commit is kept and you can retry the push. Discard removes the changes shown in its preview. Unsaved editor changes are not recovered after a crash.")),
        .init(id: "automation", title: String(localized: "Automation"), body: String(localized: "Automation reacts to GitHub and Jira events across projects. Test a pipeline with a dry run before enabling it. Jira board columns and Fix Version features also need a Jira API token.")),
        .init(id: "closing", title: String(localized: "Close, quit, and remove"), body: String(localized: "Closing the main window keeps sessions running. Quitting Cascade or restarting for an update stops its terminals after checking unsaved files. Removing a session previews the affected work; discarding uncommitted changes requires confirmation. Removing a project keeps its workspace folders and sessions.")),
        .init(id: "troubleshooting", title: String(localized: "Troubleshooting"), body: String(localized: "If GitHub or Jira data is missing, check installation and sign-in status in Settings → Integrations, then click Refresh. Sign in from your terminal with gh auth login or acli jira auth login. Open Settings → Activity for errors and Settings → System for diagnostics. Review logs for private information before sharing them.")),
        .init(id: "language", title: String(localized: "Language and shortcuts"), body: String(localized: "Cascade follows your preferred app language in macOS System Settings → General → Language & Region. Restart Cascade after changing it. Customize keyboard shortcuts in Settings → Shortcuts. Terminal output, repository content, and text from GitHub or Jira stay in their original language."))
    ]
}
