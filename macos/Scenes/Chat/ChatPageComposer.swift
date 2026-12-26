import AppKit
import Observation
import UniformTypeIdentifiers

/// A chat's message box, the app's own under the page: what it shows and what is done in it. What it
/// does is the page's, Synara's (`macos/web/chat/src/nativeComposer.tsx`): the draft, the `/` and `@`
/// menus, history, the queue, sending. The page tells what to show in parts, on its `composer` event,
/// and hears what the person does on the `composer` channel.
///
/// A terminal session's chat drawn without a page has the box's other half in the app (`TerminalComposer`), which hears
/// the same notes and sets what the box shows itself.
///
/// The text is the box's while it is written in: each change goes to the page numbered, and text of the
/// page's own (a command picked, a message sent) is taken when it answers the last change sent.
@MainActor @Observable final class ChatPageComposer {
    struct Action: Decodable, Equatable {
        enum Kind: String, Decodable { case send, stop, resume, next }
        let kind: Kind
        let enabled: Bool
        let busy: Bool
        let label: String
    }
    struct Mode: Decodable, Equatable { let id, label, help: String }
    struct Extra: Decodable, Equatable, Identifiable { let id, label: String; let on: Bool }
    struct Paste: Decodable, Equatable { let lines, characters: Int }
    struct Attachment: Decodable, Equatable, Identifiable {
        /// `selections`, `annotation`, `comments`, `pastedText`, `pullRequest`, `file` or `image`.
        let kind: String
        let id, label: String
        var detail: String?
        /// "Show in text field", for a pasted text.
        var show: String?
        var warning: String?
    }
    struct Menu: Decodable, Equatable {
        struct Row: Decodable, Equatable, Identifiable {
            let id, kind, title: String
            var detail, trailing, notice, name: String?
            var folder: Bool?
        }
        struct Group: Decodable, Equatable, Identifiable { let id: String; var label: String?; let rows: [Row] }
        let groups: [Group]
        var activeId, status, footer: String?
    }
    struct Permission: Decodable, Equatable {
        struct Row: Decodable, Equatable, Identifiable { let id, label, detail: String; let selected: Bool }
        let label, help: String
        let fullAccess: Bool
        let rows: [Row]
    }
    struct Model: Decodable, Equatable {
        struct Notice: Decodable, Equatable { let label, detail: String }
        struct Listed: Decodable, Equatable {
            let slug, name: String
            let levels: [ChatModelTraits.Level]
            var defaultEffort: String?
        }
        struct Agent: Decodable, Equatable { let provider: String; let loading: Bool; let models: [Listed] }
        let provider, model, label: String
        var status, contextLabel: String?
        var fastNotice: Notice?
        let traits: ChatModelTraits
        let agents: [Agent]
    }
    struct Meter: Decodable, Equatable { var percent: Double?; let label, title: String; let lines: [String] }
    private struct Text: Decodable { let value: String; let cursor, seq: Int }

    /// Names the draft in the box. Dictation ends with it: one draft's words never go into the next.
    private(set) var draftID = UUID()
    @ObservationIgnored let dictation: ComposerDictation
    private(set) var inputContext = ""
    var sharingDraft: Bool { editable && inputContext.isEmpty }
    /// The page has said what the box holds: until then it is drawn, empty, and takes nothing.
    private(set) var told = false
    private(set) var text = ""
    /// Where the page put the caret, with text of its own.
    private(set) var caret = 0
    private(set) var placeholder = ""
    private(set) var disabled = false
    private(set) var collapsesPaste: Paste?
    private(set) var takesFiles = false
    private(set) var filesLabel = ""
    private(set) var action: Action?
    private(set) var mode: Mode?
    private(set) var extras: [Extra] = []
    private(set) var attachments: [Attachment] = []
    /// Images still being prepared, in words.
    private(set) var preparing: String?
    private(set) var menu: Menu?
    private(set) var permission: Permission?
    private(set) var model: Model?
    private(set) var meter: Meter?
    private(set) var thumbnails: [String: NSImage] = [:]
    /// The model panel is up, by its button or by the page ("Change model").
    var choosingModel = false

    var editable: Bool { told && !disabled }

    /// The field on screen, which a view makes and lets go of.
    @ObservationIgnored weak var field: ComposerTextView?
    /// Sends the page what the person did; and the files they added.
    @ObservationIgnored var tell: ([String: JSONValue]) -> Void = { _ in }
    @ObservationIgnored var add: (ChatPageFiles) -> Void = { _ in }

    /// The number of the last change sent, and what was sent under the last few.
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var sent: [Int: String] = [:]
    @ObservationIgnored private var last: (text: String, cursor: Int, collapsed: Bool)?

    init(dictation: ComposerDictation? = nil) { self.dictation = dictation ?? ComposerDictation() }

    // MARK: Page → box

    /// Parts of the box that changed; null for a chat with no box.
    func receive(_ state: JSONValue) {
        guard case .object(let parts) = state else { return reset() }
        if let context = parts["inputContext"]?.string, context != inputContext {
            dictation.drop()
            draftID = UUID()
            inputContext = context
            sent = [:]
            last = nil
            told = false
        }
        for (name, value) in parts {
            switch name {
            case "text": if let text = try? value.decode(Text.self) { take(text) }
            case "placeholder": set(\.placeholder, value.string ?? "")
            case "disabled": set(\.disabled, value.bool ?? false)
            case "collapsesPaste": set(\.collapsesPaste, try? value.decode())
            case "takesFiles": set(\.takesFiles, value.bool ?? false)
            case "filesLabel": set(\.filesLabel, value.string ?? "")
            case "action": set(\.action, try? value.decode())
            case "mode": set(\.mode, try? value.decode())
            case "extras": set(\.extras, (try? value.decode()) ?? [])
            case "attachments":
                set(\.attachments, (try? value.decode()) ?? [])
                let images = Set(attachments.map(\.id))
                if thumbnails.keys.contains(where: { !images.contains($0) }) { thumbnails = thumbnails.filter { images.contains($0.key) } }
            case "preparing": set(\.preparing, value.string)
            case "menu": set(\.menu, try? value.decode())
            case "permission": set(\.permission, try? value.decode())
            case "model": set(\.model, try? value.decode())
            case "context": set(\.meter, try? value.decode())
            default: break
            }
        }
    }

    private func set<Value: Equatable>(_ part: ReferenceWritableKeyPath<ChatPageComposer, Value>, _ value: Value) {
        if self[keyPath: part] != value { self[keyPath: part] = value }
    }

    private func take(_ told: Text) {
        // The first word of a chat, or of a page loaded again, is taken as it is.
        guard self.told else {
            seq = told.seq
            sent = [seq: told.value]
            self.told = true
            return show(told.value, caret: told.cursor)
        }
        if told.seq == seq {
            if told.value != text { show(told.value, caret: told.cursor) }
        } else if let was = sent[told.seq], was != told.value, text.hasPrefix(was) {
            // The page changed what it had while more was written after it: the message went as the
            // next one was begun. What was written since stays.
            let more = String(text.dropFirst(was.count))
            show(told.value + more, caret: (told.value as NSString).length + (more as NSString).length)
            edit(text, cursor: caret, collapsed: true)
        }
    }

    private func show(_ value: String, caret: Int) {
        self.caret = caret
        text = value
        last = nil
    }

    func receiveThumbnail(id: String, dataURL: String) {
        guard attachments.contains(where: { $0.id == id }), let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])), let image = NSImage(data: data) else { return }
        thumbnails[id] = image
    }

    /// The page asks for the keyboard: given from the page's own controls or from nothing, never taken
    /// from the terminal, the sidebar or another field.
    func focusAsked(cursor: Int?, page: NSView?) {
        guard editable, let field, let window = field.window, window.isKeyWindow else { return }
        let responder = window.firstResponder
        let free = responder === window || (page.map { page in (responder as? NSView)?.isDescendant(of: page) ?? false } ?? false)
        guard free || responder === field else { return }
        if responder !== field { window.makeFirstResponder(field) }
        guard let cursor else { return }
        // After the text that came with it is in the field.
        DispatchQueue.main.async { [weak field] in
            guard let field, !field.hasMarkedText() else { return }
            field.setSelectedRange(NSRange(location: min(cursor, (field.string as NSString).length), length: 0))
        }
    }

    /// Gives the field the keyboard; false with no field on screen.
    @discardableResult func takeKeyboard() -> Bool {
        guard let field, let window = field.window, !field.isHiddenOrHasHiddenAncestor else { return false }
        return window.makeFirstResponder(field)
    }

    /// Off the page, or the page went: nothing is known until it speaks again.
    func reset() {
        dictation.drop()
        draftID = UUID()
        inputContext = ""
        told = false
        (text, caret, placeholder, disabled, takesFiles) = ("", 0, "", false, false)
        (collapsesPaste, action, mode, preparing, menu, permission, model, meter) = (nil, nil, nil, nil, nil, nil, nil, nil)
        (extras, attachments, thumbnails, choosingModel) = ([], [], [:], false)
        sent = [:]; last = nil
    }

    // MARK: Box → page

    /// The field's text and caret, as they are now.
    func edit(_ value: String, cursor: Int, collapsed: Bool) {
        guard editable, last.map({ $0 != (value, cursor, collapsed) }) ?? true else { return }
        last = (value, cursor, collapsed)
        seq += 1
        sent[seq] = value
        sent[seq - 32] = nil
        caret = cursor
        if text != value { text = value }
        tell(["type": "edit", "inputContext": .string(inputContext), "seq": .number(Double(seq)), "text": .string(value), "cursor": .number(Double(cursor)), "collapsed": .bool(collapsed)])
    }

    func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) {
        tell(["type": "key", "inputContext": .string(inputContext), "key": .string(key), "shift": .bool(modifiers.contains(.shift)), "meta": .bool(modifiers.contains(.command)),
              "ctrl": .bool(modifiers.contains(.control)), "alt": .bool(modifiers.contains(.option))])
    }

    func act() {
        guard let action, action.enabled else { return }
        tell(["type": .string(action.kind == .next ? "send" : action.kind.rawValue)])
    }
    func closeMenu() { tell(["type": "closeMenu"]) }
    func find() { tell(["type": "find"]) }
    func pick(_ row: Menu.Row) { tell(["type": "pick", "id": .string(row.id)]) }
    func highlight(_ row: Menu.Row) { if menu?.activeId != row.id { tell(["type": "highlight", "id": .string(row.id)]) } }
    func setPermission(_ mode: String) { tell(["type": "permission", "mode": .string(mode)]) }
    func toggle(_ extra: Extra) {
        tell(extra.id == "fast" ? ["type": "fast"] : ["type": "interaction", "mode": .string(extra.on ? "default" : extra.id)])
    }
    func leaveMode() { tell(["type": "interaction", "mode": "default"]) }
    func remove(_ attachment: Attachment) { tell(["type": "remove", "kind": .string(attachment.kind), "id": .string(attachment.id)]) }
    func open(_ attachment: Attachment) {
        if attachment.kind == "image" { tell(["type": "expand", "id": .string(attachment.id)]) }
        if attachment.show != nil { tell(["type": "show", "id": .string(attachment.id)]) }
    }
    /// The model panel is up: its lists are read again if they are old, or were never had.
    func modelsOpened() { tell(["type": "models"]) }
    func meterOpened(_ open: Bool) { tell(["type": "meter", "open": .bool(open)]) }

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

    // MARK: With no page

    /// The app itself is the box's other half: it can be written in at once.
    func begin(placeholder: String, takesFiles: Bool, filesLabel: String) {
        set(\.placeholder, placeholder); set(\.takesFiles, takesFiles); set(\.filesLabel, filesLabel)
        set(\.told, true)
    }
    func show(action: Action?) { set(\.action, action) }
    func show(menu: Menu?) { set(\.menu, menu) }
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

    func addDropped(_ providers: [NSItemProvider]) -> Bool {
        guard takesFiles else { return false }
        var accepted = false
        for provider in providers {
            // A file first: an image dragged off a web page also offers its web address.
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor [weak self] in self?.add([url]) } }
                }
            } else if let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .image) }) {
                accepted = true
                _ = provider.loadDataRepresentation(for: type) { data, _ in
                    if let data { Task { @MainActor [weak self] in self?.add(images: [(data, type)]) } }
                }
            }
        }
        return accepted
    }

    /// A paste too long to read in the field goes beside the message instead.
    func addLongText(from pasteboard: NSPasteboard) -> Bool {
        guard let limit = collapsesPaste, let text = pasteboard.string(forType: .string) else { return false }
        guard text.count >= limit.characters || text.split(separator: "\n", omittingEmptySubsequences: false).count >= limit.lines else { return false }
        tell(["type": "paste", "text": .string(text)])
        return true
    }
}

extension ChatPageComposer: DictationField {
    var dictationText: String { text }
    var dictationCaret: Int? { caret }
    var dictationSelects: Bool { last?.collapsed == false }
    func showDictation(_ text: String, caret: Int) { edit(text, cursor: caret, collapsed: true) }
    /// The page applies edits synchronously before the next note. "send" invokes its regular submission
    /// handler, never the current Stop action. With ⌘ or ⌃ it is the page's own Return, which sends the
    /// other way of the two (queued, or into the turn under way).
    func sendDictation(_ keys: NSEvent.ModifierFlags) {
        guard editable else { return }
        if keys.isDisjoint(with: [.command, .control]) {
            tell(["type": "send", "inputContext": .string(inputContext)])
        } else {
            press("Enter", keys)
        }
    }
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
