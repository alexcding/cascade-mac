//! Voice control and `cascade-control`, together and apart from the rest of the backend: the app
//! works its own interface from what a person says (`intent`, a conversation with GPT-6.3 Astra
//! through Codex) and from a local program (`control`, relayed to the app as a `control` event).
//! The rest of the crate knows this module by three things only: `mod voice`, the `voice` field of
//! `AppState` (`Voice::new`), and `routes()` merged into the router. The app's side is in `macos/Services/Voice`,
//! `macos/Components/Voice` and `macos/App/Voice`, and its route constants in `VoiceRoutes.swift`.

mod control;
mod intent;

use axum::{routing::post, Router};

use crate::AppState;

/// What voice control and `cascade-control` keep while the app runs.
pub struct Voice {
    listening: intent::Listening,
    call: intent::call::Calls,
    control: control::Control,
}

impl Voice {
    /// With `cascade-control`'s key for this launch written in the data folder (`control.rs`).
    pub fn new(data_dir: &std::path::Path) -> Self {
        Self {
            listening: intent::Listening::default(),
            call: intent::call::Calls::default(),
            control: control::Control::new(data_dir),
        }
    }
}

/// Whether a request comes from a web page: a browser marks every request a page makes (`Origin`
/// on a POST, `Sec-Fetch-*` on any), and the app's own requests and `cascade-control`'s carry
/// neither. Voice control and `cascade-control` work the app and spend the person's plan, so no page
/// reaches them, one served from localhost included, which the backend's general check lets by.
pub(crate) fn from_a_page(headers: &axum::http::HeaderMap) -> bool {
    headers.contains_key("origin") || headers.contains_key("sec-fetch-site") || headers.contains_key("sec-fetch-mode")
}

/// The routes, merged into the backend's router.
pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/control", post(control::request))
        .route("/api/control/result", post(control::result))
        .route("/api/voice/call", post(intent::call::handle))
        .route("/api/voice/start", post(intent::start))
        .route("/api/voice/stop", post(intent::stop))
        .route("/api/voice/tasks/stop", post(intent::stop_tasks))
        .route("/api/voice/transcribe", post(intent::transcribe))
        .route("/api/voice/intent", post(intent::intent))
}

#[cfg(test)]
mod route_contract {
    /// Every path the app's voice route constants name is one served here, as the crate's own
    /// `route_contract` asserts for `Routes.swift`.
    #[test]
    fn every_voice_route_the_app_names_is_served() {
        let served: Vec<&str> = include_str!("mod.rs")
            .split(".route(\"")
            .skip(1)
            .filter_map(|part| part.split('"').next())
            .collect();
        let named: Vec<&str> = include_str!("../../../../macos/Services/Voice/VoiceRoutes.swift")
            .split("= \"")
            .skip(1)
            .filter_map(|part| part.split('"').next())
            .filter(|path| path.starts_with("/api/"))
            .collect();
        assert!(named.len() >= 5, "parsed too few voice routes: {named:?}");
        let missing: Vec<_> = named.iter().filter(|path| !served.contains(path)).collect();
        assert!(missing.is_empty(), "the app names voice routes not served: {missing:?}");
    }
}
