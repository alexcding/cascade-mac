import AppKit
import Foundation
import Testing
@testable import Cascade

private let patch = """
diff --git a/Sources/App.swift b/Sources/App.swift
index 1111111..2222222 100644
--- a/Sources/App.swift
+++ b/Sources/App.swift
@@ -1,2 +1,2 @@
-let a = 1
+let a = 2
 let b = 3
diff --git a/Sources/New.swift b/Sources/New.swift
new file mode 100644
index 0000000..3333333
--- /dev/null
+++ b/Sources/New.swift
@@ -0,0 +1 @@
+struct New {}
diff --git a/Old.md b/Old.md
deleted file mode 100644
index 4444444..0000000
--- a/Old.md
+++ /dev/null
@@ -1 +0,0 @@
-gone
diff --git a/Icon.png b/Icon.png
index 5555555..6666666 100644
Binary files a/Icon.png and b/Icon.png differ

"""

/// An open file's gutter is given its section of the working changes, found by the path it changes.
@Test func eachFilesPartOfTheChangesIsFoundByItsPath() {
    let sections = DiffSnapshot.sections(patch)
    #expect(sections.map(\.path) == ["Sources/App.swift", "Sources/New.swift", "Old.md", "Icon.png"])
    #expect(sections[0].text.hasPrefix("diff --git a/Sources/App.swift") && sections[0].text.contains("+let a = 2") && !sections[0].text.contains("New.swift"))
    #expect(sections[2].text.contains("-gone"))
}

/// Code's view offers to discard only the tracked files' blocks: the untracked, added after them, are counted out.
@Test func theTrackedFilesOfThePatchAreCountedAsTheBackendCountsThem() {
    #expect(CodeReviewModel.sections(patch) == 4)
    #expect(CodeReviewModel.sections("") == 0)
}

/// A name git quotes, or ends with a tab for its space, is the file's own name in the list and for its gutter.
@Test func quotedAndSpacedNamesAreTheFilesOwn() {
    let patch = "diff --git \"a/\\346\\226\\207.md\" \"b/\\346\\226\\207.md\"\nnew file mode 100644\n--- /dev/null\n+++ \"b/\\346\\226\\207.md\"\n@@ -0,0 +1 @@\n+x\n"
        + "diff --git a/my file.txt b/my file.txt\n--- a/my file.txt\t\n+++ b/my file.txt\t\n@@ -1 +1 @@\n-a\n+b\n"
    #expect(DiffSnapshot.sections(patch).map(\.path) == ["文.md", "my file.txt"])
    #expect(CodeReviewModel.files(patch).map(\.path) == ["文.md", "my file.txt"])
}

/// A file with Windows line endings keeps the one after it: its "\r" and git's "\n" are one character to Swift.
@Test func aFileOfCarriageReturnsKeepsTheNextFile() {
    let patch = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\r\n+b\r\n"
        + "diff --git a/b.swift b/b.swift\n--- a/b.swift\n+++ b/b.swift\n@@ -1 +1 @@\n-c\n+d\n"
    #expect(DiffSnapshot.sections(patch).map(\.path) == ["a.txt", "b.swift"])
    #expect(DiffSnapshot.sections(patch).first?.text.hasSuffix("+b\r\n") == true)
    #expect(CodeReviewModel.files(patch).map(\.path) == ["a.txt", "b.swift"] && CodeReviewModel.sections(patch) == 2)
    #expect("x\r\n".endsLine && !"x".endsLine)
}

@MainActor private final class GutterFixture: EditorSurface {
    var view: NSView? { nil }
    var changed: (Bool) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }
    var counted: (Int) -> Void = { _ in }
    var asked: (EditorChange) -> Void = { _ in }
    var compared: [String] = [], stepped: [Bool] = [], reverted: [Int] = []
    func load(_ value: FileDocumentSnapshot, path: String) async throws {}
    func snapshot(freeze: Bool) async throws -> EditorBuffer { EditorBuffer(content: "", version: 0, dirty: false) }
    func acknowledge(version: Int) async throws -> Bool { false }
    func unfreeze() async throws {}
    func setAppearance(_ value: AppAppearance) {}
    func setFont(_ value: CodeFont) {}
    func focus(line: Int, column: Int) {}
    func find() {}
    func dispose() {}
    func compare(patch: String, untracked: Bool) { compared.append(untracked ? "new" : patch) }
    func step(forward: Bool) { stepped.append(forward) }
    func revert(_ change: EditorChange) -> Bool { reverted.append(change.index); return true }
}
private struct OneFile: FileDocumentService {
    func load(path: String) async throws -> FileDocumentSnapshot { .init(content: "let a = 2\n", readOnly: false, revision: String(repeating: "a", count: 64)) }
    func save(path: String, content: String, revision: String) async throws -> String { revision }
}

/// What the file's part of the changes is reaches its editor once it is loaded, and what the gutter says comes back to its model.
@MainActor @Test func aFilesGutterIsToldItsChangesAndAsksAboutOne() async throws {
    let surface = GutterFixture()
    let file = EditorDocumentViewModel(record: FileDocumentRecord(path: "/w/Sources/App.swift"), service: OneFile(), makeSurface: { surface })
    file.compare(patch: "@@ -1 +1 @@\n-let a = 1\n+let a = 2\n", untracked: false)
    #expect(surface.compared.isEmpty, "nothing to tell before it is loaded")
    file.presentation = .init(active: true)
    await file.waitForLoad()
    #expect(surface.compared.count == 1)
    file.compare(patch: "@@ -1 +1 @@\n-let a = 1\n+let a = 2\n", untracked: false)
    #expect(surface.compared.count == 1, "the same part is not told twice")
    file.compare(patch: "", untracked: true)
    #expect(surface.compared.last == "new")

    surface.counted(2)
    #expect(file.changeCount == 2)
    let change = EditorChange(index: 1, of: 2, start: 4, count: 1, kind: "changed", old: ["was"], place: [40, 120, 17])
    surface.asked(change)
    #expect(file.askedChange == change)
    file.stepChange(forward: true)
    #expect(surface.stepped == [true] && file.askedChange == nil, "moving on leaves the card")
    surface.asked(change)
    file.revert(change)
    #expect(surface.reverted == [1] && file.askedChange == nil)
}
