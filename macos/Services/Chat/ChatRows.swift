import Foundation

/// A message on its way, which the conversation does not have yet.
struct SentMessage: Codable, Equatable, Identifiable {
    var id = UUID()
    let text: String
    /// How often the chat had the same words before, where that is known: 0 for its first message.
    var had: Int?
    /// The names of the files that go with it.
    var files: [String]?
}

/// The part of a conversation that is read, by the Mac app and the iPhone's alike, which is shown from its end: the last so many of the person's messages with what came
/// of them, or so many before `from`, the message the part read last starts at. Its answer says `from`, and whether there is more
/// before it (`earlier`); a backend that knows of no parts answers with all of it.
struct ChatPart: Equatable, Sendable {
    var last: Int
    var from: String?
    /// Further back than that until there are so many lines, or a window opened on a few short messages would fill a moment later.
    var lines: Int?

    /// The first read, about two windows of it: the less it is, the sooner it shows.
    static let first = ChatPart(last: 2, lines: 100)
    /// The next read of one that has the part from `from` on: more of it once the reader nears its top.
    static func next(from: String?, older: Bool) -> ChatPart { from == nil ? first : ChatPart(last: older ? 10 : 0, from: from) }
    /// As a read's query has it.
    var query: [String: String] {
        var query = ["last": String(last)]
        query["from"] = from
        query["lines"] = lines.map(String.init)
        return query
    }
}

/// Chats as the rows the chat view draws, made by that view's own code (`crates/cascade-chat-view/src/output.rs`) off the
/// main thread. It keeps the last few, with what the reader opened in each, so going back to one shows it at once.
actor ChatRows {
    static let shared = ChatRows()

    /// Rows for the view, which takes them once.
    final class Rows: @unchecked Sendable {
        private var items: UnsafeMutableRawPointer?
        private let free: ChatLibrary.Free
        fileprivate init(_ items: UnsafeMutableRawPointer, free: @escaping ChatLibrary.Free) { self.items = items; self.free = free }
        func take() -> UnsafeMutableRawPointer? { defer { items = nil }; return items }
        deinit { if let items { free(items) } }
    }

    private final class Thread {
        let pointer: UnsafeMutableRawPointer
        let library: ChatLibrary
        var revision: String?
        var sending = false
        init(_ library: ChatLibrary) { self.library = library; pointer = library.new() }
        deinit { library.free(pointer) }
    }

    #if os(macOS)
    /// The chats the app keeps (`AppCoordinator.mostChats`), with room for the sessions' beside them: one let go of comes back
    /// with what was opened in it closed.
    static let kept = 24
    #else
    static let kept = 8
    #endif
    private var threads: [(id: String, thread: Thread)] = []

    /// The rows of the thread snapshot `json`; nil when it cannot be read.
    func load(_ json: String, revision: String, of id: String, sending: [SentMessage] = []) -> Rows? {
        guard let library = ChatLibrary.shared else { return nil }
        let thread: Thread
        if let at = threads.firstIndex(where: { $0.id == id }) {
            threads.append(threads.remove(at: at))
            thread = threads[threads.count - 1].thread
        } else {
            thread = Thread(library)
            threads.append((id, thread))
            // One with a message on its way knows what it had before that.
            if threads.count > Self.kept, let old = threads.dropLast().firstIndex(where: { !$0.thread.sending }) { threads.remove(at: old) }
        }
        // Told before what is new is read: a message is there once the thread has it once more than it had.
        let first = thread.revision == nil
        if !first { tell(sending, to: thread) }
        if thread.revision != revision {
            var json = json
            guard json.withUTF8({ library.read(thread.pointer, $0.baseAddress, $0.count) }) else {
                threads.removeAll { $0.id == id }
                return nil
            }
            thread.revision = revision
        }
        if first { tell(sending, to: thread) }
        return rows(of: thread)
    }

    /// The rows once the one of `key` is opened, or closed.
    func toggle(_ key: String, of id: String) -> Rows? {
        guard let thread = threads.last(where: { $0.id == id })?.thread else { return nil }
        var key = key
        key.withUTF8 { thread.library.toggle(thread.pointer, $0.baseAddress, $0.count) }
        return rows(of: thread)
    }

    /// A chat that is gone.
    func forget(_ id: String) { threads.removeAll { $0.id == id } }

    private func tell(_ sending: [SentMessage], to thread: Thread) {
        thread.sending = !sending.isEmpty
        guard let json = try? JSONEncoder().encode(sending) else { return }
        json.withUnsafeBytes { thread.library.sending(thread.pointer, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    private func rows(of thread: Thread) -> Rows? {
        let items = thread.library.items(thread.pointer) { at, room, size in
            let time = Date(timeIntervalSince1970: at / 1000).formatted(date: .omitted, time: .shortened)
            guard let room, time.utf8.count <= size else { return 0 }
            for (i, byte) in time.utf8.enumerated() { room[i] = byte }
            return time.utf8.count
        }
        return items.map { Rows($0, free: thread.library.freeItems) }
    }
}

/// The chat view's library (the iPhone app's is a framework), loaded when a chat is first shown or, on the Mac, behind the launch, and those of its functions that any
/// thread may call (`crates/cascade-chat-view/src/thread.rs`).
final class ChatLibrary: @unchecked Sendable {
    static let shared = ChatLibrary()

    typealias Pointer = UnsafeMutableRawPointer
    typealias Bytes = UnsafePointer<UInt8>
    typealias Free = @convention(c) (Pointer) -> Void
    private let handle: Pointer
    let new: @convention(c) () -> Pointer
    let free: Free
    let read: @convention(c) (Pointer, Bytes?, Int) -> Bool
    let sending: @convention(c) (Pointer, Bytes?, Int) -> Void
    let toggle: @convention(c) (Pointer, Bytes?, Int) -> Void
    let items: @convention(c) (Pointer, @convention(c) (Double, UnsafeMutablePointer<UInt8>?, Int) -> Int) -> Pointer?
    let freeItems: Free

    private init?() {
        guard let handle = Self.path.flatMap({ dlopen($0, RTLD_NOW) }) else { return nil }
        func function<T>(_ name: String, _: T.Type = T.self) -> T? { dlsym(handle, "chat_" + name).map { unsafeBitCast($0, to: T.self) } }
        guard let new: @convention(c) () -> Pointer = function("thread_new"), let free: Free = function("thread_free"),
              let read: @convention(c) (Pointer, Bytes?, Int) -> Bool = function("thread_read"),
              let sending: @convention(c) (Pointer, Bytes?, Int) -> Void = function("thread_sending"),
              let toggle: @convention(c) (Pointer, Bytes?, Int) -> Void = function("thread_toggle"),
              let items: @convention(c) (Pointer, @convention(c) (Double, UnsafeMutablePointer<UInt8>?, Int) -> Int) -> Pointer? = function("thread_items"),
              let freeItems: Free = function("items_free") else { return nil }
        self.handle = handle
        self.new = new; self.free = free; self.read = read; self.sending = sending; self.toggle = toggle
        self.items = items; self.freeItems = freeItems
    }

    #if os(iOS)
    static let path = Bundle.main.privateFrameworksPath.map { $0 + "/CascadeChatView.framework/CascadeChatView" }
    private static let prefix = "gpui_chat_"
    #else
    /// The app's; a test has the built app's.
    nonisolated(unsafe) static var path = Bundle.main.privateFrameworksPath.map { $0 + "/libCascadeChatView.dylib" }
    private static let prefix = "cascade_chat_"
    #endif
    /// One of the platform's own functions, which are the main thread's.
    func symbol(_ name: String) -> Pointer? { dlsym(handle, Self.prefix + name) }
}
