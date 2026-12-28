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

    /// At a menu item's size: a menu draws an image as large as it says it is.
    static func menuImage(forEditor id: String?) -> NSImage? {
        guard let id, let icon = image(forEditor: id)?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        return icon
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
                BrowserSurfaceStack(webViews: context.pages.compactMap { $0.remoteViewport == nil ? $0.webView : nil },
                                    active: model.isBlank || page.remoteViewport != nil ? nil : page.webView)
                    .accessibilityHidden(page.dialogs.request != nil)
                if model.isBlank && model.showsAddressRow {
                    // Made a web page: its favorites and this session's history, until it loads one.
                    BrowserWebStart(context: context, controls: model).id(page.id)
                } else if model.isBlank {
                    // Raycast Agents' new tab: what this tab can become. Web Page makes it one, its
                    // address row appearing with the field ready to type in.
                    BrowserStartPage(choices: workspace.newTabChoices { model.setEditingAddress(true) }).id(page.id)
                } else if page.webView == nil {
                    ContentUnavailableView(String(localized: "Page not loaded"), systemImage: "globe", description: Text(String(localized: "Select this tab to reload it.")))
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
                        TranscriptChatOverlay(chat: chat, workspace: model, agent: model.session?.agent ?? .shell, busy: terminal.agentBusy, idle: terminal.agentTurns.idle,
                                              asking: terminal.agentTurns.mayBeAsking,
                                              startedAt: terminal.agentStartedAt, active: model.isActive)
                            // A session continued in another agent has another chat, which must appear itself.
                            .id(ObjectIdentifier(chat))
                    }
                }
                .overlay(alignment: .bottom) {
                    // In Chat the composer names the model; over the terminal, nothing else does.
                    if !model.showsChat, model.agentDriver != nil { AgentSwitchNoticeView(model: model) }
                }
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

    // Keep the receiver on its chosen tab even if someone opens another locally.
    var pinned: WorkspaceTab? = nil
    private var selected: WorkspaceTab? { pinned ?? context.activeID.flatMap(context.tab) }
    private var tool: WorkspaceToolTab? {
        if case .tool(let tab) = selected { return tab }
        return nil
    }

    @ViewBuilder var body: some View {
        if pinned == nil, let viewport = context.remotePanel, viewport.tab == context.activeID {
            VStack(spacing: 0) {
                HStack {
                    Label("Sized for remote device", systemImage: "rectangle.connected.to.line.below")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("End Remote View") { viewport.end() }
                }.padding(6)
                LockedPanelSurface(viewport: viewport).id(ObjectIdentifier(viewport))
            }
        } else {
            content
        }
    }

    @ViewBuilder private var content: some View {
        if pinned == nil ? model.showsChanges : tool?.tool == .changes {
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
        } else if case .file(let document) = selected {
            WorkspaceFileBrowser(context: context, model: model, document: document)
        } else if case .page(let page) = selected {
            // Not keyed by page: a new identity would rebuild the surface and re-parent the web views.
            BrowserPane(page: page, context: context, model: page.controls, workspace: model)
        } else if tool?.tool == .simulator, let simulator = model.simulator {
            DevicePageView(model: simulator)
        } else if let tool, tool.tool == .files {
            // Keyed by tab: each Files tab has its own tree, and a crumb's card left open belongs
            // to the tab it was opened in.
            WorkspaceFileBrowser(context: context, model: model, document: nil,
                                 filesTab: tool)
                .id(tool.id)
        } else if let tab = tool, tab.tool == .terminal {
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
                if pinned == nil { await model.prepareShell(tab) }
            }
        } else if let tab = tool, tab.tool == .chat {
            // Keyed by tab: each Chat tab shows its own chat.
            PaneChatView(tab: tab, workspace: model).id(tab.id)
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
        .background(Theme.paneBackground, ignoresSafeAreaEdges: [])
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

/// What the build title drops: the worktree in its IDE, Run, and a menu each for the scheme and the
/// run destination. Run turns into Stop while a build holds the terminal, as Xcode's does, so one
/// place both starts and stops it.
private struct SessionWorkspaceBuildMenu: View {
    let model: SessionWorkspaceViewModel
    let showLog: () -> Void

    var body: some View {
        let running = model.build?.running == true
        // Started, or still finding its lists.
        let starting = model.build?.starting == true || model.build?.preparing == true
        Group {
            if let title = model.editorLabel {
                Button(action: model.openEditor) {
                    Label { Text(title) } icon: {
                        if let icon = InstalledAppIcon.menuImage(forEditor: model.editorID) { Image(nsImage: icon) }
                        else { Image(systemName: "hammer") }
                    }
                }
                .disabled(!model.canOpenExternal)
                .accessibilityIdentifier("build-open-editor")
            }
            if running {
                Button(String(localized: "Stop"), systemImage: "stop.fill") { Task { await model.stopBuild() } }
                    .accessibilityIdentifier("build-stop")
            } else {
                Button(String(localized: "Run \(model.runScheme)"), systemImage: "play.fill", action: model.run)
                    .disabled(starting || !model.canRun)
                    .accessibilityIdentifier("build-run")
            }
            // A build never takes a pane, so this is the way to its log, where a failure is read: there once a build
            // has made one. Not while one is starting: the viewer and the build would both find no shell and each create one.
            if model.buildTerminal != nil {
                Button(String(localized: "Show Build Log"), systemImage: "text.alignleft", action: showLog)
                    .disabled(model.build?.starting == true)
                    .accessibilityIdentifier("build-log")
            }
            Divider()
            Group {
                Menu(String(localized: "Scheme"), systemImage: "square.stack.3d.up") {
                    SessionWorkspaceSchemeMenu(model: model)
                }
                .accessibilityIdentifier("build-scheme")
                Menu(String(localized: "Run Destination"), systemImage: "iphone") {
                    SessionWorkspaceRunDestinationMenu(model: model)
                }
                .accessibilityIdentifier("build-destination")
            }
            .disabled(!model.canRun || starting || running)
            Divider()
            SessionWorkspaceNameMenu(model: model)
        }
        // macOS 27 leaves a menu's icons out unless they are asked for.
        .labelStyle(.titleAndIcon)
    }
}

/// The session itself, as its sidebar row's menu has it: Pin, Rename, and Auto Rename, which has the agent name it.
private struct SessionWorkspaceNameMenu: View {
    let model: SessionWorkspaceViewModel

    var body: some View {
        Button(model.pinned ? String(localized: "Unpin") : String(localized: "Pin"),
               systemImage: model.pinned ? "pin.slash" : "pin", action: model.togglePin)
            .accessibilityIdentifier("session-pin")
        Button(String(localized: "Rename…"), systemImage: "pencil") {
            guard let id = model.session?.id else { return }
            SessionRenamePrompt.show(name: model.title, over: NSApp.mainWindow,
                                     suggest: { try await model.suggestName(id) }) { model.rename(id, to: $0) }
        }
        .accessibilityIdentifier("session-rename")
        Button(String(localized: "Auto Rename"), systemImage: "sparkles") { Task { await model.autoRename() } }
            .disabled(model.naming)
            .accessibilityIdentifier("session-auto-rename")
    }
}

/// The schemes, a check on the chosen one. A pick is saved at once; there is nothing to confirm.
private struct SessionWorkspaceSchemeMenu: View {
    let model: SessionWorkspaceViewModel

    var body: some View {
        if let build = model.build, !build.schemes.isEmpty {
            Picker(String(localized: "Scheme"), selection: Binding(get: { build.scheme }, set: model.chooseScheme)) {
                ForEach(build.schemes, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
        } else {
            SessionWorkspaceRunListsStatus(model: model)
        }
    }
}

/// The chosen scheme's destinations, a check on the chosen one. A pick is saved at once.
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
            // Apart, as Xcode lists them: a device and its namesake simulator read alike.
            destinations(String(localized: "Devices"), build.hardware)
            destinations(String(localized: "Simulators"), build.simulatorsOnly)
        }
        SessionWorkspaceRunListsStatus(model: model)
    }
}

/// How the lists of schemes and destinations stand, and Refresh, which reads both again.
private struct SessionWorkspaceRunListsStatus: View {
    let model: SessionWorkspaceViewModel

    var body: some View {
        if let build = model.build {
            if let error = build.error { Text(error) }
            // Run's own error says this already.
            else if build.destinationUnavailable {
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

/// A buildable session's title: its project's name and its own, a button that drops its build menu. Beside it, what its IDE or its last Run has to say.
struct SessionWorkspaceBuildTitle: View {
    let model: SessionWorkspaceViewModel
    @State private var showsLog = false

    var body: some View {
        HStack(spacing: 8) {
            TitleMenu {
                SessionWorkspaceBuildMenu(model: model) { showsLog = true }
            } label: {
                HStack(spacing: 6) {
                    if let project = model.projectName { TitleProject(name: project) }
                    TitleCap(width: PageTitle<EmptyView>.maxWidth) {
                        Text(model.title).font(.windowTitle).lineLimit(1).truncationMode(.tail)
                    }
                    .layoutPriority(1)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            .help(model.projectName.map { "\($0) / \(model.title)" } ?? model.title)
            .accessibilityIdentifier("build-menu")
            .task(id: model.canRun) { model.prepareRun() }
            .popover(isPresented: $showsLog, arrowEdge: .bottom) {
                if let build = model.buildTerminal {
                    TerminalPane(session: build).id(build.id)
                        .frame(width: BuildLog.size.width, height: BuildLog.size.height)
                }
            }
            // Short of room, what is beside the name gives way first.
            .layoutPriority(1)
            status
        }
        // Where every screen's title starts.
        .padding(.leading, PageTitle<EmptyView>.leadingInset)
    }

    /// Why Run is slow or did not start, and how Auto Rename goes: nothing else shows it.
    @ViewBuilder private var status: some View {
        if model.naming {
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(String(localized: "Asking the agent for a name…"))
                    .font(.subheadline).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
        } else if let error = model.namingError {
            failure(error)
        } else if model.warmup.running || model.warmup.failed {
            TitleCap(width: 280) { SessionWorkspaceWarmupLine(state: model.warmup) }
                .help(SessionWorkspaceWarmupLine.help(model.warmup))
        } else if let error = model.build?.error, model.build?.quietError == false {
            // The title's menu is where another scheme or destination is picked.
            failure(error)
        }
    }

    private func failure(_ error: String) -> some View {
        TitleCap(width: 280) {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline).foregroundStyle(Theme.danger)
                .lineLimit(1).truncationMode(.tail)
        }
        .help(error)
    }
}

/// As wide as its content up to `width`. A frame's `maxWidth` takes the whole of it once offered,
/// which leaves a gap after a short line.
struct TitleCap: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? .infinity, width), height: proposal.height)
    }
}

/// The worktree's IDE preparation, beside the session title. A fresh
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
