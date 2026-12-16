import AppKit
import SwiftUI
import WebKit

private struct FallbackToolbarIcon: View {
    enum Kind { case code, split, branch }
    let kind: Kind
    var side: CGFloat = 18

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 24
            context.scaleBy(x: scale, y: scale)
            var path = Path()
            switch kind {
            case .code:
                path.move(to: .init(x: 9, y: 17)); path.addLine(to: .init(x: 4, y: 12)); path.addLine(to: .init(x: 9, y: 7))
                path.move(to: .init(x: 15, y: 7)); path.addLine(to: .init(x: 20, y: 12)); path.addLine(to: .init(x: 15, y: 17))
            case .split:
                path.addRoundedRect(in: .init(x: 3, y: 4.5, width: 18, height: 15), cornerSize: .init(width: 3.5, height: 3.5))
                path.move(to: .init(x: 14, y: 4.5)); path.addLine(to: .init(x: 14, y: 19.5))
            case .branch:
                path.move(to: .init(x: 6, y: 3)); path.addLine(to: .init(x: 6, y: 15))
                path.addEllipse(in: .init(x: 15, y: 3, width: 6, height: 6))
                path.addEllipse(in: .init(x: 3, y: 15, width: 6, height: 6))
                path.move(to: .init(x: 18, y: 9)); path.addCurve(to: .init(x: 9, y: 18), control1: .init(x: 18, y: 13.97), control2: .init(x: 13.97, y: 18))
            }
            context.stroke(path, with: .foreground, style: .init(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
        .frame(width: side, height: side)
    }
}

/// Xcode's own activity-view tile: it draws a hammer symbol on a blue rounded square with an
/// inset hairline, not a bitmap, so this is the same composition from the public symbol. The
/// tile takes the theme's accent; the white is the artwork's own ink, as in the bundled brand PNGs.
private struct XcodeBuildIcon: View {
    let side: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.23, style: .continuous)
        shape.fill(Theme.accent)
            .overlay { shape.inset(by: side * 0.1).strokeBorder(.white.opacity(0.55), lineWidth: max(1, side * 0.045)) }
            .overlay { Image(systemName: "hammer.fill").font(.system(size: side * 0.5, weight: .medium)).foregroundStyle(.white) }
            .frame(width: side, height: side)
    }
}

private struct ToolbarBrandIcon: View {
    let name: String?
    let fallback: FallbackToolbarIcon.Kind
    var height: CGFloat = 18

    var body: some View {
        if name == "xcode" {
            XcodeBuildIcon(side: height)
        } else if let name, let image = Self.load(name) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else if let name, let image = InstalledAppIcon.image(forEditor: name) {
            // No artwork of ours: the installed app's own icon.
            Image(nsImage: image)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: height, height: height)
        } else {
            FallbackToolbarIcon(kind: fallback, side: height)
        }
    }

    /// Read once per name, a miss too: the artwork is the app's own and does not change while it runs.
    @MainActor private static var loaded: [String: NSImage?] = [:]

    @MainActor private static func load(_ name: String) -> NSImage? {
        if let image = loaded[name] { return image }
        let image = read(name)
        loaded[name] = image
        return image
    }

    private static func read(_ name: String) -> NSImage? {
        let filename = "\(name).png"
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/CascadeImages")
            .appendingPathComponent(filename)
        if let image = NSImage(contentsOf: bundled) { return image }

        // Xcode development builds do not run the packaging script, so resolve the
        // same committed artwork from the checkout while iterating.
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<8 {
            directory.deleteLastPathComponent()
            let candidate = directory.appendingPathComponent("macos/Resources/ProviderImages")
                .appendingPathComponent(filename)
            if let image = NSImage(contentsOf: candidate) { return image }
        }
        return nil
    }
}

/// The installed IDE's own icon, as Finder and the Dock draw it, for an IDE with no artwork of ours:
/// found by its bundle ID wherever LaunchServices knows it, else by the name `open -a` opens it by
/// (`ExternalTool.editors`). A miss is kept for a minute, so the toolbar's redraws do not look
/// again each time and an IDE installed later is still found.
@MainActor private enum InstalledAppIcon {
    private static var found: [String: NSImage] = [:]
    private static var missed: [String: Date] = [:]

    static func image(forEditor id: String) -> NSImage? {
        if let image = found[id] { return image }
        if let missed = missed[id], Date().timeIntervalSince(missed) < 60 { return nil }
        guard let tool = ExternalTool.editors.first(where: { $0.id == id }),
              let url = tool.bundleID.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:))
                ?? location(of: tool.application) else { missed[id] = Date(); return nil }
        missed[id] = nil
        let image = NSWorkspace.shared.icon(forFile: url.path)
        found[id] = image
        return image
    }

    private static func location(of application: String) -> URL? {
        let folders = [URL(fileURLWithPath: "/Applications"),
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                       URL(fileURLWithPath: "/System/Applications")]
        return folders.map { $0.appendingPathComponent("\(application).app") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

struct BrowserSurface: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// Every loaded page of a panel stays in the window, and switching tabs only changes which one
/// is hidden. A web view that leaves the window drops its painted layers and comes back blank
/// until the page draws again, which is a flash on every tab switch.
struct BrowserSurfaceStack: NSViewRepresentable {
    let webViews: [WKWebView]
    let active: WKWebView?

    func makeNSView(context: Context) -> BrowserSurfaceHost { BrowserSurfaceHost() }
    func updateNSView(_ host: BrowserSurfaceHost, context: Context) { host.show(active, among: webViews) }
}

final class BrowserSurfaceHost: NSView {
    func show(_ active: WKWebView?, among webViews: [WKWebView]) {
        for stale in subviews where !webViews.contains(where: { $0 === stale }) { stale.removeFromSuperview() }
        // Only a view nobody holds, or one a previous host of this panel left behind: WebKit moves
        // a page into its own window for element fullscreen, and it must be left there.
        for view in webViews where view.superview == nil || (view.superview !== self && view.superview is BrowserSurfaceHost) {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        let focused = window?.firstResponder as? NSView
        let handsOn = webViews.contains { view in view !== active && focused?.isDescendant(of: view) == true }
        for view in webViews { view.isHidden = view !== active }
        // Hiding a view does not take the keyboard from it: hand it on, or keys reach a page
        // nobody can see.
        if handsOn { window?.makeFirstResponder(active) }
    }
}

struct BrowserPane: View {
    let page: BrowserPage
    let context: WorkspaceContext
    let model: BrowserControlsViewModel
    let workspace: SessionWorkspaceViewModel
    @FocusState private var finding: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Navigation and the address live in the compact tab bar above this pane.
            if context.findVisible {
                HStack {
                    TextField(String(localized: "Find in page"), text: Binding(get: { context.findText }, set: { context.findText = $0 }))
                        .capsuleField()
                        .focused($finding).onSubmit { model.find(context.findText) }
                    if model.found == false { Text(String(localized: "No match")).font(.caption).foregroundStyle(.secondary) }
                    Button(String(localized: "Previous Match"), systemImage: "chevron.up") { model.find(context.findText, backwards: true) }
                    Button(String(localized: "Next Match"), systemImage: "chevron.down") { model.find(context.findText) }
                    Button(String(localized: "Close Find"), systemImage: "xmark") { context.findVisible = false }
                }.glassIconButtons().padding(8)
            }
            if let error = model.error {
                HStack { Text(error).font(.callout); Spacer(); Button(String(localized: "Retry"), action: model.retry) }
                    .padding(10).foregroundStyle(.orange)
            }
            ForEach(page.downloads) { download in
                BrowserDownloadRow(download: download) { page.dismiss(download) }
            }
            ZStack {
                BrowserSurfaceStack(webViews: context.pages.compactMap(\.webView), active: model.isBlank ? nil : page.webView)
                    .accessibilityHidden(page.dialogs.request != nil)
                if model.isBlank {
                    // Safari's start page: a blank tab shows where this panel has been.
                    // Per tab: what one blank tab expanded or searched is not the next one's.
                    BrowserStartPage(context: context, controls: model, worktree: workspace.session?.worktree,
                                     reopenFile: { workspace.reopen(.file($0)) }, tools: workspace.startPageTools()).id(page.id)
                } else if page.webView == nil {
                    ContentUnavailableView(String(localized: "Page suspended"), systemImage: "globe", description: Text(String(localized: "Select this tab to reload it.")))
                }
            }
        }
        .onAppear { model.synchronizeAddress() }
        .onChange(of: page.id) { model.synchronizeAddress() }
        .onChange(of: context.findVisible) { _, value in if value { finding = true } }
        .onExitCommand { context.findVisible = false }
    }
}

/// One saved file under the address: a bar while it transfers, then where it went.
private struct BrowserDownloadRow: View {
    let download: BrowserDownload
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: download.error != nil ? "exclamationmark.circle" : download.finished ? "checkmark.circle" : "arrow.down.circle")
                .foregroundStyle(download.error != nil ? Theme.danger : Theme.textSecondary)
            Text(download.filename).font(.callout).lineLimit(1).truncationMode(.middle)
            if let error = download.error { Text(error).font(.caption).foregroundStyle(Theme.danger).lineLimit(1) }
            else if download.running { ProgressView(value: download.fraction).frame(maxWidth: 160) }
            Spacer()
            if download.finished { Button(String(localized: "Show in Finder"), action: download.reveal) }
            Button(download.running ? String(localized: "Cancel Download") : String(localized: "Dismiss"), systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-download")
    }
}

struct SessionWorkspaceView: View {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let error = context.error { Text(error).font(.caption).foregroundStyle(.orange).padding(8) }
            if let error = model.launchError {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled).padding(8)
                    .accessibilityIdentifier("workspace-launch-error")
            }
            primaryContent
                // In Chat the composer is at the foot, so the error goes to the top.
                .overlay(alignment: model.showsChat ? .top : .bottom) { AgentCommandErrorView(model: model) }
        }
        .background { if let driver = model.agentDriver { SessionAgentKeeper(model: model, driver: driver).id("\(context.id)|\(driver.cli)") } }
    }

    /// Beside a terminal, the context pane is not drawn here: it is the window's inspector column
    /// (`SessionWorkspacePane`), presented by the app for the workspace on screen.
    @ViewBuilder private var primaryContent: some View {
        if model.showsTerminal {
            terminalContent
        } else {
            VStack(spacing: 0) {
                Divider()
                SessionWorkspaceContextContent(context: context, model: model)
            }
        }
    }

    @ViewBuilder private var terminalContent: some View {
        if let terminal = model.terminal {
            TerminalPane(session: terminal).id(terminal.id)
                .allowsHitTesting(!model.chatCoversTerminal)
                .overlay(alignment: .top) {
                    if model.showsChat, let chat = model.chat {
                        TranscriptChatOverlay(chat: chat, workspace: model, busy: terminal.agentBusy, idle: terminal.agentTurns.idle,
                                              asking: terminal.agentTurns.mayBeAsking,
                                              startedAt: terminal.agentStartedAt, active: model.isActive,
                                              placeholder: model.session?.agent.chatPlaceholder ?? "")
                    }
                }
                .overlay(alignment: .bottom) {
                    // In Chat the composer names the model; over the terminal, nothing else does.
                    if !model.showsChat, model.agentDriver != nil { AgentSwitchNoticeView(model: model) }
                }
                .overlay(alignment: .bottom) {
                    // In Chat the chat view answers what the agent asks; over the terminal, this card.
                    if model.showsTerminalAsks, let agent = model.session?.agent {
                        TerminalPromptCard(model: model.terminalAsks, agentName: agent.label)
                    }
                }
                .onChange(of: TerminalPromptWatch(runID: terminal.termID, shown: model.showsTerminalAsks),
                          initial: true) { _, watch in model.watchTerminalPrompts(runID: watch.runID) }
                .onDisappear { model.terminalAsks.watch(runID: nil) }
                .task(id: terminal.id) { model.restoreChatMode() }
        } else if model.removingSession {
            ProgressView(String(localized: "Removing Session…"))
        } else if model.session != nil {
            ProgressView(String(localized: "Opening Terminal…"))
        } else {
            VStack(spacing: 12) {
                Text(model.terminalPrompt).foregroundStyle(.secondary)
                Button(String(localized: "Open Terminal"), systemImage: "terminal", action: model.openTerminal).buttonStyle(.borderedProminent)
            }
        }
    }

}

private struct SessionWorkspaceContextContent: View {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    var body: some View {
        VStack(spacing: 0) {
            if model.shownPane == .term {
                // Safari's compact layout: the tab bar is the address bar, so the browser needs no second row.
                BrowserCompactTabBar(context: context, model: model)
                Divider()
            }
            SessionWorkspaceContextBody(context: context, model: model)
        }
    }
}

private struct ShellRequest: Equatable {
    let tab: WorkspaceToolTab
    let missing: Bool
    let removing: Bool
}

/// What the context pane shows under its bars: the tab strip, and the address or review row.
struct SessionWorkspaceContextBody: View {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    @ViewBuilder var body: some View {
        if model.showsChanges {
            // The review row above carries the Changes/History switch and the commit action; the diff
            // fills the pane.
            Group {
                if context.reviewSection == .history, let history = model.history { GitHistoryView(model: history) }
                else if context.reviewSection == .changes, let diff = model.diff {
                    // The changed files to the right of the diff, split as the editor's tree is
                    // (`WorkspaceFileBrowser`); choosing one scrolls the diff to it.
                    if diff.filesShown {
                        ThinSplitView(leading: .init(min: 200), trailing: .init(min: 120, ideal: 240, max: 400)) {
                            DiffView(model: diff, showsHeader: false)
                        } trailingContent: {
                            DiffChangedFiles(diff: diff)
                        }
                    } else {
                        DiffView(model: diff, showsHeader: false)
                    }
                }
                else { Color.clear }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.shownPane == .term, let document = context.activeDocument {
            WorkspaceFileBrowser(context: context, model: model, document: document)
        } else if model.shownPane == .term, let page = context.activePage {
            // Not keyed by page: a new identity would rebuild the surface and re-parent the web views.
            BrowserPane(page: page, context: context, model: page.controls, workspace: model)
        } else if model.shownPane == .simulator, let simulator = model.simulator {
            DevicePageView(model: simulator)
        } else if context.activeTool == .files {
            // Keyed by tab: each Files tab has its own tree, and a crumb's card left open belongs
            // to the tab it was opened in.
            WorkspaceFileBrowser(context: context, model: model, document: nil,
                                 filesTab: context.activeID.flatMap(WorkspaceToolTab.init(id:)))
                .id(context.activeID)
        } else if context.activeTool == .terminal, let tab = context.activeID.flatMap(WorkspaceToolTab.init(id:)) {
            // Keyed by tab: each Terminal tab is a shell of its own in the worktree.
            Group {
                if let shell = model.shell(for: tab) {
                    // Kept out of the title-bar zone, where the pane's tab strip is.
                    TerminalPane(session: shell, safeAreaEdges: []).id(shell.id)
                } else { Color.clear }
            }
            .id(tab.id)
            // Asked again whenever the tab has no shell and may get one: a removal that failed
            // after ending the session's shells leaves its tabs to start new ones.
            .task(id: ShellRequest(tab: tab, missing: model.shell(for: tab) == nil, removing: model.removingSession)) {
                await model.prepareShell(tab)
            }
        } else if context.activeTool == .chat, let tab = context.activeID.flatMap(WorkspaceToolTab.init(id:)) {
            // Keyed by tab: each Chat tab shows its own chat.
            PaneChatView(tab: tab, workspace: model).id(context.activeID)
        } else if context.activeTool == .live {
            Group {
                if let live = model.live { LivePanelView(live: live, workspace: model) }
                else if !model.canShowLive {
                    ContentUnavailableView(String(localized: "No agent"), systemImage: WorkspaceTool.live.symbol,
                                           description: Text(String(localized: "This session runs no agent to show.")))
                } else { Color.clear }
            }
            .task(id: model.canShowLive) { model.prepareLive() }
        } else {
            BlankPane(context: context, model: model)
        }
    }
}

/// The review's controls, in a row under the pane's tab strip while Diff's tab is shown
/// (`SessionWorkspacePane`): the Changes/History switch leading, Commit and the changed files'
/// toggle trailing.
struct ReviewBar: View {
    let context: WorkspaceContext
    let diff: DiffViewModel?

    var body: some View {
        HStack(spacing: 10) {
            SegmentedPicker(title: String(localized: "Review section"), options: ReviewSection.allCases, label: \.title,
                                 selection: Binding(get: { context.reviewSection }, set: context.setReviewSection))
            // The slack between the switch and the buttons. The same buttons over History, so
            // switching moves nothing: Commit still commits the working changes, and the changed
            // files' toggle waits.
            Spacer(minLength: 4)
            if let diff {
                // Ahead of the capsule, which keeps its place at the edge while it spins.
                if diff.showsProgress { ProgressView().controlSize(.small) }
                // Commit and the changed files' toggle in one capsule, as Run and Stop are.
                ButtonGroup {
                    if let actions = diff.actions {
                        Button(action: diff.requestActions) {
                            Label(String(localized: "Commit…"), systemImage: "checkmark.circle")
                                .labelStyle(.titleAndIcon)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .frame(maxHeight: .infinity)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(actions.busy)
                        .opacity(actions.busy ? 0.5 : 1)
                        .commitPopover(diff)
                        Divider().frame(height: 16)
                    }
                    FileTreeToggle(shown: Binding(get: { diff.filesShown }, set: { diff.filesShown = $0 }),
                                   enabled: context.reviewSection == .changes)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .accessibilityIdentifier("workspace-review-bar")
    }
}

/// The changed files beside the diff, reading them in its own body: a split's pane is updated
/// when the split is, not when the diff's files change.
private struct DiffChangedFiles: View {
    let diff: DiffViewModel
    var body: some View { ChangedFilesView(files: diff.changedFiles, reveal: diff.reveal) }
}

/// The right pane with nothing in it: a real surface that names what
/// the pane is for, not a void. It gives the open/close animation something to resize.
struct BlankPane: View {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    var body: some View {
        VStack(spacing: 5) {
            Text(String(localized: "Nothing open in this panel"))
                .font(Theme.Typography.emptyTitle)
                .foregroundStyle(Theme.textSecondary)
            Text(String(localized: "Use ＋ to open a web page or search this worktree's files."))
                .font(Theme.Typography.emptyHint).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 260)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Under the pane's bar, not behind it: a background into the top safe area hides its tabs.
        .paneSurface(ignoresSafeAreaEdges: [])
    }
}

/// The project's IDE icon ahead of the session title; opens the worktree in that editor.
struct SessionWorkspaceEditorButton: View {
    let model: SessionWorkspaceViewModel
    var height: CGFloat = 18

    var body: some View {
        if let title = model.editorLabel {
            Button(action: model.openEditor) {
                ToolbarBrandIcon(name: model.editorID, fallback: .code, height: height)
            }
            .buttonStyle(.plain)
            .help(title)
            .disabled(!model.canOpenExternal)
        }
    }
}

/// Run and the run destination in one capsule. Run turns into Stop while a build holds the
/// terminal, as Xcode's does, so one place both starts and stops it; the gear's menu picks the
/// scheme and the destination, each saved as it is picked.
struct SessionWorkspaceRunButton: View {
    let model: SessionWorkspaceViewModel

    var body: some View {
        let running = model.build?.running == true
        // A direct run has no sheet, so the button is what shows it has started, or is still
        // finding its lists.
        let starting = model.build?.starting == true || model.build?.preparing == true
        // The stock navigation style is what draws one capsule with the system's divider; the
        // automatic style splits the pair into two glass circles.
        ControlGroup {
            if running {
                Button(String(localized: "Stop"), systemImage: "stop.fill") { Task { await model.stopBuild() } }
                    .help(String(localized: "Stop the build"))
                    .accessibilityIdentifier("build-stop")
            } else {
                Button(String(localized: "Run \(model.runScheme)"), systemImage: "play.fill", action: model.run)
                    .help(String(localized: "Build and run \(model.runScheme)"))
                    .disabled(starting || !model.canRun)
                    .accessibilityIdentifier("build-run")
            }
            Menu {
                SessionWorkspaceRunDestinationMenu(model: model)
            } label: {
                Label(String(localized: "Run Destination"), systemImage: "gear")
            }
            .menuIndicator(.hidden)
            .accessibilityIdentifier("build-destination")
            .help(String(localized: "Choose the scheme and the run destination"))
            .disabled(!model.canRun || starting || running)
        }
        .controlGroupStyle(.navigation)
        .labelStyle(.iconOnly)
        .task(id: model.canRun) { model.prepareRun() }
    }
}

/// The gear's menu: the scheme and the destination, a check on each chosen one. A pick is saved
/// at once; there is nothing to confirm.
private struct SessionWorkspaceRunDestinationMenu: View {
    let model: SessionWorkspaceViewModel

    /// One heading's destinations, the chosen one checked. Not a picker: two pickers on one
    /// choice leave the other holding a selection none of its rows has.
    @ViewBuilder private func destinations(_ title: String, _ list: [BuildSimulator]) -> some View {
        if !list.isEmpty, let build = model.build {
            Section(title) {
                ForEach(list) { destination in
                    Toggle(destination.label, isOn: Binding(
                        get: { build.simulator == destination.udid },
                        set: { if $0 { model.chooseDestination(destination.udid) } }))
                }
            }
        }
    }

    var body: some View {
        if let build = model.build {
            if let error = build.error { Text(error) }
            Picker(String(localized: "Scheme"), selection: Binding(get: { build.scheme }, set: model.chooseScheme)) {
                ForEach(build.schemes, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.inline)
            // Apart, as Xcode lists them: a device and its namesake simulator read alike.
            destinations(String(localized: "Devices"), build.hardware)
            destinations(String(localized: "Simulators"), build.simulatorsOnly)
            // Run's own error says this already.
            if build.destinationUnavailable, build.error == nil {
                Text(String(localized: "This destination is not connected. Refresh, or choose another."))
            }
            if build.loading || build.warmingLists { Text(String(localized: "Loading destinations…")) }
            else if build.schemes.isEmpty, build.error == nil {
                Text(build.listsLoaded ? String(localized: "The project has no scheme to run.")
                    : String(localized: "Refresh to list the schemes and destinations."))
            }
            Divider()
            Button(String(localized: "Refresh Destinations"), action: model.refreshRunDestinations)
                .disabled(build.loading)
        } else {
            Text(String(localized: "Loading destinations…"))
        }
    }
}

/// Xcode's activity view for a buildable session: the IDE icon beside the scheme over the session
/// title. The icon and the text both open the worktree in the IDE.
struct SessionWorkspaceBuildTitle: View {
    let model: SessionWorkspaceViewModel
    @Environment(ToolbarRoom.self) private var room: ToolbarRoom?

    var body: some View {
        HStack(spacing: 8) {
            SessionWorkspaceEditorButton(model: model, height: 22)
            Button(action: model.openEditor) {
                // Measured as wide as the scheme and no wider, so a long session title neither moves
                // the agent's controls nor widens the button. The line itself is drawn over its
                // place, running on into the free toolbar after the title and not clickable there.
                SchemeWidthStack {
                    Text(model.runScheme).font(.headline).lineLimit(1)
                        .frame(maxWidth: 320, alignment: .leading)
                    // The line's height, held by text that draws nothing: the line itself may animate.
                    Text(verbatim: " ").font(.subheadline).lineLimit(1).hidden()
                }
                .contentShape(Rectangle())
                .overlay {
                    GeometryReader { proxy in
                        subtitle
                            .frame(width: proxy.size.width + overhang, alignment: .leading)
                            .frame(height: proxy.size.height, alignment: .bottom)
                    }
                    .allowsHitTesting(false)
                }
            }
            .buttonStyle(.plain)
            // The line is drawn where the pointer never reaches it, so its explanation is the button's.
            // Not disabled without an IDE: the scheme and title would grey out. `openEditor` refuses.
            .help(model.warmup.running || model.warmup.failed
                ? SessionWorkspaceWarmupLine.help(model.warmup)
                : model.build.flatMap { $0.quietError ? nil : $0.error } ?? model.editorLabel ?? "")
            SessionWorkspaceBuildLogButton(model: model)
        }
        .padding(.leading, 8)
    }

    /// While the worktree is being prepared, that is the more useful subtitle: the session's name
    /// is in the sidebar, the reason Run is slow is not.
    @ViewBuilder private var subtitle: some View {
        if model.warmup.running || model.warmup.failed {
            SessionWorkspaceWarmupLine(state: model.warmup)
        } else if let error = model.build?.error, model.build?.quietError == false {
            // Why the last run did not start: nothing else shows it, and the gear's menu is where
            // another scheme or destination is picked.
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline).foregroundStyle(Theme.danger)
                .lineLimit(1).truncationMode(.tail)
        } else {
            Text(model.title).font(.subheadline).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.tail)
        }
    }

    /// The free toolbar past the title; none while the log button stands beside the text, since the
    /// line would run under it.
    private var overhang: CGFloat {
        SessionWorkspaceBuildLogButton.shows(model) ? 0 : room?.afterLeading ?? 0
    }
}

/// A leading-aligned column as wide as its first view: every line under it is offered that
/// width alone, and truncates to it.
private struct SchemeWidthStack: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return .zero }
        let top = first.sizeThatFits(proposal)
        let below = subviews.dropFirst().map { $0.sizeThatFits(ProposedViewSize(width: top.width, height: nil)).height }
        return CGSize(width: top.width, height: top.height + below.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height
        }
    }
}

/// The worktree's IDE preparation, in the line the session title usually holds. A fresh
/// checkout resolves its package graph before anything can build, and a build that waits on it
/// silently reads as a hang; the glyph turns for as long as the work is real.
private struct SessionWorkspaceWarmupLine: View {
    let state: IDEWarmupState
    private static let turn: TimeInterval = 1.1

    var body: some View {
        HStack(spacing: 4) {
            // The angle is read off the clock rather than animated in: an implicit
            // `repeatForever` animation on a view whose frame is still settling animates the
            // position too, and the glyph drifts across the toolbar instead of turning in place.
            TimelineView(.animation(paused: !state.running)) { context in
                Image(systemName: state.failed ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(state.failed ? Theme.danger : Theme.accent)
                    .rotationEffect(.degrees(state.running ? Self.angle(at: context.date) : 0))
            }
            .frame(width: 12, height: 12)
            Text(state.failed ? String(localized: "\(state.displayLabel) failed") : String(localized: "\(state.displayLabel)…"))
                .font(.subheadline).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.tail)
        }
    }

    static func help(_ state: IDEWarmupState) -> String {
        state.failed ? state.message : String(localized: "\(state.displayLabel) in this worktree, so the first build does not wait on it")
    }

    private static func angle(at date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: turn) / turn * 360
    }
}

/// A build never takes a pane, so this is the way to its log: a spinner while it runs, a log
/// glyph once it has ended, since that is where a failure is read. The log is a popover.
private struct SessionWorkspaceBuildLogButton: View {
    let model: SessionWorkspaceViewModel
    @State private var presented = false

    /// Once the app is launched the build is over; it still holds the terminal, so Stop stays.
    static func busy(_ model: SessionWorkspaceViewModel) -> Bool {
        model.build?.starting == true || model.build?.preparing == true
            || (model.build?.running == true && model.build?.launched != true)
    }

    static func shows(_ model: SessionWorkspaceViewModel) -> Bool { busy(model) || model.buildTerminal != nil }

    var body: some View {
        let busy = Self.busy(model)
        if Self.shows(model) {
            Button { presented.toggle() } label: {
                Group {
                    if busy { ProgressView().controlSize(.small) }
                    else { Image(systemName: "text.alignleft").foregroundStyle(Theme.textSecondary) }
                }
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Show the build log"))
            // Not while a build is starting: the viewer and the build would both find no shell and
            // each create one.
            .disabled(model.buildTerminal == nil || model.build?.starting == true)
            .accessibilityIdentifier("build-log")
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                if let build = model.buildTerminal {
                    TerminalPane(session: build).id(build.id)
                        .frame(width: BuildLog.size.width, height: BuildLog.size.height)
                }
            }
        }
    }
}

/// What decides whether the terminal's card watches its prompts: the terminal, and whether it is
/// on screen with no chat over it.
private struct TerminalPromptWatch: Equatable {
    let runID: String?
    let shown: Bool
}
