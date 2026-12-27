import Foundation

/// A diff read by the shared view's library, on whatever thread asks, for a `DiffPage` to show.
final class DiffReading: @unchecked Sendable {
    private typealias Read = @convention(c) (UnsafePointer<UInt8>?, Int) -> UnsafeMutableRawPointer?
    private typealias Free = @convention(c) (UnsafeMutableRawPointer) -> Void
    private var pointer: UnsafeMutableRawPointer?
    private let free: Free

    /// Nil when it is no snapshot, or without the library.
    init?(_ snapshot: Data) {
        guard let library = ChatLibrary.shared, let read = library.symbol("diff_read"), let free = library.symbol("diff_free") else { return nil }
        self.free = unsafeBitCast(free, to: Free.self)
        pointer = snapshot.withUnsafeBytes { unsafeBitCast(read, to: Read.self)($0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count) }
        if pointer == nil { return nil }
    }
    deinit { if let pointer { free(pointer) } }
    /// What shows it has it from then on.
    fileprivate func take() -> UnsafeMutableRawPointer? { defer { pointer = nil }; return pointer }
}

/// The changes as the shared view draws them (`crates/cascade-chat-view/src/diff.rs`). `DiffViewModel` has it.
@MainActor final class DiffPage: SharedView {
    /// What the reader did, or what it shows now: `files`, `open` or `discard`.
    var tell: ([String: Any]) -> Void = { _ in }
    private var waiting: DiffReading?
    private var font = CodeFont(size: 12)

    init() { super.init { library, dark, surface in library.diffOpen(dark, surface) } }

    override func opened() { if let waiting { self.waiting = nil; show(waiting) } }

    override func told(_ what: UInt8, _ said: String) {
        guard what == 5, let body = try? JSONSerialization.jsonObject(with: Data(said.utf8)) as? [String: Any] else { return }
        tell(body)
    }

    func show(_ reading: DiffReading) {
        guard view != nil else { waiting = reading; return }
        if let diff = reading.take() { library?.diffShow(id, diff) }
        shown()
    }

    func setFont(_ font: CodeFont) {
        self.font = font
        paint()
    }
    override func paint() {
        guard view != nil else { return }
        var family = font.family
        family.withUTF8 { library?.diffLook(id, dark, surface, Float(font.size), $0.baseAddress, $0.count) }
    }

    /// Goes to a file by its place in the diff, or among the untracked ones.
    func reveal(untracked: Bool, index: Int) { if view != nil { library?.diffReveal(id, untracked, UInt32(index)) } }

    override func close() {
        super.close()
        waiting = nil
        tell = { _ in }
    }
}
