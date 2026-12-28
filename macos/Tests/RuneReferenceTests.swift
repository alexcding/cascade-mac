import AppKit
import Foundation
import Testing

// No live projects or browser credentials. Only export when explicitly requested.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CASCADE_NATIVE_REFERENCE"] == "1"))
struct RuneReferenceTests {
  @Test func export() async throws {
    let model = await referenceWindowModel()
    await model.start()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".build/APPKIT-REFERENCE")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    func save(_ name: String, _ window: NSWindow, _ size: NSSize) async throws {
      window.appearance = NSAppearance(named: size.width < 800 ? .darkAqua : .aqua)
      window.setContentSize(size)
      let view = try #require(window.contentView)
      view.layoutSubtreeIfNeeded()
      // Hidden windows skip viewDidAppear, where the app normally places these dividers.
      let controller = try #require(window.contentViewController as? NSSplitViewController)
      let sidebar: CGFloat = name.hasPrefix("settings-") ? 200 : MainWindowMetrics.sidebarIdeal
      controller.splitView.setPosition(sidebar, ofDividerAt: 0)
      try await Task.sleep(for: .milliseconds(400))
      view.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let box = view.bounds
      #expect(box.size == size)
      let rep = try #require(view.bitmapImageRepForCachingDisplay(in: box))
      view.cacheDisplay(in: box, to: rep)
      let image = try #require(rep.representation(using: .png, properties: [:]))
      let file = root.appendingPathComponent("\(name)-\(Int(size.width))")
      try image.write(to: file.appendingPathExtension("png"))
      var tree = [String]()
      func traverse(_ node: NSView) {
        guard !node.isHidden, !node.bounds.isEmpty else { return }
        let b = node.convert(node.bounds, to: view)
        let rect = [b.minX, view.isFlipped ? b.minY : box.height - b.maxY, b.width, b.height]
        let text = (node as? NSTextField)?.stringValue ?? (node as? NSButton)?.title ?? ""
        tree.append(
          "\(type(of: node))\t\(rect)\t\(node.identifier?.rawValue ?? "")\t\(text.replacingOccurrences(of: "\n", with: " "))"
        )
        for child in node.subviews { traverse(child) }
      }
      traverse(view)
      try tree.joined(separator: "\n").write(
        to: file.appendingPathExtension("tsv"), atomically: true, encoding: .utf8)
      print("Exported \(file.lastPathComponent) \(box)")
    }
    let main = MainWindowController(model: model)
    let w = try #require(main.window)
    let settings = try #require(model.settings)
    let sw = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 820, height: 720),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered,
      defer: false)
    sw.isReleasedWhenClosed = false
    let split = SettingsSplitController(model: model)
    sw.contentViewController = split
    for width in [1000, 760] {
      let size = NSSize(width: width, height: width == 1000 ? 680 : 480)
      w.appearance = NSAppearance(named: width == 1000 ? .aqua : .darkAqua)
      sw.appearance = w.appearance
      for (name, dest) in [
        ("overview", SidebarDestination.overview), ("pulls", .pullRequests),
        ("automation", .automation), ("new-task", .newSession), ("project", .project("p")),
      ] {
        model.select(dest)
        if name == "overview" {
          model.dashboard?.selectProject(nil)
          model.dashboard?.selectTab(.overview)
        }
        try await save(name, w, size)
        if name == "overview" {
          model.dashboard?.selectTab(.tickets)
          try await save("tickets", w, size)
          model.coordinator.navigate(to: .projectBoard(projectID: "p"))
          try await save("board", w, size)
        }
      }
      for section in SettingsSection.allCases {
        settings.section = section
        try await save(
          "settings-" + section.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"), sw,
          NSSize(width: width == 1000 ? 820 : 720, height: width == 1000 ? 720 : 560))
      }
    }
    await model.stop()
    sw.close()
    w.orderOut(nil)
  }
}
