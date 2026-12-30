import Foundation

// Output travels from the socket straight to this bounded pipeline, never through
// observable app state. OpenCode parses on its worker thread; the drain fence is
// waited on a worker, so parsing and replay cannot block the UI actor.
final class TerminalPipe: @unchecked Sendable {
    struct Diagnostics: Codable, Sendable {
        let queuedBytes: Int
        let queuedEvents: Int
        let peakQueuedBytes: Int
        let peakQueuedEvents: Int
        let receivedBytes: UInt64
        let pauseCount: UInt64
        let resumeCount: UInt64
        let failed: Bool
    }
    private let lock = NSLock()
    private let outputQueue = DispatchQueue(label: "cascade.terminal.output", qos: .userInitiated)
    private var client: PtydClient?
    private var termID: String?
    private var input: TerminalInputQueue?
    private var replaying = true
    private var attaching = true
    private var buffered: [PtyEvent] = []
    private var queuedBytes = 0
    private var queuedEvents = 0
    private var peakQueuedBytes = 0
    private var peakQueuedEvents = 0
    private var receivedBytes: UInt64 = 0
    private var pauseCount: UInt64 = 0
    private var resumeCount: UInt64 = 0
    private var paused = false
    private var failed = false
    /// A guest that fell too far behind: it hears nothing more and reconnects (`overflowLocked`).
    private var shedding = false
    private var lastSequence: UInt64 = 0
    private var lastStateSequence: UInt64?
    private var ended = false
    private var inputEnqueues = 0
    /// Told when the person types or pastes, while something is being written at the prompt for them.
    private var typingWatch: (@Sendable () -> Void)?
    private var typed = false
    private var typingFollow: (@Sendable () -> Void)?
    private var outputFollow: (@Sendable () -> Void)?
    private var outputTold = false, outputAt = DispatchTime.now()
    private var latestViewport: PtyGeometry?
    /// The grid the terminal has, whoever sized it.
    private var shared: PtyGrid?
    var sharedGrid: PtyGrid? { lock.withLock { shared } }
    /// Another Mac's terminal (`TerminalSession.remote`): its app sizes it, so this pipe never
    /// asks to change it, and the view shows the terminal at the size it is given. Its colours are
    /// this Mac's theme: the ones that Mac's app gave it are not applied here, as its font is not.
    /// A program there asking for the colours (OSC 10/11, the colour-scheme report) is still
    /// answered by that Mac's daemon with that Mac's: the program runs there.
    ///
    /// Nor does it hold that Mac's terminal up: a pause asked from here would freeze it there too,
    /// for as long as this Mac drew slowly (in the background, napping), so it asks for none — that
    /// Mac's relay passes none on either. Fallen too far behind once it has shown the terminal, it
    /// reconnects and starts again from the terminal's current screen; behind on its very first
    /// screen, it shows the error, as any first connect that fails does.
    private var guest = false
    private var theme: PtyTheme?
    private let busy: @Sendable () -> Void
    private let error: @Sendable (String) -> Void
    private let exited: @Sendable (Int) -> Void
    private var stream: TerminalStream?
    var hasStream: Bool { lock.withLock { stream != nil } }
    func install(_ stream: TerminalStream) { lock.withLock { self.stream = stream } }
    func drain() async {
        await withCheckedContinuation { continuation in
            outputQueue.async { [self] in
                _ = lock.withLock { stream }?.drain()
                continuation.resume()
            }
        }
    }
    var isClosed: Bool { lock.withLock { failed } }
    var diagnostics: Diagnostics {
        lock.withLock { .init(queuedBytes: queuedBytes, queuedEvents: queuedEvents,
            peakQueuedBytes: peakQueuedBytes, peakQueuedEvents: peakQueuedEvents,
            receivedBytes: receivedBytes, pauseCount: pauseCount, resumeCount: resumeCount, failed: failed) }
    }

    init(onBusy: @escaping @Sendable () -> Void = {}, onError: @escaping @Sendable (String) -> Void, onExit: @escaping @Sendable (Int) -> Void) {
        busy = onBusy
        error = onError
        exited = onExit
    }

    var currentTheme: PtyTheme? { lock.withLock { theme } }

    func setTheme(_ value: PtyTheme) {
        lock.withLock {
            guard theme != value else { return }
            theme = value
            guard !failed, !guest, let termID else { return }
            client?.fire(.init(op: "theme", term: termID, theme: value))
        }
    }

    func bind(client: PtydClient, id: String, guest: Bool = false) {
        lock.lock()
        self.client = client; termID = id
        self.guest = guest
        // A reattached shell may still have the previous window's palette.
        if !guest, let theme { client.fire(.init(op: "theme", term: id, theme: theme)) }
        input?.close()
        input = TerminalInputQueue(send: { data in
            let _: Bool? = try await client.request(.init(op: "write", term: id, bytes: data))
        }, onBusy: busy, onError: { [weak self] message in
            guard let self else { return }
            self.lock.lock(); self.failLocked(message); self.lock.unlock()
        })
        lock.unlock()
    }

    func measuredGeometry() async throws -> PtyGeometry {
        for _ in 0..<100 {
            let (failed, viewport) = lock.withLock { (self.failed, latestViewport) }
            guard !failed else { throw PtyError.closed }
            if let viewport, viewport.cellWidthPixels > 0, viewport.cellHeightPixels > 0 {
                let geometry = viewport
                try geometry.validate()
                return geometry
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw PtyError.connection(String(localized: "The native terminal did not report measured cell pixels."))
    }

    func synchronizeGrid() async throws {
        for _ in 0..<100 {
            // Read and enqueue under the same lock as callbacks. A newer resize
            // cannot overtake this fence and then be overwritten by an old size.
            let sent: Bool = try await withCheckedThrowingContinuation { continuation in
                lock.lock(); defer { lock.unlock() }
                guard !failed, let client, termID != nil else { continuation.resume(throwing: PtyError.closed); return }
                guard let viewport = latestViewport else { continuation.resume(returning: false); return }
                do {
                    client.sendAcknowledged(try resizeRequestLocked(viewport)) { result in
                        continuation.resume(with: result.map { _ in true })
                    }
                } catch { continuation.resume(throwing: error) }
            }
            if sent { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw PtyError.connection(String(localized: "The native terminal did not report its grid size."))
    }

    func receive(_ event: PtyEvent) {
        lock.lock()
        defer { lock.unlock() }
        guard event.id == termID, !failed, !shedding else { return }
        queuedEvents += 1
        peakQueuedEvents = max(peakQueuedEvents, queuedEvents)
        guard queuedEvents <= 16384 else { overflowLocked(String(localized: "Terminal output exceeded its event limit.")); return }
        if event.ev == "inputError" {
            let message = event.message ?? String(localized: "PTY write failed.")
            failLocked(String(localized: "Terminal input delivery failed: \(message) Earlier input may have been sent; remaining input was stopped. Check the shell before reattaching."))
            return
        }
        if event.ev == "data" {
            guard let bytes = event.bytes, event.seq != nil else {
                failLocked(String(localized: "The terminal daemon sent an incomplete byte frame.")); return
            }
            queuedBytes += bytes.count
            receivedBytes &+= UInt64(bytes.count)
            peakQueuedBytes = max(peakQueuedBytes, queuedBytes)
            guard queuedBytes <= 8 * 1024 * 1024 else { overflowLocked(String(localized: "Terminal output exceeded its buffer limit.")); return }
            if queuedBytes > 1024 * 1024 && !paused && !guest { flowLocked(true) }
            outputAt = .now()
            if let outputFollow, !outputTold { outputTold = true; outputFollow() }
        }
        if attaching {
            buffered.append(event)
        }
        else { scheduleLocked(event) }
    }

    func attach(_ snapshot: PtySnapshot, onReady: @escaping @Sendable () -> Void) async throws {
        try snapshot.header.validate()
        guard let stream = lock.withLock({ self.stream }), snapshot.bytes.count == snapshot.header.size else {
            throw PtyError.closed
        }
        let pixels = lock.withLock { latestViewport }
        stream.resize(snapshot.header.cols, snapshot.header.rows, width: pixels?.cellWidthPixels ?? 8,
                      height: pixels?.cellHeightPixels ?? 17)
        stream.feed(snapshot.bytes)
        guard stream.drain() else { throw PtyError.timeout }
        finishSnapshotAttachment(snapshot.header, onReady: onReady)
    }

    private func finishSnapshotAttachment(_ header: PtySnapshot.Header, onReady: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return }
        shared = PtyGrid(cols: header.cols, rows: header.rows)
        lastSequence = header.seq
        lastStateSequence = header.stateSeq
        // Import does not replay historical side effects. Live protocol replies
        // must be delivered while the UI still gates user interaction.
        replaying = false
        for event in buffered {
            if (event.ev == "data" || event.ev == "resize"), let state = event.stateSeq, state <= header.stateSeq {
                consumedLocked(event.bytes?.count ?? 0)
            } else { scheduleLocked(event) }
            if failed { break }
        }
        buffered.removeAll()
        attaching = false
        outputQueue.async { [self] in
            lock.lock()
            let ready = !failed && !ended
            lock.unlock()
            if ready { onReady() }
        }
    }

    private func scheduleLocked(_ event: PtyEvent) {
        guard !failed else { return }
        if let state = lastStateSequence, event.ev == "data" || event.ev == "resize" {
            guard let next = event.stateSeq, let sequence = event.seq else {
                failLocked(String(localized: "The terminal daemon omitted ordered state metadata.")); return
            }
            guard next > state else { consumedLocked(event.bytes?.count ?? 0); return }
            guard state < UInt64.max, next == state + 1 else {
                failLocked(String(localized: "Terminal state sequence gap; reattachment required.")); return
            }
            if event.ev == "resize" {
                guard sequence == lastSequence, let cols = event.cols, let rows = event.rows,
                      cols > 0, rows > 0, cols <= 4096, rows <= 4096,
                      UInt32(cols) * UInt32(rows) <= 1024 * 1024 else {
                    failLocked(String(localized: "The terminal daemon returned an invalid ordered resize.")); return
                }
                lastStateSequence = next
                shared = PtyGrid(cols: cols, rows: rows)
                let stream = self.stream, pixels = latestViewport
                outputQueue.async { [self] in
                    stream?.resize(cols, rows, width: pixels?.cellWidthPixels ?? 8, height: pixels?.cellHeightPixels ?? 17)
                    lock.withLock { consumedLocked(0) }
                }
                return
            }
            guard lastSequence < UInt64.max, sequence == lastSequence + 1 else {
                failLocked(String(localized: "Terminal output sequence gap; reattachment required.")); return
            }
            lastStateSequence = next
        }
        if event.ev == "data", let sequence = event.seq, let bytes = event.bytes {
            guard sequence > lastSequence else { consumedLocked(bytes.count); return }
            guard sequence == lastSequence + 1 else { failLocked(String(localized: "Terminal output sequence gap; reconnect required.")); return }
            lastSequence = sequence
            outputQueue.async { [self] in
                lock.lock(); let active = !failed; lock.unlock()
                guard active else { return }
                guard let stream = lock.withLock({ self.stream }) else { return }
                stream.feed(bytes)
                if !stream.waitForStream() { lock.withLock { failLocked("OpenCode output stalled.") }; return }
                lock.lock(); consumedLocked(bytes.count); lock.unlock()
            }
        } else if event.ev == "exit" {
            ended = true
            outputQueue.async { [self] in
                _ = lock.withLock { stream }?.drain()
                lock.lock(); replaying = true; consumedLocked(0); lock.unlock()
                exited(event.exitCode ?? 0)
            }
        } else { consumedLocked(0) }
    }

    private func consumedLocked(_ count: Int, event: Bool = true) {
        queuedBytes = max(0, queuedBytes - count)
        if event { queuedEvents = max(0, queuedEvents - 1) }
        if paused && queuedBytes < 256 * 1024 { flowLocked(false) }
    }

    private func flowLocked(_ pause: Bool) {
        paused = pause
        if pause { pauseCount &+= 1 } else { resumeCount &+= 1 }
        client?.fire(.init(op: "flow", term: termID, pause: pause))
    }

    /// Too much output waiting: a terminal of this Mac fails, having paused its PTY to no avail; a
    /// guest, which pauses nothing, sheds what it holds and reconnects through the disconnect path.
    private func overflowLocked(_ message: String) {
        guard guest else { failLocked(message); return }
        shedding = true
        buffered.removeAll()
        client?.close()
    }

    private func failLocked(_ message: String) {
        guard !failed else { return }
        failed = true
        input?.close()
        buffered.removeAll()
        if paused { flowLocked(false) }
        client?.close()
        error(message)
    }

    /// Told once as output comes, and again only for what comes after it was at rest (`outputRested`).
    func followOutput(_ told: @escaping @Sendable () -> Void) { lock.withLock { outputFollow = told } }
    func outputRested() -> Bool {
        lock.withLock {
            guard DispatchTime.now().uptimeNanoseconds - outputAt.uptimeNanoseconds > 400_000_000 else { return false }
            outputTold = false
            return true
        }
    }

    /// Told of each key the person presses, for as long as the terminal is there.
    func followTyping(_ told: @escaping @Sendable () -> Void) { lock.withLock { typingFollow = told } }

    /// Watches for the person's own keys from now on; nil stops.
    func watchTyping(_ told: (@Sendable () -> Void)?) {
        lock.withLock { typingWatch = told; typed = false }
    }

    /// The person has typed since the watch began: known before their key is on its way.
    var personTyped: Bool { lock.withLock { typed } }

    /// The terminal's own answers to what a program asks (its colours, the cursor's place, what it can do)
    /// and the reports a program turned on (the pointer, the focus) go the way keys do, and are no typing.
    static func isReport(_ data: Data) -> Bool {
        let bytes = Array(data.prefix(64))
        // Option with one of these keys is the two bytes alone.
        guard bytes.count > 2, bytes[0] == 0x1b else { return false }
        // Strings: OSC, DCS, APC, PM and SOS.
        if [UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X")].contains(bytes[1]) { return true }
        guard bytes[1] == UInt8(ascii: "[") else { return false }
        // No key begins its numbers with one of these; a kitty key's are plain.
        if (UInt8(ascii: "<")...UInt8(ascii: "?")).contains(bytes[2]) { return true }
        guard let final = bytes[2...].first(where: { $0 >= 0x40 }) else { return false }
        if final == bytes[2] { return [UInt8(ascii: "I"), UInt8(ascii: "O"), UInt8(ascii: "M")].contains(final) }
        return [UInt8(ascii: "R"), UInt8(ascii: "c"), UInt8(ascii: "n"), UInt8(ascii: "t"), UInt8(ascii: "y"), UInt8(ascii: "M")].contains(final)
    }

    func personIsTyping() {
        let told = lock.withLock { () -> (@Sendable () -> Void)? in
            guard let typingWatch, !typed else { return nil }
            typed = true
            return typingWatch
        }
        told?()
    }

    func write(_ data: Data) {
        lock.lock()
        // The drain fence keeps replies to historical terminal queries from being
        // injected into the live shell after the replay has supposedly finished.
        guard !replaying, !failed, !ended, termID != nil else { lock.unlock(); return }
        let input = input
        inputEnqueues += 1
        var told: (@Sendable () -> Void)?
        let key = !Self.isReport(data), follow = key ? typingFollow : nil
        if let typingWatch, !typed, key { typed = true; told = typingWatch }
        lock.unlock()
        told?()
        input?.enqueue(data)
        follow?()
        lock.lock(); inputEnqueues -= 1; lock.unlock()
    }

    private func resizeRequestLocked(_ viewport: PtyGeometry) throws -> PtyRequest {
        try viewport.validate()
        return PtyRequest(op: "resize", term: termID, cols: viewport.cols, rows: viewport.rows)
    }

    func resize(_ viewport: PtyGeometry) {
        guard viewport.cols > 0, viewport.rows > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let previous = latestViewport
        latestViewport = viewport
        guard !failed, !guest, termID != nil, let client else { return }
        if let previous {
            let unchanged = previous.cols == viewport.cols && previous.rows == viewport.rows
            if unchanged { return }
        }
        do {
            client.sendAcknowledged(try resizeRequestLocked(viewport)) { [weak self, weak client] result in
                guard case .failure(let error) = result, let self else { return }
                if (error as? PtyError)?.permitsReconnect == true {
                    // Size changes are recoverable from the next snapshot. Let
                    // the existing disconnect path assess pending user input.
                    client?.close()
                    return
                }
                self.lock.lock(); defer { self.lock.unlock() }
                self.failLocked(String(localized: "Terminal resize failed: \(error.localizedDescription)"))
            }
        } catch { failLocked(error.localizedDescription) }
    }

    func close() {
        lock.lock()
        failed = true
        input?.close()
        buffered.removeAll()
        if paused { flowLocked(false) }
        client?.close()
        client = nil
        lock.unlock()
    }

    func freezeForReconnect() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let idleInput = input?.freezeForReconnect() == true
        // A guest shed while attaching has nothing unsettled: no input goes out until the replay is
        // done. Mid-reconnect, that attempt is retried at the terminal's current screen; on the first
        // connect there is no retry (`TerminalSession.connectionLost` waits for a terminal shown once).
        let safe = !failed && !ended && (!attaching || shedding) && inputEnqueues == 0 && idleInput
        failed = true
        buffered.removeAll()
        if paused { flowLocked(false) }
        client?.close()
        client = nil
        return safe
    }
}
