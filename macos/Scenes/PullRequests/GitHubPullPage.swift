import WebKit

/// One of GitHub's own pages of a pull request, kept to it: what leads elsewhere (GitHub's header, the
/// repository's navigation, the title and the tabs) is not drawn, a link to the pull request's other page
/// opens the other tab, and any other link opens in the browser. Sign-in pages are left as they are.
struct GitHubPullPage {
    /// The open pull request's tabs, named as the page names them.
    enum Tab: String, CaseIterable {
        /// The conversation: the description, comments, checks and what happened.
        case summary
        /// The files, all of them or one commit's, in GitHub's older and newer page.
        case changes
    }

    enum Step: Equatable {
        case stay
        /// The page this one is: signing in may end on GitHub's front page.
        case start
        case other
        case browser
    }

    let pull: URL
    let tab: Tab

    /// Which of the pull request's pages an address is.
    func place(of url: URL) -> Tab? {
        guard url.host?.lowercased() == pull.host?.lowercased() else { return nil }
        let path = url.path.lowercased(), pull = pull.path.lowercased()
        if path == pull { return .summary }
        guard path.hasPrefix(pull + "/") else { return nil }
        return ["files", "changes", "commits"].contains(path.dropFirst(pull.count + 1).prefix { $0 != "/" }) ? .changes : nil
    }

    func holds(_ url: URL) -> Bool { place(of: url) == tab }

    /// Where the page may go. `link`: a link was clicked, rather than a form sent or a redirect followed.
    func step(to url: URL, from current: URL?, link: Bool) -> Step {
        let inside = current.flatMap(place(of:)) != nil
        if let place = place(of: url) { return place == tab ? .stay : inside ? .other : .start }
        if link, inside { return .browser }
        return url.host == pull.host && ["", "/"].contains(url.path) ? .start : .stay
    }

    /// Run in a world of the app's own as each document starts, before anything is drawn. GitHub follows
    /// its own links without a navigation, which `step` never sees: one that leaves the page is given a
    /// window of its own instead, which the app is asked for.
    var script: String {
        let path = (try? JSONEncoder().encode(pull.path)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        return """
        (() => {
          const pull = \(path);
          const place = (url) => {
            const path = url.pathname.toLowerCase().replace(/\\/$/, ""), root = pull.toLowerCase();
            if (url.origin !== location.origin) return null;
            if (path === root) return "summary";
            return path.startsWith(root + "/") && ["files", "changes", "commits"].includes(path.slice(root.length + 1).split("/")[0])
              ? "changes" : null;
          };
          if (!place(location)) return;
          const sheet = new CSSStyleSheet();
          sheet.replaceSync(`
            .js-header-wrapper, header[role="banner"], header[aria-label="Global navigation menu"], footer.footer,
            #repository-container-header, #partial-discussion-header, .tabnav:has(a[href$="${pull}/commits"]),
            [class*="PageHeader-PageHeader"]:not([class*="prHeader__"]), [class*="prTitleArea__"], [class*="miniHeaderInner__"], [class*="TabNav__"],
            \(tab == .summary ? #"[class*="prHeader__"],"# : "")
            nav:has(a[href$="${pull}/commits"]) { display: none !important; }
            /* The newer page keeps 48px above its toolbar, the file names and the side panel for its title. */
            [class*="updatedHeaderToolbar__"] { --sticky-header-extra-offset: 0px !important; }
            [class*="FilesToolbarStickyHeader__"] {
              --header-height: calc(var(--toolbar-height) - var(--borderWidth-thin, 1px)) !important;
            }
            [class*="SidePanelWithPersistentMiniHeader__"][data-sticky] { top: var(--base-sticky-header-height, 0px) !important; }
          `);
          document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
          addEventListener("click", (event) => {
            const link = event.composedPath().find((element) => element instanceof HTMLAnchorElement && element.href);
            if (!link || !/^https?:$/.test(link.protocol) || place(new URL(link.href)) === "\(tab.rawValue)") return;
            link.target = "_blank";
            event.stopImmediatePropagation();
          }, true);
        })();
        """
    }

    @MainActor func attach(to configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
    }
}
