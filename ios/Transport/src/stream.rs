use super::{events, response, runtime, Mac};
use anyhow::Result;
use serde::Deserialize;
use serde_json::Value;
use std::{
    ffi::{c_char, CStr},
    ptr,
};
use tokio::task::JoinHandle;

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
}

pub struct MobileStream(JoinHandle<()>);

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
    let Ok(Subscription::Events { mac }) = serde_json::from_slice(CStr::from_ptr(request).to_bytes()) else {
        return ptr::null_mut();
    };
    let Ok(runtime) = runtime() else {
        return ptr::null_mut();
    };
    let worker = runtime.spawn(async move {
        if let Err(error) = events::listen(mac, &sink).await {
            sink.send(Err(error));
        }
    });
    Box::into_raw(Box::new(MobileStream(worker)))
}

/// # Safety
/// Close each live stream once.
#[no_mangle]
pub unsafe extern "C" fn cascade_stream_close(handle: *mut MobileStream) {
    Box::from_raw(handle).0.abort();
}
