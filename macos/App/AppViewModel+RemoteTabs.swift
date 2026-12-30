import Foundation
import WebKit

/// A session's panel here, worked from a paired Mac: its tabs opened, closed and sent to an address, as that Mac's own
/// panel does with its own (`RemoteSessionPane`). What is typed in one goes with its pictures (`BrowserViewport`).
extension AppViewModel {
    /// What a paired Mac may open in a session's panel, by `WorkspaceTool`'s names and `page`. The file tree and a new
    /// chat are left out: there they could be looked at and nothing more.
    func tabKinds(for session: WorkspaceSession) -> [String] {
        guard !session.worktree.isEmpty else { return ["page"] }
        let tools: [WorkspaceTool] = projects.first { $0.id == session.projectId }?.ide == "xcode" ? [.simulator] : []
        return [WorkspaceTool.changes.rawValue, "page", WorkspaceTool.terminal.rawValue] + tools.map(\.rawValue)
    }

    func changeRemoteTab(_ op: String, task: String, args: JSONValue) async throws -> JSONValue? {
        guard let session = sessions.first(where: { $0.id == task }), !isRemoving(task) else {
            throw BackendError.operation(String(localized: "Task unavailable."))
        }
        let id = "task:\(task)"
        let context = viewer.contexts[id] ?? viewer.restore(id: id, url: session.url, title: session.title)
        switch op {
        case "open-tab":
            guard let kind = args["kind"]?.string, tabKinds(for: session).contains(kind) else { break }
            let tab = try await openRemoteTab(kind, address: args["address"]?.string, for: session, in: context)
            return try .from(BrowserViewport.named(tab, in: context))
        case "close-tab":
            guard let asked = args["tab"]?.string else { break }
            // Closed meanwhile is what was asked for.
            guard let tab = context.tab(asked) else { return nil }
            if case .file(let file) = tab {
                // Asked here, whether to save would wait for someone at this Mac.
                guard !file.dirty else {
                    throw BackendError.operation(String(localized: "“\(tab.title)” has unsaved changes. Save or close it on that Mac."))
                }
                context.closeByHand(tab)
                // A file closes once its editor was asked, too.
                for _ in 0..<40 where context.tab(asked) != nil { try await Task.sleep(for: .milliseconds(50)) }
                guard context.tab(asked) == nil else {
                    throw BackendError.operation(String(localized: "“\(tab.title)” could not be closed. Close it on that Mac."))
                }
            } else { context.closeByHand(tab) }
            return nil
        case "go-tab":
            guard let asked = args["tab"]?.string, case .page(let page)? = context.tab(asked), let web = page.webView else {
                throw BackendError.operation(String(localized: "That page is no longer open."))
            }
            switch args["to"]?.string {
            // Never to the start page, as Back goes to here: that is no tab a paired Mac is shown.
            case "back": if web.canGoBack { web.goBack() }
            case "forward": if web.canGoForward { web.goForward() }
            case "reload": page.reload()
            case "stop": page.stop()
            case "address": try page.navigate(Self.remoteAddress(args["address"]?.string).absoluteString)
            default: throw BackendError.operation(String(localized: "This Mac's Cascade cannot do that."))
            }
            return nil
        default: break
        }
        throw BackendError.operation(String(localized: "This Mac's Cascade cannot do that."))
    }

    /// What was typed for an address, read as this Mac's own address field reads it: an address, else a search.
    static func remoteAddress(_ typed: String?) throws -> URL {
        guard let typed, typed.utf8.count <= 8192, let url = webAddress(typed) ?? BrowserControlsViewModel.searchURL(for: typed) else {
            throw BackendError.operation(String(localized: "Enter a web address, like example.com."))
        }
        return url
    }

    private func openRemoteTab(_ kind: String, address: String?, for session: WorkspaceSession, in context: WorkspaceContext) async throws -> WorkspaceTab {
        guard let tool = WorkspaceTool(rawValue: kind) else {
            let url = try Self.remoteAddress(address)
            // It takes the place of a New Tab, as a page typed into one does.
            let blank = context.replaceableBlank
            guard let page = context.open(url.absoluteString) else { throw BackendError.operation(context.error ?? String(localized: "Enter a web address, like example.com.")) }
            if let blank { context.inPlace { context.close(blank) } }
            return .page(page)
        }
        if tool == .changes { prepareChanges(for: session, context: context) }
        if tool == .simulator { simulatorModel(for: session, context: context)?.choose() }
        // The kind's empty tab is the one it opens in.
        if let empty = context.tabs.first(where: { if case .tool(let made) = $0 { made.tool == tool && context.isBlank($0) } else { false } }) {
            context.select(empty)
        } else { context.openTool(tool, replacingBlank: true, another: true) }
        guard let tab = context.activeID.flatMap(context.tab), case .tool(let made) = tab, made.tool == tool else {
            throw BackendError.operation(String(localized: "The tab could not be opened."))
        }
        if tool == .terminal {
            // Its shell starts once the paired Mac looks at it; with none there is no tab to look at.
            await prepareWorkspaceShell(made, in: context)
            guard workspaceShell(made, in: context) != nil else {
                context.close(tab)
                throw BackendError.operation(String(localized: "The terminal could not be opened."))
            }
        }
        return tab
    }
}
