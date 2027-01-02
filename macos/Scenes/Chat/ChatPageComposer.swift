import AppKit
import Observation
import UniformTypeIdentifiers

/// A chat's message box: what it shows, and what is done in it, which it tells its other half (`TerminalComposer`) in notes. That one
/// has the draft's files, the `/` and `@` menus, history and sending, and says what the box shows.
@MainActor @Observable final class ChatPageComposer {
    struct Action: Equatable {
        enum Kind: String { case send, stop, resume, next }
        let kind: Kind
        let enabled: Bool
        let busy: Bool
        let label: String
    }
    struct Mode: Equatable { let id, label, help: String }
    struct Extra: Equatable, Identifiable { let id, label: String; let on: Bool }
    struct Attachment: Equatable, Identifiable {
        /// `file` or `image`.
        let kind: String
        let id, label: String
    }
    struct Menu: Equatable {
        struct Row: Equatable, Identifiable {
            let id: String
            var kind: String
            let title: String
            var detail, trailing, notice, name: String?
            var folder: Bool?
        }
        struct Group: Equatable, Identifiable { let id: String; var label: String?; let rows: [Row] }
        let groups: [Group]
        var activeId, status, footer: String?
    }
    struct Permission: Equatable {
        struct Row: Equatable, Identifiable { let id, label, detail: String; let selected: Bool }
        let label, help: String
        let fullAccess: Bool
        let rows: [Row]
    }
    struct Model: Equatable {
        struct Notice: Equatable { let label, detail: String }
        struct Listed: Equatable {
            let slug, name: String
            let levels: [ChatModelTraits.Level]
            var defaultEffort: String?
        }
        struct Agent: Equatable { let provider: String; let loading: Bool; let models: [Listed] }
        let provider, model, label: String
        var status, contextLabel: String?
        var fastNotice: Notice?
        let traits: ChatModelTraits
        let agents: [Agent]
    }
    struct Meter: Equatable { var percent: Double?; let label, title: String; let lines: [String] }

    /// Names the draft in the box. Dictation ends with it: one draft's words never go into the next.
    private(set) var draftID = UUID()
    @ObservationIgnored let dictation: ComposerDictation
    /// Its other half is there: until then it is drawn, empty, and takes nothing.
    private(set) var editable = false
    private(set) var text = ""
    /// Where the caret is put, with text that is not the person's typing.
    private(set) var caret = 0
    private(set) var placeholder = ""
    private(set) var takesFiles = false
    private(set) var filesLabel = ""
    private(set) var action: Action?
    private(set) var mode: Mode?
    private(set) var extras: [Extra] = []
    private(set) var attachments: [Attachment] = []
    /// Images still being prepared, in words.
    private(set) var preparing: String?
    private(set) var menu: Menu?
    /// The rest of the lit command's name, drawn in grey after the caret.
    private(set) var hint: String?
    private(set) var permission: Permission?
    private(set) var model: Model?
    private(set) var meter: Meter?
    private(set) var thumbnails: [String: NSImage] = [:]
    /// The model panel is up.
    var choosingModel = false
    /// What a command asked the box to open, until it has.
    enum Opening: Equatable {
        case permission
        /// Lines on what the chat runs with, under the model.
        case status(title: String, lines: [String])
    }
    var opening: Opening?

    /// The field on screen, which a view makes and lets go of.
    @ObservationIgnored weak var field: ComposerTextView?
    /// The `/` and `@` menu on screen with it. It and the field are given the menu and the hint at once, with the keystroke that
    /// changed them: a turn later, the field drew the new text with the last hint after it ("/re" as "/reiew"), and the menu its last rows.
    @ObservationIgnored weak var suggestions: ComposerSuggestions?
    /// Tells what the person did; and the files they added.
    @ObservationIgnored var tell: ([String: JSONValue]) -> Void = { _ in }
    @ObservationIgnored var add: (ChatPageFiles) -> Void = { _ in }

    @ObservationIgnored private var last: (text: String, cursor: Int, collapsed: Bool)?

    init(dictation: ComposerDictation? = nil) { self.dictation = dictation ?? ComposerDictation() }

    // MARK: What it shows

    private func set<Value: Equatable>(_ part: ReferenceWritableKeyPath<ChatPageComposer, Value>, _ value: Value) {
        if self[keyPath: part] != value { self[keyPath: part] = value }
    }

    private func show(_ value: String, caret: Int) {
        self.caret = caret
        text = value
        last = nil
    }

    /// Gives the field the keyboard; false with no field on screen.
    @discardableResult func takeKeyboard() -> Bool {
        guard let field, let window = field.window, !field.isHiddenOrHasHiddenAncestor else { return false }
        return window.makeFirstResponder(field)
    }

    /// Its chat is gone.
    func reset() {
        dictation.drop()
        draftID = UUID()
        editable = false
        (text, caret, placeholder, takesFiles) = ("", 0, "", false)
        (action, mode, preparing, menu, permission, model, meter) = (nil, nil, nil, nil, nil, nil, nil)
        (extras, attachments, thumbnails, choosingModel, opening) = ([], [], [:], false, nil)
        last = nil
    }

    // MARK: What is done in it

    /// The field's text and caret, as they are now.
    func edit(_ value: String, cursor: Int, collapsed: Bool) {
        guard editable, last.map({ $0 != (value, cursor, collapsed) }) ?? true else { return }
        last = (value, cursor, collapsed)
        caret = cursor
        if text != value { text = value }
        // Text from elsewhere (dictation, a paired phone's draft) is in the field before the hint worked out from it.
        if let field, field.string != value { (field.delegate as? ChatPageComposerField.Coordinator)?.show(value, caret: cursor) }
        tell(["type": "edit", "text": .string(value), "cursor": .number(Double(cursor)), "collapsed": .bool(collapsed)])
    }

    func press(_ key: String) {
        tell(["type": "key", "key": .string(key)])
    }

    func act() {
        guard let action, action.enabled else { return }
        tell(["type": .string(action.kind == .next ? "send" : action.kind.rawValue)])
    }
    func closeMenu() { tell(["type": "closeMenu"]) }
    func pick(_ row: Menu.Row) { tell(["type": "pick", "id": .string(row.id)]) }
    func highlight(_ row: Menu.Row) { if menu?.activeId != row.id { tell(["type": "highlight", "id": .string(row.id)]) } }
    func setPermission(_ mode: String) { tell(["type": "permission", "mode": .string(mode)]) }
    func toggle(_ extra: Extra) {
        tell(extra.id == "fast" ? ["type": "fast"] : ["type": "interaction", "mode": .string(extra.on ? "default" : extra.id)])
    }
    func leaveMode() { tell(["type": "interaction", "mode": "default"]) }
    func remove(_ attachment: Attachment) { tell(["type": "remove", "kind": .string(attachment.kind), "id": .string(attachment.id)]) }
    /// The model panel is up: its lists are read again if they are old, or were never had.
    func modelsOpened() { tell(["type": "models"]) }

    func choose(_ agent: SessionAgent, _ selection: AgentSelection) {
        guard let provider = agent.driver?.chatProvider else { return }
        tell(["type": "model", "provider": .string(provider), "model": .string(selection.model),
              "effort": selection.effort.map(JSONValue.string) ?? .null])
    }
    func setEffort(_ value: String) { tell(["type": "effort", "value": .string(value)]) }
    func setContext(_ value: String) { tell(["type": "context", "value": .string(value)]) }
    func setThinking(_ on: Bool) { tell(["type": "thinking", "on": .bool(on)]) }
    func setFastMode(_ on: Bool) { tell(["type": "fastMode", "on": .bool(on)]) }
    func resetTraits() { tell(["type": "reset"]) }

    // MARK: From its other half

    /// It is there: the box can be written in.
    func begin(placeholder: String, takesFiles: Bool, filesLabel: String) {
        set(\.placeholder, placeholder); set(\.takesFiles, takesFiles); set(\.filesLabel, filesLabel)
        set(\.editable, true)
    }
    func show(action: Action?) { set(\.action, action) }
    func show(menu: Menu?) {
        guard menu != self.menu else { return }
        self.menu = menu
        suggestions?.show(menu)
    }
    func show(hint: String?) {
        guard hint != self.hint else { return }
        self.hint = hint
        field?.hint = hint
    }
    func show(permission: Permission?) { set(\.permission, permission) }
    func show(model: Model?) { set(\.model, model) }
    func show(meter: Meter?) { set(\.meter, meter) }
    func show(mode: Mode?, extras: [Extra]) { set(\.mode, mode); set(\.extras, extras) }
    func show(attachments: [Attachment], thumbnails: [String: NSImage], preparing: String?) {
        set(\.attachments, attachments); set(\.preparing, preparing)
        self.thumbnails = thumbnails
    }
    /// Text that is not the person's typing: a command picked, a message sent or given back.
    /// The field has it at once: written and sent in one go, the text is as the view last drew it, and nothing would update the field.
    func replace(_ value: String, caret: Int) {
        show(value, caret: caret)
        (field?.delegate as? ChatPageComposerField.Coordinator)?.show(value, caret: caret)
    }
    /// A key nothing here had a use for does what it does in any text.
    func passOn(_ key: String) { (field?.delegate as? ChatPageComposerField.Coordinator)?.perform(key) }

    // MARK: Files

    /// Picked, dropped or pasted: images go with the message, anything else is named by its path.
    func add(_ urls: [URL]) {
        let urls = urls.filter(\.isFileURL)
        guard takesFiles, !urls.isEmpty else { return }
        let add = add
        Task { add(await Task.detached(priority: .userInitiated) { ChatPagePick.read(urls) }.value) }
    }

    /// Images with no file of their own: a screenshot on the clipboard, one dragged off a page.
    func add(images: [(data: Data, type: UTType)]) {
        guard takesFiles else { return }
        let files = images.compactMap { ChatPageFiles.Image(data: $0.data, type: $0.type) }
        if !files.isEmpty { add(ChatPageFiles(images: files)) }
    }

    func carriesFiles(_ pasteboard: NSPasteboard) -> Bool { takesFiles && ChatAttachmentReader.carriesFiles(pasteboard) }

    /// False for text, which is the field's to insert.
    func addFiles(from pasteboard: NSPasteboard) -> Bool {
        guard carriesFiles(pasteboard) else { return false }
        let urls = ChatPagePick.fileURLs(on: pasteboard)
        if !urls.isEmpty { add(urls) } else { add(images: TerminalPastePayload.stageable(from: pasteboard)?.contents ?? []) }
        return true
    }

    /// Dropped anywhere on the box: files, or an image dragged off a web page, which offers its web address too.
    func takesDrop(_ pasteboard: NSPasteboard) -> Bool { takesFiles && ChatAttachmentReader.takesDrop(pasteboard) }
    func addDropped(_ pasteboard: NSPasteboard) -> Bool {
        guard takesDrop(pasteboard) else { return false }
        let urls = ChatPagePick.fileURLs(on: pasteboard)
        if !urls.isEmpty { add(urls) } else { add(images: TerminalPastePayload.stageable(from: pasteboard)?.contents ?? []) }
        return true
    }
}

extension ChatPageComposer: DictationField {
    var dictationText: String { text }
    var dictationCaret: Int? { caret }
    var dictationSelects: Bool { last?.collapsed == false }
    func showDictation(_ text: String, caret: Int) { edit(text, cursor: caret, collapsed: true) }
    /// Never the current Stop action.
    func sendDictation() { if editable { tell(["type": "send"]) } }
    func focusForDictation() { takeKeyboard() }
}

extension ChatPageFiles.Image {
    /// An image the agents take, as it is; any other, as a PNG.
    init?(data: Data, type: UTType) {
        let name = String(localized: "Pasted image")
        if let mime = type.preferredMIMEType, ChatImageTypes.sent.contains(mime), data.count <= ChatPagePick.maxImageBytes {
            self.init(name: "\(name).\(type.preferredFilenameExtension ?? "png")", mimeType: mime, data: data)
        } else if let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]), png.count <= ChatPagePick.maxImageBytes {
            self.init(name: "\(name).png", mimeType: "image/png", data: png)
        } else {
            return nil
        }
    }
}
