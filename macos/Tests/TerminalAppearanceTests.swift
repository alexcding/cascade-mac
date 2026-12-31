import AppKit
import Testing

@MainActor @Test func appearanceChangesKeepTheOpenCodeStream() throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
    state.mount(view)
    let stream = try #require(view.stream)
    stream.feed(Data("unchanged".utf8))
    try #require(stream.drain())
    let small = try #require(view.grid)
    if small.cellWidthPixels == 16 {
        // The system monospaced face is always available. A minimal Mac
        // may lack the separately selectable family, so Rune then keeps
        // the default face and its original metrics.
        let installed = NSFontManager.shared.availableFontFamilies.contains("SF Mono")
        state.style = TerminalStyle(font: CodeFont(family: "SF Mono", size: 13))
        if installed {
            #expect(view.grid?.cellHeightPixels == 31)
        } else {
            #expect(view.grid == small)
        }
    }
    view.appearance = NSAppearance(named: .darkAqua)
    state.style = TerminalStyle(font: CodeFont(size: 18), darkTheme: "Xcode Dark")
    view.appearance = NSAppearance(named: .aqua)
    let large = try #require(view.grid)
    #expect(large.cellHeightPixels > small.cellHeightPixels && large.rows < small.rows)
    #expect(view.stream === stream)
    #expect(view.text()?.contains("unchanged") == true)
}

/// The worker can reapply the host palette when it first polls for output.
/// Check the pixels after that poll as well as after a live appearance change.
@MainActor @Test func runePromptKeepsContrastAcrossAppearances() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentView = view
    window.orderFront(nil)
    defer { window.contentView = nil; window.close() }
    view.appearance = NSAppearance(named: .aqua)
    state.mount(view)
    let stream = try #require(view.stream)
    stream.feed(Data("\u{1b}[?25lTerminal prompt".utf8))

    func verify(light: Bool) async throws {
        try #require(stream.drain())
        _ = await view.capture()
        try #require(stream.drain())
        let image = try #require(await view.capture())
        let bitmap = NSBitmapImageRep(cgImage: image)
        let background = try #require(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        #expect(background.alphaComponent > 0.99)
        #expect(light ? background.redComponent > 0.9 : background.redComponent < 0.25)
        var ink = 0
        for y in 0..<min(image.height, 72) {
            for x in 0..<min(image.width, 280) {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(pixel.redComponent - background.redComponent) > 0.5 { ink += 1 }
            }
        }
        #expect(ink > 40, "The prompt should be legible against the pane background")
    }
    try await verify(light: true)
    state.style = TerminalStyle(darkTheme: "Xcode Dark", lightTheme: "Xcode Light")
    view.appearance = NSAppearance(named: .darkAqua)
    try await verify(light: false)
    view.appearance = NSAppearance(named: .aqua)
    try await verify(light: true)
}

/// A palette or weight change must repaint rows even when no PTY output arrives.
@MainActor @Test func terminalRestylesExistingRowsInLightMode() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    state.style = TerminalStyle(font: CodeFont(family: "SF Mono", size: 13), thickenStrength: 0)
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentView = view
    window.orderFront(nil)
    defer { window.contentView = nil; window.close() }
    view.appearance = NSAppearance(named: .aqua)
    state.mount(view)
    let stream = try #require(view.stream)
    stream.feed(Data("\u{1b}[?25lTerminal sample \u{1b}[31mMMMM".utf8))

    func sample() async throws -> (background: CGFloat, ink: CGFloat, red: CGFloat) {
        try #require(stream.drain())
        _ = await view.capture()
        try #require(stream.drain())
        let image = try #require(await view.capture())
        let bitmap = NSBitmapImageRep(cgImage: image)
        let background = try #require(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        var ink: CGFloat = 0
        var red: CGFloat = 0
        for y in 0..<min(image.height, 64) {
            for x in 0..<min(image.width, 400) {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                ink += background.greenComponent - pixel.greenComponent
                red = max(red, pixel.redComponent - pixel.greenComponent)
            }
        }
        return (background.redComponent, ink, red)
    }

    let initial = try await sample()
    state.style.lightTheme = "Xcode Light"
    let regular = try await sample()
    #expect(regular.background > initial.background)
    #expect(regular.red > initial.red)
    state.style.thickenStrength = 255
    let bold = try await sample()
    #expect(bold.ink > regular.ink * 1.1)
    state.style.thickenStrength = 0
    // A capture taken while the rows are repainted may still hold some of the last look.
    var restored = try await sample()
    for _ in 0..<5 where abs(restored.ink - regular.ink) >= 1 { restored = try await sample() }
    #expect(abs(restored.ink - regular.ink) < 1)
}
