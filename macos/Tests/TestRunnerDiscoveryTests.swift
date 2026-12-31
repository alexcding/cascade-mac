import Foundation
import Testing

struct TestRunnerDiscoveryTests {
    @Test func discoverySeparatesSavedNearbyAndUnpaired() {
        let hosts = TestRunnerDiscovery.parse("mini\tmini.local:5000\tnearby\nunpaired\tlab.local:4000\tnearby\nci\tci.local:3000\tsaved\nbad;id\tbad\tnearby\n")
        #expect(hosts.map(\.alias) == ["mini", nil, "ci"])
        #expect(hosts.map(\.nearby) == [true, true, false])
        #expect(TestRunnerDiscovery.parse("No runners found.").isEmpty)
    }

    @Test func buildsOnlyExplicitRemoteCommands() {
        let tool = TestRunnerDiscovery(executable: URL(fileURLWithPath: "/Mac Build Tools.app/Contents/MacOS/mbt"))
        let command = tool.command(alias: "mini", project: "My App.xcodeproj", scheme: "App", plan: "My UI")
        #expect(command == "'/Mac Build Tools.app/Contents/MacOS/mbt' test --host mini --project 'My App.xcodeproj' --scheme 'App' --plan 'My UI'")
        #expect(tool.command(alias: "unpaired", project: "A.xcodeproj", scheme: "A", plan: "") == nil)
        #expect(tool.command(alias: "mini", project: "../A.xcodeproj", scheme: "A", plan: "") == nil)
        let legacy = TestRunnerDiscovery(executable: URL(fileURLWithPath: "/testrelay"))
        #expect(legacy.command(alias: "mini", project: "A.xcworkspace", scheme: "A", plan: "") == "'/testrelay' remote mini --project 'A.xcworkspace' --scheme 'A'")
    }

    @Test func pairingUsesStdinAndDiscoveryReadsTheCli() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let tool = TestRunnerDiscovery(executable: directory.appendingPathComponent("mbt"))
        let script = """
        #!/bin/sh
        if [ "$1" = hosts ]; then
            printf 'lab\\tlab.local:4000\\tnearby\\n'
        else
            [ "$#" = 2 ] && [ "$1" = pair ] && [ "$2" = lab ] && read -r invite && [ "$invite" = private ]
        fi
        """
        try script.write(to: tool.executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.executable.path)
        try await tool.pair(alias: "lab", invitation: "private")
        let hosts = try await tool.hosts()
        #expect(hosts == [.init(alias: "lab", address: "lab.local:4000", nearby: true)])
    }

    @Test func aNewSessionsProjectIsCopiedFromItsFolder() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = directory.appendingPathComponent("tree")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        #expect(!TestRunnerDiscovery.holdsXcodeProject(folder))
        try files.createDirectory(at: folder.appendingPathComponent("mac/App.xcodeproj"), withIntermediateDirectories: true)
        #expect(TestRunnerDiscovery.holdsXcodeProject(folder))
        let tool = TestRunnerDiscovery(executable: directory.appendingPathComponent("mbt"))
        try "#!/bin/sh\necho \"$*\" > ran\n".write(to: tool.executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.executable.path)
        try await tool.mirror(alias: "mini", folder: folder)
        #expect(try String(contentsOf: folder.appendingPathComponent("ran"), encoding: .utf8) == "mirror --host mini\n")
        await #expect(throws: (any Error).self) { try await tool.mirror(alias: "bad;name", folder: folder) }
        // The earlier TestRelay build has no such command.
        await #expect(throws: (any Error).self) { try await TestRunnerDiscovery(executable: directory.appendingPathComponent("testrelay")).mirror(alias: "mini", folder: folder) }
    }

    /// A tool that never answers, its output held open by a helper of its own.
    @MainActor @Test func aToolThatHangsIsEndedAndSaidSo() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let tool = TestRunnerDiscovery(executable: directory.appendingPathComponent("mbt"), patience: 0.5)
        try "#!/bin/sh\nsleep 8 &\nwait\n".write(to: tool.executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.executable.path)
        let model = TestRunnerSettingsViewModel(preferences: TestRunnerPreferences(defaults: TestDefaults.store("test-runner"))) { tool }
        let started = ContinuousClock.now
        await model.discover()
        #expect(ContinuousClock.now - started < .seconds(6))
        #expect(!model.busy && !model.searched && !model.status.isEmpty)
    }

    /// Pairing works and leaves a helper holding the output open; reading the list then fails.
    @MainActor @Test func whatWorkedIsNotTakenBackByAFailedRefresh() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let tool = TestRunnerDiscovery(executable: directory.appendingPathComponent("mbt"), patience: 20)
        try "#!/bin/sh\n[ \"$1\" = pair ] || exit 1\nsleep 25 &\nexit 0\n".write(to: tool.executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.executable.path)
        let model = TestRunnerSettingsViewModel(preferences: TestRunnerPreferences(defaults: TestDefaults.store("test-runner"))) { tool }
        await model.discover()
        let search = model.status
        let paired = await model.pair(name: "lab", invitation: "private")
        #expect(paired, "the tool ended well, whatever its helper still holds")
        let refresh = model.status
        await model.forget("lab")
        #expect(Set([search, refresh, model.status, ""]).count == 4, "each failure says its own")
        model.retire()
        #expect(await model.pair(name: "lab", invitation: "private") == false)
    }

    @MainActor @Test func forgettingTheChosenRunnerGoesBackToThisMac() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let tool = TestRunnerDiscovery(executable: directory.appendingPathComponent("mbt"))
        try "#!/bin/sh\n[ \"$1\" != hosts ] || printf 'lab\\tlab.local:4000\\tsaved\\n'\n".write(to: tool.executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.executable.path)
        let preferences = TestRunnerPreferences(defaults: TestDefaults.store("test-runner"))
        preferences.selection = "mini"
        let model = TestRunnerSettingsViewModel(preferences: preferences) { tool }
        #expect(model.aliases == ["mini"])
        #expect(await model.pair(name: "bad;name", invitation: "private") == false)
        #expect(await model.pair(name: " lab ", invitation: "private"))
        #expect(model.aliases == ["lab", "mini"] && model.status.isEmpty)
        await model.forget("mini")
        #expect(model.selection.isEmpty && model.aliases == ["lab"])
    }

    @MainActor @Test func defaultIsLocalAndExplicitChoiceSurvivesReopening() {
        let defaults = TestDefaults.store("test-runner")
        let preferences = TestRunnerPreferences(defaults: defaults)
        #expect(preferences.selection.isEmpty)
        preferences.selection = "mini"
        #expect(TestRunnerPreferences(defaults: defaults).selection == "mini")
    }

    @Test func workspaceTestsUseTheSelectedRunnerAndRelativeProject() throws {
        let tool = TestRunnerDiscovery(executable: URL(fileURLWithPath: "/Applications/Mac Build Tools.app/Contents/MacOS/mbt"))
        let device = BuildSimulator(udid: "sim-1", name: "iPhone 17", runtime: "iOS 26.0")
        func command(_ runner: String, target: String = "/tmp/work/mac/App.xcodeproj") throws -> String {
            try XcodeTestCommand.make(root: "/tmp/work", target: target, scheme: "My App", device: device, runner: runner, tool: tool)
        }
        let local = try command("")
        #expect(local.contains("/usr/bin/xcodebuild -project 'mac/App.xcodeproj' -scheme 'My App' -destination 'id=sim-1' -hideShellScriptEnvironment test"))
        // Run's compiler settings, or each would compile the other's work again.
        var settings = BuildSettings(appPath: "", bundleId: "", target: "", configuration: "Debug")
        settings.compilerMappings = "/tmp/tree=/^wt"
        let cached = try XcodeTestCommand.make(root: "/tmp/work", target: "/tmp/work/App.xcodeproj", scheme: "App", device: device,
                                               runner: "", settings: settings)
        #expect(cached.contains(settings.cachingFlags + " test)") && cached.contains("SWIFT_ENABLE_PREFIX_MAPPING=YES"))
        let remote = try command("mini")
        #expect(remote.contains("test --host mini --project 'mac/App.xcodeproj' --scheme 'My App' --ios 'iPhone 17' --os '26.0'"))
        #expect(!remote.contains("xcodebuild"))
        #expect(throws: (any Error).self) { try command("mini", target: "/tmp/other/App.xcodeproj") }
        #expect(throws: (any Error).self) { try command("bad;alias") }
    }
}
