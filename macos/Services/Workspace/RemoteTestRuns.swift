import Darwin
import Foundation
import Observation

/// One test sent to another Mac, as Mac Build Tools records it on this one (`runner_records.py`).
struct RemoteTestRun: Decodable, Equatable, Identifiable, Sendable {
    struct Test: Decodable, Equatable, Sendable {
        let name: String
        let state: String
        var seconds: Double?
        var message: String?
    }
    enum Outcome { case running, passed, failed, stopped }

    let id: String
    let pid: pid_t
    let scheme: String
    let path: String
    var host: String?
    let phase: String
    /// The build step under way.
    var now: String?
    let started: Date
    var launched: Date?
    var ended: Date?
    var code: Int?
    var stopped: Bool?
    var problem: String?
    let tests: [Test]

    func count(_ state: String) -> Int { tests.lazy.filter { $0.state == state }.count }
    var current: String? { tests.last { $0.state == "running" }?.name }

    /// The tool may be gone, and its process number another's, with its record still saying it runs.
    var outcome: Outcome {
        if ended == nil { return alive ? .running : .stopped }
        return stopped == true ? .stopped : code == 0 ? .passed : .failed
    }
    private var alive: Bool {
        guard pid > 1 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { return false }
        return abs(Double(info.pbi_start_tvsec) - (launched ?? started).timeIntervalSince1970) < 60
    }

    static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("TestRelay/Network/Runs")
    }

    /// The last one sent from this worktree.
    static func latest(in worktree: String, from directory: URL = directory) -> Self? {
        let root = URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path + "/"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.lazy.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? decoder.decode(Self.self, from: $0) } }
            .filter { $0.host != nil && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path.hasPrefix(root) }
            .max { $0.started < $1.started }
    }
}

/// What the pane's Tests tab shows: the last test sent to another Mac from this worktree, read again while the tab is on screen.
@MainActor @Observable final class RemoteTestRuns {
    private(set) var run: RemoteTestRun?
    private(set) var outcome = RemoteTestRun.Outcome.stopped
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private let directory: URL

    init(directory: URL = RemoteTestRun.directory) { self.directory = directory }

    func read(worktree: String) async {
        let directory = directory
        let (next, outcome) = await Task.detached(priority: .utility) {
            let run = RemoteTestRun.latest(in: worktree, from: directory)
            return (run, run?.outcome ?? .stopped)
        }.value
        guard !Task.isCancelled else { return }
        if next != run { run = next }
        if outcome != self.outcome { self.outcome = outcome }
    }
    func follow(worktree: String) {
        reading?.cancel()
        reading = Task { [weak self] in
            while !Task.isCancelled {
                await self?.read(worktree: worktree)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    func rest() { reading?.cancel(); reading = nil }
    isolated deinit { reading?.cancel() }
}
