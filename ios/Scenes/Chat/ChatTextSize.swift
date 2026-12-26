import CoreGraphics

/// The size of a chat's text, which a pinch changes and Settings has.
enum ChatTextSize {
    static let range = 14...24

    static func pinched(_ start: Int, scale: CGFloat) -> Int {
        let value = CGFloat(start) * scale
        return Int(min(CGFloat(range.upperBound), max(CGFloat(range.lowerBound), value)).rounded())
    }
}
