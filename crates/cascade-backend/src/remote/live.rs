//! A viewer's line for moving pictures, a phone's or, for a simulator, another Mac's (`routes::open_peer_live`): `GET /api/session-live?task=…&show=tabs|simulator` with
//! `Upgrade: cascade-live`. Once upgraded, both ends send records, each a `u32` little-endian length and
//! its bytes; a record of JSON starts with `{`.
//!
//! - `tabs`: the session's panel as the app draws it, pushed (`browser::push`).
//! - `simulator`: the device its worktree has attached, and nothing around it: the stream the Mac's own
//!   Simulator tab shows, as the device's encoder made it, and the phone's touches (`device::frames::relay`).
//!   The phone says of each frame that it was shown, and is sent no more while it is behind (`flow.rs`).
//!   The phone names the session, never a device. The line ends when another is attached.
//!
//! A phone too new for its Mac finds no such route, and one whose session has no device is told `409`: it
//! asks for the panel's pictures as it always did (`browser::frame`).

use std::sync::Arc;

use axum::{
    extract::{Query, Request, State},
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    Extension,
};
use futures_util::{SinkExt, StreamExt};
use hyper_util::rt::TokioIo;
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_util::{
    bytes::Bytes,
    codec::{FramedRead, FramedWrite, LengthDelimitedCodec},
};

use super::{browser, listener::{revoked, Client}, store};
use crate::{
    device::{frames::{self, Pace, Told}, manager::{DeviceEvent, DeviceManager}, service::normalize_owner},
    error::ApiError,
    AppState,
};

pub(super) const UPGRADE: &str = "cascade-live";
pub(super) const PATH: &str = "/api/session-live";
/// Lines open at once, over every device.
pub(super) const LINES: usize = 4;
/// What a phone sends is short.
const WORD: usize = 4 * 1024;
const PICTURE: usize = 8 * 1024 * 1024;

#[derive(serde::Deserialize)]
pub(super) struct Asked {
    task: String,
    show: Show,
}

#[derive(Clone, Copy, PartialEq, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
enum Show {
    Tabs,
    Simulator,
}

fn records(most: usize) -> LengthDelimitedCodec {
    LengthDelimitedCodec::builder().little_endian().max_frame_length(most).new_codec()
}

/// The session's device: whose it is, and which.
async fn attached(state: &AppState, worktree: &str) -> Option<(DeviceManager, String, String)> {
    let manager = state.device.supported()?.clone();
    let owner = normalize_owner(worktree);
    let udid = manager.owner_state(&owner).await.attached_device_udid?;
    Some((manager, owner, udid))
}

pub(super) async fn open(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Query(asked): Query<Asked>, mut request: Request) -> Response {
    if request.headers().get(header::UPGRADE).and_then(|value| value.to_str().ok()) != Some(UPGRADE) {
        return ApiError::status(StatusCode::UPGRADE_REQUIRED, "upgrade to cascade-live").into_response();
    }
    // Heard from before the client is looked up again, so a revocation in between is not missed.
    let revocations = state.remote.revocations();
    let turned_off = state.remote.turned_off();
    let Some(upgrade) = request.extensions_mut().remove::<hyper::upgrade::OnUpgrade>() else {
        return ApiError::bad_request("cannot upgrade this connection").into_response();
    };
    let session = match state.db.task(&asked.task).await {
        Ok(Some(session)) => session,
        Ok(None) => return ApiError::not_found("No such session").into_response(),
        Err(error) => return ApiError::from(error).into_response(),
    };
    let device = match asked.show {
        Show::Tabs => None,
        Show::Simulator => match attached(&state, &session.worktree).await {
            Some(device) => Some(device),
            None => return ApiError::conflict("No simulator is open in this session.").into_response(),
        },
    };
    let Ok(slot) = state.remote.lines.clone().try_acquire_owned() else {
        return ApiError::status(StatusCode::SERVICE_UNAVAILABLE, "too many devices are watching").into_response();
    };
    match store::client_exists(&state.db, &id).await {
        Ok(true) => {}
        Ok(false) => return ApiError::status(StatusCode::UNAUTHORIZED, "unauthorized").into_response(),
        Err(error) => return ApiError::from(error).into_response(),
    }
    let revocation = revoked(state.db.clone(), id.clone(), revocations);
    tokio::spawn(async move {
        let _slot = slot;
        let Ok(upgraded) = upgrade.await else { return };
        let ended = async { tokio::select! { () = revocation => {} () = turned_off => {} } };
        serve(state, &id, &session.id, device, TokioIo::new(upgraded), ended).await;
    });
    Response::builder()
        .status(StatusCode::SWITCHING_PROTOCOLS)
        .header(header::CONNECTION, "upgrade")
        .header(header::UPGRADE, UPGRADE)
        .body(axum::body::Body::empty())
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn serve(state: AppState, client: &str, task: &str, device: Option<(DeviceManager, String, String)>, line: impl AsyncRead + AsyncWrite, ended: impl std::future::Future<Output = ()>) {
    let (read, write) = tokio::io::split(line);
    let out = FramedWrite::new(write, records(PICTURE));
    let ended = std::pin::pin!(ended);
    // Ends with the line, or as `ended` says; what each does as it ends is done either way.
    let heard = FramedRead::new(read, records(WORD)).take_while(|word| std::future::ready(word.is_ok())).filter_map(|word| std::future::ready(word.ok())).take_until(ended);
    match device {
        None => {
            let out = out.with(|told: Value| std::future::ready(Ok::<_, std::io::Error>(Bytes::from(told.to_string()))));
            let heard = heard.map(|word| serde_json::from_slice(&word).unwrap_or(Value::Null));
            browser::push(&state, client, task, Box::pin(out), Box::pin(heard)).await;
        }
        Some((manager, owner, udid)) => {
            // The record is the envelope behind its length, which is what goes on the line.
            let out = out.with(|told: Told| std::future::ready(Ok::<_, std::io::Error>(match told {
                Told::Text(text) => Bytes::from(text),
                Told::Envelope(record) => Bytes::copy_from_slice(frames::envelope(&record)),
            })));
            let mut events = manager.subscribe();
            let (watched, devices) = (udid.clone(), manager.clone());
            let replaced = async move {
                // Asked once it is listened to, and again when some of what was told is lost: it may have been this.
                let mut unsure = true;
                loop {
                    if std::mem::take(&mut unsure) && devices.owner_state(&owner).await.attached_device_udid.as_deref() != Some(&watched) { return }
                    match events.recv().await {
                        Ok(DeviceEvent::State { owner: whose, state }) if whose == owner && state.attached_device_udid.as_deref() != Some(&watched) => return,
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => unsure = true,
                        _ => {}
                    }
                }
            };
            let pace = Arc::new(Pace::default());
            let shown = pace.clone();
            let heard = heard.take_until(Box::pin(replaced)).filter_map(move |word| {
                let shown = serde_json::from_slice::<Value>(&word).is_ok_and(|word| !word["shown"].is_null()).then(|| shown.shown()).is_some();
                std::future::ready((!shown).then(|| String::from_utf8_lossy(&word).into_owned()))
            });
            frames::relay(state, manager, udid, Box::pin(out), Box::pin(heard), Some(pace)).await;
        }
    }
}
