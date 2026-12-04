//! `POST /api/device/rpc {method, params}`: Synara's device RPC (`wsDeviceHandlers.ts`), for the
//! Simulator tab, which is Synara's own `DevicePanel` in a page. The app forwards the page's
//! `device.*` requests here as they are; the answer is Synara's result for the method.
//!
//! Synara keys a pane by thread, Cascade by owner (the session's worktree): a `threadId` in is the
//! owner, and the owner of a state out is its `threadId`. Each handler's doc in `routes.rs` names
//! the method it answers. The methods are the ones the panel
//! calls; the agent reaches the rest through its own tools (`tools.rs`).

use axum::{extract::State, http::HeaderMap, Json};
use serde::Deserialize;
use serde_json::{Map, Value};

use super::{
    backend::DeviceScreenshotOptions,
    routes::{self, ApiResult},
};
use crate::{error::ApiError, AppState};

#[derive(Deserialize)]
pub struct RpcBody {
    method: String,
    #[serde(default)]
    params: Value,
}

/// The params, with `threadId` renamed `owner` for the routes that take one.
fn as_owner(params: Value) -> Value {
    let mut object = match params {
        Value::Object(object) => object,
        _ => Map::new(),
    };
    if let Some(thread) = object.remove("threadId") {
        object.insert("owner".into(), thread);
    }
    Value::Object(object)
}

/// A result in Synara's spelling: an owner is a `threadId`, and what Cascade booted Synara calls
/// its own (`bootSource: "synara"`, `synaraBooted`). The app spells the states it pushes the same
/// way (`DevicePageModel`).
pub fn synara(value: Value) -> Value {
    match value {
        Value::Object(object) => Value::Object(
            object
                .into_iter()
                .map(|(key, value)| {
                    let key = match key.as_str() {
                        "owner" => "threadId".to_owned(),
                        "cascadeBooted" => "synaraBooted".to_owned(),
                        _ => key,
                    };
                    let value = if key == "bootSource" && value == "cascade" { Value::from("synara") } else { synara(value) };
                    (key, value)
                })
                .collect(),
        ),
        Value::Array(items) => Value::Array(items.into_iter().map(synara).collect()),
        other => other,
    }
}

fn body<T: for<'de> Deserialize<'de>>(params: Value) -> Result<Json<T>, ApiError> {
    serde_json::from_value(params).map(Json).map_err(|error| ApiError::bad_request(error.to_string()))
}

#[derive(Deserialize)]
struct UdidParams {
    udid: String,
}

#[derive(Deserialize)]
struct ScreenshotParams {
    udid: String,
    #[serde(default)]
    save: bool,
}

fn manager(state: &AppState) -> Result<super::manager::DeviceManager, ApiError> {
    state.device.supported().cloned().ok_or_else(|| ApiError::bad_request(routes::UNSUPPORTED_MESSAGE))
}

fn failed(error: impl std::fmt::Display) -> ApiError {
    ApiError::bad_request(error.to_string())
}

fn to_value(value: &impl serde::Serialize) -> Result<Value, ApiError> {
    serde_json::to_value(value).map_err(ApiError::internal)
}

pub async fn rpc(State(state): State<AppState>, headers: HeaderMap, Json(request): Json<RpcBody>) -> ApiResult {
    // As the chat's and the files' routes do: a web page that rebinds its name to the loopback
    // address must not drive a device or read its screen.
    if crate::local::foreign_origin(&headers) {
        return Err(ApiError::forbidden("forbidden"));
    }
    let params = request.params;
    let method = request.method;
    let result = match method.as_str() {
        "device.getThreadState" => routes::owner_state(State(state), body(as_owner(params))?).await?.0,
        "device.attach" => routes::attach(State(state), body(as_owner(params))?).await?.0,
        "device.detach" => routes::detach(State(state), body(as_owner(params))?).await?.0,
        "device.list" => {
            let bytes = serde_json::to_vec(&params).map_err(ApiError::internal)?;
            routes::list(State(state), bytes.into()).await?.0
        }
        "device.boot" => routes::boot(State(state), body(params)?).await?.0,
        // Synara's void results are null.
        "device.shutdown" => {
            let _ = routes::shutdown(State(state), body(params)?).await?;
            Value::Null
        }
        "device.tap" => {
            let _ = routes::tap(State(state), body(params)?).await?;
            Value::Null
        }
        "device.swipe" => {
            let _ = routes::swipe(State(state), body(params)?).await?;
            Value::Null
        }
        "device.typeText" => {
            let _ = routes::type_text(State(state), body(params)?).await?;
            Value::Null
        }
        "device.keyEvent" => {
            let _ = routes::key(State(state), body(params)?).await?;
            Value::Null
        }
        "device.pressButton" => {
            let _ = routes::button(State(state), body(params)?).await?;
            Value::Null
        }
        "device.screenshot" => {
            let Json(params) = body::<ScreenshotParams>(params)?;
            let udid = routes::udid(&params.udid)?;
            let options = DeviceScreenshotOptions { save: params.save, ..Default::default() };
            to_value(&manager(&state)?.screenshot(&udid, options).await.map_err(failed)?.result)?
        }
        "device.describeUi" => {
            let Json(params) = body::<UdidParams>(params)?;
            let udid = routes::udid(&params.udid)?;
            to_value(&manager(&state)?.describe_ui(&udid).await.map_err(failed)?)?
        }
        "device.startRecording" => {
            let Json(params) = body::<UdidParams>(params)?;
            let udid = routes::udid(&params.udid)?;
            to_value(&manager(&state)?.start_recording(&udid).await.map_err(failed)?)?
        }
        "device.stopRecording" => {
            let Json(params) = body::<UdidParams>(params)?;
            let udid = routes::udid(&params.udid)?;
            to_value(&manager(&state)?.stop_recording(&udid).await.map_err(failed)?)?
        }
        other => return Err(ApiError::bad_request(format!("Unknown device method: {other}"))),
    };
    // Only a state or a boot speaks of owners and boot sources; a UI tree or a screenshot is
    // passed on untouched.
    let spelled = matches!(
        method.as_str(),
        "device.getThreadState" | "device.attach" | "device.detach" | "device.list" | "device.boot"
    );
    Ok(Json(if spelled { synara(result) } else { result }))
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::synara;

    /// A boot past the cap and a state, as Synara's panel reads them.
    #[test]
    fn results_are_spelled_as_synara_spells_them() {
        let limit = json!({ "kind": "boot-limit-reached", "limit": 3,
            "cascadeBooted": [{ "udid": "A", "bootSource": "cascade" }, { "udid": "B", "bootSource": "user" }] });
        assert_eq!(
            synara(limit),
            json!({ "kind": "boot-limit-reached", "limit": 3,
                "synaraBooted": [{ "udid": "A", "bootSource": "synara" }, { "udid": "B", "bootSource": "user" }] })
        );
        let state = json!({ "owner": "/w", "version": 2, "devices": [{ "udid": "A", "bootSource": "cascade", "name": "cascade" }] });
        assert_eq!(
            synara(state),
            json!({ "threadId": "/w", "version": 2, "devices": [{ "udid": "A", "bootSource": "synara", "name": "cascade" }] }),
            "only the boot source's value changes, never another field's"
        );
    }
}
