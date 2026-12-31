//! Says that a paired device which is not looking has something to hear: an agent finished, or waits for an
//! answer (docs/remote/08-anywhere.md, "Notifications"). The app leaves it in iCloud, whose push says only
//! that much on the device: no task, project or word of an agent's.

use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use super::{log, store};
use crate::{AppState, Event};

/// A state must stand this long to be told: one answered at the Mac, or seen there, is not.
const SETTLE: Duration = if cfg!(test) { Duration::from_millis(100) } else { Duration::from_secs(5) };

#[derive(Debug, Clone, PartialEq)]
enum News {
    Asks,
    Finished(String),
}

/// What there is to say of a session in `now`, if anything: it waits for an answer, or its agent's last
/// turn ended and nobody has looked at it on the Mac.
fn news(now: &Value) -> Option<News> {
    if now["needsInput"] == true {
        return Some(News::Asks);
    }
    let ended = now["completionId"].as_str().filter(|id| !id.is_empty())?;
    (now["done"] == true && now["busy"] != true).then(|| News::Finished(ended.to_owned()))
}

/// The sessions with news in `now` that `before` did not have. One `before` did not list is new to
/// this backend, not news: the app has just started.
fn fresh(before: &Map<String, Value>, now: &Map<String, Value>) -> Vec<(String, News)> {
    now.iter()
        .filter_map(|(id, state)| {
            let (was, is) = (news(before.get(id)?), news(state)?);
            (was.as_ref() != Some(&is)).then(|| (id.clone(), is))
        })
        .collect()
}

/// The app reported its sessions' states: `before`, then `now`.
pub(crate) fn changed(state: &AppState, before: &Map<String, Value>, now: &Map<String, Value>) {
    let fresh = fresh(before, now);
    if fresh.is_empty() {
        return;
    }
    // One that changes again waits anew, and is told once.
    let began = Instant::now();
    {
        let mut settling = state.remote.settling.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        settling.extend(fresh.iter().map(|(id, _)| (id.clone(), began)));
    }
    let state = state.clone();
    tokio::spawn(async move {
        tokio::time::sleep(SETTLE).await;
        let last: Vec<_> = {
            let mut settling = state.remote.settling.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            fresh.into_iter().filter(|(id, _)| settling.get(id) == Some(&began) && settling.remove(id).is_some()).collect()
        };
        let standing: Vec<_> = {
            let statuses = state.remote.statuses.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            last.into_iter().filter(|(id, was)| statuses.sessions.get(id).and_then(news).as_ref() == Some(was)).collect()
        };
        if let Err(error) = tell(&state, standing).await {
            log(&state, "error", "notification_unsent", json!({ "error": format!("{error:#}") }));
        }
    });
}

/// Settings → Notifications' kinds, as the app keeps them in the config: on unless turned off.
pub(crate) const DONE: &str = "notify_agent_done";
pub(crate) const ASKS: &str = "notify_agent_asks";

async fn wanted(state: &AppState, news: &News) -> bool {
    let key = if *news == News::Asks { ASKS } else { DONE };
    state.db.config_value(key).await.ok().flatten().as_deref() != Some("false")
}

async fn tell(state: &AppState, news: Vec<(String, News)>) -> anyhow::Result<()> {
    let mut kept = Vec::with_capacity(news.len());
    for (task, said) in news {
        if wanted(state, &said).await {
            kept.push((task, said));
        }
    }
    let news = kept;
    if news.is_empty() || state.remote.running.lock().await.is_none() {
        return Ok(());
    }
    let away = store::notified(&state.db).await?.into_iter().filter(|(client, _)| !state.remote.listening(client));
    let places: Vec<String> = away.map(|(_, place)| place).collect();
    if places.is_empty() {
        return Ok(());
    }
    log(state, "info", "notified", json!({ "count": news.len() }));
    for (task, news) in news {
        state.publish(Event::RemoteNews { task, asks: news == News::Asks, places: places.clone() });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn states(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    #[test]
    fn news_is_a_question_or_an_unseen_end_the_mac_had_not_told_before() {
        let working = states(json!({ "a": { "busy": true }, "b": { "busy": true }, "c": { "busy": true } }));
        let now = states(json!({
            "a": { "busy": true, "needsInput": true },
            "b": { "busy": false, "done": true, "completionId": "t1" },
            // Looked at on the Mac as it ended.
            "c": { "busy": false, "done": false, "completionId": "t2" },
            // Not listed before: the app has just started.
            "d": { "needsInput": true },
        }));
        assert_eq!(fresh(&working, &now), [("a".into(), News::Asks), ("b".into(), News::Finished("t1".into()))]);
        assert!(fresh(&now, &now).is_empty(), "told once");
        let next = states(json!({ "b": { "busy": false, "done": true, "completionId": "t3" } }));
        assert_eq!(fresh(&now, &next), [("b".into(), News::Finished("t3".into()))]);
    }
}
