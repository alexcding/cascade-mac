import AppKit

/// Each terminal's view, with how to write to its PTY. A terminal takes no `insertText` from
/// outside a key press (Ghostty pastes only while a key event is being handled, and the plain
/// NSResponder call goes nowhere), so voice and `cascade-control` type into one as the app's own
/// Send does: by writing to the shell. `TerminalSession` registers each view it makes.
@MainActor enum VoiceTerminals {
    private static let writers = NSMapTable<NSView, Writer>.weakToStrongObjects()

    final class Writer {
        let write: (String) async throws -> Void
        /// The rows it shows, one a line.
        let text: () async -> String?
        /// Whether its agent is asking for a permission, or may be.
        let asking: () -> Bool
        init(text: @escaping () async -> String?, asking: @escaping () -> Bool, write: @escaping (String) async throws -> Void) {
            self.text = text; self.asking = asking; self.write = write
        }
    }

    static func register(_ view: NSView, text: @escaping () async -> String? = { nil }, asking: @escaping () -> Bool = { false },
                         write: @escaping (String) async throws -> Void) {
        writers.setObject(Writer(text: text, asking: asking, write: write), forKey: view)
    }

    /// The writer of the terminal this view is, or is inside.
    static func writer(for responder: NSResponder?) -> Writer? {
        var view = responder as? NSView
        while let current = view {
            if let writer = writers.object(forKey: current) { return writer }
            view = current.superview
        }
        return nil
    }

    /// Types `text` into the terminal, then Return if asked: as a person would, the text first and
    /// Return a moment later, so a prompt that redraws on each key takes both.
    /// Only text reaches the shell: a line break would run what follows it as a second command, and an
    /// escape or a control key (Ctrl-C, Ctrl-D) does what its key does. Line breaks become spaces and
    /// the rest is dropped; Return is `submit`'s alone.
    static func type(_ text: String, submit: Bool, with writer: Writer) async throws {
        let text = plain(text)
        if !text.isEmpty { try await writer.write(text) }
        guard submit else { return }
        if !text.isEmpty { try await Task.sleep(for: .milliseconds(60)) }
        try await writer.write("\r")
    }

    static func plain(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        return String(String.UnicodeScalarView(lines.unicodeScalars.filter { scalar in
            scalar == "\t" || !(scalar.value < 0x20 || (0x7f...0x9f).contains(scalar.value))
        }))
    }
}
