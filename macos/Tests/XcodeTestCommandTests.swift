import Testing

struct XcodeTestCommandTests {
    private func command(target: String = "/tmp/work/mac/App.xcodeproj", settings: BuildSettings? = nil) throws -> String {
        try XcodeTestCommand.make(root: "/tmp/work", target: target, scheme: "My App",
                                  device: BuildSimulator(udid: "sim-1", name: "iPhone 17", runtime: "iOS 26.0"), settings: settings)
    }

    @Test func testsTheWorktreesOwnProject() throws {
        #expect(try command().contains("/usr/bin/xcodebuild -project 'mac/App.xcodeproj' -scheme 'My App' -destination 'id=sim-1' -hideShellScriptEnvironment test"))
        #expect(try command(target: "/tmp/work/App.xcworkspace").contains("-workspace 'App.xcworkspace'"))
        #expect(throws: (any Error).self) { try command(target: "/tmp/other/App.xcodeproj") }
    }

    /// Run's compiler settings, or each would compile the other's work again.
    @Test func usesTheCompilerSettingsOfRun() throws {
        var settings = BuildSettings(appPath: "", bundleId: "", target: "", configuration: "Debug")
        settings.compilerMappings = "/tmp/tree=/^wt"
        let cached = try command(settings: settings)
        #expect(cached.contains(settings.cachingFlags + " test)") && cached.contains("SWIFT_ENABLE_PREFIX_MAPPING=YES"))
    }
}
