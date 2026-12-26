use super::{events, live, response, runtime, Mac};
use anyhow::Result;
use serde::Deserialize;
use serde_json::Value;
use std::{
    ffi::{c_char, CStr},
    ptr,
};
use tokio::{sync::mpsc, task::JoinHandle};

type Callback = extern "C" fn(usize, *mut c_char);

// Swift retains a continuation for this worker. Only this task calls it,
// including the final release when cancelled during a pending network read.
pub(super) struct Sink(usize, Callback);

impl Sink {
    pub(super) fn send(&self, value: Result<Value>) {
        (self.1)(self.0, response(value));
    }
}
impl Drop for Sink {
    fn drop(&mut self) {
        (self.1)(self.0, ptr::null_mut());
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Subscription {
    Events { mac: Mac },
    /// A session's tabs or its simulator as they move (`live`).
    Live { mac: Mac, task: String, show: String },
}

/// The worker, and what a `Live` one is to say. That one ends by itself once there is nothing left to.
pub struct MobileStream(JoinHandle<()>, Option<mpsc::UnboundedSender<String>>);

/// # Safety
/// The request must be a live C string. The callback must accept responses
/// from any thread until it receives null, including if opening fails.
#[no_mangle]
pub unsafe extern "C" fn cascade_stream_open(
    request: *const c_char,
    context: usize,
    callback: Callback,
) -> *mut MobileStream {
    let sink = Sink(context, callback);
    let Ok(asked) = serde_json::from_slice::<Subscription>(CStr::from_ptr(request).to_bytes()) else {
        return ptr::null_mut();
    };
    let Ok(runtime) = runtime() else {
        return ptr::null_mut();
    };
    let (say, words) = mpsc::unbounded_channel();
    let say = matches!(asked, Subscription::Live { .. }).then_some(say);
    let worker = runtime.spawn(async move {
        let ended = match asked {
            Subscription::Events { mac } => events::listen(mac, &sink).await,
            Subscription::Live { mac, task, show } => live::watch(mac, &task, &show, words, &sink).await,
        };
        if let Err(error) = ended {
            sink.send(Err(error));
        }
    });
    Box::into_raw(Box::new(MobileStream(worker, say)))
}

/// Says `word`, a JSON object, on a line that is open or still opening; one that ended drops it.
///
/// # Safety
/// The stream must not be closed yet, and the word must be a live C string.
#[no_mangle]
pub unsafe extern "C" fn cascade_stream_send(handle: *const MobileStream, word: *const c_char) {
    if let (Some(say), Ok(word)) = (&(*handle).1, CStr::from_ptr(word).to_str()) {
        let _ = say.send(word.to_owned());
    }
}

/// # Safety
/// Close each live stream once.
#[no_mangle]
pub unsafe extern "C" fn cascade_stream_close(handle: *mut MobileStream) {
    let MobileStream(worker, say) = *Box::from_raw(handle);
    if say.is_none() {
        worker.abort();
    }
}
