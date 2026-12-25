import Foundation
import GhosttyTerminal

// Output travels from the socket straight to this bounded pipeline, never through
// observable app state. Ghostty parses on its own serial queue; the drain fence is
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
    private var latestViewport: InMemoryTerminalViewport?
    private var ownsGeometryResponses = false
    private var ownsAppearanceResponses = false
    /// Another Mac's terminal (`TerminalSession.remote`): its size is that Mac's, so this pipe never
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
    private var latestAppearance: PtyAppearance?
    private let busy: @Sendable () -> Void
    private let error: @Sendable (String) -> Void
    private let exited: @Sendable (Int) -> Void
    private(set) var memory: InMemoryTerminalSession!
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
        memory = InMemoryTerminalSession(write: { [weak self] in self?.write($0) }, resize: { [weak self] in
            self?.resize($0)
        }, appearance: { [weak self] in self?.appearanceChanged($0) }, suppressesPixelOnlyResizes: false)
    }

    func bind(client: PtydClient, id: String, geometryOwned: Bool = false, appearanceOwned: Bool = false, guest: Bool = false) {
        lock.lock()
        self.client = client; termID = id
        self.guest = guest
        ownsGeometryResponses = geometryOwned
        ownsAppearanceResponses = appearanceOwned
        input?.close()
        input = TerminalInputQueue(send: { data in
            let _: Bool? = try await client.request(.init(op: "write", term: id, bytes: data))
        }, onBusy: busy, onError: { [weak self] message in
            guard let self else { return }
            self.lock.lock(); self.failLocked(message); self.lock.unlock()
        })
        lock.unlock()
    }

    @MainActor
    func prepareAppearance() throws -> PtyAppearance {
        guard memory.enableAppearanceCallbacks(), let appearance = lock.withLock({ latestAppearance }) else {
            throw PtyError.connection(String(localized: "The native terminal could not provide its configured colors."))
        }
        try appearance.validate()
        return appearance
    }

    private func appearanceChanged(_ values: [UInt32]) {
        let appearance = PtyAppearance(values: values)
        lock.lock(); defer { lock.unlock() }
        guard !failed, latestAppearance != appearance else { return }
        do { try appearance.validate() }
        catch { failLocked(error.localizedDescription); return }
        latestAppearance = appearance
        guard ownsAppearanceResponses, !guest, let client, let termID else { return }
        client.sendAcknowledged(.init(op: "appearance", term: termID, appearance: appearance)) { [weak self] result in
            guard case .failure(let error) = result, let self else { return }
            self.lock.lock(); self.failLocked(error.localizedDescription); self.lock.unlock()
        }
    }

    func synchronizeAppearance() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); defer { lock.unlock() }
            guard !failed, ownsAppearanceResponses, let client, let termID, let latestAppearance else {
                continuation.resume(throwing: PtyError.closed); return
            }
            client.sendAcknowledged(.init(op: "appearance", term: termID, appearance: latestAppearance)) { result in
                continuation.resume(with: result.map { _ in () })
            }
        }
    }

    func measuredGeometry() async throws -> PtyGeometry {
        for _ in 0..<100 {
            let (failed, viewport) = lock.withLock { (self.failed, latestViewport) }
            guard !failed else { throw PtyError.closed }
            if let viewport, viewport.cellWidthPixels > 0, viewport.cellHeightPixels > 0 {
                let geometry = PtyGeometry(viewport)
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
        }
        if attaching {
            buffered.append(event)
        }
        else { scheduleLocked(event) }
    }

    @MainActor
    func attach(_ snapshot: PtySnapshot, daemonOwnsStateResponses: Bool = false, daemonOwnsIdentityResponses: Bool = false, daemonOwnsGeometryResponses: Bool = false, daemonOwnsAppearanceResponses: Bool = false, onReady: @escaping @Sendable () -> Void) async throws {
        try snapshot.header.validate()
        guard daemonOwnsGeometryResponses == (snapshot.header.geometry != nil),
              !daemonOwnsGeometryResponses || daemonOwnsIdentityResponses else {
            throw PtyError.connection(String(localized: "The terminal snapshot geometry does not match its response owner."))
        }
        guard daemonOwnsAppearanceResponses == (snapshot.header.appearance != nil) else {
            throw PtyError.connection(String(localized: "The terminal snapshot appearance does not match its response owner."))
        }
        guard snapshot.bytes.count == snapshot.header.size else {
            throw PtyError.connection(String(localized: "The terminal snapshot is incomplete."))
        }
        guard memory.restoreSnapshot(snapshot.bytes) else {
            throw PtyError.connection(String(localized: "The terminal snapshot could not be imported; the shell is still running."))
        }
        if daemonOwnsGeometryResponses {
            guard memory.enableHostGeometryResponses() else {
                throw PtyError.connection(String(localized: "Terminal geometry response ownership could not be configured."))
            }
        } else if daemonOwnsIdentityResponses {
            guard memory.enableHostIdentityResponses() else {
                throw PtyError.connection(String(localized: "Terminal identity response ownership could not be configured."))
            }
        } else if daemonOwnsStateResponses, !memory.enableHostStateResponses() {
            throw PtyError.connection(String(localized: "Terminal state response ownership could not be configured."))
        }
        if let appearance = snapshot.header.appearance {
            let ownColors = lock.withLock { guest }
            guard ownColors || memory.applyHostAppearance(appearance.values), memory.enableHostAppearanceResponses() else {
                throw PtyError.connection(String(localized: "Terminal color response ownership could not be configured."))
            }
        }
        let memory = memory!
        // Metadata uses Ghostty's bounded app mailbox. Keep draining it while
        // the worker publishes, including when an occluded surface has no ticks.
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                _ = memory.flushSnapshotMetadataCallbacks()
                do { try await Task.sleep(for: .milliseconds(10)) }
                catch { return }
            }
        }
        let published = await Task.detached(operation: { memory.publishSnapshotMetadata() }).value
        ticker.cancel()
        guard published,
              memory.flushSnapshotMetadataCallbacks() else {
            throw PtyError.connection(String(localized: "The restored terminal metadata could not be published."))
        }
        try Task.checkCancellation()
        finishSnapshotAttachment(snapshot.header, onReady: onReady)
    }

    private func finishSnapshotAttachment(_ header: PtySnapshot.Header, onReady: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return }
        lastSequence = header.seq
        lastStateSequence = header.stateSeq
        // Import does not replay historical side effects. Live protocol replies
        // must be delivered while the UI still gates user interaction.
        replaying = false
        for event in buffered {
            if (event.ev == "data" || event.ev == "resize" || event.ev == "appearance"), let state = event.stateSeq, state <= header.stateSeq {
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

    func attach(_ attachment: PtyAttachment, onReady: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return }
        do { try attachment.validateReplay() }
        catch { failLocked(error.localizedDescription); return }
        lastSequence = attachment.seq
        let replay = attachment.bytes
        queuedBytes += replay.count
        peakQueuedBytes = max(peakQueuedBytes, queuedBytes)
        guard queuedBytes <= 8 * 1024 * 1024 else { failLocked(String(localized: "Terminal attachment exceeded its buffer limit.")); return }
        if queuedBytes > 1024 * 1024 && !paused && !guest { flowLocked(true) }
        outputQueue.async { [self] in
            memory.receive(replay)
            memory.waitForPendingOutput()
            lock.lock()
            guard !failed else { lock.unlock(); return }
            replaying = false
            consumedLocked(replay.count, event: false)
            lock.unlock()
            onReady()
        }
        for event in buffered {
            if event.ev == "data", (event.seq ?? 0) <= attachment.seq {
                consumedLocked(event.bytes?.count ?? 0)
            } else { scheduleLocked(event) }
        }
        buffered.removeAll()
        attaching = false
    }

    private func scheduleLocked(_ event: PtyEvent) {
        guard !failed else { return }
        if let state = lastStateSequence, event.ev == "data" || event.ev == "resize" || event.ev == "appearance" {
            guard let next = event.stateSeq, let sequence = event.seq else {
                failLocked(String(localized: "The terminal daemon omitted ordered state metadata.")); return
            }
            guard next > state else { consumedLocked(event.bytes?.count ?? 0); return }
            guard state < UInt64.max, next == state + 1 else {
                failLocked(String(localized: "Terminal state sequence gap; reattachment required.")); return
            }
            if event.ev == "appearance" {
                guard ownsAppearanceResponses, sequence == lastSequence, let appearance = event.appearance else {
                    failLocked(String(localized: "The terminal returned an invalid ordered appearance change.")); return
                }
                do { try appearance.validate() } catch { failLocked(error.localizedDescription); return }
                lastStateSequence = next
                let ownColors = guest
                outputQueue.async { [self] in
                    lock.lock(); let active = !failed; lock.unlock()
                    guard active else { return }
                    let applied = ownColors || memory.applyHostAppearance(appearance.values)
                    lock.lock(); defer { lock.unlock() }
                    if !applied { failLocked(String(localized: "The terminal could not apply its ordered color change.")) }
                    consumedLocked(0)
                }
                return
            }
            if event.ev == "resize" {
                guard sequence == lastSequence, let cols = event.cols, let rows = event.rows,
                      cols > 0, rows > 0, cols <= 4096, rows <= 4096,
                      UInt32(cols) * UInt32(rows) <= 1024 * 1024 else {
                    failLocked(String(localized: "The terminal daemon returned an invalid ordered resize.")); return
                }
                lastStateSequence = next
                guard ownsGeometryResponses == (event.geometry != nil) else {
                    failLocked(String(localized: "The terminal daemon changed geometry response ownership during a resize.")); return
                }
                if let geometry = event.geometry {
                    do { try geometry.validate() }
                    catch { failLocked(error.localizedDescription); return }
                    guard geometry.cols == cols, geometry.rows == rows else {
                        failLocked(String(localized: "The terminal daemon returned inconsistent resize geometry.")); return
                    }
                }
                outputQueue.async { [self] in
                    lock.lock(); let active = !failed; lock.unlock()
                    guard active else { return }
                    let applied: Bool
                    if let geometry = event.geometry {
                        applied = memory.applyHostGeometry(columns: cols, rows: rows,
                            cellWidthPixels: geometry.cellWidthPixels, cellHeightPixels: geometry.cellHeightPixels)
                    } else { applied = memory.applyHostGridSize(columns: cols, rows: rows) }
                    if !applied {
                        lock.lock(); failLocked(String(localized: "The terminal could not apply its ordered grid change.")); lock.unlock()
                    }
                    lock.lock(); consumedLocked(0); lock.unlock()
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
                memory.receive(bytes)
                memory.waitForPendingOutput()
                lock.lock(); consumedLocked(bytes.count); lock.unlock()
            }
        } else if event.ev == "exit" {
            ended = true
            outputQueue.async { [self] in
                memory.waitForPendingOutput()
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

    private func write(_ data: Data) {
        lock.lock()
        // The drain fence keeps replies to historical terminal queries from being
        // injected into the live shell after the replay has supposedly finished.
        guard !replaying, !failed, !ended, termID != nil else { lock.unlock(); return }
        let input = input
        inputEnqueues += 1
        var told: (@Sendable () -> Void)?
        if let typingWatch, !typed, !Self.isReport(data) { typed = true; told = typingWatch }
        lock.unlock()
        told?()
        input?.enqueue(data)
        lock.lock(); inputEnqueues -= 1; lock.unlock()
    }

    private func resizeRequestLocked(_ viewport: InMemoryTerminalViewport) throws -> PtyRequest {
        var request = PtyRequest(op: "resize", term: termID, cols: viewport.columns, rows: viewport.rows)
        if ownsGeometryResponses {
            let geometry = PtyGeometry(viewport)
            try geometry.validate()
            request.geometry = geometry
        }
        return request
    }

    private func resize(_ viewport: InMemoryTerminalViewport) {
        guard viewport.columns > 0, viewport.rows > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let previous = latestViewport
        latestViewport = viewport
        guard !failed, !guest, termID != nil, let client else { return }
        if let previous {
            let unchanged = ownsGeometryResponses ? PtyGeometry(previous) == PtyGeometry(viewport)
                : previous.columns == viewport.columns && previous.rows == viewport.rows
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
