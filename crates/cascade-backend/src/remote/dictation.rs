//! One ordered exchange per microphone chunk. Audio and hypotheses travel only
//! between the paired request and its native recognizer, never on the event bus.
use axum::{http::StatusCode, Json};
use serde_json::{json, Value};
use std::{sync::OnceLock, time::Duration};
use tokio::sync::oneshot;

use crate::error::ApiError;

type Reply = oneshot::Sender<Result<String, String>>;
pub(crate) type Recognize = dyn Fn(&str, &[u8], Reply) + Send + Sync;
pub(crate) type Service = OnceLock<Box<Recognize>>;

pub(super) async fn exchange(
    service: &Service, client: &str, body: &[u8],
) -> Result<Json<Value>, ApiError> {
    let unavailable = || ApiError::status(StatusCode::SERVICE_UNAVAILABLE,
        "Dictation needs the Cascade Mac app with its embedded backend.");
    let recognize = service.get().ok_or_else(unavailable)?;
    let (send, receive) = oneshot::channel();
    recognize(client, body, send);
    match tokio::time::timeout(Duration::from_secs(65), receive).await {
        Ok(Ok(Ok(text))) => Ok(Json(json!({ "text": text }))),
        Ok(Ok(Err(message))) => Err(ApiError::bad_request(message)),
        Ok(Err(_)) => Err(unavailable()),
        Err(_) => Err(ApiError::status(StatusCode::GATEWAY_TIMEOUT,
            "Transcription timed out on the Mac.")),
    }
}
