import Foundation
import JavaScriptCore

/// A chat as the rows the chat view draws: Synara's own code, which the Mac's page runs too, built beside that page as
/// `TranscriptRows.js` (`macos/web/chat/src/transcriptRows.ts`) and run here in JavaScriptCore, off the main thread, with
/// no page, network or Mac in its reach. It keeps one chat at a time, with what the reader opened in it.
actor ChatRows {
    static let shared = ChatRows(script: bundled)

    static var bundled: URL? { Bundle.main.url(forResource: "TranscriptRows", withExtension: "js", subdirectory: "ChatPage") }

    private let script: URL?
    private var page: JSValue?
    private var failed = false

    init(script: URL?) { self.script = script }

    /// The rows of the thread snapshot `json`, as JSON; nil when it cannot be read.
    func load(_ json: String) -> String? { call("load", json, Locale.current.identifier(.bcp47)) }
    /// The rows once the one of `key` is opened, or closed.
    func toggle(_ key: String) -> String? { call("toggle", key) }

    private func call(_ name: String, _ arguments: Any...) -> String? {
        guard let page = open(), let context = page.context else { return nil }
        context.exception = nil
        let rows = page.invokeMethod(name, withArguments: arguments)
        guard context.exception == nil, let rows, rows.isString else {
            #if DEBUG
            print("Chat rows:", context.exception?.toString() ?? "no rows")
            #endif
            return nil
        }
        return rows.toString()
    }

    private func open() -> JSValue? {
        if let page { return page }
        guard !failed, let script, let source = try? String(contentsOf: script, encoding: .utf8), let context = JSContext() else { return nil }
        context.evaluateScript(source, withSourceURL: script)
        let page = context.objectForKeyedSubscript("cascadeTranscript")
        guard context.exception == nil, let page, page.isObject else {
            failed = true
            return nil
        }
        self.page = page
        return page
    }
}
