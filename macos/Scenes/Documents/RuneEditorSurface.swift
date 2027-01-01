import AppKit

/// The file editor behind the `EditorSurface` contract: Rune's code editor in the shared view (`EditorPage`), with AppKit's own
/// find bar over it.
@MainActor final class RuneEditorSurface: EditorSurface {
    var changed: (Bool) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }
    var counted: (Int) -> Void = { _ in }
    var asked: (EditorChange) -> Void = { _ in }
    var view: NSView? { frame }

    private var frame: EditorFrame?
    private var page: EditorPage? { frame?.page }
    private var font = CodeFont(size: 12)
    private var style = EditorStyle()

    func load(_ value: FileDocumentSnapshot, path: String) async throws {
        let page = EditorPage(text: value.content, path: path, readOnly: value.readOnly)
        guard page.view != nil else { throw Self.gone }
        page.font = font
        page.style = style
        page.changed = { [weak self, weak page] in if let page { self?.changed(page.dirty) } }
        page.counted = { [weak self] in self?.counted($0) }
        page.asked = { [weak self] in self?.asked($0) }
        frame = EditorFrame(page: page)
    }
    private static var gone: Error { BackendError.operation(String(localized: "The editor is no longer available.")) }

    func snapshot(freeze: Bool) async throws -> EditorBuffer {
        guard let page else { throw Self.gone }
        if freeze { page.freeze(true) }
        let text = page.submit()
        return EditorBuffer(content: text, version: page.version, dirty: page.dirty)
    }
    func acknowledge(version: Int) async throws -> Bool { page?.saved(version: version) ?? false }
    func unfreeze() async throws { page?.freeze(false) }

    func setAppearance(_ value: AppAppearance) {
        frame?.appearance = switch value {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }
    func setFont(_ value: CodeFont) { font = value; page?.font = value }
    func setStyle(_ value: EditorStyle) { style = value; page?.style = value }
    func focus(line: Int, column: Int) {
        page?.go(line: line, column: column)
        frame?.takeKeyboard()
    }
    func find() { frame?.find(.showFindInterface) }
    func compare(patch: String, untracked: Bool) { page?.compare(patch: patch, untracked: untracked) }
    func step(forward: Bool) { page?.step(forward: forward) }
    func revert(_ change: EditorChange) -> Bool { page?.revert(change) ?? false }

    func dispose() {
        page?.close()
        frame?.removeFromSuperview()
        frame = nil
        changed = { _ in }
        failed = { _ in }
        counted = { _ in }
        asked = { _ in }
    }
}

/// The text, and AppKit's find bar over it while something is looked for.
final class EditorFrame: NSView, @MainActor NSTextFinderBarContainer {
    let page: EditorPage
    private let host = ChatSurfaceHost()
    private let finder = NSTextFinder()
    private let client: EditorFinderClient
    private var matches: NSKeyValueObservation?

    init(page: EditorPage) {
        self.page = page
        client = EditorFinderClient(page: page)
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(host)
        host.show(page)
        finder.client = client
        finder.findBarContainer = self
        finder.isIncrementalSearchingEnabled = true
        finder.incrementalSearchingShouldDimContentView = false
        page.textMoved = { [weak self] in self?.finder.noteClientStringWillChange() }
        page.cancelled = { [weak self] in if self?.isFindBarVisible == true { self?.find(.hideFindInterface) } }
        matches = finder.observe(\.incrementalMatchRanges) { [weak self] _, _ in
            DispatchQueue.main.async { self?.markMatches() }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func takeKeyboard() { if let view = page.view { window?.makeFirstResponder(view) } }
    func find(_ action: NSTextFinder.Action) { if finder.validateAction(action) { finder.performAction(action) } }
    private func markMatches() { page.mark(isFindBarVisible ? finder.incrementalMatchRanges.map(\.rangeValue) : []) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if let focus = window?.firstResponder as? NSView, focus.isDescendant(of: self) {
            let action: NSTextFinder.Action? = switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
            case ("g", .command): .nextMatch
            case ("g", [.command, .shift]): .previousMatch
            case ("e", .command): .setSearchString
            case ("f", [.command, .option]): .showReplaceInterface
            default: nil
            }
            if let action { find(action); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    // The find bar
    var findBarView: NSView? {
        didSet {
            guard findBarView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if isFindBarVisible { findBarView.map(addSubview) }
            needsLayout = true
        }
    }
    var isFindBarVisible = false {
        didSet {
            guard isFindBarVisible != oldValue else { return }
            if isFindBarVisible { findBarView.map(addSubview) } else {
                findBarView?.removeFromSuperview()
                page.mark([])
                takeKeyboard()
            }
            needsLayout = true
        }
    }
    func findBarViewDidChangeHeight() { needsLayout = true }
    func contentView() -> NSView? { host }

    override func layout() {
        super.layout()
        let bar = isFindBarVisible ? findBarView?.frame.height ?? 0 : 0
        findBarView?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bar)
        host.frame = NSRect(x: 0, y: bar, width: bounds.width, height: max(0, bounds.height - bar))
    }
}

/// What the find bar reads and replaces.
@MainActor final class EditorFinderClient: NSObject, @MainActor NSTextFinderClient {
    private weak var page: EditorPage?
    init(page: EditorPage) { self.page = page }

    var string: String { page?.text ?? "" }
    var isSelectable: Bool { true }
    var allowsMultipleSelection: Bool { false }
    var isEditable: Bool { page?.writable == true }
    var firstSelectedRange: NSRange { page?.selection ?? NSRange(location: 0, length: 0) }
    var selectedRanges: [NSValue] {
        get { [NSValue(range: firstSelectedRange)] }
        set { if let range = newValue.first?.rangeValue { page?.selection = range } }
    }
    func scrollRangeToVisible(_ range: NSRange) { page?.reveal(range) }
    /// Replace All is one step to undo, so it is done here, whole, and the finder is told to do nothing more.
    func shouldReplaceCharacters(inRanges ranges: [NSValue], with strings: [String]) -> Bool {
        guard isEditable else { return false }
        guard ranges.count > 1, let text = strings.first else { return true }
        let texts = strings.count == ranges.count ? strings : Array(repeating: text, count: ranges.count)
        let parts = zip(ranges.map(\.rangeValue), texts).sorted { $0.0.location < $1.0.location }
        page?.replace(parts.map(\.0), with: parts.map(\.1))
        return false
    }
    func replaceCharacters(in range: NSRange, with string: String) { page?.replace([range], with: [string]) }
    func contentView(at index: Int, effectiveCharacterRange range: NSRangePointer) -> NSView {
        range.pointee = NSRange(location: 0, length: string.utf16.count)
        return page?.view ?? NSView()
    }
    func rects(forCharacterRange range: NSRange) -> [NSValue]? { page?.place(of: range).map { [NSValue(rect: $0)] } }
    var visibleCharacterRanges: [NSValue] { [NSValue(range: NSRange(location: 0, length: string.utf16.count))] }
}
