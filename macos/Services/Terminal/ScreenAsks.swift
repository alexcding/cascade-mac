import Foundation

/// Tells the session of a permission its agent asks for in the terminal alone, so every screen shows it and any may answer: it goes
/// where a hook's does (`agents::permission`), and the answer comes back to be pressed here. It knows no CLI (`AgentDriver.screenPrompt`).
/// The terminal is looked at as its output comes to rest, never by the clock.
@MainActor final class ScreenAsks {
    struct Bridge {
        /// Offers it, under an id of its own.
        var offer: (_ id: String, _ prompt: ScreenPrompt) async throws -> Void
        /// It is no longer on the screen.
        var withdraw: (_ id: String) async -> Void
    }
    private let read: @MainActor () async -> ScreenPrompt?
    private let type: @MainActor (String) async throws -> Void
    /// Whether output came to rest, having been told of since.
    private let rested: () -> Bool
    /// Whether a hook tells of what is asked, `besides` the ones offered here.
    var told: (_ besides: Set<String>) -> Bool = { _ in false }
    var bridge: Bridge?

    private(set) var offered: (id: String, prompt: ScreenPrompt)?
    /// The last one taken back. That it is over is told a moment later, and until then it is no other prompt.
    private var withdrawn: String?
    private var hooked: Bool { told(Set([offered?.id, withdrawn].compactMap { $0 })) }
    /// Left to the terminal by the person: not offered again while it is up.
    private var left: ScreenPrompt?
    private var leaves = false
    private var following: Task<Void, Never>?
    private var looking = false, again = false, answering = false

    init(read: @escaping @MainActor () async -> ScreenPrompt?, type: @escaping @MainActor (String) async throws -> Void,
         rested: @escaping () -> Bool) {
        (self.read, self.type, self.rested) = (read, type, rested)
    }

    /// The terminal's output goes on again.
    func outputCame() {
        guard bridge != nil, following == nil else { return }
        following = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                let done = rested()
                // The next output is told of anew, and may come while this looks.
                if done { following = nil }
                if done || offered != nil { await look() }
                if done { return }
            }
        }
    }

    func look() async {
        guard let bridge, !answering else { return }
        guard !looking else { again = true; return }
        looking = true
        defer { looking = false }
        repeat {
            again = false
            if leaves { leaves = false; left = await read() }
            guard offered != nil || !hooked else { continue }
            let now = await read()
            if let offered, now?.isSame(as: offered.prompt) != true || hooked {
                (self.offered, withdrawn) = (nil, offered.id)
                await bridge.withdraw(offered.id)
            }
            if let now, left?.isSame(as: now) == true { continue }
            left = nil
            guard let now, offered == nil, !answering, !hooked else { continue }
            let id = UUID().uuidString.lowercased()
            offered = (id, now)
            do { try await bridge.offer(id, now) } catch { offered = nil }
        } while again
    }

    /// Its terminal is let go: nobody can answer there any more.
    func close() {
        following?.cancel()
        if let offered, let bridge { Task { await bridge.withdraw(offered.id) } }
        (offered, bridge) = (nil, nil)
    }

    /// How one asked by a hook ended: left to the terminal by the person, it is not offered from there again. It is looked at now: the next
    /// one there is another.
    func hookLeft(_ id: String) {
        guard id != withdrawn else { return }
        leaves = true
        outputCame()
    }

    /// How the one offered ended. `choice`: the person's answer.
    func ended(_ id: String, outcome: String?, choice: String?) {
        guard let offered, offered.id == id else { return }
        self.offered = nil
        guard outcome == "answered", let choice else {
            if outcome == "terminal" { left = offered.prompt }
            return
        }
        answering = true
        Task {
            try? await press(choice == "allow", for: offered.prompt)
            // What it did takes a moment to show. Still up, its key was refused, and it is asked again.
            try? await Task.sleep(for: .milliseconds(700))
            answering = false
            await look()
        }
    }

    /// The marker is seen on the yes, in the same prompt, before Return is pressed.
    private func press(_ allows: Bool, for prompt: ScreenPrompt) async throws {
        guard var now = await read(), now.isSame(as: prompt) else { return }
        guard allows else { return try await type("\u{1b}") }
        for _ in 0..<now.marked {
            try await type("\u{1b}[A")
            let was = now.marked
            for _ in 0..<25 where now.marked == was {
                try await Task.sleep(for: .milliseconds(20))
                guard let next = await read(), next.isSame(as: prompt) else { return }
                now = next
            }
            guard now.marked == was - 1 else { return }
        }
        guard now.marked == 0 else { return }
        try await type("\r")
    }
}
