import AppKit
import Observation

/// A message box's text, as dictation writes in it.
@MainActor protocol DictationField: AnyObject {
    var dictationText: String { get }
    var dictationCaret: Int? { get }
    /// Text is selected in the box: to be corrected, so it is left alone.
    var dictationSelects: Bool { get }
    func showDictation(_ text: String, caret: Int)
    /// `keys` are those held with the Return that asked for it, which may mean another way of sending.
    func sendDictation(_ keys: NSEvent.ModifierFlags)
    func focusForDictation()
}

/// Dictation into a message box. The words stand in the box's own text, at the caret, as they are said,
/// and are revised there until the recording's own transcript takes their place. What the person
/// corrects among them stays corrected (`DictationDraft`), and what they write around them is theirs.
@Observable @MainActor final class ComposerDictation {
    let capture: DictationCapture
    @ObservationIgnored private let exchange: DictationCapture.Exchange
    @ObservationIgnored private weak var field: (any DictationField)?
    /// The text either side of the words, and the words, with the spaces that set them apart.
    @ObservationIgnored private var head = ""
    @ObservationIgnored private var tail = ""
    @ObservationIgnored private var spoken = ""
    @ObservationIgnored private var sendKeys: NSEvent.ModifierFlags = []

    var active: Bool { capture.active }
    var failure: String? { capture.failure }

    init(capture: DictationCapture? = nil, exchange: @escaping DictationCapture.Exchange = DictationService.local) {
        self.capture = capture ?? DictationCapture()
        self.exchange = exchange
    }

    func start(in field: any DictationField) {
        guard !active else { return }
        self.field = field
        sendKeys = []
        anchor(in: field)
        capture.onPreview = { [weak self] in self?.write($0) }
        capture.onSilence = { [weak self] in self?.sendTyped() ?? false }
        capture.start(exchange: { [weak self, exchange] frame in
            let reply = try await exchange(frame)
            // Before the reply revises the words: a correction is of the words it was made to.
            self?.follow()
            // Words picked out to be corrected stand still. The next reply has all that was said meanwhile.
            if frame.action == .audio, let self, !spoken.isEmpty, self.field?.dictationSelects == true { return "" }
            return reply
        }) { [weak self] words in
            guard let self, write(words), let field = self.field else { return }
            if capture.shouldSend { field.sendDictation(sendKeys) } else { field.focusForDictation() }
        }
        // Return, Escape and corrections are the field's while the microphone is on.
        field.focusForDictation()
    }

    /// Stops the microphone. The words stay in the box, or are sent once they are transcribed.
    func finish(send: Bool = false) { capture.finish(send: send) }

    /// Stops and takes back what was said. A file put among the words stays.
    func cancel() {
        guard active else { return }
        if follow(), !spoken.isEmpty {
            let files = spoken.filter { $0 == ChatCompletion.fileMark }
            field?.showDictation(head + files + tail, caret: (head + files).utf16.count)
        }
        capture.cancel()
    }

    /// Stops and leaves the box as it stands: its message is on its way, or the box has gone.
    func drop() {
        if active { capture.cancel() }
        clearFailure()
    }

    /// Send was pressed, by Return or the arrow. True when dictation sends the message itself, once the
    /// last words are written.
    func takesSend(_ keys: NSEvent.ModifierFlags = []) -> Bool {
        switch capture.phase {
        case .listening, .finishing:
            sendKeys = keys
            finish(send: true)
            return true
        case .preparing: drop()
        case .idle: clearFailure()
        }
        return false
    }

    /// Return was for what the person typed, when nothing was said.
    private func sendTyped() -> Bool {
        guard capture.shouldSend, spoken.isEmpty, let field, field.dictationText.contains(where: { !$0.isWhitespace }) else { return false }
        field.sendDictation(sendKeys)
        return true
    }

    func clearFailure() { if capture.failure != nil { capture.failure = nil } }

    /// The words go in at the caret.
    private func anchor(in field: any DictationField) {
        let text = field.dictationText
        let range = NSRange(location: field.dictationCaret ?? text.utf16.count, length: 0)
        let point = Range(range, in: text)?.lowerBound ?? text.endIndex
        (head, tail, spoken) = (String(text[..<point]), String(text[point...]), "")
    }

    /// Takes up what the person changed since the words were last written. A change among the words
    /// corrects them; anything written beside them is the person's own, never taken back or revised. With
    /// no telling where the words are any more, dictation stops and the text is left to them.
    @discardableResult private func follow() -> Bool {
        guard active, let field else { return false }
        // Nothing said yet: wherever the person writes meanwhile.
        if spoken.isEmpty, capture.preview.isEmpty { anchor(in: field); return true }
        let now = field.dictationText
        guard now != head + spoken + tail else { return true }
        let new = Array(now), words = Array(spoken), old = Array(head) + words + Array(tail)
        let from = head.count, to = from + words.count
        // What was changed: `start..<end` of the old text, which now reads `start..<until`.
        let start = zip(old, new).prefix { $0 == $1 }.count
        let same = zip(old[start...].reversed(), new[start...].reversed()).prefix { $0 == $1 }.count
        let end = old.count - same, until = new.count - same
        if start > to || start == to && (!words.isEmpty || end > to) {
            // Letters typed straight onto the last word correct it ("test", "tests").
            var typed = to
            if start == to, end == to, words.last?.isWhitespace == false {
                while typed < until, new[typed].isCased || new[typed].isNumber || new[typed].isPunctuation { typed += 1 }
            }
            tail = String(new[typed...])
            if typed > to { correct(String(new[from..<typed])) }
        } else if end <= from {
            head = String(new[..<(new.count - (old.count - from))])
        } else if start >= from, end <= to {
            correct(String(new[from..<(new.count - (old.count - to))]))
        } else if !words.isEmpty, let place = now.range(of: spoken), now.range(of: spoken, range: place.upperBound..<now.endIndex) == nil {
            // Written on both sides of them at once.
            (head, tail) = (String(now[..<place.lowerBound]), String(now[place.upperBound...]))
        } else {
            drop()
            return false
        }
        return true
    }

    private func correct(_ words: String) {
        spoken = words
        capture.preview = words.trimmingCharacters(in: .whitespaces)
    }

    /// Where the caret stands after `words`: before the space that sets them apart from what follows.
    private func end(of words: String) -> Int {
        head.utf16.count + words.utf16.count - (words.last == " " ? 1 : 0)
    }

    @discardableResult private func write(_ words: String) -> Bool {
        guard follow(), let field else { return false }
        let before = end(of: spoken)
        let result = DictationCapture.inserting(words, into: head + tail, at: head.utf16.count)
        let next = words.isEmpty ? "" : String(result.text.dropFirst(head.count).dropLast(tail.count))
        guard next != spoken else { return true }
        // The caret goes on with the words, unless the person has put it somewhere else.
        var caret = end(of: next)
        if let old = field.dictationCaret, old != before {
            caret = old < before ? min(old, caret) : old - before + caret
        }
        spoken = next
        field.showDictation(head + next + tail, caret: caret)
        return true
    }
}
