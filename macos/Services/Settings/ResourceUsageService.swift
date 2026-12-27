import Darwin
import Foundation

enum ResourceGroup: String, Sendable {
    case app = "App", backend = "Backend", terminals = "Terminals", web = "WebKit", helpers = "Helpers"
    var title: String {
        switch self {
        case .app: String(localized: "App")
        case .backend: String(localized: "Backend")
        case .terminals: String(localized: "Terminals")
        case .web: "WebKit"
        case .helpers: String(localized: "Helpers")
        }
    }
}
struct ResourceRoot: Sendable {
    let pid: Int32
    let group: ResourceGroup
    /// What the processes it started count as, when not as itself.
    var descendants: ResourceGroup?
}
struct ProcessResourceCounter: Sendable, Identifiable {
    let pid: Int32
    let startedSeconds: UInt64
    let startedMicroseconds: UInt64
    let name: String
    let group: ResourceGroup
    let footprintBytes: UInt64
    let cpuTicks: UInt64
    let sampledTicks: UInt64
    var id: String { "\(pid):\(startedSeconds):\(startedMicroseconds)" }
    func cpuPercent(since previous: Self?) -> Double? {
        guard let previous, previous.id == id, sampledTicks > previous.sampledTicks,
              cpuTicks >= previous.cpuTicks else { return nil }
        // PROC_PIDTASKINFO and mach_absolute_time both use Mach clock units.
        // Apple verifies the counter unit in xnu/tests/recount/recount_perf_tests.c.
        return 100 * Double(cpuTicks - previous.cpuTicks) / Double(sampledTicks - previous.sampledTicks)
    }
}
struct ResourceUsageSample: Sendable {
    var processes: [ProcessResourceCounter]
    var notes: [String] = []
    var updatedAt = Date()
}
protocol ResourceUsageService: Sendable { func sample() async throws -> ResourceUsageSample }

// Kernel reads run off the UI actor. No shell commands, process arguments or private
// WebKit selectors are used. The process table is read only to find the helpers macOS
// launched on this app's behalf, which are children of launchd rather than of the app.
actor NativeProcessResourceSampler {
    private typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: ResponsiblePID? = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
        "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: ResponsiblePID.self) }

    // Physical footprint is what Activity Monitor reports. Resident size also counts
    // shared library and reclaimable pages, which overstates a process several times over.
    private static func footprint(of pid: Int32) -> UInt64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }

    private static func counter(pid: Int32, group: ResourceGroup, parent: Int32?) -> ProcessResourceCounter? {
        var info = proc_taskallinfo()
        let size = Int32(MemoryLayout<proc_taskallinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size,
              info.pbsd.pbi_pid == UInt32(pid),
              parent == nil || info.pbsd.pbi_ppid == UInt32(parent!) else { return nil }
        let (ticks, overflow) = info.ptinfo.pti_total_user.addingReportingOverflow(info.ptinfo.pti_total_system)
        guard !overflow else { return nil }
        var name = withUnsafeBytes(of: info.pbsd.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if name.isEmpty { name = withUnsafeBytes(of: info.pbsd.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        return .init(pid: pid, startedSeconds: info.pbsd.pbi_start_tvsec,
            startedMicroseconds: info.pbsd.pbi_start_tvusec, name: name.isEmpty ? String(localized: "Process") : name,
            group: group, footprintBytes: footprint(of: pid) ?? info.ptinfo.pti_resident_size,
            cpuTicks: ticks, sampledTicks: mach_absolute_time())
    }

    // WebKit's content, networking and GPU processes, and the other XPC services macOS
    // starts for the app, name the app as their responsible process. So does what a program in a
    // terminal left running when it ended, a build or dev server, which is the person's.
    private static func helpers(of owner: Int32, excluding seen: Set<Int32>) -> [ProcessResourceCounter] {
        guard let responsiblePID else { return [] }
        var pids = [Int32](repeating: 0, count: 8192)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 1, !seen.contains(pid), responsiblePID(pid) == owner,
                  let found = counter(pid: pid, group: isOwn(pid) ? .helpers : .terminals, parent: nil) else { return nil }
            guard found.name.hasPrefix("com.apple.WebKit.") else { return found }
            return counter(pid: pid, group: .web, parent: nil)
        }
    }

    /// macOS's or the app's own program; one whose path cannot be read passes for it.
    private static func isOwn(_ pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return true }
        return isOwn(path: String(cString: buffer))
    }
    static func isOwn(path: String) -> Bool {
        ["/System/", "/Library/Apple/", "/usr/libexec/", Bundle.main.bundlePath + "/"].contains { path.hasPrefix($0) }
    }

    func sample(roots: [ResourceRoot]) throws -> ResourceUsageSample {
        let limit = 512
        var queue = roots.filter { $0.pid > 1 }.map { (root: $0, parent: Int32?.none) }
        var seen = Set<Int32>(), counters: [ProcessResourceCounter] = []
        var skipped = 0, truncated = false, index = 0
        while index < queue.count && index < limit {
            try Task.checkCancellation()
            let item = queue[index]; index += 1
            guard seen.insert(item.root.pid).inserted else { continue }
            guard let counter = Self.counter(pid: item.root.pid, group: item.root.group, parent: item.parent)
            else { skipped += 1; continue }
            counters.append(counter)
            var children = [Int32](repeating: 0, count: limit)
            errno = 0
            let count = children.withUnsafeMutableBytes { proc_listchildpids(item.root.pid, $0.baseAddress, Int32($0.count)) }
            if count < 0 || (count == 0 && errno != 0) { skipped += 1; continue }
            if count >= limit { truncated = true }
            for pid in children.prefix(min(limit, Int(count))) where pid > 1 && !seen.contains(pid) {
                guard queue.count < limit else { truncated = true; break }
                queue.append((ResourceRoot(pid: pid, group: item.root.descendants ?? item.root.group), item.root.pid))
            }
        }
        if !truncated, roots.contains(where: { $0.pid == getpid() }) {
            counters += Self.helpers(of: getpid(), excluding: seen)
        }
        var notes: [String] = []
        if skipped > 0 { notes.append(String(localized: "Unavailable or changed process reads: \(skipped).")) }
        if truncated { notes.append(String(localized: "Process sampling reached its 512-process limit; totals are partial.")) }
        return .init(processes: counters, notes: notes)
    }
}

struct NativeResourceUsageService: ResourceUsageService {
    let api: APIClient?
    let pty: PtydConfiguration?
    private let sampler = NativeProcessResourceSampler()
    init(api: APIClient?, pty: PtydConfiguration?) { self.api = api; self.pty = pty }

    func sample() async throws -> ResourceUsageSample {
        async let backend = backendRoot()
        async let terminal = terminalRoot()
        let discoveries = await [backend, terminal]
        try Task.checkCancellation()
        // Explicit roots precede the app so a child backend/daemon keeps its own
        // category even when also reachable through the app's descendants.
        var result = try await sampler.sample(roots: Self.roots(discovered: discoveries.compactMap(\.root), app: getpid()))
        result.notes += discoveries.compactMap(\.note)
        return result
    }

    /// The embedded backend answers with the app's own process: that row is the app's, and the
    /// programs it starts (`gh`, a chat's agent, a build) are the backend's.
    static func roots(discovered: [ResourceRoot], app: Int32) -> [ResourceRoot] {
        discovered.filter { $0.pid != app }
            + [ResourceRoot(pid: app, group: .app, descendants: discovered.first { $0.pid == app }?.group)]
    }

    private func backendRoot() async -> (root: ResourceRoot?, note: String?) {
        guard let api else { return (nil, String(localized: "Backend is disconnected; its resources are not included.")) }
        do {
            let pid = try await api.health().pid
            guard pid > 1 else { throw BackendError.incompatible }
            return (ResourceRoot(pid: pid, group: .backend), nil)
        }
        catch { return (nil, String(localized: "Backend resources are unavailable: \(error.localizedDescription)")) }
    }
    private func terminalRoot() async -> (root: ResourceRoot?, note: String?) {
        guard let pty else { return (nil, String(localized: "Terminal configuration is unavailable.")) }
        let client = PtydClient(onEvent: { _ in })
        defer { client.close() }
        do {
            try pty.validateSocket()
            let hello = try await client.connect(path: pty.socketPath)
            guard hello.pid > 1 else { throw PtyError.connection(String(localized: "Invalid PTY helper identity.")) }
            // The helper is Cascade's own; what it runs is the person's.
            return (ResourceRoot(pid: hello.pid, group: .helpers, descendants: .terminals), nil)
        } catch {
            if PtydHost.mayStartDaemon(after: error) { return (nil, String(localized: "PTY helper is not running.")) }
            return (nil, String(localized: "Terminal resources are unavailable: \(error.localizedDescription)"))
        }
    }
}
