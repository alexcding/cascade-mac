import AppKit

// The native counterpart of `src/renderer/css/tokens.css`. Same palette, same names, so the two
// apps stay one design. Dark mode is a pure value swap — never write a per-widget colour.
//
// A second theme is a new `ThemePalette` assigned to `Theme.palette`; call sites never change.
//
// This carries only the tokens something currently renders. `tokens.css` also defines the nav
// text, the attention dot, the per-CLI tints, the menu surface and the syntax colours; those come
// across with the first native screen that draws them, rather than shipping unused.

/// A colour with a light and a dark value, resolved at draw time from the active `NSAppearance`.
/// One instance mirrors one custom property pair in `tokens.css` (`:root` vs `[data-theme=dark]`).
struct ThemeColor: Sendable {
    let light: UInt32
    let dark: UInt32
    var lightAlpha: Double = 1
    var darkAlpha: Double = 1

    var nsColor: NSColor {
        let (light, dark, lightAlpha, darkAlpha) = (self.light, self.dark, self.lightAlpha, self.darkAlpha)
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(themeRGB: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

extension NSColor {
    fileprivate convenience init(themeRGB rgb: UInt32, alpha: Double) {
        self.init(srgbRed: Double((rgb >> 16) & 0xFF) / 255,
                  green: Double((rgb >> 8) & 0xFF) / 255,
                  blue: Double(rgb & 0xFF) / 255,
                  alpha: alpha)
    }
}

/// Every colour token one theme defines. Field names match the CSS custom properties they carry.
struct ThemePalette: Sendable {
    let surfaceHover: ThemeColor
    let border: ThemeColor
    /// The chosen segment of a segmented switch over a `border` track: white, and in dark an
    /// elevated control's grey.
    let segmentSelected: ThemeColor
    let textSecondary, textTertiary: ThemeColor
    let accent, accentBackground: ThemeColor
    /// The accent, lighter but solid: the microphone while voice control is on.
    let accentLight: ThemeColor
    let success, successBackground: ThemeColor
    let warn, warnBackground: ThemeColor
    let danger, dangerBackground: ThemeColor
    let merged, mergedBackground: ThemeColor
    let syntaxKeyword, syntaxString, syntaxComment, syntaxNumber, syntaxFunction: ThemeColor
    /// Synara's picker panel, on its default theme, for the app's own pickers
    /// to read as the same: its fill, text, muted text, hairline, the fill under the pointer and
    /// under the pick, its accent, its star, and its shadow.
    let chatPanel, chatPanelText, chatPanelMuted, chatPanelBorder, chatPanelHover, chatPanelSelected: ThemeColor
    let chatPanelAccent, chatPanelStar, chatPanelShadow: ThemeColor
    /// The pages' text steps under the primary ink: secondary words, then quieter labels and hints.
    let ink2, ink3: ThemeColor
    /// A page's rules and card outlines, and a plain button's outline.
    let hairline, buttonBorder: ThemeColor
    /// A link in page text, and words that report something broken.
    let link, criticalText: ThemeColor
    /// What waits on the user: its amber washed for a box behind it, the box's outline, and its
    /// words on the page or in the box, clearing 4.5:1 in both appearances.
    let attention, attentionRule, attentionText: ThemeColor
    /// The shadow under the chosen tab in a page's tab pill, which lifts it out of the pill as the
    /// system's segmented control's thumb is.
    let segmentThumbShadow: ThemeColor
    /// The soft fill of a control on the message box.
    let composerFill: ThemeColor
    /// The soft shadow round a sheet of glass, and the line at its top and bottom, which only a light page needs.
    let glassShadow, glassRim: ThemeColor
}

extension ThemePalette {
    /// The values in `src/renderer/css/tokens.css`.
    static let cascade = ThemePalette(
        surfaceHover: .init(light: 0xF1F3F5, dark: 0x2A2A2A),
        border: .init(light: 0xE7E9EE, dark: 0x323232),
        segmentSelected: .init(light: 0xFFFFFF, dark: 0x5A5A5E),
        textSecondary: .init(light: 0x565D68, dark: 0xA2A2A2),
        textTertiary: .init(light: 0x9298A3, dark: 0x6E6E6E),
        accent: .init(light: 0x2563EB, dark: 0x4B86F0),
        accentBackground: .init(light: 0xEFF4FF, dark: 0x1C2740),
        accentLight: .init(light: 0x5B9DFA, dark: 0x7DB2FF),
        success: .init(light: 0x16A34A, dark: 0x4ADE80),
        successBackground: .init(light: 0xF0FDF4, dark: 0x14251A),
        warn: .init(light: 0xD97706, dark: 0xFBBF24),
        warnBackground: .init(light: 0xFFFBEB, dark: 0x2A2310),
        danger: .init(light: 0xDC2626, dark: 0xF87171),
        dangerBackground: .init(light: 0xFEF2F2, dark: 0x2A1A1A),
        merged: .init(light: 0x7C3AED, dark: 0xA78BFA),
        mergedBackground: .init(light: 0xF5F3FF, dark: 0x241D33),
        syntaxKeyword: .init(light: 0xCF222E, dark: 0xFF7B72),
        syntaxString: .init(light: 0x0A3069, dark: 0xA5D6FF),
        syntaxComment: .init(light: 0x6E7781, dark: 0x8B949E),
        syntaxNumber: .init(light: 0x0550AE, dark: 0x79C0FF),
        syntaxFunction: .init(light: 0x8250DF, dark: 0xD2A8FF),
        // As Synara's page resolves them (`--popover`, `--color-text-foreground`,
        // `--muted-foreground`, `--border`, `--color-background-button-secondary-hover`,
        // `--color-background-elevated-secondary`, `--color-text-accent`, Tailwind's amber-400,
        // and the picker's own shadow) in light and dark.
        chatPanel: .init(light: 0xFFFFFF, dark: 0x171717),
        chatPanelText: .init(light: 0x0D0D0D, dark: 0xFCFCFC),
        chatPanelMuted: .init(light: 0x0D0D0D, dark: 0xFCFCFC, lightAlpha: 0.596, darkAlpha: 0.58),
        chatPanelBorder: .init(light: 0x0D0D0D, dark: 0xFCFCFC, lightAlpha: 0.07, darkAlpha: 0.07),
        chatPanelHover: .init(light: 0x0D0D0D, dark: 0xFCFCFC, lightAlpha: 0.03, darkAlpha: 0.04),
        chatPanelSelected: .init(light: 0x0D0D0D, dark: 0xFCFCFC, lightAlpha: 0.04, darkAlpha: 0.008),
        chatPanelAccent: .init(light: 0x0169CC, dark: 0x3386D6),
        chatPanelStar: .init(light: 0xFBBF24, dark: 0xFBBF24),
        chatPanelShadow: .init(light: 0x0D0D0D, dark: 0x000000, lightAlpha: 0.07, darkAlpha: 0.30),
        ink2: .init(light: 0x52514E, dark: 0xC3C2B7),
        ink3: .init(light: 0x6E6D68, dark: 0x9B9A90),
        hairline: .init(light: 0xE6E5E0, dark: 0x2C2C2A),
        buttonBorder: .init(light: 0xDDDCD6, dark: 0x383835),
        link: .init(light: 0x1C5CAB, dark: 0x86B6EF),
        criticalText: .init(light: 0xB02A2A, dark: 0xF08A8A),
        attention: .init(light: 0xFDF8EC, dark: 0x2A2310),
        attentionRule: .init(light: 0xEAD7A6, dark: 0x4A3A14),
        attentionText: .init(light: 0x8A5A00, dark: 0xF5C45C),
        segmentThumbShadow: .init(light: 0x000000, dark: 0x000000, lightAlpha: 0.14, darkAlpha: 0.45),
        composerFill: .init(light: 0x0D0D0D, dark: 0xFCFCFC, lightAlpha: 0.05, darkAlpha: 0.08),
        glassShadow: .init(light: 0x000000, dark: 0x000000, lightAlpha: 0.08, darkAlpha: 0.08),
        // As the system's own toolbar buttons have it on a white page: 231 of 255 at the foot, fainter than the sides.
        glassRim: .init(light: 0x000000, dark: 0x000000, lightAlpha: 0.095, darkAlpha: 0)
    )
}

enum Theme {
    /// The active theme. Assign a different `ThemePalette` here to reskin the app.
    static let palette = ThemePalette.cascade

    /// Fixed tint over the title bar material in the main and Settings sidebars.
    static let sidebarWash = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor.windowBackgroundColor.withAlphaComponent(0.65)
            : NSColor(srgbRed: 0xf2 / 255, green: 0xf3 / 255, blue: 0xf5 / 255, alpha: 0.85)
    }

    /// Symbols a surface shares with another, so the two cannot drift apart. A glyph only one
    /// surface draws stays at its call site.
    enum Symbol {
        /// The mark that closes a tab, wherever tabs are listed: the sidebar's Tabs rows and the
        /// browser and files tab bars. Each sizes it for its own slot.
        static let close = "xmark.circle.fill"
    }

    enum Size {
        /// 1 — a hairline rule.
        static let hairline: CGFloat = 1
        /// 30 — a field on a page (`FaceField`), and its corner.
        static let field: CGFloat = 30
        static let fieldRadius: CGFloat = 8
        /// 32 — a large round toolbar button, and the fields that sit beside one.
        static let largeControl: CGFloat = 32
        /// 36 — the window toolbar's own controls (extra large, as AppKit sizes a segmented control
        /// there), and the pills that line up with them under it.
        static let toolbarControl: CGFloat = 36
        /// 760 — the Settings column cap, matching the web page.
        static let readableColumn: CGFloat = 760
    }
}

/// The semantic tint pairs of badges and pills, one case a pair (`ThemeTone.ink`, in Controls).
enum ThemeTone: Sendable { case neutral, success, warning, danger, accent, merged }
