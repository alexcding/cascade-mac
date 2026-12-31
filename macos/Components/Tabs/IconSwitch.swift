import AppKit

/// A switch of icons, the toolbar's Terminal / Chat and the pane's kinds: the system's own tabs from macOS 27 on, a segmented control, and
/// `PillBar` before it. How they are
/// drawn is the system's: in an inspector column, as the pane is, and in a toolbar the whole control is Liquid Glass with a flat grey choice;
/// on a plain page it is grey with the choice under glass. No style, size, appearance or background of ours changes which (macOS 27.3).
final class IconSwitch: NSView {
    var select: (String) -> Void = { _ in }
    /// Whether it is the system's: in a toolbar, one that has its glass from the item it is in.
    static var isSystems: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return true }
        #endif
        return false
    }
    private let tabs: SystemTabs?
    private let pill: PillBar?
    private let name: String

    init(label: String, identifier: String) {
        name = identifier
        tabs = SystemTabs(label: label, identifier: identifier)
        pill = tabs == nil ? PillBar(label: label, identifier: identifier, glass: true) : nil
        super.init(frame: .zero)
        tabs?.select = { [weak self] in self?.select($0) }
        pill?.select = { [weak self] in self?.select($0) }
        for part in [tabs, pill].compactMap(\.self) as [NSView] { addSubview(part) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ segments: [PillBar.Segment], selection: String, of owner: AnyHashable? = nil) {
        tabs?.show(segments, selection: selection)
        pill?.show(segments, selection: selection, of: owner)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
    override var intrinsicContentSize: NSSize { tabs?.whole ?? pill?.intrinsicContentSize ?? .zero }
    /// Where segment `id` is drawn, in the window's coordinates: the chat's quick menu hangs under the toolbar's Chat.
    func frameInWindow(of id: String) -> NSRect? {
        if let tabs { return tabs.frame(of: id).map { tabs.convert($0, to: nil) } }
        func named(_ view: NSView) -> NSView? {
            view.accessibilityIdentifier() == "\(name)-\(id)" ? view : view.subviews.lazy.compactMap(named).first
        }
        return pill.flatMap(named).map { $0.convert($0.bounds, to: nil) }
    }
    override func layout() {
        super.layout()
        tabs?.fit(bounds)
        pill?.frame = bounds
    }
}

/// The system's segmented control in its tabs role. To VoiceOver each segment is a tab, named `<identifier>-<its id>`.
private final class SystemTabs: NSSegmentedControl {
    var select: (String) -> Void = { _ in }
    /// Its size with room for every segment at its full width.
    private(set) var whole = NSSize.zero
    private let name: String
    private var segments: [PillBar.Segment] = []
    private var selection = ""
    /// As wide as `PillBar`'s icons are.
    private static let side: CGFloat = 43
    private var width: CGFloat = 0

    /// Nil where the system has no such role.
    init?(label: String, identifier: String) {
        name = identifier
        super.init(frame: .zero)
        #if compiler(>=6.4)
        guard #available(macOS 27, *) else { return nil }
        role = .tabs
        #else
        return nil
        #endif
        trackingMode = .selectOne
        controlSize = .extraLarge
        target = self
        action = #selector(picked)
        setAccessibilityLabel(label)
        setAccessibilityIdentifier(identifier)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ segments: [PillBar.Segment], selection: String) {
        if segments != self.segments {
            self.segments = segments
            segmentCount = segments.count
            for (index, segment) in segments.enumerated() {
                setImage(segment.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: segment.title) }?
                    .withSymbolConfiguration(.init(pointSize: 16, weight: .regular, scale: .medium)), forSegment: index)
                setToolTip(segment.title, forSegment: index)
            }
            widen(to: Self.side)
            whole = fittingSize
            for case let (part as any NSAccessibilityProtocol, segment) in zip(cell?.accessibilityChildren() ?? [], segments) {
                part.setAccessibilityIdentifier("\(name)-\(segment.id)")
            }
        }
        self.selection = selection
        mark()
    }
    /// Where a segment is, the segments standing together in the middle of the control.
    func frame(of id: String) -> NSRect? {
        guard let index = segments.firstIndex(where: { $0.id == id }), index < segmentCount else { return nil }
        let widths = (0..<segmentCount).map { width(forSegment: $0) }
        let x = (bounds.width - widths.reduce(0, +)) / 2 + widths[..<index].reduce(0, +)
        return NSRect(x: x, y: 0, width: widths[index], height: bounds.height)
    }
    /// Short of room, the segments share what there is.
    func fit(_ bounds: NSRect) {
        let count = CGFloat(max(1, segmentCount))
        widen(to: min(Self.side, max(0, Self.side - (whole.width - bounds.width) / count)))
        frame = bounds
    }
    private func widen(to width: CGFloat) {
        guard width != self.width || (0..<segmentCount).contains(where: { self.width(forSegment: $0) != width }) else { return }
        self.width = width
        for index in 0..<segmentCount { setWidth(width, forSegment: index) }
    }
    private func mark() {
        let chosen = segments.firstIndex { $0.id == selection } ?? -1
        if selectedSegment != chosen { selectedSegment = chosen }
    }
    @objc private func picked() {
        guard segments.indices.contains(selectedSegment) else { return }
        select(segments[selectedSegment].id)
        // It has moved by itself. Where nothing came of the pick, it goes back to what is on show.
        checking?.cancel()
        checking = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.mark() }
        }
    }
    private var checking: Task<Void, Never>?
}
