import CoreText
import Foundation
import Observation

enum CodeFontKind: String, CaseIterable, Identifiable {
    case term, diff
    var id: String { rawValue }
    var title: String { self == .term ? String(localized: "Terminal") : String(localized: "Code and diffs") }
    var rowTitle: String { self == .term ? String(localized: "Terminal font") : String(localized: "Code font") }
    var defaultSize: Int { self == .term ? 13 : 12 }
    static let sizeRange: ClosedRange<Int> = 9...20
}

struct CodeFont: Codable, Equatable, Sendable {
    let family: String
    let size: Int
    init(family: String = "", size: Int) {
        self.family = Self.validFamily(family) ? family : ""
        self.size = min(CodeFontKind.sizeRange.upperBound, max(CodeFontKind.sizeRange.lowerBound, size))
    }
    init(_ kind: CodeFontKind, settings: [String: String]) {
        self.init(family: settings["\(kind.rawValue)_font_family"] ?? "",
                  size: Int(settings["\(kind.rawValue)_font_size"] ?? "") ?? kind.defaultSize)
    }
    static func validFamily(_ value: String) -> Bool {
        value.utf8.count <= 256 && value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
    var json: String { String(decoding: try! JSONEncoder().encode(self), as: UTF8.self) }
}

protocol CodeFontCatalog: Sendable { func families() async -> [String] }
actor InstalledCodeFontCatalog: CodeFontCatalog {
    func families() -> [String] {
        let names = CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []
        return names.filter { name in
            CodeFont.validFamily(name) && CTFontGetSymbolicTraits(CTFontCreateWithName(name as CFString, 13, nil)).contains(.traitMonoSpace)
        }
    }
}

@MainActor @Observable final class FontSettingsViewModel {
    private(set) var families: [String] = []
    private(set) var loading = false
    @ObservationIgnored private let catalog: any CodeFontCatalog
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    init(catalog: any CodeFontCatalog) { self.catalog = catalog }
    func refresh() {
        guard task == nil else { return }
        loading = true
        let generation = generation
        task = Task {
            defer { if self.generation == generation { task = nil; loading = false } }
            let result = await catalog.families()
            if !Task.isCancelled && self.generation == generation { families = result }
        }
    }
    func cancelRead() -> Task<Void, Never>? {
        let pending = task; generation = UUID(); task?.cancel(); task = nil; loading = false; return pending
    }
    func stop() async { await cancelRead()?.value }
}
