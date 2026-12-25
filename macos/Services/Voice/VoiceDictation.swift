import AppKit
import WebKit

/// Where a phrase that is not a request goes when the person is typing: into what has the keyboard
/// focus, at the caret, as dictation. Only Cascade's own focus, and only while Cascade is in front:
/// with another app in front, the person types there. What the Mac plays itself never reaches the
/// model as a phrase (the microphone is heard echo-cancelled, `SpeechVoiceListener`), so a video's
/// words are not dictated.
@MainActor enum VoiceDictation {
    struct Focus: Equatable {
        let responder: ObjectIdentifier
        var pageField: String?
    }

    /// What has the focus, when it takes dictation: a field, a text area, a terminal or a page's field.
    @MainActor enum Target {
        case text(NSTextView)
        case terminal(NSResponder, VoiceTerminals.Writer)
        case page(WKWebView, String)

        var responder: NSResponder {
            switch self {
            case .text(let editor): editor
            case .terminal(let responder, _): responder
            case .page(let page, _): page
            }
        }

        /// What the text goes into: a field's own control, as its editor is the window's, shared by
        /// every field in it; else the view itself.
        var identity: Focus {
            if case .text(let editor) = self, let field = editor.delegate as? NSTextField { return Focus(responder: ObjectIdentifier(field)) }
            if case .page(let page, let field) = self { return Focus(responder: ObjectIdentifier(page), pageField: field) }
            return Focus(responder: ObjectIdentifier(responder))
        }

        var name: String {
            switch self {
            case .text(let editor): editor.delegate is NSTextField ? "a text field" : editor is ComposerTextView ? "a message box" : "a text area"
            case .terminal: "a terminal"
            case .page: "a field of a page"
            }
        }
    }

    /// Whether a phrase begun now may run long, as dictation does: the focus takes it (a page's field
    /// asked of the page), and it would not be refused there (`refusesTerminal`). Asked as a phrase
    /// begins, while it is still being said, so no phrase waits for it.
    static func mayRunLong() async -> Bool {
        guard let target = await target() else { return false }
        if case .terminal = target, refusesTerminal() { return false }
        return true
    }

    /// Whether dictation into a terminal is refused now: an agent waits, or may wait, for a
    /// permission answer. The app sets it when voice control starts.
    static var refusesTerminal: @MainActor () -> Bool = { false }

    /// The focus, if dictation would go to it now.
    static func target(live: Bool = false) async -> Target? {
        // Live requests come from WebRTC's echo-cancelled track and require a client handoff.
        guard live || VoiceEcho.cancelled.withLock({ $0 }), NSApp?.isActive == true, let window = NSApp.keyWindow, let responder = window.firstResponder, !(responder is NSWindow) else { return nil }
        if AppControl.isTerminal(responder) {
            return VoiceTerminals.writer(for: responder).map { .terminal(responder, $0) }
        }
        if let editor = responder as? NSTextView {
            // Never a password: a secure field's editor is its own.
            guard editor.isEditable, !(editor.delegate is NSSecureTextField) else { return nil }
            return .text(editor)
        }
        if let page = responder as? WKWebView {
            let field = try? await page.evaluateJavaScript(focusedField, in: nil, contentWorld: .defaultClient) as? String
            guard let field, NSApp.isActive, NSApp.keyWindow?.firstResponder === page else { return nil }
            return .page(page, field)
        }
        return nil
    }

    /// The focus a turn offered for dictation: what is dictated goes there or nowhere, so a click
    /// elsewhere while the model thinks never takes it (a terminal, at an agent's prompt).
    private static var offered: Focus?

    /// The focus, if dictation would go to it now, remembered as the one offered.
    static func offer(live: Bool = false) async -> Target? {
        let found = await target(live: live)
        guard !Task.isCancelled else { return nil }
        offered = found.map(\.identity)
        return found
    }

    /// Writes `text` at the caret, with a space before it where the text there runs on.
    /// `refuse` says why it may not go to this target (an agent asking in that terminal), or nil.
    static func dictate(_ text: String, live: Bool = false, refuse: (Target) -> String? = { _ in nil }) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let target = await target(live: live), offered == target.identity else {
            throw BackendError.operation(String(localized: "Nothing was dictated: the focus moved, or this phrase was already written."))
        }
        try Task.checkCancellation()
        // One phrase, one piece: the offer is spent.
        offered = nil
        if let reason = refuse(target) { throw BackendError.operation(reason) }
        switch target {
        case .text(let editor):
            let string = editor.string as NSString
            // At the end of what is selected, never over it: a selection is not text to be replaced.
            let selected = editor.selectedRange()
            let caret = NSRange(location: NSMaxRange(selected), length: 0)
            let before = caret.location > 0 && caret.location <= string.length
                ? string.substring(with: string.rangeOfComposedCharacterSequence(at: caret.location - 1)).last : nil
            editor.insertText(spaced(text, after: before), replacementRange: caret)
            remember(nil)
        case .terminal(let responder, let writer):
            // A terminal tells no caret: what was last dictated into it, a moment ago, is what is before it.
            let id = ObjectIdentifier(responder)
            let before = last.flatMap { $0.target == id && Date().timeIntervalSince($0.at) < runsOn ? $0.end : nil }
            try await VoiceTerminals.type(spaced(text, after: before), submit: false, with: writer)
            remember((id, text.last, Date()))
        case .page(let page, let field):
            // Spaced by the same rule as a field and a terminal, from what the page says is before its caret.
            let before = (try? await page.evaluateJavaScript(beforeCaret, in: nil, contentWorld: .defaultClient) as? String)?.last
            try Task.checkCancellation()
            guard NSApp.isActive, NSApp.keyWindow?.firstResponder === page else { throw AppControl.Failure.nothingFocused }
            let done = try? await page.evaluateJavaScript(insert(spaced(text, after: before), field: field), in: nil, contentWorld: .defaultClient) as? Bool
            guard done == true else { throw BackendError.operation(String(localized: "The page's field took no text.")) }
            remember(nil)
        }
    }

    /// How long after a piece of dictation into a terminal the next is taken to run on from it.
    /// Short: the person may have sent it or typed there since, which nothing here hears.
    private static let runsOn: TimeInterval = 20
    private static var last: (target: ObjectIdentifier, end: Character?, at: Date)?
    /// Something else was typed or sent into a terminal: what is before its caret is no longer known.
    static func forget() { last = nil }
    private static func remember(_ piece: (ObjectIdentifier, Character?, Date)?) {
        last = piece.map { (target: $0.0, end: $0.1, at: $0.2) }
    }

    /// The text, with a space before it when what is before the caret runs on: none at the start, after
    /// a space or an opening bracket, before closing punctuation, or beside Chinese or Japanese, which
    /// write no spaces. Fields, terminals and pages alike.
    static func spaced(_ text: String, after before: Character?) -> String {
        guard let before, let first = text.first, !before.isWhitespace, !first.isWhitespace,
              !".,!?;:)]}%…’”".contains(first), !"([\"“‘/".contains(before),
              !unspaced(before), !unspaced(first) else { return text }
        return " " + text
    }

    /// Han, kana and full-width punctuation.
    private static func unspaced(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F: true
            default: false
            }
        }
    }

    // MARK: Pages

    /// A web view can host many fields. Keep their identities in the isolated
    /// script world and recheck the same element inside the insertion script.
    static var focusedField: String { """
        (() => {
          const el = document.activeElement;
          if (!el || el === document.body) return false;
          const tag = el.tagName.toLowerCase();
          if (el.type === 'password' || (el.getAttribute('autocomplete') || '').split(/\\s+/).some(t => /^(cc-|one-time-code$|current-password$|new-password$)/.test(t))) return false;
          const editable = !el.disabled && !el.readOnly && (el.isContentEditable || tag === 'textarea' ||
            (tag === 'input' && !['checkbox', 'radio', 'button', 'submit', 'reset', 'file', 'range', 'color', 'hidden'].includes(el.type)));
          if (!editable) return false;
          const fields = globalThis.cascadeDictationFields ??= new WeakMap();
          if (!fields.has(el)) fields.set(el, '\(UUID().uuidString)');
          return fields.get(el);
        })()
        """
    }

    /// The character before the page's caret, or "" at the start of the field.
    private static let beforeCaret = """
        (() => {
          const el = document.activeElement;
          if (!el) return '';
          if (typeof el.selectionStart === 'number') return (el.value || '').slice(0, el.selectionStart).slice(-1);
          const s = document.getSelection();
          if (s && s.rangeCount && s.anchorNode && s.anchorNode.nodeType === 3) return s.anchorNode.textContent.slice(0, s.anchorOffset).slice(-1);
          return '';
        })()
        """

    /// Inserts at the page's caret as typed, the page's own input handlers hearing it.
    static func insert(_ text: String, field: String) -> String {
        guard let id = UUID(uuidString: field) else { return "false" }
        let quoted = String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
        return "(\(focusedField)) === '\(id.uuidString)' && document.execCommand('insertText', false, \(quoted))"
    }
}
