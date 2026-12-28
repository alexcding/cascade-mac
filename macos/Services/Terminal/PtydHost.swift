import Foundation
import Darwin

struct PtydConfiguration: Sendable {
    let executable: URL
    let directory: URL
    let socketPath: String

    static func current() throws -> Self {
        try resolved(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment,
                     dataDirectory: DataDirectory.explicit)
    }

    /// Only `--pty-socket` names a socket. `CASCADE_PTYD_SOCK` is how the app tells the daemon it
    /// starts where to listen, and is never read back: a daemon that predates this exports it to
    /// its shells, so a development build run from one of the installed app's terminals joined
    /// the installed app's daemon, and its Quit stopped every shell there.
    static func resolved(arguments args: [String], environment env: [String: String], dataDirectory explicit: String?) throws -> Self {
        func argument(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let data = explicit ?? DataDirectory.standard.path
        let executable = argument("--ptyd-path").map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cascade-ptyd")
        return Self(executable: executable, directory: URL(fileURLWithPath: data).appendingPathComponent("ptyd-native-spike"),
                    socketPath: try argument("--pty-socket") ?? defaultSocket(environment: env, dataDirectory: explicit))
    }

    /// A run given its own data folder gets its own daemon, named for that folder, so quitting it
    /// never stops the installed app's shells.
    static func defaultSocket(environment: [String: String], dataDirectory: String? = nil) throws -> String {
        // Keep the OpenCode endpoint independent of older installed helpers.
        let name = dataDirectory.map { path in
            // FNV-1a: stable across launches, unlike `hashValue`. Fixed width, so the name's length
            // never depends on the folder.
            let key = URL(fileURLWithPath: path).standardizedFileURL.path
            let hash = String(key.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }, radix: 16)
            return "cascade-oc-ptyd-\(String(repeating: "0", count: 16 - hash.count))\(hash).sock"
        } ?? "cascade-oc-ptyd.sock"
        let candidate = environment["TMPDIR"] ?? ""
        let directory: String
        // Leaves the socket path well under the 104 bytes `validateSocket` allows, whatever the name.
        if candidate.hasPrefix("/"), candidate.utf8.count + name.utf8.count < 94, privateDirectory(candidate) {
            directory = candidate
        } else {
            directory = "/tmp/cascade-\(getuid())"
            if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw PtyError.connection(String(localized: "Cannot create terminal socket directory.")) }
            guard privateDirectory(directory) else { throw PtyError.connection(String(localized: "Terminal socket directory is not private.")) }
        }
        return URL(fileURLWithPath: directory).appendingPathComponent(name).path
    }

    static func privateDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == getuid()
            && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o077 == 0
    }

    func validateSocket() throws {
        guard socketPath.hasPrefix("/"), socketPath.utf8.count < 104 else {
            throw PtyError.connection(String(localized: "Terminal socket path must be absolute and shorter than 104 bytes."))
        }
        var info = stat()
        if lstat(socketPath, &info) == 0 {
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else {
                throw PtyError.connection(String(localized: "Refusing an unowned or non-socket terminal endpoint."))
            }
        } else if errno != ENOENT { throw PtyError.connection(String(localized: "Cannot inspect terminal socket.")) }
    }
}

actor PtydHost {
    let configuration: PtydConfiguration
    private var child: Process?

    init(configuration: PtydConfiguration) { self.configuration = configuration }

    func connect(client: PtydClient) async throws -> PtyHello {
        try configuration.validateSocket()
        // Never replace a daemon which responds with an incompatible protocol.
        if FileManager.default.fileExists(atPath: configuration.socketPath) {
            do { return try await client.connect(path: configuration.socketPath) }
            catch { if !Self.mayStartDaemon(after: error) { throw error } }
        }
        guard FileManager.default.isExecutableFile(atPath: configuration.executable.path) else {
            throw PtyError.connection(String(localized: "PTY helper is missing. Bundle it or pass --ptyd-path."))
        }
        try FileManager.default.createDirectory(at: configuration.directory, withIntermediateDirectories: true)
        let log = configuration.directory.appendingPathComponent("ptyd.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let process = Process()
        process.executableURL = configuration.executable
        process.arguments = [configuration.directory.path]
        var environment = ProcessInfo.processInfo.environment
        environment["CASCADE_PTYD_SOCK"] = configuration.socketPath
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        child = process
        // It listens within a few milliseconds, and the first terminal after a launch waits here: asked often
        // for half a second, then now and then, four seconds in all.
        for attempt in 0..<135 {
            try await Task.sleep(for: .milliseconds(attempt < 100 ? 5 : 100))
            try configuration.validateSocket()
            do { return try await client.connect(path: configuration.socketPath) }
            catch { if !Self.mayStartDaemon(after: error) { throw error } }
        }
        let diagnostic = (try? String(contentsOf: log, encoding: .utf8))?.suffix(500) ?? ""
        throw PtyError.connection(String(localized: "PTY daemon did not become ready: \(diagnostic). See \(log.path)."))
    }

    // A stale socket or not-yet-created socket is the only reason to launch/retry.
    // A responsive but silent, malformed, or incompatible peer must never cause
    // helper replacement, repeated handshakes, or reuse of a connected client.
    static func mayStartDaemon(after error: Error) -> Bool {
        guard case PtyError.socket(let code) = error else { return false }
        return code == ENOENT || code == ECONNREFUSED
    }

    // Explicit Quit must also work after relaunch, before a pane has reattached,
    // or after its old connection failed. This path never starts a new helper.
    func stopExisting() async throws {
        try configuration.validateSocket()
        let client = PtydClient(onEvent: { _ in })
        defer { client.close() }
        let hello: PtyHello
        do { hello = try await client.connect(path: configuration.socketPath) }
        catch { if Self.mayStartDaemon(after: error) { return }; throw error }
        try await terminate(client: client, hello: hello)
    }

    // Session removal/restart owns only these paired shells. A missing daemon is
    // already stopped; never create one just to remove a session record.
    func stopPaired(keys: Set<String>) async throws {
        guard !keys.isEmpty else { return }
        try configuration.validateSocket()
        let client = PtydClient(onEvent: { _ in })
        defer { client.close() }
        do { _ = try await client.connect(path: configuration.socketPath) }
        catch { if Self.mayStartDaemon(after: error) { return }; throw error }
        let all: [PtyInfo] = try await client.request(.init(op: "list"))
        let owned = all.filter { $0.paired && keys.contains($0.pairKey) }
        for term in owned { let _: Bool = try await client.request(.init(op: "kill", term: term.id)) }
        for _ in 0..<100 {
            let remaining: [PtyInfo] = try await client.request(.init(op: "list"))
            if !remaining.contains(where: { $0.paired && keys.contains($0.pairKey) }) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw PtyError.connection(String(localized: "Session processes did not stop. The worktree has been kept; retry the operation."))
    }

    /// The shell of each paired terminal the daemon runs, by pair key. Asking never starts a daemon:
    /// with none running there are no shells.
    func pairedShells() async throws -> [String: Int32] {
        try configuration.validateSocket()
        let client = PtydClient(onEvent: { _ in })
        defer { client.close() }
        do { _ = try await client.connect(path: configuration.socketPath) }
        catch { if Self.mayStartDaemon(after: error) { return [:] }; throw error }
        let all: [PtyInfo] = try await client.request(.init(op: "list"))
        return Dictionary(all.filter(\.paired).map { ($0.pairKey, Int32(bitPattern: $0.pid)) }, uniquingKeysWith: { first, _ in first })
    }

    // The M1 namespace is exclusively for the spike. Never invokes the daily
    // daemon's killAll. Verify the connected PID again before signalling it.
    func quit(client: PtydClient, hello: PtyHello) async {
        try? await terminate(client: client, hello: hello)
        client.close()
        child = nil
    }

    private func terminate(client: PtydClient, hello: PtyHello) async throws {
        let current: PtyHello = try await client.request(.init(op: "hello"))
        guard current.pid == hello.pid, current.pid > 1 else { throw PtyError.connection(String(localized: "PTY daemon identity changed during Quit.")) }
        // The helper waits for all shells in parallel, including a three-second
        // grace period for children that ignore SIGHUP. Verify before signalling.
        let _: Int = try await client.request(.init(op: "killAll"), timeout: 10)
        for _ in 0..<50 {
            let remaining: [PtyInfo] = try await client.request(.init(op: "list"))
            if remaining.isEmpty {
                let check: PtyHello = try await client.request(.init(op: "hello"))
                guard check.pid == hello.pid else { throw PtyError.connection(String(localized: "PTY daemon identity changed during Quit.")) }
                if Darwin.kill(check.pid, SIGTERM) != 0 && errno != ESRCH { throw PtyError.socket(errno) }
                child = nil
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw PtyError.connection(String(localized: "Terminal processes did not stop. Quit can be retried."))
    }
}
