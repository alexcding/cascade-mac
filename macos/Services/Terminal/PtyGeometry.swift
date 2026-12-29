import Foundation

/// How large a terminal is, in cells.
struct PtyGrid: Equatable, Sendable {
    let cols: UInt16
    let rows: UInt16
    /// What a paired Mac may ask for: neither a sliver, which a window passing through one leaves, nor past what any screen has.
    var isUsable: Bool { (20...500).contains(cols) && (5...300).contains(rows) }
}

struct PtyGeometry: Codable, Sendable, Equatable {
    let cols: UInt16
    let rows: UInt16
    let cellWidthPixels: UInt32
    let cellHeightPixels: UInt32

    func validate() throws {
        guard cols > 0, rows > 0, cols <= 4096, rows <= 4096,
              UInt32(cols) * UInt32(rows) <= 1024 * 1024,
              cellWidthPixels > 0, cellHeightPixels > 0,
              UInt64(cols) * UInt64(cellWidthPixels) <= UInt16.max,
              UInt64(rows) * UInt64(cellHeightPixels) <= UInt16.max else {
            throw PtyError.connection(String(localized: "The terminal geometry exceeds the supported grid or pixel dimensions."))
        }
    }
}
