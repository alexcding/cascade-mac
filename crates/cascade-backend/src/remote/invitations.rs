//! Pairing a device by a QR code or an invitation (docs/remote/08-anywhere.md). Either carries a token good
//! for one thing: `/pair/request`, which asks to be let in. The pairing sheet's QR code lets its reader
//! in at once (`pairing::scanned`). An invitation is for someone with another Apple Account: the app puts
//! its token in an iCloud space shared with that one person, it opens a tunnel, and the person at this Mac
//! decides. Only then is the device given a client token of its own. The invitation is used up by that,
//! and the client keeps its id, which is how the app knows which shared space is whose.

use std::{
    collections::HashMap,
    sync::{Mutex, MutexGuard},
    time::{Duration, Instant},
};

use axum::{
    extract::{Extension, State},
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::Notify;

use super::{store, tunnels::Proof};
use crate::{error::ApiError, AppState, Event};

/// How long an invitation can be used.
const STANDS: chrono::Duration = chrono::Duration::days(3);
/// How long one request waits for the person: less than a client waits for any answer. It asks again.
const WAIT: Duration = if cfg!(test) { Duration::from_millis(300) } else { Duration::from_secs(10) };
/// A device not heard from for this long has given up.
const ASKING: Duration = Duration::from_secs(30);

#[derive(Default)]
pub(crate) struct Invitations {
    /// The devices asking now, by invitation. Short lock, never held across an await.
    asking: Mutex<HashMap<String, Asking>>,
    decided: Notify,
}

struct Asking {
    label: String,
    /// Tells the device apart from any other that has the link: the answer is about this one alone.
    asker: String,
    heard: Instant,
    allowed: bool,
}

impl Invitations {
    fn lock(&self) -> MutexGuard<'_, HashMap<String, Asking>> {
        let mut asking = self.asking.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        asking.retain(|_, device| device.heard.elapsed() < ASKING);
        asking
    }
}

#[derive(Serialize)]
pub struct Made {
    pub id: String,
    pub token: String,
    /// Unix seconds.
    pub expires: i64,
}

/// What the QR code says: this Mac's certificate, the ways to it and `token`, good until `expires`.
/// The iPhone app reads it (`PairingLink`).
pub(super) async fn link(state: &AppState, port: u16, name: &str, token: &str, expires: i64) -> anyhow::Result<String> {
    use anyhow::Context;
    let host = store::host(&state.db).await?.context("the listener has no certificate")?;
    let mut query = url::form_urlencoded::Serializer::new(String::new());
    query.append_pair("id", &host.identity.fingerprint()).append_pair("name", name).append_pair("token", token).append_pair("until", &expires.to_string());
    for address in super::addresses(port) {
        query.append_pair("at", &address);
    }
    // A space, as every reader of a URL takes it.
    Ok(format!("cascade-pair://mac?{}", query.finish().replace('+', "%20")))
}

pub async fn make(state: &AppState) -> Result<Made, ApiError> {
    if state.remote.running.lock().await.is_none() {
        return Err(ApiError::conflict("turn on other Macs' access first"));
    }
    let expires = (chrono::Utc::now() + STANDS).timestamp();
    let (id, token) = store::add_invitation(&state.db, expires).await.map_err(ApiError::internal)?;
    super::log(state, "info", "invitation_made", json!({ "client": id }));
    state.publish(Event::RemoteInvitations);
    Ok(Made { id, token, expires })
}

#[derive(Serialize)]
pub struct Invitation {
    pub id: String,
    pub expires: i64,
    /// The name the device asking to be let in gives itself, while it asks.
    pub asking: Option<String>,
    /// Which device that is, for `answer`: another may be asking by the time the person decides.
    pub asker: Option<String>,
}

pub async fn list(state: &AppState) -> Result<Vec<Invitation>, ApiError> {
    let stored = store::invitations(&state.db).await?;
    let asking = state.remote.invitations.lock();
    Ok(stored
        .into_iter()
        .map(|(id, expires)| {
            let device = asking.get(&id).filter(|device| !device.allowed);
            Invitation { asking: device.map(|device| device.label.clone()), asker: device.map(|device| device.asker.clone()), id, expires }
        })
        .collect())
}

/// The person's answer about the device `asker`. Only that one is let in, and only while it asks: a yes
/// is never kept for a later one, nor given to another that took its place. A no ends the invitation.
pub async fn answer(state: &AppState, id: &str, asker: &str, allow: bool) -> Result<(), ApiError> {
    if !allow {
        return cancel(state, id).await;
    }
    match state.remote.invitations.lock().get_mut(id) {
        Some(device) if device.asker == asker => device.allowed = true,
        _ => return Err(ApiError::conflict("That device is no longer asking. Open the invitation on it again.")),
    }
    state.remote.invitations.decided.notify_waiters();
    Ok(())
}

pub async fn cancel(state: &AppState, id: &str) -> Result<(), ApiError> {
    let removed = store::remove_invitation(&state.db, id).await?;
    state.remote.invitations.lock().remove(id);
    state.remote.invitations.decided.notify_waiters();
    if !removed {
        return Err(ApiError::not_found("Not found"));
    }
    super::log(state, "info", "invitation_cancelled", json!({ "client": id }));
    state.publish(Event::RemoteInvitations);
    // Its connection goes once the device has been told no.
    let (state, id) = (state.clone(), id.to_owned());
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let _ = state.remote.revoked.send(id);
    });
    Ok(())
}

#[derive(Deserialize)]
pub(crate) struct Ask {
    #[serde(default)]
    label: String,
    /// Made up by the device, the same each time it asks.
    #[serde(default)]
    asker: String,
    /// The token this device held here before, whose client the new one replaces.
    #[serde(default)]
    replaces: Option<String>,
}

/// `POST /pair/request` `{label}` with an invitation's token → `{token}` once the person allowed
/// it, `202` while they have not answered (the device asks again), `403` once they refused.
pub(crate) async fn ask(State(state): State<AppState>, proof: Option<Extension<Proof>>, headers: HeaderMap, Json(body): Json<Ask>) -> Result<Response, ApiError> {
    let token = headers.get(header::AUTHORIZATION).and_then(|value| value.to_str().ok()).and_then(|value| value.strip_prefix("Bearer "));
    let refused = || ApiError::forbidden("not allowed");
    let token = token.ok_or_else(refused)?;
    let label: String = body.label.chars().filter(|letter| !letter.is_control()).take(64).collect();
    if let Some(token) = super::pairing::scanned(&state, token, &label, body.replaces.as_deref()).await? {
        return Ok(Json(json!({ "token": token })).into_response());
    }
    let id = store::invitation_for(&state.db, token).await?.ok_or_else(refused)?;
    if let Some(Extension(proof)) = proof {
        proof.given();
    }
    let until = tokio::time::Instant::now() + WAIT;
    let label = loop {
        // Listening before looking: an answer in between is heard.
        let decided = state.remote.invitations.decided.notified();
        tokio::pin!(decided);
        decided.as_mut().enable();
        if !store::invited(&state.db, &id).await? {
            return Err(refused());
        }
        let mut new = false;
        let allowed = {
            let mut asking = state.remote.invitations.lock();
            // The device shown to the person stays the one they answer about. Another with the same link
            // waits, and is asked about if the first gives up.
            let device = asking.entry(id.clone()).or_insert_with(|| {
                new = true;
                Asking { label: label.clone(), asker: body.asker.clone(), heard: Instant::now(), allowed: false }
            });
            if device.asker == body.asker {
                device.heard = Instant::now();
                device.allowed.then(|| device.label.clone())
            } else {
                None
            }
        };
        if let Some(label) = allowed {
            break label;
        }
        if new {
            super::log(&state, "info", "invitation_asked", json!({ "client": id, "label": label }));
            state.publish(Event::RemoteInvitations);
        }
        if tokio::time::timeout_at(until, decided).await.is_err() {
            return Ok((StatusCode::ACCEPTED, Json(json!({ "waiting": true }))).into_response());
        }
    };
    let token = store::accept_invitation(&state.db, &id, &label).await.map_err(ApiError::internal)?.ok_or_else(refused)?;
    state.remote.invitations.lock().remove(&id);
    super::log(&state, "info", "client_paired", json!({ "label": label, "client": id, "invited": true }));
    super::pairing::replace(&state, &id, body.replaces.as_deref()).await;
    state.publish(Event::RemoteInvitations);
    state.publish(Event::RemoteClients);
    Ok(Json(json!({ "token": token })).into_response())
}
