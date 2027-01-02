import AppKit

/// The message box of every chat, New Task's own sheet: the text, what goes with the message over it, and
/// at its foot "+", the permission and the mode, then the model, how full the conversation is and the round
/// button. The `/` and `@` menu (`suggestions`) stands over it on the page, and never takes the
/// keyboard from the text. What a terminal session's agent is and does is the app's to know (`Terminal`).
/// It can go on to another chat (`show`): what it does, it does for the chat it shows then.
final class ChatBox: NSView {
    /// What a terminal session shows where a chat has its permission, context and model.
    struct Terminal {
        var input: SessionInput? = nil
        var agent: SessionAgent
        var model: String
        var effort: String?
        var tokens: Int?
        var window: Int?
        var percent: Double?
        /// The model panel, handed what closes it; none where the model is only named.
        var panel: ((_ close: @escaping () -> Void) -> NSView)?
    }

    let suggestions: ComposerSuggestions
    /// Off while something is asked in its place.
    var isEnabled = true { didSet { if isEnabled != oldValue { show(); endDictation() } } }

    private var composer: ChatPageComposer { coordinator.composer }
    private var terminal: () -> Terminal?
    private let coordinator: ChatPageComposerField.Coordinator
    private let field = ComposerScrollView(frame: .zero)
    private let files = AttachmentRow()
    private let mobile = NSStackView()
    private var recording: Recognition?
    private let failure: DictationFailureLine
    private let sheet: ComposerSheet

    private let plus = ComposerDisc(), start = ComposerDisc()
    private let permission = ComposerPill(.init(title: "", chevron: true), identifier: "chat-composer-permission")
    private let mode = ComposerPill(.init(title: "", active: true), identifier: "chat-composer-mode")
    private let notice = ComposerPill(.init(title: "", interactive: false))
    private let named = ComposerPill(.init(agent: .shell, title: "", interactive: false))
    private let meter = MeterButton()
    private let mic: DictationButton
    private var strip: DictationStrip?
    private lazy var model = ComposerAgentButton(help: String(localized: "Switch the agent’s model and effort"), identifier: "chat-composer-model") { [weak self] close in
        self?.modelPanel(close) ?? NSView()
    }
    private let adding = DropPanel(), permitting = DropPanel(), metering = DropPanel()
    private var observing: [Observing] = []

    init(_ composer: ChatPageComposer, terminal: @escaping () -> Terminal? = { nil }) {
        self.terminal = terminal
        let coordinator = ChatPageComposerField.Coordinator(composer)
        self.coordinator = coordinator
        suggestions = ComposerSuggestions(highlight: { coordinator.composer.highlight($0) }, pick: { coordinator.composer.pick($0) })
        failure = DictationFailureLine { coordinator.composer.dictation.clearFailure() }
        mic = DictationButton { coordinator.composer.dictation.start(in: coordinator.composer) }
        sheet = ComposerSheet(above: [files], field: field, below: [mobile, failure])
        super.init(frame: .zero)
        sheet.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sheet)
        NSLayoutConstraint.activate([sheet.topAnchor.constraint(equalTo: topAnchor), sheet.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     sheet.leadingAnchor.constraint(equalTo: leadingAnchor), sheet.trailingAnchor.constraint(equalTo: trailingAnchor)])
        sheet.accepts = { [weak self] in self?.isEnabled == true && coordinator.composer.takesDrop($0) }
        sheet.dropped = { coordinator.composer.addDropped($0) }
        let text = field.textView
        text.delegate = coordinator
        text.composer = coordinator
        text.setAccessibilityIdentifier("chat-composer")
        text.setTextFont(.systemFont(ofSize: ComposerMetrics.font))
        coordinator.textView = text
        coordinator.targeted = { [weak sheet, weak coordinator] in sheet?.ringed = $0 && coordinator?.composer.takesFiles == true }
        composer.field = text
        composer.suggestions = suggestions
        wire()
        sheet.row.show(leading: [plus], chips: [permission, mode], agent: [notice, model, named, meter, mic], start: [start])
        follow()
    }
    private func follow() {
        observing = [
            Observing { [weak self] in self?.show() },
            Observing { [weak self] in if let self { suggestions.show(composer.menu) } },
            Observing(reading: { [weak self] in self?.dictationIsOver == true }) { [weak self] in if $0 { self?.endDictation() } },
            Observing(reading: { [weak self] in self?.drafts }) { [weak self] in self?.share($0) },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    /// Another chat's, with its own draft, where the last one stood.
    func show(_ next: ChatPageComposer, terminal: @escaping () -> Terminal?) {
        observing.forEach { $0.end() }
        leave()
        model.open(false)
        if composer.field === field.textView { composer.field = nil }
        if composer.suggestions === suggestions { composer.suggestions = nil }
        self.terminal = terminal
        lastDrafts = nil
        sheet.ringed = false
        coordinator.show(next)
        next.field = field.textView
        next.suggestions = suggestions
        follow()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { (composer.field, composer.suggestions) = (field.textView, suggestions) } else { leave() }
    }
    /// Dictation ends with the box it writes in. What was said stays written.
    private func leave() {
        composer.dictation.drop()
        [adding, permitting, metering].forEach { $0.close() }
    }

    // MARK: What it shows

    private func show() {
        let text = field.textView, info = terminal(), dictation = composer.dictation
        text.placeholder = composer.placeholder
        text.hint = composer.hint
        if text.isEditable != composer.editable {
            text.isEditable = composer.editable
            // One that had the keyboard while the chat was read draws its caret now.
            if composer.editable, text.window?.firstResponder === text { text.updateInsertionPointStateAndRestartTimer(true) }
        }
        coordinator.show(composer.text, caret: composer.caret)
        files.show(composer.attachments, thumbnails: composer.thumbnails, preparing: composer.preparing) { [composer] in composer.remove($0) }
        failure.show(dictation.failure)
        show(mobile: info?.input?.recording)

        plus.plus(active: adding.isOpen, enabled: isEnabled && (composer.takesFiles || !composer.extras.isEmpty), label: String(localized: "Attach"),
                  help: String(localized: "Attach files or folders. Images go with the message; other files are named by their path."), identifier: "chat-composer-attach")
        showChips(info)
        showModel(info)
        if dictation.active != (strip != nil) {
            strip = dictation.active ? DictationStrip(dictation) : nil
            sheet.row.show(leading: [plus], chips: strip == nil ? [permission, mode] : [], agent: strip.map { [$0] } ?? [notice, model, named, meter, mic], start: [start])
        }
        mic.show(enabled: dictates)
        showStart()
        sheet.row.changed()
    }

    private func showStart() {
        let dictation = composer.dictation
        start.isHidden = false
        if dictation.active { return start.dictating(dictation.capture) }
        if let action = composer.action {
            start.start(Self.symbol(action.kind), enabled: isEnabled && action.enabled, busy: action.busy, label: action.label, identifier: "chat-composer-\(action.kind.rawValue)")
            start.press = { [composer] in
                composer.dictation.clearFailure()
                composer.act()
            }
        } else {
            start.isHidden = composer.editable
            start.start(enabled: false, label: String(localized: "Send"), identifier: "chat-composer-send")
        }
    }

    private func showChips(_ info: Terminal?) {
        permission.isHidden = info != nil || composer.permission == nil
        if info == nil, let shown = composer.permission {
            let chosen = shown.rows.first(where: \.selected)?.id
            permission.look = .init(symbol: Self.symbol(permission: chosen), title: shown.label, chevron: true, active: permitting.isOpen,
                                    tint: chosen == "full-access" ? Theme.palette.attentionText.nsColor : nil)
            permission.toolTip = shown.help
            permission.isEnabled = isEnabled
        }
        mode.isHidden = composer.mode == nil
        if let shown = composer.mode {
            mode.look = .init(symbol: Self.symbol(mode: shown.id), title: shown.label, active: true)
            mode.toolTip = shown.help
            mode.isEnabled = isEnabled
        }
    }

    private func showModel(_ info: Terminal?) {
        let listed = info == nil ? composer.model : nil
        notice.isHidden = listed?.fastNotice == nil
        if let fast = listed?.fastNotice {
            notice.look = .init(title: fast.label, interactive: false, tint: Theme.palette.warn.nsColor)
            notice.toolTip = fast.detail
        }
        named.isHidden = info == nil || info?.panel != nil
        model.isHidden = info == nil ? listed == nil : info?.panel == nil
        if let info {
            named.look = .init(agent: info.agent, title: info.model, interactive: false)
            model.show(agent: info.agent, title: info.model, detail: info.effort)
        } else if let listed {
            let detail = [listed.status, listed.contextLabel].compactMap { $0 }.joined(separator: " ")
            model.show(agent: AgentDrivers.of(chatProvider: listed.provider).flatMap { SessionAgent(rawValue: $0.cli) } ?? .shell, title: listed.label,
                       detail: detail.isEmpty ? nil : detail)
        }
        model.isEnabled = isEnabled
        let full = info.map(Self.meter) ?? composer.meter
        meter.isHidden = full == nil
        if let full { meter.show(full) }
        meter.isEnabled = isEnabled
        // `/model` opens the panel too, once its button is on screen; `/permissions` and `/status` theirs.
        let choosing = composer.choosingModel
        if choosing != model.isOpen { DispatchQueue.main.async { [weak self] in self?.openModels() } }
        if let opening = composer.opening { DispatchQueue.main.async { [weak self] in self?.open(opening) } }
    }
    private func open(_ opening: ChatPageComposer.Opening) {
        guard composer.opening == opening else { return }
        composer.opening = nil
        guard window != nil else { return }
        switch opening {
        case .permission: if !permission.isHidden, !permitting.isOpen { choosePermission() }
        case .status(let title, let lines):
            let anchor: NSView = !model.isHidden ? model : !meter.isHidden ? meter : start
            showLines(title: title, lines: lines, under: anchor)
        }
    }
    private func openModels() {
        guard window != nil, !model.isHidden || model.isOpen else { return }
        model.open(composer.choosingModel)
    }

    private func modelPanel(_ close: @escaping () -> Void) -> NSView {
        if let panel = terminal()?.panel { return panel(close) }
        return AgentModelPanel.chat(composer, done: close)
    }

    private func show(mobile next: Recognition?) {
        mobile.isHidden = next == nil
        guard next !== recording else { return }
        recording = next
        mobile.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let next { mobile.addArrangedSubview(MobileDictationField(next)) }
    }

    // MARK: What is done in it

    private func wire() {
        plus.press = { [weak self] in self?.add() }
        permission.press = { [weak self] in self?.choosePermission() }
        mode.press = { [coordinator] in coordinator.composer.leaveMode() }
        meter.press = { [weak self] in self?.openMeter() }
        model.opened = { [coordinator] in if coordinator.composer.choosingModel != $0 { coordinator.composer.choosingModel = $0 } }
        adding.closed = { [weak self] in self?.show() }
        permitting.closed = { [weak self] in self?.show() }
    }

    private func pick() {
        pickFiles(over: self) { [composer] urls in
            composer.add(urls)
            composer.takeKeyboard()
        }
    }

    /// Files and folders, and the modes the next message can go in; with files alone, their panel at once.
    private func add() {
        guard !composer.extras.isEmpty else { return pick() }
        var rows: [NSView] = []
        if composer.takesFiles {
            rows.append(PickRow(.init(title: composer.filesLabel, symbol: "paperclip")) { [weak self] in self?.adding.close(); self?.pick() })
        }
        rows += composer.extras.map { extra in
            PickRow(.init(title: extra.label, symbol: Self.symbol(mode: extra.id), selected: extra.on, checks: true)) { [weak self, composer] in
                composer.toggle(extra)
                self?.adding.close()
            }
        }
        adding.toggle(pickList(rows, width: 230), under: plus)
        show()
    }

    private func choosePermission() {
        let rows = (composer.permission?.rows ?? []).map { row in
            PickRow(.init(title: row.label, detail: row.detail, symbol: Self.symbol(permission: row.id), selected: row.selected, checks: true, size: 13)) { [weak self, composer] in
                composer.setPermission(row.id)
                self?.permitting.close()
            }
        }
        permitting.toggle(pickList(rows, width: 320), under: permission)
        show()
    }

    private func openMeter() {
        guard let shown = terminal().map(Self.meter) ?? composer.meter else { return }
        showLines(title: shown.title, lines: shown.lines, under: meter)
    }
    private func showLines(title: String, lines: [String], under anchor: NSView) {
        let lines = [NSTextField.note(title, font: .systemFont(ofSize: 12, weight: .semibold))]
            + lines.map { .note($0, font: .systemFont(ofSize: 12), color: .secondaryLabelColor) }
        lines.forEach { $0.preferredMaxLayoutWidth = 256 }
        let list = NSStackView(views: lines)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        list.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        metering.toggle(list, under: anchor)
    }

    /// Not while a paired phone is dictating here, or a list of the agent's stands in the box's place.
    private var dictates: Bool { isEnabled && composer.editable && terminal()?.input?.recording == nil }
    private var dictationIsOver: Bool { composer.dictation.active && (!dictates || DictationButton.microphoneInUse) }
    private func endDictation() { if dictationIsOver { composer.dictation.drop() } }

    // MARK: The draft a paired phone shares

    /// The draft a paired phone shares with a session's box, once the box has its own back.
    /// An incoming edit is never interpreted as a button press.
    private struct Drafts: Equatable { let id: UUID, page: String, shared: String }
    private var lastDrafts: Drafts?
    private var drafts: Drafts? {
        guard composer.editable, let input = terminal()?.input else { return nil }
        return Drafts(id: composer.draftID, page: composer.text, shared: input.text)
    }
    private func share(_ drafts: Drafts?) {
        guard drafts != lastDrafts else { return }
        lastDrafts = drafts
        guard let drafts, let input = terminal()?.input else { return }
        let value = input.reconcile(drafts.page)
        if composer.text != value { composer.edit(value, cursor: value.utf16.count, collapsed: true) }
    }

    // MARK: Words and symbols

    private static func meter(_ terminal: Terminal) -> ChatPageComposer.Meter? {
        guard terminal.percent != nil || terminal.tokens != nil else { return nil }
        let percent = terminal.percent.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) }
        let count = { (value: Int) in value.formatted(.number.notation(.compactName)) }
        let tokens = terminal.tokens.map { used in terminal.window.map { "\(count(used)) / \(count($0))" } ?? count(used) }
        let line = [percent, tokens].compactMap { $0 }.joined(separator: " · ")
        let title = String(localized: "Context window")
        return .init(percent: terminal.percent, label: "\(title): \(line)", title: title, lines: [line])
    }
    private static func symbol(_ kind: ChatPageComposer.Action.Kind) -> String {
        switch kind {
        case .send: "arrow.up"
        case .stop: "stop.fill"
        case .resume: "play.fill"
        case .next: "arrow.right"
        }
    }
    private static func symbol(mode: String) -> String {
        switch mode {
        case "plan": "checklist"
        case "debug": "ladybug"
        default: "bolt"
        }
    }
    private static func symbol(permission mode: String?) -> String {
        switch mode {
        case "full-access": "exclamationmark.shield"
        case "auto": "checkmark.shield"
        default: "hand.raised"
        }
    }
}

/// How full the conversation is, as a ring to press for its words.
private final class MeterButton: NSButton {
    var press: () -> Void = {}
    private var share: CGFloat = 0
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { press() }
    override var intrinsicContentSize: NSSize { NSSize(width: 14 + ComposerMetrics.rowPadding * 2, height: ComposerMetrics.rowControl) }

    func show(_ meter: ChatPageComposer.Meter) {
        share = min(max((meter.percent ?? 0) / 100, 0), 1)
        toolTip = meter.label
        describe(meter.label, identifier: "chat-composer-context")
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let ring = NSRect(x: bounds.midX - 6, y: bounds.midY - 6, width: 12, height: 12), track = NSBezierPath(ovalIn: ring), arc = NSBezierPath()
        track.lineWidth = 2
        Theme.palette.textTertiary.nsColor.faded(0.35).setStroke()
        track.stroke()
        guard share > 0 else { return }
        arc.appendArc(withCenter: NSPoint(x: ring.midX, y: ring.midY), radius: 6, startAngle: -90, endAngle: -90 + 360 * share)
        arc.lineWidth = 2
        arc.lineCapStyle = .round
        (share >= 0.9 ? Theme.palette.warn : Theme.palette.textSecondary).nsColor.setStroke()
        arc.stroke()
    }
}

/// What goes with the message, in lines: an image as itself, anything else by name.
private final class AttachmentRow: NSView {
    private struct Shown: Equatable { let files: [ChatPageComposer.Attachment], pictures: [NSImage?], preparing: String? }
    private var shown: Shown?
    private var lines: CGFloat = -1
    private static let gap: CGFloat = 6
    override var isFlipped: Bool { true }

    func show(_ files: [ChatPageComposer.Attachment], thumbnails: [String: NSImage], preparing: String?, remove: @escaping (ChatPageComposer.Attachment) -> Void) {
        let next = Shown(files: files, pictures: files.map { thumbnails[$0.id] }, preparing: preparing)
        guard next != shown else { return }
        shown = next
        subviews.forEach { $0.removeFromSuperview() }
        for (file, picture) in zip(files, next.pictures) { addSubview(AttachmentChip(file, picture: picture) { remove(file) }) }
        if let preparing {
            let spinner = NSProgressIndicator.small()
            spinner.turn(true)
            addSubview(NSStackView(views: [spinner, NSTextField.line(preparing, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)]))
        }
        isHidden = subviews.isEmpty
        lines = -1
        needsLayout = true
        invalidateIntrinsicContentSize()
    }

    private func places(_ width: CGFloat) -> [NSRect] {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        return subviews.map { view in
            let size = view.fittingSize
            if x > 0, x + size.width > width { y += line + Self.gap; x = 0; line = 0 }
            defer { x += size.width + Self.gap; line = max(line, size.height) }
            return NSRect(x: x, y: y, width: min(size.width, max(width, 40)), height: size.height)
        }
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: places(bounds.width > 0 ? bounds.width : 600).map(\.maxY).max() ?? 0)
    }
    override func layout() {
        super.layout()
        for (view, frame) in zip(subviews, places(bounds.width)) { view.frame = frame }
        if lines != bounds.width { lines = bounds.width; invalidateIntrinsicContentSize() }
    }
}

private final class AttachmentChip: PaintedView {
    init(_ file: ChatPageComposer.Attachment, picture: NSImage?, remove: @escaping () -> Void) {
        super.init(Theme.palette.surfaceHover.nsColor)
        let close = GlyphButton("xmark", size: 8, weight: .bold, side: 16, label: String(localized: "Remove"), press: remove)
        close.contentTintColor = .secondaryLabelColor
        toolTip = file.label
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(file.label)
        close.translatesAutoresizingMaskIntoConstraints = false
        if file.kind == "image" {
            radius = 10
            border = Theme.palette.border.nsColor
            layer?.masksToBounds = true
            let image = CoverImage(picture), disc = PaintedView(Theme.palette.chatPanel.nsColor)
            image.fill(self)
            disc.radius = 8
            disc.translatesAutoresizingMaskIntoConstraints = false
            addSubview(disc)
            addSubview(close)
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 52), heightAnchor.constraint(equalToConstant: 52),
                close.topAnchor.constraint(equalTo: topAnchor, constant: 3), close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
                disc.leadingAnchor.constraint(equalTo: close.leadingAnchor), disc.trailingAnchor.constraint(equalTo: close.trailingAnchor),
                disc.topAnchor.constraint(equalTo: close.topAnchor), disc.bottomAnchor.constraint(equalTo: close.bottomAnchor)])
        } else {
            radius = 8
            let icon = NSImageView(), name = NSTextField.line(file.label, font: .systemFont(ofSize: 12), cut: .byTruncatingMiddle)
            icon.setAccessibilityElement(false)
            if let own = FileIconStore.shared.image(forFile: file.label, light: !effectiveAppearance.isDark) {
                icon.image = own
                icon.imageScaling = .scaleProportionallyUpOrDown
            } else {
                icon.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
                icon.contentTintColor = .secondaryLabelColor
            }
            for view in [icon, name] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
            addSubview(close)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 26), widthAnchor.constraint(lessThanOrEqualToConstant: 253),
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), icon.widthAnchor.constraint(equalToConstant: 14), icon.heightAnchor.constraint(equalToConstant: 14),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), close.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 6),
                close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5)]
                + [icon, name, close].map { $0.centerYAnchor.constraint(equalTo: centerYAnchor) })
        }
    }

    /// A picture that fills its square, cut at its edges.
    private final class CoverImage: NSView {
        private let picture: NSImage?
        init(_ picture: NSImage?) { self.picture = picture; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func draw(_ dirtyRect: NSRect) {
            guard let picture, picture.size.width > 0, picture.size.height > 0 else {
                let photo = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: [.secondaryLabelColor]))
                if let photo { photo.draw(at: NSPoint(x: bounds.midX - photo.size.width / 2, y: bounds.midY - photo.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1) }
                return
            }
            let scale = max(bounds.width / picture.size.width, bounds.height / picture.size.height)
            let size = NSSize(width: picture.size.width * scale, height: picture.size.height * scale)
            picture.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height))
        }
    }
}
