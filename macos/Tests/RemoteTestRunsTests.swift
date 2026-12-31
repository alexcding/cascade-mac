import AppKit
import Foundation
import Testing

@MainActor struct RemoteTestRunsTests {
    private func record(_ id: String, _ more: [String: Any], in folder: URL) throws {
        var data: [String: Any] = ["id": id, "pid": 1, "scheme": "Demo", "path": "/work/tree/App/Demo.xcodeproj", "host": "mini",
                                   "phase": "Finished", "started": 1000, "tests": [[String: Any]]()]
        data.merge(more) { $1 }
        try JSONSerialization.data(withJSONObject: data).write(to: folder.appendingPathComponent(id + ".json"))
    }

    @Test func theLastRunSentFromThisWorktreeIsShown() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runs = RemoteTestRuns(directory: folder)
        await runs.read(worktree: "/work/tree")
        #expect(runs.run == nil)
        try record("old", ["ended": 1100, "code": 0], in: folder)
        try record("here", ["started": 9000, "host": NSNull()], in: folder)
        try record("other", ["started": 9000, "path": "/work/tree-two/Demo.xcodeproj"], in: folder)
        try Data("{".utf8).write(to: folder.appendingPathComponent("half.json"))
        await runs.read(worktree: "/work/tree")
        #expect(runs.run?.id == "old" && runs.outcome == .passed)
        try record("failed", ["started": 2000, "ended": 2100, "code": 65,
                              "tests": [["name": "A/a", "state": "passed"], ["name": "A/b", "state": "failed", "message": "no"]]], in: folder)
        await runs.read(worktree: "/work/tree")
        #expect(runs.run?.id == "failed" && runs.outcome == .failed && runs.run?.count("failed") == 1)
        // Its process is gone, though the record never ended.
        try record("lost", ["started": 3000, "phase": "Testing"], in: folder)
        await runs.read(worktree: "/work/tree")
        #expect(runs.outcome == .stopped)
        var info = proc_bsdinfo()
        proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        try record("live", ["started": Double(info.pbi_start_tvsec), "pid": getpid(), "phase": "Building", "now": "Compiling Demo"], in: folder)
        await runs.read(worktree: "/work/tree")
        #expect(runs.outcome == .running && runs.run?.now == "Compiling Demo" && runs.run?.current == nil)
    }
}
