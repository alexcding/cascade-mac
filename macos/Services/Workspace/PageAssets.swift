import AppKit
import Foundation

/// The app's own pages (`Resources/ChatPage`, built from `macos/web/chat`): the working-changes diff, the Simulator's device
/// panel and Pull Requests. Their code highlighter splits into chunks loaded on demand, so any plain file name in that folder is
/// served; nothing outside it, and nothing but html, css and js.
enum PageAssets {
    static let scheme = "cascade-chat"
    static let bundle = Bundle(for: PageBundle.self)
    private static let types = ["html": "text/html", "css": "text/css", "js": "text/javascript"]

    #if DEBUG
    /// The unit-test bundle compiles these sources but carries no app resources, so tests point
    /// this at `Resources/ChatPage` in the source tree. A release build has no such switch.
    nonisolated(unsafe) static var directoryOverride: URL?
    #else
    static var directoryOverride: URL? { nil }
    #endif

    static func data(for url: URL) -> (Data, String)? {
        let name = url.lastPathComponent
        guard url.scheme == scheme, url.host == "page", url.path == "/\(name)",
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }),
              !name.hasPrefix("."), let type = types[url.pathExtension] else { return nil }
        let stem = (name as NSString).deletingPathExtension
        // A synchronized resource folder may or may not keep its directory in the bundle.
        guard let file = directoryOverride?.appendingPathComponent(name)
                ?? bundle.url(forResource: stem, withExtension: url.pathExtension, subdirectory: "ChatPage")
                ?? bundle.url(forResource: stem, withExtension: url.pathExtension),
              let data = try? Data(contentsOf: file) else { return nil }
        return (data, type)
    }

    /// The pane's colour in an appearance (`Theme.paneBackground`), `#rrggbb`: what a page takes for its ground.
    static func surface(in appearance: NSAppearance) -> String {
        // sRGB either way: a component read off a catalog or grey colour throws.
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var color = NSColor(srgbRed: dark ? 0 : 1, green: dark ? 0 : 1, blue: dark ? 0 : 1, alpha: 1)
        appearance.performAsCurrentDrawingAppearance {
            if let resolved = NSColor(Theme.paneBackground).usingColorSpace(.sRGB) { color = resolved }
        }
        let channel = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", channel(color.redComponent), channel(color.greenComponent), channel(color.blueComponent))
    }
}

private final class PageBundle {}

/// What a page's model sends it: a reply to one of its requests, or a push on a channel.
enum PageOutput: Equatable {
    case reply(id: String, JSONValue)
    case push(channel: String, JSONValue)

    /// The script that delivers it, through `window.nativeChat`.
    var script: String {
        switch self {
        case .reply(let id, let value):
            "window.nativeChat.reply(\(JSONValue.string(id).jsonText), \(value.jsonText))"
        case .push(let channel, let value):
            "window.nativeChat.push(\(JSONValue.string(channel).jsonText), \(value.jsonText))"
        }
    }
}
