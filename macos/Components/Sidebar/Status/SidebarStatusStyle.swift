import Foundation

/// The same geometry and sRGB palette for the Mac's AppKit sidebar and the iPhone's SwiftUI one.
enum SidebarStatusStyle {
    static let slot: CGFloat = 14
    static let ring: CGFloat = 12
    static let dot: CGFloat = 7
    static let line: CGFloat = 1.5
    static let revolution = 1.6
    static let trackOpacity = 0.25
    static let waiting: (light: UInt32, dark: UInt32) = (0xf5c000, 0xffd60a)
    static let done: (light: UInt32, dark: UInt32) = (0x1f9d68, 0x44ba82)
    static let neutral: (light: UInt32, dark: UInt32) = (0x565d68, 0xa2a2a2)
    static let claude: UInt32 = 0xd97757
    static let codex: UInt32 = 0x707af0
}
