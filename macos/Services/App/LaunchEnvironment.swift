import Foundation

/// What launched the app may have told dyld to load into it: Xcode inserts libraries of its own into a
/// build it runs or previews (`DYLD_INSERT_LIBRARIES=@executable_path/__preview.dylib`). They are loaded
/// by the time any of the app's code runs, and are for the app alone. A program the app starts would
/// inherit the settings, look for the library beside itself and be ended by dyld before it ran: `gh`,
/// `git`, the agents, a terminal's shell.
enum LaunchEnvironment {
    /// Takes them out of the app's own environment, which every child process is given. Called once,
    /// before the app starts any program or thread of its own, and before its first terminal: Ghostty keeps
    /// the length of the environment it started with, and reads past the end of one that has shrunk since.
    static func dropLoaderSettings() {
        for name in loaderSettings(in: ProcessInfo.processInfo.environment) { unsetenv(name) }
    }

    /// The names of those settings in an environment.
    static func loaderSettings(in environment: [String: String]) -> [String] {
        environment.keys.filter { $0.hasPrefix("DYLD_") }
    }
}
