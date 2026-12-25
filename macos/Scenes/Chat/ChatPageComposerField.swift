import AppKit
import SwiftUI

/// The text of a chat's message box: New Task's field (`ComposerScrollView`), whose keys go to the page
/// first where Synara gives them a meaning — Return, the arrows and Tab in a menu, Up and Down through
/// the prompts sent before. A key the page has no use for comes back, and does here what it does in any
/// text.
struct ChatPageComposerField: NSViewRepresentable {
    let composer: ChatPageComposer
    // Passed in, not read off `composer` here, so the view that owns this one updates it when they change.
    let text: String
    let caret: Int
    let placeholder: String
    let editable: Bool
    let fontSize: CGFloat
    @Binding var dropTargeted: Bool
    /// ⌘F: the keyboard goes to the page, which opens its find bar.
    let find: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(composer) }

    func makeNSView(context: Context) -> ComposerScrollView {
        let view = ComposerScrollView(frame: .zero)
        view.textView.delegate = context.coordinator
        view.textView.composer = context.coordinator
        view.textView.setAccessibilityIdentifier("chat-composer")
        context.coordinator.textView = view.textView
        return view
    }

    func updateNSView(_ view: ComposerScrollView, context: Context) {
        let coordinator = context.coordinator, field = view.textView
        coordinator.composer = composer
        coordinator.find = find
        coordinator.targeted = { if dropTargeted != $0 { dropTargeted = $0 } }
        composer.field = field
        field.placeholder = placeholder
        field.setTextFont(.systemFont(ofSize: fontSize))
        if field.isEditable != editable {
            field.isEditable = editable
            // One that had the keyboard while the chat was read draws its caret now.
            if editable, field.window?.firstResponder === field { field.updateInsertionPointStateAndRestartTimer(true) }
        }
        coordinator.show(text, caret: caret)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, ComposerTextHandling {
        var composer: ChatPageComposer
        weak var textView: ComposerTextView?
        var find: () -> Void = {}
        var targeted: (Bool) -> Void = { _ in }
        /// Set while the page's text is being put in the field, which is not an edit to report.
        private var applying = false

        init(_ composer: ChatPageComposer) { self.composer = composer }

        func show(_ text: String, caret: Int) {
            guard let textView, textView.string != text, !textView.hasMarkedText() else { return }
            applying = true
            let whole = NSRange(location: 0, length: (textView.string as NSString).length)
            // Past `isEditable`: the page's own text goes in whether or not the person may type.
            if textView.shouldChangeText(in: whole, replacementString: text) || !textView.isEditable {
                textView.textStorage?.replaceCharacters(in: whole, with: NSAttributedString(string: text, attributes: textView.textAttributes))
                textView.didChangeText()
            }
            textView.setSelectedRange(NSRange(location: min(caret, (text as NSString).length), length: 0))
            textView.typingAttributes = textView.textAttributes
            applying = false
            (textView.enclosingScrollView as? ComposerScrollView)?.textChanged()
        }

        private func report() {
            // Text still being composed (an input method's) is not written yet.
            guard !applying, let textView, !textView.hasMarkedText() else { return }
            let selection = textView.selectedRange()
            composer.edit(textView.string, cursor: NSMaxRange(selection), collapsed: selection.length == 0)
        }

        func textDidChange(_ notification: Notification) {
            report()
            (textView?.enclosingScrollView as? ComposerScrollView)?.textChanged()
        }
        func textViewDidChangeSelection(_ notification: Notification) { report() }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let menu = composer.menu != nil
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                guard menu || onEdgeLine(top: true) else { return false }
                composer.press("ArrowUp")
            case #selector(NSResponder.moveDown(_:)):
                guard menu || onEdgeLine(top: false) else { return false }
                composer.press("ArrowDown")
            case #selector(NSResponder.insertTab(_:)):
                if menu { composer.press("Tab") } else { textView.window?.selectNextKeyView(nil) }
            case #selector(NSResponder.insertBacktab(_:)):
                textView.window?.selectPreviousKeyView(nil)
            case #selector(NSResponder.cancelOperation(_:)):
                // Never the system's word completion, which Escape opens in a text view.
                if menu { composer.closeMenu() } else if composer.dictation.active { composer.dictation.cancel() } else { textView.nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil) }
            case #selector(NSResponder.complete(_:)):
                break
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent.map({ $0.type == .keyDown && !$0.modifierFlags.isDisjoint(with: [.shift, .option]) }) ?? false {
                    insert("\n")
                } else {
                    report()
                    if menu || !composer.dictation.takesSend() { composer.press("Enter") }
                }
            case #selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                insert("\n")
            default:
                return false
            }
            return true
        }

        /// A key the page left alone.
        func perform(_ key: String) {
            guard let textView else { return }
            switch key {
            case "ArrowUp": textView.moveUp(nil)
            case "ArrowDown": textView.moveDown(nil)
            case "Tab": textView.window?.selectNextKeyView(nil)
            case "Enter": insert("\n")
            case "Slash": insert("/")
            default: break
            }
        }

        private func insert(_ text: String) {
            guard let textView, textView.isEditable else { return }
            textView.insertText(text, replacementRange: textView.selectedRange())
        }

        /// The caret, with nothing selected, is on the first line drawn, or the last.
        private func onEdgeLine(top: Bool) -> Bool {
            guard let textView, let layout = textView.layoutManager else { return false }
            let selection = textView.selectedRange()
            guard selection.length == 0 else { return false }
            guard layout.numberOfGlyphs > 0 else { return true }
            let end = (textView.string as NSString).length
            func line(_ location: Int) -> CGFloat {
                // Past a last line break the caret has a line of its own.
                if location == end, layout.extraLineFragmentTextContainer != nil { return layout.extraLineFragmentRect.minY }
                return layout.lineFragmentRect(forGlyphAt: min(layout.glyphIndexForCharacter(at: location), layout.numberOfGlyphs - 1), effectiveRange: nil).minY
            }
            return line(selection.location) == line(top ? 0 : end)
        }

        // MARK: ComposerTextHandling

        /// The keys with ⌘ or ⌃ the page has a meaning for, and the second of two slashes.
        func handles(_ event: NSEvent) -> Bool {
            guard let textView, !textView.hasMarkedText() else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if [36, 76].contains(event.keyCode), !modifiers.isDisjoint(with: [.command, .control]) {
                report()
                if composer.menu != nil || !composer.dictation.takesSend(modifiers) { composer.press("Enter", modifiers) }
                return true
            }
            if modifiers == .command, event.charactersIgnoringModifiers == "f" { find(); return true }
            if modifiers.isEmpty, event.characters == "/", textView.string == "/", composer.menu != nil { composer.press("Slash"); return true }
            return false
        }

        func pasteFiles(from pasteboard: NSPasteboard) -> Bool {
            guard composer.editable else { return false }
            return composer.addFiles(from: pasteboard) || composer.addLongText(from: pasteboard)
        }
        func carriesFiles(_ pasteboard: NSPasteboard) -> Bool { composer.carriesFiles(pasteboard) }
        func setDropTargeted(_ targeted: Bool) { self.targeted(targeted) }
    }
}
