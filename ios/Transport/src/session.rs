//! A task's conversation as this phone shows it: a copy kept with the Mac's (`screen`), so only what changed is sent.
use std::{
    collections::HashMap,
    sync::Mutex,
    time::{Duration, Instant},
};

use anyhow::Result;
use hyper::Method;
use serde_json::{json, Value};

use crate::{
    screen::{self, lock, Owner, Screens},
    transcript_path, Mac, Part,
};
use base64::{engine::general_purpose::STANDARD, Engine};

/// The conversations gone back to without being sent again.
static SCREENS: Screens = Screens::new(8);
/// The Macs whose Cascade is from before `screen::SYNC`, and when that was found: it may be updated any time.
static BEFORE: Mutex<Option<HashMap<String, Instant>>> = Mutex::new(None);
const AGAIN: Duration = Duration::from_secs(300);

/// The Mac knows of no `screen::SYNC`.
#[derive(Debug)]
pub(crate) struct Older;

impl std::fmt::Display for Older {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Update Cascade on the Mac.")
    }
}
impl std::error::Error for Older {}

struct There<'a> {
    mac: &'a Mac,
    task: &'a str,
}

impl Owner for There<'_> {
    type Error = anyhow::Error;

    async fn sync(&self, have: Vec<u8>, wait: u64) -> Result<Option<Vec<u8>>> {
        let body = json!({ "have": STANDARD.encode(have) });
        let told = self.mac.request(Method::POST, &screen::sync_path(self.task, wait), Some(&body)).await?;
        screen::answer(&told).map_err(anyhow::Error::msg)
    }

    async fn page(&self, before: &str) -> Result<Value> {
        self.mac.get(&screen::page_path(self.task, before)).await
    }
}

/// As the Mac's `/api/session-transcript` answers, which an older one is asked for.
pub(crate) async fn read(mac: &Mac, task: &str, since: Option<&str>, wait: Option<u64>, part: &Part) -> Result<Value> {
    let before = lock(&BEFORE).as_ref().and_then(|macs| macs.get(&mac.id)).is_some_and(|found| found.elapsed() < AGAIN);
    if !before {
        let screen = SCREENS.of(&name(&mac.id, task), Default::default);
        let older = part.from.is_some() && part.last.is_some_and(|last| last > 0);
        match screen::show(&screen, &There { mac, task }, since, part.from.as_deref(), older, wait.unwrap_or(0)).await {
            Err(error) if error.is::<Older>() => {
                lock(&BEFORE).get_or_insert_default().insert(mac.id.clone(), Instant::now());
            }
            read => return read,
        }
    }
    mac.get(&transcript_path(task, since, wait, part)).await
}

fn name(mac: &str, task: &str) -> String {
    format!("{mac}/{task}")
}

pub(crate) fn leave(mac: &str) {
    let of = name(mac, "");
    SCREENS.forget(|name| name.starts_with(&of));
}
