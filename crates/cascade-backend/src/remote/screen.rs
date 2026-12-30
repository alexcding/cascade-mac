//! Keeps one screen's copy of a session (`cascade_sync::Screen`) up with the Mac that owns it, over whatever the two are joined by:
//! this app's own chat, a paired Mac's session here, and the iPhone (`ios/Transport`), which compiles this file too.
use std::{
    future::Future,
    sync::{Arc, Mutex, MutexGuard},
};

use base64::{engine::general_purpose::STANDARD, Engine};
use cascade_sync::Screen;
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use serde_json::Value;

/// The most pages one question for older messages reads, when a turn is longer than all of them.
const PAGES: usize = 8;
/// The most pages read to come back to what a screen showed before the agent went on without it.
const APART: usize = 40;

/// The session where it is kept.
pub(crate) trait Owner: Sync {
    type Error: Send;
    /// What a screen that has `have` lacks (`cascade_sync::Owner::answer`), waited for up to `wait` seconds.
    fn sync(&self, have: Vec<u8>, wait: u64) -> impl Future<Output = Result<Option<Vec<u8>>, Self::Error>> + Send;
    /// The page before `before` (`cascade_sync::Client::take_page`).
    fn page(&self, before: &str) -> impl Future<Output = Result<Value, Self::Error>> + Send;
}

/// Screens by what they show, the one asked for last at the end, and no more than so many.
pub(crate) struct Screens(Mutex<Vec<(String, Arc<Mutex<Screen>>)>>, usize);

impl Screens {
    pub(crate) const fn new(most: usize) -> Self {
        Self(Mutex::new(Vec::new()), most)
    }

    /// Whether the one named so is here. (The iPhone keeps none in a file to ask this for.)
    #[allow(dead_code)]
    pub(crate) fn has(&self, name: &str) -> bool {
        lock(&self.0).iter().any(|(of, _)| of == name)
    }

    /// The one named so, or a new one of `open`'s.
    pub(crate) fn of(&self, name: &str, open: impl FnOnce() -> Screen) -> Arc<Mutex<Screen>> {
        let mut screens = lock(&self.0);
        let screen = match screens.iter().position(|(of, _)| of == name) {
            Some(at) => screens.remove(at).1,
            None => Arc::new(Mutex::new(open())),
        };
        if screens.len() >= self.1 {
            screens.remove(0);
        }
        screens.push((name.to_owned(), screen.clone()));
        screen
    }

    pub(crate) fn forget(&self, gone: impl Fn(&str) -> bool) {
        lock(&self.0).retain(|(name, _)| !gone(name));
    }
}

pub(crate) fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// `Screen::read` once the owner was asked, with one more turn of the person's before what there is when `older`. One that has what is
/// shown now (`since`) may wait for something new. `from`: the first item on a screen that shows more than its copy has, one the app kept
/// itself. The copy is not held while the owner is waited for, so older messages are had meanwhile.
pub(crate) async fn show<O: Owner>(screen: &Mutex<Screen>, owner: &O, since: Option<&str>, from: Option<&str>, older: bool, wait: u64) -> Result<Value, O::Error> {
    let (mut have, seen, from) = {
        let screen = lock(screen);
        (screen.have(), since == Some(screen.revision().as_str()), from.filter(|_| !screen.shows()))
    };
    // What the reader has is further back than what is here.
    let short = |screen: &Screen| screen.apart() || screen.shows() && from.is_some_and(|from| !screen.has(from));
    let mut wait = if seen && !older { wait } else { 0 };
    // One that cannot use its answer has nothing then, and is given all of it.
    for _ in 0..2 {
        let Some(answer) = owner.sync(have, wait).await? else { break };
        let mut screen = lock(screen);
        if screen.take(&answer).is_ok() {
            break;
        }
        (have, wait) = (screen.have(), 0);
    }
    // The agent went on by more than a page while this was not shown: nothing goes from the reader for that.
    for _ in 0..APART {
        let looks = {
            let screen = lock(screen);
            short(&screen) && screen.older().is_some()
        };
        if !looks {
            break;
        }
        read_back(screen, owner).await?;
        // The page is gone, and with it all that was read: there is nothing to come back to.
        if lock(screen).older() == Some("") {
            break;
        }
    }
    {
        let mut screen = lock(screen);
        if short(&screen) {
            screen.let_go();
        }
    }
    let mut pages = 0;
    while older && pages < PAGES {
        match read_back(screen, owner).await? {
            // All of it was here: the reader would see nothing come.
            Some(0) => {}
            Some(_) => pages += 1,
            None => break,
        }
    }
    Ok(lock(screen).read(since.filter(|_| !older)))
}

/// The page before what the screen has, taken: what came of it (`Screen::take_page`), or nothing when there is none.
async fn read_back<O: Owner>(screen: &Mutex<Screen>, owner: &O) -> Result<Option<usize>, O::Error> {
    let Some(before) = lock(screen).older().map(str::to_owned) else { return Ok(None) };
    let page = owner.page(&before).await?;
    Ok(lock(screen).take_page(&before, page))
}

/// Where a paired Mac is asked for `Owner::sync`, which it answers in bytes: `pool::exchange` gives them as `answer` reads them.
pub(crate) const SYNC: &str = "/api/session-sync";

pub(crate) fn sync_path(task: &str, wait: u64) -> String {
    format!("{SYNC}?task={}&wait={wait}", utf8_percent_encode(task, NON_ALPHANUMERIC))
}

pub(crate) fn page_path(task: &str, before: &str) -> String {
    let [task, before] = [task, before].map(|name| utf8_percent_encode(name, NON_ALPHANUMERIC));
    format!("/api/session-page?task={task}&before={before}")
}

/// Nothing when there was nothing new.
pub(crate) fn answer(told: &Value) -> Result<Option<Vec<u8>>, &'static str> {
    match told {
        Value::Null => Ok(None),
        told => told.as_str().and_then(|bytes| STANDARD.decode(bytes).ok()).map(Some).ok_or("The other Mac's answer could not be read"),
    }
}
