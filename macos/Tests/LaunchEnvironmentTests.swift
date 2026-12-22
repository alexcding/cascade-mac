import Foundation
import Testing
@testable import Cascade

/// Xcode's inserted libraries are the app's alone: a program it starts is not told to load them.
@Test func aProgramTheAppStartsIsNotToldToLoadXcodesLibraries() throws {
    setenv("DYLD_CASCADE_TEST", "@executable_path/__preview.dylib", 1)
    setenv("CASCADE_LAUNCH_TEST", "kept", 1)
    defer { unsetenv("DYLD_CASCADE_TEST"); unsetenv("CASCADE_LAUNCH_TEST") }
    LaunchEnvironment.dropLoaderSettings()
    #expect(getenv("DYLD_CASCADE_TEST") == nil)
    #expect(!ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("DYLD_") }, "what the daemon and the backend are started with")
    #expect(ProcessInfo.processInfo.environment["CASCADE_LAUNCH_TEST"] == "kept")
}
