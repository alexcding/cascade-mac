import Foundation
import Observation

@MainActor @Observable final class TestRunnerPreferences {
    static let shared = TestRunnerPreferences()
    private let defaults: UserDefaults
    private static let key = "workspace.testRunner"
    var selection: String {
        didSet { defaults.set(selection, forKey: Self.key) }
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selection = defaults.string(forKey: Self.key) ?? ""
    }
}

/// Settings → Test Runners: the Macs Mac Build Tools knows, pairing with one, and the one Run Tests uses.
@MainActor @Observable final class TestRunnerSettingsViewModel {
    private(set) var hosts: [TestRunnerDiscovery.Host] = []
    /// The Macs were asked for, so an empty list means there are none.
    private(set) var searched = false
    private(set) var busy = false
    private(set) var status = ""
    private let preferences: TestRunnerPreferences
    private let installed: () -> TestRunnerDiscovery?

    init(preferences: TestRunnerPreferences = .shared, installed: @escaping () -> TestRunnerDiscovery? = TestRunnerDiscovery.installed) {
        self.preferences = preferences
        self.installed = installed
    }

    /// The paired Mac Run Tests uses; empty is this Mac.
    var selection: String {
        get { preferences.selection }
        set { preferences.selection = newValue }
    }
    /// The Macs to choose from. The one chosen stays though the last look did not find it.
    var aliases: [String] {
        let known = hosts.compactMap(\.alias)
        return selection.isEmpty || known.contains(selection) ? known : known + [selection]
    }

    private var retired = false
    func retire() { retired = true }

    func discover() async {
        await perform(orSay: String(localized: "Couldn’t look for runners. Check Local Network access and try again."))
    }

    /// False when nothing was paired; `status` says why.
    func pair(name: String, invitation: String) async -> Bool {
        let alias = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = invitation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TestRunnerDiscovery.validAlias(alias), !secret.isEmpty else {
            status = String(localized: "Enter a short name such as mini and paste an invitation.")
            return false
        }
        return await perform(orSay: String(localized: "Check Local Network access. For pairing, use a new invitation and an unused name.")) {
            try await $0.pair(alias: alias, invitation: secret)
        }
    }

    func forget(_ alias: String) async {
        await perform(orSay: String(localized: "Couldn’t forget \(alias). Try again.")) { tool in
            try await tool.forget(alias: alias)
            self.hosts.removeAll { $0.alias == alias }
            if self.selection == alias { self.selection = "" }
        }
    }

    /// Does one thing with the tool, if there is one to do, then reads the Macs again. True once that
    /// thing is done, though the list could not be read after it: `status` never takes it back.
    @discardableResult
    private func perform(orSay problem: String, _ action: ((TestRunnerDiscovery) async throws -> Void)? = nil) async -> Bool {
        guard !retired, !busy else { return false }
        guard let tool = installed() else {
            status = String(localized: "Install Mac Build Tools or TestRelay in Applications.")
            return false
        }
        busy = true
        status = String(localized: "Checking runners…")
        defer { busy = false }
        var done = false
        do {
            if let action { try await action(tool); done = true }
            hosts = try await tool.hosts()
            searched = true
            status = ""
        } catch {
            status = if done { String(localized: "Done, but the list couldn’t be read again. Choose Find Runners to try again.") }
                else if error is TestRunnerDiscovery.TimedOut { String(localized: "Mac Build Tools took too long to answer. Try again.") }
                else { problem }
        }
        return done
    }
}
