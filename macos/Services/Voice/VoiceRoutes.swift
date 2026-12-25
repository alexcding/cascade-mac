/// Voice control's and `cascade-control`'s routes, kept with the feature rather than in
/// `Routes.swift`; `crates/cascade-backend/src/voice/mod.rs` asserts each is served.
extension Routes {
    static let CONTROL = "/api/control"
    static let CONTROL_RESULT = "/api/control/result"
    static let VOICE_CALL = "/api/voice/call"
    static let VOICE_TRANSCRIBE = "/api/voice/transcribe"
    static let VOICE_START = "/api/voice/start"
    static let VOICE_STOP = "/api/voice/stop"
    static let VOICE_INTENT = "/api/voice/intent"
}
