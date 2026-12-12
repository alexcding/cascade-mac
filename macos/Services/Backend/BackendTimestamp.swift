import Foundation

/// A stamp the backend wrote: to the millisecond, or a stamp without them.
func backendTimestamp(_ value: String) -> Date? {
    BackendStamp.precise.date(from: value) ?? BackendStamp.plain.date(from: value)
}

/// Shared by every caller, on any thread: `ISO8601DateFormatter` is thread-safe.
private enum BackendStamp {
    nonisolated(unsafe) static let precise: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) static let plain = ISO8601DateFormatter()
}
