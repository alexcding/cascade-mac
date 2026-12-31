import Foundation

/// What Run Tests types into the build's terminal: the scheme's tests, on this Mac or a device of its own.
enum XcodeTestCommand {
    static func make(root: String, target: String, scheme: String, device: BuildSimulator, settings: BuildSettings? = nil) throws -> String {
        let quote = SessionAgent.quote
        let directory = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let path = URL(fileURLWithPath: target).resolvingSymlinksInPath().path
        guard !scheme.isEmpty, !device.udid.isEmpty, path.hasPrefix(directory + "/"),
              [root, target, scheme, device.udid].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw BackendError.operation(String(localized: "Choose an Xcode project and scheme in this worktree.")) }
        let relative = String(path.dropFirst(directory.count + 1))
        let package = relative.hasSuffix("Package.swift")
        let folder = package ? (path as NSString).deletingLastPathComponent : directory
        let document = package ? "" : " \(relative.hasSuffix(".xcworkspace") ? "-workspace" : "-project") \(quote(relative))"
        let destination = device.kind == .mac ? "platform=macOS" : "id=" + device.udid
        // No -configuration: the scheme's Test action names its own.
        return "(cd \(quote(folder)) && /usr/bin/xcodebuild\(document) -scheme \(quote(scheme)) -destination \(quote(destination)) -hideShellScriptEnvironment\(settings?.cachingFlags ?? "") test)"
    }
}
