import Foundation

enum PtyError: LocalizedError, Sendable {
    case connection(String), socket(Int32), protocolMismatch(UInt32), timeout, closed, overflow, inputBusy
    var permitsReconnect: Bool {
        switch self {
        case .closed, .timeout: true
        case .socket(let code): [ENOENT, ECONNREFUSED, ECONNRESET, ENOTCONN, EPIPE].contains(code)
        default: false
        }
    }
    var errorDescription: String? {
        switch self {
        case .connection(let text): text
        case .socket(let code): String(cString: strerror(code))
        case .protocolMismatch(let version): String(localized: "Terminal daemon protocol \(Int(version)) is incompatible; expected 2.")
        case .timeout: String(localized: "The terminal daemon did not respond.")
        case .closed: String(localized: "The terminal daemon connection closed.")
        case .inputBusy: String(localized: "Another device was sending input. Some keystrokes were skipped. Check the terminal before continuing.")
        case .overflow: String(localized: "The terminal connection exceeded its bounded buffer.")
        }
    }
}

struct PtyInfo: Codable, Sendable, Identifiable {
    let id: String
    let cwd: String
    let title: String
    let paired: Bool
    let pairKey: String
    let hasContext: Bool
    let pid: UInt32
    let created: UInt64
}

struct PtyHello: Decodable, Sendable {
    let `protocol`: UInt32
    let pid: Int32
    let dataEncoding: String?
    let acknowledgedInput: Bool?
    var snapshotRevision: String? = nil
    var startupCommand: Bool? = nil

    func validateStartupCommand() throws {
        guard startupCommand == true else {
            throw PtyError.connection(String(localized: "This PTY helper cannot start the agent in its shell. Save your work, quit Cascade explicitly, rebuild the helper, and reopen. Existing shells have been preserved."))
        }
    }

    func validateSnapshots() throws {
        guard snapshotRevision == PtySnapshot.revision else {
            throw PtyError.connection(String(localized: "This PTY helper cannot provide compatible terminal snapshots. Save your work, quit Cascade explicitly, rebuild the helper, and reopen. Existing shells have been preserved."))
        }
    }

    func validateInputAcknowledgements() throws {
        guard acknowledgedInput == true else {
            throw PtyError.connection(String(localized: "This PTY helper cannot acknowledge input failures. Save your work, quit Cascade explicitly, rebuild the helper, and reopen. Existing shells have been preserved."))
        }
    }

    func validateByteTransport() throws {
        guard dataEncoding == "base64" else {
            throw PtyError.connection(String(localized: "This PTY helper cannot preserve terminal bytes. Quit Cascade explicitly after saving your work, rebuild the helper, and reopen. Existing shells have been preserved."))
        }
    }
}

struct PtyEvent: Decodable, Sendable {
    let ev: String
    let id: String
    let bytes: Data?
    let seq: UInt64?
    let exitCode: Int?
    let signal: Int?
    var message: String? = nil
    var stateSeq: UInt64? = nil
    var cols: UInt16? = nil
    var rows: UInt16? = nil
    var geometry: PtyGeometry? = nil
}

/// The same defaults Rune draws, in foreground, background, cursor and ANSI order.
struct PtyTheme: Encodable, Equatable, Sendable {
    let dark: Bool
    let colors: [UInt32]

    init(_ palette: TerminalColors) {
        colors = palette.rgb
        // Either appearance picker accepts any theme. Report the actual
        // background's luma so the scheme agrees with the OSC 11 reply.
        let background = colors[1]
        let r = background >> 16, g = (background >> 8) & 255, b = background & 255
        dark = 299 * r + 587 * g + 114 * b < 128_000
    }
}

struct PtyRequest: Encodable, Sendable {
    struct Options: Encodable, Sendable {
        var cwd: String
        var shell: String?
        var paired = false
        var pairKey: String
        var geometry: PtyGeometry? = nil
        var startupCommand: String? = nil
        var theme: PtyTheme? = nil
    }
    var id: UInt64?
    var op: String
    var term: String?
    var data: String?
    var agentPgid: Int32?
    /// Written only while this group is in the foreground, and holding nothing for a Return, as `agentPgid` does.
    var foregroundPgid: Int32?
    enum LinePart: String, Encodable, Sendable { case paste, `return` }
    var linePart: LinePart?
    var bytes: Data?
    var dataEncoding: String?
    var eventScope: String?
    var cols: UInt16?
    var rows: UInt16?
    var pause: Bool?
    var opts: Options?
    var theme: PtyTheme?
    var snapshotRevision: String?
    var token: UInt64?
    var offset: Int?
    var geometry: PtyGeometry?
}

// Stream framing is independent of socket reads. Decode only complete UTF-8 JSON
// lines; raw reads can split both escape sequences and multibyte characters.
struct PtyFramer {
    private var pending = Data()
    var limit = 2 * 1024 * 1024

    mutating func append(_ data: Data) throws -> [Data] {
        var frames: [Data] = []
        for byte in data {
            if byte == 10 {
                if !pending.isEmpty { frames.append(pending) }
                pending.removeAll(keepingCapacity: true)
            } else {
                guard pending.count < limit else { throw PtyError.overflow }
                pending.append(byte)
            }
        }
        return frames
    }
}
