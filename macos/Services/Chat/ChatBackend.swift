import AppKit
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Which chat it is and the folder it works in, which the files it names are looked for in.
struct ChatPageContext: Equatable, Sendable {
    var threadId: String
    var projectId: String
    var cwd: String
    var projectName: String
    /// Nothing can be written to it: a subagent's thread, a paired Mac's chat.
    var readOnly = false
    /// It is a paired Mac's.
    var remote = false
}

/// Where a chat of our own is read from and what is done in it goes to: the chat backend (`ChatServiceBackend`), or a test's.
protocol ChatPageBackend: Sendable {
    func call(_ method: String, params: JSONValue) async throws -> JSONValue
    /// `ServerProviderStatus[]`.
    func providers() async throws -> JSONValue
    /// `{snapshotSequence, thread}`, or null for a thread the backend does not have.
    func snapshot(threadID: String) async throws -> JSONValue
    /// The same of a part of it, with `from`, `earlier` and `earlierSaid`, what the person said before it.
    func snapshot(threadID: String, part: ChatPart) async throws -> JSONValue
}

extension ChatPageBackend {
    func snapshot(threadID: String, part: ChatPart) async throws -> JSONValue { try await snapshot(threadID: threadID) }
}

/// A live chat: everything to the chat backend, as it is. The service is looked up for each call,
/// so a chat outlives a reconnect without being rebuilt.
struct ChatServiceBackend: ChatPageBackend {
    let service: @Sendable @MainActor () -> (any ChatServing)?

    private func resolve() async throws -> any ChatServing {
        guard let service = await service() else { throw ChatRPCError(message: String(localized: "Not connected to the backend.")) }
        return service
    }
    func call(_ method: String, params: JSONValue) async throws -> JSONValue {
        try await resolve().rpc(method, params: params)
    }
    func providers() async throws -> JSONValue { try await resolve().providerStatuses() }
    func snapshot(threadID: String) async throws -> JSONValue {
        try await resolve().rpc("orchestration.getThreadDetailSnapshot", params: ["threadId": .string(threadID)])
    }
    func snapshot(threadID: String, part: ChatPart) async throws -> JSONValue {
        try await resolve().rpc("orchestration.getThreadDetailSnapshot", params: [
            "threadId": .string(threadID), "last": .number(Double(part.last)), "from": part.from.map(JSONValue.string) ?? .null,
            "lines": part.lines.map { .number(Double($0)) } ?? .null])
    }
}

/// What a chat asks of the app, for whoever shows it.
enum ChatPageEvent: Equatable {
    case openLink(URL)
    case openFile(path: String, line: Int?)
    /// Another chat to show: a fork made here.
    case openThread(String)
}

/// One size for every chat, kept across launches, as the terminal font is: a session's conversation, a Chat tab and a chat of
/// its own alike. ⌘+ / ⌘− step it, ⌘0 goes back to actual size, and every open chat follows at once.
/// The conversation alone: the message box, and what is asked in its place, keep their size.
@MainActor enum ChatPageZoom {
    private static let key = "workspace.chatZoom"
    @MainActor @Observable fileprivate final class Size {
        var value = CGFloat(UserDefaults.standard.object(forKey: ChatPageZoom.key) as? Double ?? 1)
    }
    private static let size = Size()
    /// Read by the views that follow it.
    static var current: CGFloat { size.value }

    static func step(_ delta: Double?) {
        let zoom = delta.map { min(3, max(0.5, current + $0)) } ?? 1
        UserDefaults.standard.set(Double(zoom), forKey: key)
        size.value = zoom
    }

    /// The key window's keyboard is in a chat: its conversation or its message box. New Task's box and a new chat's are no chat's.
    static var focused: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder as? NSView else { return false }
        if let field = responder as? ComposerTextView { return field.composer is ChatPageComposerField.Coordinator }
        return sequence(first: responder, next: \.superview).contains { ($0 as? ChatSurfaceHost)?.transcript is ChatTranscript }
    }
}

/// What is picked, dropped or pasted into a message: the paths it mentions, and the images it attaches.
struct ChatPageFiles: Sendable, Equatable {
    struct Image: Sendable, Equatable {
        var name: String
        var mimeType: String
        var data: Data
    }
    var paths: [String] = []
    var images: [Image] = []

    var isEmpty: Bool { paths.isEmpty && images.isEmpty }

}

/// How Finder files split, the same for the open panel, a drop and a paste: a regular file whose
/// type is an image the agents take (`ChatImageTypes.sent`) is an image; any other file (RAW, SVG,
/// HEIC included), every folder, and an image too large to import go to the agent by path. Each
/// file is looked at once, on disk, links resolved, so a folder or a link to one named `x.png` is
/// never taken for an image.
enum ChatPagePick {
    /// Synara's `PROVIDER_SEND_TURN_MAX_IMAGE_IMPORT_BYTES`: the largest image it will prepare.
    static let maxImageBytes = 32 * 1024 * 1024
    /// Synara's `PROVIDER_SEND_TURN_MAX_ATTACHMENTS`, the images one message carries.
    static let maxImages = 20
    /// The image bytes one drop or paste reads: images past it go by their path rather than filling the memory.
    static let maxPushedBytes = 64 * 1024 * 1024

    /// The MIME type `url` is attached as, or nil when it goes by its path.
    static func imageType(of url: URL) -> String? {
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= maxImageBytes,
              let type = (values.contentType ?? UTType(filenameExtension: resolved.pathExtension))?.preferredMIMEType?.lowercased(),
              ChatImageTypes.sent.contains(type) else { return nil }
        return type
    }

    /// What a drop or paste of `urls` adds. Reads the images, so it is run off the main actor. Past
    /// one more image than a message carries none is read: the box refuses what is over the limit,
    /// and says so, from the first one over it. An image that cannot be read goes by its path.
    static func read(_ urls: [URL]) -> ChatPageFiles {
        var files = ChatPageFiles()
        var pushed = 0
        for url in urls {
            guard let type = imageType(of: url) else { files.paths.append(url.path); continue }
            guard files.images.count <= maxImages else { continue }
            guard let data = try? Data(contentsOf: url.resolvingSymlinksInPath(), options: .mappedIfSafe),
                  data.count <= maxImageBytes, pushed + data.count <= maxPushedBytes else { files.paths.append(url.path); continue }
            pushed += data.count
            files.images.append(.init(name: url.lastPathComponent, mimeType: type, data: data))
        }
        return files
    }

    /// The Finder files a pasteboard carries.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}
