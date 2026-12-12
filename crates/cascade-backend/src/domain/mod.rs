//! The backend's own types: what crosses a module boundary instead of `serde_json::Value`, with
//! serde names that are the JSON the app already reads, and the one format its stamps are written
//! in (`now`). Nothing here touches a process, a file or a database.

mod fault;
mod project;
mod session;
mod snapshot;

pub use fault::Fault;
pub use project::Project;
pub use session::{folder, Session};
pub use snapshot::PrSnapshot;

/// Now, as the backend's stamps are written: RFC 3339 in UTC, to the millisecond, as
/// JavaScript's `toISOString` writes it.
pub fn now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}
