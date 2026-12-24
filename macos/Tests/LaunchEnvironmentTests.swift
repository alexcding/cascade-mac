import Testing
@testable import Cascade

/// Xcode's inserted libraries are the app's alone: a program it starts is not told to load them.
/// Asked of a made-up environment, never this process's: Ghostty keeps the length of the environment it
/// started with, so a variable taken out while other tests run crashes the next terminal made.
@Test func aProgramTheAppStartsIsNotToldToLoadXcodesLibraries() {
    let names = LaunchEnvironment.loaderSettings(in: [
        "DYLD_INSERT_LIBRARIES": "@executable_path/__preview.dylib",
        "DYLD_FRAMEWORK_PATH": "/tmp/Build",
        "CASCADE_DATA_DIR": "/tmp/data",
        "NOT_DYLD_SETTING": "kept",
    ])
    #expect(Set(names) == ["DYLD_INSERT_LIBRARIES", "DYLD_FRAMEWORK_PATH"])
}
