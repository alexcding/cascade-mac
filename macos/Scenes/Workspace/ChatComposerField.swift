import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What `ChatComposerField` writes into: a message with one `ChatCompletion.fileMark` per attached
/// file, the files in order, and what Return does.
@MainActor protocol ChatComposing: DictationField {
    /// The message can be written in now, and files added to it.
    var canEdit: Bool { get }
    var canAttach: Bool { get }
    /// Bumped to hand the keyboard to the field.
    var focusRequest: Int { get }
    /// The last `focusRequest` a field acted on: kept by the model, so a field shown anew, or one
    /// that goes on to show another model, neither acts on a request twice nor misses one.
    var focusTaken: Int { get set }
    func requestFocus()
    /// The field changed: its text with a mark for each file, the files in order, and its caret.
    func edit(_ text: String, files: [ChatAttachment], caret: Int?)
    /// Places files at the caret.
    func attach(_ files: [ChatAttachment])
    /// Places what `files` produces once it is ready (a staged screenshot, a dropped file).
    func attach(when files: @escaping @MainActor () async -> [ChatAttachment])
    /// Return: sends the message.
    func submit() async
    /// The message as `edit` takes it, and its files; the caret, nil while text is selected.
    var draft: String { get }
    var attachments: [ChatAttachment] { get }
    var caret: Int? { get }
    /// The `/` and `@` menu over the box.
    var completion: ComposerCompletion { get }
    var dictation: ComposerDictation { get }
}

extension ChatComposing {
    /// The word at the caret written out as `row`.
    func complete(with row: ComposerCompletion.Menu.Row) {
        guard canEdit, let done = completion.completing(draft, caret: caret, with: row) else { return }
        edit(done.text, files: attachments, caret: done.caret)
        requestFocus()
    }
}

/// The chat's message field: text with each attached file placed in it as a chip. It is AppKit
/// because SwiftUI's field holds no chips and has no paste or drop of its own; this one handles them
/// itself, so nothing listens to the whole app's keys on its behalf.
///
/// The model holds the message; the field shows it and reports every edit back. A chip is one
/// character, so Backspace, Cut, or Select All then Delete take its file out of the message, and
/// Undo puts it back.
///
/// It serves any `ChatComposing` model: New Task's (`ProjectComposerModel`) and the new-chat forms'
/// (`NewChatViewModel`).
struct ChatComposerField: NSViewRepresentable {
    let chat: any ChatComposing
    // Passed in, not read off `chat` here, so the view that owns this one updates it when they change.
    let text: String
    let files: [ChatAttachment]
    let caret: Int?
    /// Read here, not in the field, so the view that owns this one updates it when it changes.
    let focusRequest: Int
    /// The chat is the one on screen. A field still hidden cannot take the keyboard.
    let active: Bool
    let placeholder: String
    @Binding var dropTargeted: Bool
    var fontSize: CGFloat = 14
    /// Off while the message is being sent: the field shows it but takes no edits.
    var editable = true
    let identifier: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ComposerScrollView {
        let view = ComposerScrollView(frame: .zero)
        view.textView.delegate = context.coordinator
        view.textView.composer = context.coordinator
        context.coordinator.textView = view.textView
        return view
    }

    func updateNSView(_ view: ComposerScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        view.textView.placeholder = placeholder
        view.textView.setTextFont(.systemFont(ofSize: fontSize))
        if view.textView.isEditable != editable { view.textView.isEditable = editable }
        if view.textView.accessibilityIdentifier() != identifier { view.textView.setAccessibilityIdentifier(identifier) }
        coordinator.show(text: text, files: files, caret: caret)
        if active, focusRequest != chat.focusTaken {
            chat.focusTaken = focusRequest
            // After this update: the pass that shows the chat unhides it, and a hidden field
            // cannot take the keyboard.
            DispatchQueue.main.async { [weak textView = view.textView, weak coordinator] in
                // Another session may have been switched to since.
                guard coordinator?.parent?.active == true, let textView, let window = textView.window else { return }
                window.makeFirstResponder(textView)
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, ComposerTextHandling {
        var parent: ChatComposerField?
        weak var textView: ComposerTextView?
        /// Set while the model's message is being put in the field, which is not an edit to report.
        private var applying = false

        private var chat: (any ChatComposing)? { parent?.chat }

        /// Puts the model's message in the field when it is not what the field holds: after a
        /// send, a completion, or files placed from outside the field. As one undoable change.
        func show(text: String, files: [ChatAttachment], caret: Int?) {
            guard let textView, let storage = textView.textStorage else { return }
            let current = ChatComposerField.content(of: storage)
            guard current.text != text || current.files.map(\.id) != files.map(\.id) else { return }
            applying = true
            defer { applying = false }
            let replacement = ChatComposerField.attributed(text, files: files, attributes: textView.textAttributes)
            let whole = NSRange(location: 0, length: storage.length)
            if textView.shouldChangeText(in: whole, replacementString: replacement.string) {
                storage.replaceCharacters(in: whole, with: replacement)
                textView.didChangeText()
            }
            textView.setSelectedRange(NSRange(location: min(caret ?? storage.length, storage.length), length: 0))
            textView.typingAttributes = textView.textAttributes
            (textView.enclosingScrollView as? ComposerScrollView)?.textChanged()
        }

        private func report() {
            guard !applying, let chat, let textView, let storage = textView.textStorage else { return }
            let content = ChatComposerField.content(of: storage)
            let selection = textView.selectedRange()
            let caret = selection.length == 0 ? min(selection.location, (content.text as NSString).length) : nil
            chat.edit(content.text, files: content.files, caret: caret)
        }

        func textDidChange(_ notification: Notification) {
            report()
            (textView?.enclosingScrollView as? ComposerScrollView)?.textChanged()
        }

        func textViewDidChangeSelection(_ notification: Notification) { report() }

        func textDidEndEditing(_ notification: Notification) { chat?.completion.hide() }

        /// Return sends; with Shift, Option, Control or Command held it starts a new line. While the `/`
        /// or `@` menu is up the arrows move in it, Return and Tab pick, and Escape closes it.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let chat else { return false }
            let row = chat.completion.active
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                guard row != nil else { return false }
                chat.completion.move(by: -1)
            case #selector(NSResponder.moveDown(_:)):
                guard row != nil else { return false }
                chat.completion.move(by: 1)
            case #selector(NSResponder.insertTab(_:)):
                if let row { chat.complete(with: row) } else { textView.window?.selectNextKeyView(nil) }
            case #selector(NSResponder.cancelOperation(_:)):
                if row != nil { chat.completion.dismiss(); break }
                if chat.dictation.active { chat.dictation.cancel(); break }
                // Never the system's word completion, which Escape opens in a text view: up the chain,
                // to whatever holds the field (a sheet, a window that closes on it).
                textView.nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
            case #selector(NSResponder.complete(_:)):
                break
            case #selector(NSResponder.insertNewline(_:)):
                if !(NSApp.currentEvent?.modifierFlags.intersection([.shift, .option]).isEmpty ?? true) {
                    insertNewline(in: textView)
                } else if let row {
                    chat.complete(with: row)
                } else if !chat.dictation.takesSend() {
                    Task { await chat.submit() }
                }
            case #selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                insertNewline(in: textView)
            default:
                return false
            }
            return true
        }

        /// A plain newline: a line separator would reach the terminal as a character of its own.
        private func insertNewline(in textView: NSTextView) {
            textView.insertText("\n", replacementRange: textView.selectedRange())
        }

        /// Return with Command or Control is no text command of AppKit's.
        func handles(_ event: NSEvent) -> Bool {
            guard let textView, textView.isEditable, !textView.hasMarkedText(), event.type == .keyDown, [36, 76].contains(event.keyCode),
                  !event.modifierFlags.isDisjoint(with: [.command, .control]) else { return false }
            insertNewline(in: textView)
            return true
        }

        /// Copied files and screenshots become chips at the caret; text pastes as plain text.
        func pasteFiles(from pasteboard: NSPasteboard) -> Bool {
            guard let chat, ChatAttachmentReader.carriesFiles(pasteboard) else { return false }
            // A held message keeps its own files: nothing is added until it is sent or cancelled.
            guard chat.canAttach else { NSSound.beep(); return true }
            report()
            return ChatAttachmentReader.paste(from: pasteboard, into: chat)
        }

        func carriesFiles(_ pasteboard: NSPasteboard) -> Bool {
            (chat?.canAttach ?? false) && ChatAttachmentReader.carriesFiles(pasteboard)
        }

        func setDropTargeted(_ targeted: Bool) {
            if parent?.dropTargeted != targeted { parent?.dropTargeted = targeted }
        }
    }
}

extension ChatComposerField {
    /// The field's content as the model holds it: text with one mark per file, and the files in
    /// order. A mark with no file behind it (an image dropped some other way) is left out, and so
    /// is a second copy of a chip already in the message.
    static func content(of storage: NSAttributedString) -> (text: String, files: [ChatAttachment]) {
        var text = ""
        var files: [ChatAttachment] = []
        let string = storage.string as NSString
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            let piece = string.substring(with: range)
            let chip = value as? ChatFileAttachment
            for character in piece {
                guard character == ChatCompletion.fileMark else { text.append(character); continue }
                guard let chip, !files.contains(where: { $0.id == chip.file.id }) else { continue }
                text.append(character)
                files.append(chip.file)
            }
        }
        return (text, files)
    }

    static func attributed(_ text: String, files: [ChatAttachment],
                           attributes: [NSAttributedString.Key: Any] = ComposerTextView.attributes) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var run = ""
        var next = 0
        for character in text {
            guard character == ChatCompletion.fileMark else { run.append(character); continue }
            if !run.isEmpty { result.append(NSAttributedString(string: run, attributes: attributes)); run = "" }
            guard next < files.count else { continue }
            let chip = NSMutableAttributedString(attachment: ChatFileAttachment(file: files[next]))
            chip.addAttributes(attributes, range: NSRange(location: 0, length: chip.length))
            result.append(chip)
            next += 1
        }
        if !run.isEmpty { result.append(NSAttributedString(string: run, attributes: attributes)) }
        return result
    }
}

/// A chat composer's "+", as the chat page's: picks files and folders,
/// placed as chips at the caret, then gives the field the keyboard back.
struct ChatAttachButton: View {
    let chat: any ChatComposing
    let help: String
    var identifier: String?
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            ComposerPlus()
        }
        .buttonStyle(.plain)
        // Read here, so the button redraws when it changes.
        .disabled(!chat.canAttach)
        .help(help)
        .accessibilityLabel(String(localized: "Attach"))
        .modifier(OptionalAccessibilityIdentifier(identifier: identifier))
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { chat.attach(ChatAttachmentReader.files(urls)) }
            chat.requestFocus()
        }
    }
}

/// An accessibility identifier only when there is one: an empty one would still be set.
private struct OptionalAccessibilityIdentifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier { content.accessibilityIdentifier(identifier) } else { content }
    }
}

extension View {
    /// Files and images dropped anywhere on a chat composer's card land in its message.
    func chatAttachmentDrop(into chat: any ChatComposing, targeted: Binding<Bool>) -> some View {
        onDrop(of: ChatAttachmentReader.dropTypes, isTargeted: targeted) { providers in
            chat.canAttach && ChatAttachmentReader.drop(providers, into: chat)
        }
    }
}

/// Grows with its text from one line to ten, then scrolls.
final class ComposerScrollView: NSScrollView {
    let textView: ComposerTextView
    /// A text view built on its own text system does not keep its storage; this does.
    private let storage: NSTextStorage
    private var measuredWidth: CGFloat = -1
    /// Room for a second line from the start, so the box has its size before anything is written.
    private static let minLines: CGFloat = 2, maxLines: CGFloat = 10

    override init(frame frameRect: NSRect) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        self.storage = storage
        textView = ComposerTextView(frame: .zero, textContainer: container)
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        documentView = textView
        textView.configure()
        // A scroll view stretches to whatever it is offered, so SwiftUI would share the pane's
        // height between it and the conversation; it is only as tall as its text.
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: textHeight)
    }

    private var lineHeight: CGFloat {
        ceil(textView.layoutManager?.defaultLineHeight(for: textView.textFont) ?? 17)
    }

    private var textHeight: CGFloat {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return lineHeight * Self.minLines }
        layout.ensureLayout(for: container)
        let used = ceil(layout.usedRect(for: container).height)
        return min(max(used, lineHeight * Self.minLines), lineHeight * Self.maxLines)
    }

    func textChanged() {
        invalidateIntrinsicContentSize()
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    override func layout() {
        super.layout()
        // Wrapping depends on the width, so a new width can mean a new height.
        if contentSize.width != measuredWidth {
            measuredWidth = contentSize.width
            invalidateIntrinsicContentSize()
        }
        // The text view is as tall as the field at least, so the space under a short message is
        // the text view's to click in.
        let least = contentSize.height
        if textView.minSize.height != least {
            textView.minSize = NSSize(width: 0, height: least)
            // Down as well as up: a field that shrank leaves no text view taller than it to scroll.
            textView.sizeToFit()
        }
    }

    /// A click in the field outside the text view still lands in the text.
    override func mouseDown(with event: NSEvent) {
        guard textView.isSelectable, let window else { return super.mouseDown(with: event) }
        window.makeFirstResponder(textView)
    }
}

/// What a composer's text view asks of whoever keeps its message.
@MainActor protocol ComposerTextHandling: AnyObject {
    /// Takes what a paste or a drop carries besides text; false leaves it to the field as text.
    func pasteFiles(from pasteboard: NSPasteboard) -> Bool
    func carriesFiles(_ pasteboard: NSPasteboard) -> Bool
    func setDropTargeted(_ targeted: Bool)
    /// Takes a key press before the field does.
    func handles(_ event: NSEvent) -> Bool
}

extension ComposerTextHandling {
    func handles(_ event: NSEvent) -> Bool { false }
}

final class ComposerTextView: NSTextView {
    weak var composer: (any ComposerTextHandling)?
    var placeholder = "" {
        didSet {
            guard placeholder != oldValue else { return }
            setAccessibilityLabel(String(localized: "Message"))
            setAccessibilityPlaceholderValue(placeholder)
            needsDisplay = true
        }
    }

    static let font = NSFont.systemFont(ofSize: 14)
    static var attributes: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: NSColor.labelColor] }
    /// The text's font: 14 points unless the field asks for another size.
    private(set) var textFont = ComposerTextView.font
    var textAttributes: [NSAttributedString.Key: Any] { [.font: textFont, .foregroundColor: NSColor.labelColor] }

    /// A new size restyles what is typed, the next text and the placeholder.
    func setTextFont(_ value: NSFont) {
        guard value.pointSize != textFont.pointSize else { return }
        textFont = value
        font = value
        if let storage = textStorage, storage.length > 0 {
            storage.addAttribute(.font, value: value, range: NSRange(location: 0, length: storage.length))
        }
        typingAttributes = textAttributes
        (enclosingScrollView as? ComposerScrollView)?.textChanged()
        needsDisplay = true
    }

    func configure() {
        // Rich only for its chips: pasted text arrives plain.
        isRichText = true
        importsGraphics = false
        allowsImageEditing = false
        allowsUndo = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = .zero
        drawsBackground = false
        font = textFont
        textColor = .labelColor
        typingAttributes = textAttributes
        smartInsertDeleteEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        usesFindBar = false
        registerForDraggedTypes(registeredDraggedTypes + [.fileURL, .tiff, .png])
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
        // On its one line, cut short where the field ends.
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (placeholder as NSString).draw(in: bounds.insetBy(dx: textContainerInset.width, dy: textContainerInset.height),
                                       withAttributes: [.font: textFont, .foregroundColor: NSColor.placeholderTextColor, .paragraphStyle: style])
    }

    override func keyDown(with event: NSEvent) {
        if composer?.handles(event) != true { super.keyDown(with: event) }
    }

    /// Asked of every view in the window; only the one being written in has keys of its own.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, composer?.handles(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        // The placeholder comes and goes with the first character.
        needsDisplay = true
    }

    override func paste(_ sender: Any?) {
        if composer?.pasteFiles(from: .general) == true { return }
        pasteAsPlainText(sender)
    }

    // Files dragged in land as chips where they are dropped; anything else drops as text would.

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard composer?.carriesFiles(sender.draggingPasteboard) == true else { return super.draggingEntered(sender) }
        composer?.setDropTargeted(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard composer?.carriesFiles(sender.draggingPasteboard) == true else { return super.draggingUpdated(sender) }
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        composer?.setDropTargeted(false)
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        composer?.setDropTargeted(false)
        guard let composer, composer.carriesFiles(sender.draggingPasteboard) else { return super.performDragOperation(sender) }
        let index = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        setSelectedRange(NSRange(location: index, length: 0))
        return composer.pasteFiles(from: sender.draggingPasteboard)
    }
}

/// A file in the message, drawn as a chip.
final class ChatFileAttachment: NSTextAttachment {
    let file: ChatAttachment

    @MainActor init(file: ChatAttachment) {
        self.file = file
        super.init(data: nil, ofType: nil)
        let icons = FileIconStore.shared
        let chip = ChatFileChip(name: file.name, lightIcon: icons.image(forFile: file.name, light: true),
                                darkIcon: icons.image(forFile: file.name, light: false))
        let size = chip.size
        // Drawn when shown, so its colours follow the appearance it is shown in. AppKit may call
        // this off the main thread, so drawing a chip touches nothing tied to it.
        image = NSImage(size: size, flipped: false) { rect in
            chip.draw(in: rect)
            return true
        }
        // Across the baseline, centred on the text beside it.
        bounds = CGRect(x: 0, y: -5, width: size.width, height: size.height)
    }

    required init?(coder: NSCoder) { nil }
}

/// Icon and name in a rounded box, as wide as the name up to a limit.
struct ChatFileChip: Sendable {
    let name: String
    /// The icon theme's images for the file when the chip was made, loaded then rather than at
    /// every draw; without them the chip draws a symbol.
    let lightIcon: NSImage?
    let darkIcon: NSImage?

    private static let height: CGFloat = 20
    private static let maxNameWidth: CGFloat = 180
    /// Room between a chip and the text either side of it.
    private static let margin: CGFloat = 2
    private static let icon: CGFloat = 14

    private static var font: NSFont { NSFont.systemFont(ofSize: 12) }

    private var nameWidth: CGFloat {
        min(ceil((name as NSString).size(withAttributes: [.font: Self.font]).width), Self.maxNameWidth)
    }

    var size: NSSize {
        NSSize(width: Self.margin * 2 + 8 + Self.icon + 4 + nameWidth + 8, height: Self.height)
    }

    func draw(in frame: NSRect) {
        let box = frame.insetBy(dx: Self.margin, dy: 1)
        let outline = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        Theme.palette.surfaceHover.nsColor.setFill()
        outline.fill()
        Theme.palette.border.nsColor.setStroke()
        outline.lineWidth = 1
        outline.stroke()

        let light = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .aqua
        let isImage = UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) ?? false
        if let image = light ? lightIcon : darkIcon {
            image.draw(in: NSRect(x: box.minX + 8, y: box.midY - Self.icon / 2, width: Self.icon, height: Self.icon))
        } else if let image = NSImage(systemSymbolName: isImage ? "photo" : "doc", accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [Theme.palette.textSecondary.nsColor]))) {
            let size = image.size
            image.draw(in: NSRect(x: box.minX + 8 + (Self.icon - size.width) / 2, y: box.midY - size.height / 2,
                                  width: size.width, height: size.height))
        }

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
        let lineHeight = ceil(Self.font.ascender - Self.font.descender)
        let rect = NSRect(x: box.minX + 8 + Self.icon + 4, y: box.midY - lineHeight / 2, width: nameWidth, height: lineHeight)
        (name as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}

extension ChatComposing {
    var dictationText: String { draft }
    var dictationCaret: Int? { caret }
    var dictationSelects: Bool { caret == nil }
    func showDictation(_ text: String, caret: Int) {
        if canEdit { edit(text, files: attachments, caret: caret) }
    }
    /// In a task of its own: a submission takes no more text, which ends the dictation that asked for it.
    func sendDictation(_ keys: NSEvent.ModifierFlags) { if canEdit { Task { await submit() } } }
    func focusForDictation() { requestFocus() }
}
