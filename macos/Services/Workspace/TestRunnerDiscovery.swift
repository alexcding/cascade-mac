import Foundation
import os

/// Mac Build Tools owns Bonjour, invitations and saved credentials.
struct TestRunnerDiscovery: Sendable {
    struct Host: Equatable, Identifiable, Sendable {
        let alias: String?
        let address: String
        let nearby: Bool
        var id: String { alias.map { "alias:" + $0 } ?? address }
    }

    /// The tool was still going when its time was up, and was ended.
    struct TimedOut: Error {}

    let executable: URL
    /// How long one command may take, in seconds.
    var patience: TimeInterval = 30

    static func installed() -> Self? {
        let files = FileManager.default
        for relative in ["Mac Build Tools.app/Contents/MacOS/mbt", "TestRelay.app/Contents/MacOS/testrelay"] {
            for base in [URL(fileURLWithPath: "/Applications"), files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")] {
                let url = base.appendingPathComponent(relative)
                if files.isExecutableFile(atPath: url.path) { return Self(executable: url) }
            }
        }
        return nil
    }

    static func validAlias(_ name: String) -> Bool {
        name != "unpaired" && name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}/) != nil
    }

    static func parse(_ text: String) -> [Host] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.components(separatedBy: "\t")
            guard fields.count == 3, !fields[1].isEmpty,
                  fields[0] == "unpaired" || validAlias(fields[0]),
                  fields[2] == "nearby" || fields[2] == "saved" else { return nil }
            return Host(alias: fields[0] == "unpaired" ? nil : fields[0], address: fields[1], nearby: fields[2] == "nearby")
        }
    }

    func command(alias: String, project: String, scheme: String, plan: String) -> String? {
        guard Self.validAlias(alias), !scheme.isEmpty, !project.hasPrefix("/"),
              !project.split(separator: "/").contains(".."),
              project.hasSuffix(".xcodeproj") || project.hasSuffix(".xcworkspace"),
              [project, scheme, plan].allSatisfy({ !$0.hasPrefix("-") && $0.count <= 512 && $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { return nil }
        let quote = SessionAgent.quote
        // The published TestRelay build calls this command "remote".
        let target = executable.lastPathComponent == "mbt" ? "test --host" : "remote"
        return "\(quote(executable.path)) \(target) \(alias) --project \(quote(project)) --scheme \(quote(scheme))"
            + (plan.isEmpty ? "" : " --plan \(quote(plan))")
    }

    func hosts() async throws -> [Host] {
        Self.parse(try await run(["hosts"]))
    }

    func forget(alias: String) async throws {
        guard Self.validAlias(alias) else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await run(["forget", alias])
    }

    func pair(alias: String, invitation: String) async throws {
        guard Self.validAlias(alias), !invitation.isEmpty, invitation.utf8.count <= 2048,
              invitation.rangeOfCharacter(from: .newlines) == nil else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await run(["pair", alias], input: invitation)
    }

    /// Brings that Mac's copy of this repository up to date, so the session's first test sends only its changes.
    func mirror(alias: String, folder: URL) async throws {
        guard Self.validAlias(alias), executable.lastPathComponent == "mbt" else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await run(["mirror", "--host", alias], in: folder)
    }

    /// Whether a worktree has an Xcode project to test, near its top.
    static func holdsXcodeProject(_ folder: URL) -> Bool {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let item = files?.nextObject() as? URL {
            if ["xcodeproj", "xcworkspace"].contains(item.pathExtension) { return true }
            if files?.level ?? 0 >= 3 { files?.skipDescendants() }
        }
        return false
    }

    private func run(_ arguments: [String], input: String? = nil, in folder: URL? = nil) async throws -> String {
        let process = Process(), output = Pipe(), stdin = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        if let folder { process.currentDirectoryURL = folder }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin
        // Invitations are short and never appear in process arguments or logs.
        if let input { try stdin.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8)) }
        try stdin.fileHandleForWriting.close()
        try process.run()
        let reader = output.fileHandleForReading, patience = patience
        return try await withCheckedThrowingContinuation { continuation in
            // Whichever comes first answers: the tool's end, or its time being up.
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<String, any Error>?>(initialState: continuation)
            let answer: @Sendable (Result<String, any Error>) -> Bool = { result in
                guard let continuation = waiting.withLock({ held in defer { held = nil }; return held }) else { return false }
                continuation.resume(with: result)
                return true
            }
            let read = OSAllocatedUnfairLock(initialState: Data()), drained = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                while case let part = reader.availableData, !part.isEmpty { read.withLock { $0.append(part) } }
                drained.signal()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                process.waitUntilExit()
                // A helper of the tool's can hold the output open after it, so its end is not waited for long.
                _ = drained.wait(timeout: .now() + 1)
                let data = read.withLock { $0 }
                _ = answer(process.terminationStatus == 0 ? .success(String(decoding: data, as: UTF8.self)) : .failure(CocoaError(.executableLoad)))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience) {
                guard answer(.failure(TimedOut())), process.isRunning else { return }
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }
}

enum XcodeTestCommand {
    static func make(root: String, target: String, scheme: String, device: BuildSimulator,
                     runner: String, settings: BuildSettings? = nil, tool: TestRunnerDiscovery? = nil) throws -> String {
        let quote = SessionAgent.quote
        let directory = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let path = URL(fileURLWithPath: target).resolvingSymlinksInPath().path
        guard !scheme.isEmpty, !device.udid.isEmpty, path.hasPrefix(directory + "/"),
              [root, target, scheme, device.udid, device.name].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw BackendError.operation(String(localized: "Choose an Xcode project and scheme in this worktree.")) }
        let relative = String(path.dropFirst(directory.count + 1))
        let prefix = "(cd \(quote(directory)) && "
        if runner.isEmpty {
            let flag = relative.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
            let destination = device.kind == .mac ? "platform=macOS" : "id=" + device.udid
            let document = relative.hasSuffix("Package.swift") ? "" : " \(flag) \(quote(relative))"
            let cwd = document.isEmpty ? "(cd \(quote((path as NSString).deletingLastPathComponent)) && " : prefix
            // No -configuration: the scheme's Test action names its own.
            return cwd + "/usr/bin/xcodebuild\(document) -scheme \(quote(scheme)) -destination \(quote(destination)) -hideShellScriptEnvironment\(settings?.cachingFlags ?? "") test)"
        }
        guard let tool = tool ?? TestRunnerDiscovery.installed() else {
            throw BackendError.operation(String(localized: "Install Mac Build Tools or select This Mac in Settings → Test Runners."))
        }
        guard device.kind == .mac || device.kind == .simulator,
              var command = tool.command(alias: runner, project: relative, scheme: scheme, plan: "") else {
            throw BackendError.operation(String(localized: "Remote tests require an Xcode project or workspace and a Mac or iOS Simulator destination."))
        }
        if device.kind == .simulator {
            guard device.runtime.hasPrefix("iOS ") else {
                throw BackendError.operation(String(localized: "Remote simulators require an iOS destination."))
            }
            command += " --ios \(quote(device.name)) --os \(quote(String(device.runtime.dropFirst(4))))"
        }
        return prefix + command + ")"
    }
}
