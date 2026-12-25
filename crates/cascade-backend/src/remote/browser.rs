//! One demand-driven HEVC frame per round trip. The paired client can name only
//! a session and one of its tabs. Frame bytes never enter the shared event feed.
use std::{collections::HashMap, sync::Mutex, time::Duration};

use super::{listener::Client, store};
use crate::{error::ApiError, AppState, Event};
use axum::{extract::State, http::StatusCode, Extension, Json};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::oneshot;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Request {
    task: String,
    tab: Option<String>,
    width: u16,
    height: u16,
    cursor: Option<String>,
    input: Option<Input>,
    // Presence also opts in to receiving metadata-only replies on static pages.
    #[serde(rename = "lowData", skip_serializing_if = "Option::is_none")]
    low_data: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stream: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    close: Option<bool>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Input {
    x: f64,
    y: f64,
    scroll: Option<f64>,
}

type Answer = Result<Value, ApiError>;

#[derive(Default)]
pub(super) struct Pending(Mutex<HashMap<String, (String, oneshot::Sender<Answer>)>>);

impl Pending {
    pub(super) fn answer(&self, key: &str, ok: bool, data: Value, error: Option<String>) {
        let Some((_, tx)) = self.0.lock().unwrap_or_else(|p| p.into_inner()).remove(key) else {
            return;
        };
        let _ = tx.send(if ok {
            Ok(data)
        } else {
            Err(ApiError::conflict(
                error.unwrap_or_else(|| "Browser unavailable".into()),
            ))
        });
    }

    fn begin(&self, client: &str, key: &str) -> Result<oneshot::Receiver<Answer>, ApiError> {
        let mut pending = self.0.lock().unwrap_or_else(|p| p.into_inner());
        pending.retain(|_, (_, tx)| !tx.is_closed());
        if pending.len() >= 4 || pending.values().any(|(id, _)| id == client) {
            return Err(ApiError::status(
                StatusCode::TOO_MANY_REQUESTS,
                "A browser frame is already in progress.",
            ));
        }
        let (tx, rx) = oneshot::channel();
        pending.insert(key.to_owned(), (client.to_owned(), tx));
        Ok(rx)
    }
}

pub(super) async fn frame(
    State(state): State<AppState>,
    Extension(Client(client)): Extension<Client>,
    Json(request): Json<Request>,
) -> Result<Json<Value>, ApiError> {
    if !(64..=2048).contains(&request.width)
        || !(64..=2048).contains(&request.height)
        || request.task.len() > 256
        || request.stream.as_ref().is_some_and(|id| uuid::Uuid::parse_str(id).is_err())
        || (request.close == Some(true)
            && (request.stream.is_none() || request.input.is_some() || request.cursor.is_some()))
        || request.tab.as_ref().is_some_and(|id| id.len() > 256)
        || request.cursor.as_ref().is_some_and(|id| id.len() > 64)
        || request.input.as_ref().is_some_and(|i| {
            request.cursor.is_none()
                || request.tab.is_none()
                || !(0.0..1.0).contains(&i.x)
                || !(0.0..1.0).contains(&i.y)
                || i.scroll.is_some_and(|d| d.abs() > 2.0)
        })
    {
        return Err(ApiError::bad_request("Invalid browser viewport or input."));
    }
    if state.db.task(&request.task).await?.is_none() {
        return Err(ApiError::not_found("No such session"));
    }
    let key = format!("browser-{}", uuid::Uuid::new_v4());
    let reply = state.remote.browser.begin(&client, &key)?;
    let mut args = json!(request);
    args["viewer"] = json!(client);
    state.publish(Event::RemoteCommand {
        key,
        op: "browser-frame".into(),
        task: Some(request.task),
        project: None,
        args,
    });
    let response = tokio::time::timeout(Duration::from_secs(6), reply)
        .await
        .ok()
        .and_then(Result::ok)
        .ok_or_else(|| {
            ApiError::status(
                StatusCode::GATEWAY_TIMEOUT,
                "The Mac did not return a browser frame.",
            )
        })??;
    if !store::client_exists(&state.db, &client).await? {
        return Err(ApiError::status(
            StatusCode::UNAUTHORIZED,
            "Access revoked.",
        ));
    }
    Ok(Json(response))
}
