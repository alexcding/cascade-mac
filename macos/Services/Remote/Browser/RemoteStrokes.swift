import AppKit
import WebKit

extension RemoteStroke {
    /// A key's code on an ANSI keyboard, which is what Cascade and WebKit know it by, and the character AppKit gives it.
    private static let named: [Key: (code: UInt16, character: Int)] = [
        .enter: (36, 0x0D), .tab: (48, 0x09), .escape: (53, 0x1B), .delete: (51, 0x7F), .forwardDelete: (117, NSDeleteFunctionKey),
        .left: (123, NSLeftArrowFunctionKey), .right: (124, NSRightArrowFunctionKey), .down: (125, NSDownArrowFunctionKey), .up: (126, NSUpArrowFunctionKey),
        .home: (115, NSHomeFunctionKey), .end: (119, NSEndFunctionKey), .pageUp: (116, NSPageUpFunctionKey), .pageDown: (121, NSPageDownFunctionKey),
    ]
    private static let letters: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    ]
    /// The rest a page may have a key of its own for.
    private static let others: [Character: UInt16] = [
        "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29, "=": 24, "-": 27, "]": 30, "[": 33, "'": 39, ";": 41,
        ",": 43, "/": 44, "?": 44, ".": 47, " ": 49,
    ]
    private static let flags: [(Held, NSEvent.ModifierFlags)] = [(.shift, .shift), (.control, .control), (.option, .option), (.command, .command)]

    /// The key `event` is, where it is one the other Mac is told by name; nil for one that writes something.
    init?(_ event: NSEvent) {
        let held = Self.flags.filter { event.modifierFlags.contains($0.1) }.map(\.0)
        // The keypad's Enter is the same key to a page and a terminal.
        let code = event.keyCode == 76 ? 36 : event.keyCode
        if let key = Self.named.first(where: { $0.value.code == code })?.key {
            self = .key(key, held)
        } else if held.contains(.control), !held.contains(.command), let letter = event.charactersIgnoringModifiers?.lowercased().first, Self.letters[letter] != nil {
            self = .letter(letter, held)
        } else { return nil }
    }

    /// The key as this Mac's keyboard would press it; nil for words.
    fileprivate func event(_ type: NSEvent.EventType, in window: NSWindow?) -> NSEvent? {
        guard let key else { return nil }
        var flags = Self.flags.filter { held?.contains($0.0) == true }.reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.1) }
        let code: UInt16, plain: String, typed: String
        if let name = Key(rawValue: key), let found = Self.named[name], let scalar = Unicode.Scalar(UInt32(found.character)) {
            code = found.code
            plain = String(scalar)
            // As AppKit has a backtab.
            typed = name == .tab && flags.contains(.shift) ? "\u{19}" : plain
            if found.character >= NSUpArrowFunctionKey { flags.insert(.function) }
            if [.left, .right, .up, .down].contains(name) { flags.insert(.numericPad) }
        } else if key.count == 1, let letter = key.first, let ascii = letter.asciiValue, let found = Self.letters[letter] {
            code = found
            plain = key
            typed = flags.contains(.control) ? String(Unicode.Scalar(ascii & 0x1F)) : key
        } else { return nil }
        return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                windowNumber: window?.windowNumber ?? 0, context: nil, characters: typed, charactersIgnoringModifiers: plain,
                                isARepeat: false, keyCode: code)
    }

    /// One plain character as its key, for a page that listens for keys with no field to write in.
    fileprivate static func press(_ text: String, _ type: NSEvent.EventType, in window: NSWindow?) -> NSEvent? {
        guard text.count == 1, let character = text.lowercased().first, let code = letters[character] ?? others[character] else { return nil }
        return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: text == text.lowercased() && text != "?" ? [] : .shift,
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window?.windowNumber ?? 0, context: nil,
                                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
    }
}

/// What a paired Mac typed is given to the view itself: never to the app's event queue, and without this Mac's keyboard going anywhere.
extension WKWebView {
    func type(_ stroke: RemoteStroke) {
        if let text = stroke.text {
            // In a field, words are put in as an input method does it: this Mac's own, which may write
            // another script, never sees them. With no field they are keys, for a page with keys of its own.
            if inputContext == nil {
                for character in text {
                    guard let down = RemoteStroke.press(String(character), .keyDown, in: window),
                          let up = RemoteStroke.press(String(character), .keyUp, in: window) else { continue }
                    keyDown(with: down)
                    keyUp(with: up)
                }
            } else {
                (self as Any as? NSTextInputClient)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            return
        }
        if stroke.held?.contains(.command) == true, RemoteStroke.Key(rawValue: stroke.key ?? "") == nil {
            // The one command that is of the field alone: this Mac's clipboard is not the other's.
            if stroke.key == "a" { selectAll(nil) }
            return
        }
        guard let down = stroke.event(.keyDown, in: window), let up = stroke.event(.keyUp, in: window) else { return }
        keyDown(with: down)
        keyUp(with: up)
    }
}

extension WorkspaceTerminalView {
    func type(_ stroke: RemoteStroke) {
        if let text = stroke.text {
            // Lines are pasted, as they are here: the shell is told they are, and does not run each.
            if text.contains(where: { $0 == "\n" || $0 == "\t" }) { paste(text: text) }
            else { insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            return
        }
        var stroke = stroke
        if stroke.held?.contains(.command) == true {
            // As ⌘ with these does in a terminal here (`performKeyEquivalent`).
            guard let letter = ["left": "a", "right": "e", "delete": "u"][stroke.key ?? ""] else { return }
            stroke = .init(key: letter, held: [.control])
        }
        if let down = stroke.event(.keyDown, in: window) { keyDown(with: down) }
    }
}
