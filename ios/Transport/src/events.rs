//! One subscription per visible Mac. Events invalidate snapshots, never deliver
//! commands or replace the host's authoritative state.
use super::{client, identity, Mac, Sink};
use anyhow::{ensure, Context, Result};
use http_body_util::BodyExt;
use hyper::Method;
use serde_json::{json, Value};
use std::{collections::BTreeSet, time::Duration};
use tokio::time::{sleep_until, Instant};

#[derive(Default)]
struct Changes {
    full: bool,
    status: bool,
    chats: bool,
    threads: BTreeSet<String>,
}

impl Changes {
    fn add(&mut self, item: &str) {
        let event = serde_json::from_str::<Value>(item).unwrap_or_default();
        match event["type"].as_str() {
            Some("session-status") => self.status = true,
            Some("chat-shell" | "chat-removed") => self.chats = true,
            Some("chat-thread") => match event["threadId"].as_str() {
                Some(id) if self.threads.len() < 64 => {
                    self.threads.insert(id.into());
                }
                _ => self.full = true,
            },
            Some("session-command-done") => {}
            _ => self.full = true,
        }
    }

    fn send(self, sink: &Sink) {
        sink.send(Ok(json!({"full":self.full,"status":self.status,"chats":self.chats,"threads":self.threads})));
    }
}

pub(super) async fn listen(mac: Mac, sink: &Sink) -> Result<()> {
    let client::Open {
        response,
        connection: _connection,
        packed,
    } = client::open(
        &mac.address,
        identity::pinned_client_config(&mac.id)?,
        Method::GET,
        "/api/stream?changes=true",
        Some(&mac.token),
        None,
    )
    .await?;
    ensure!(response.status().is_success(), "Event stream unavailable");
    let mut body = response.into_body();
    let mut parser = client::Sse::default();
    let mut changes = Changes::default();
    let mut silent = Instant::now() + Duration::from_secs(45);
    let mut refresh = Instant::now() + Duration::from_secs(60);
    let mut flush = refresh;
    let mut next_batch = Instant::now();
    // Subscribe before fetching so a change during a snapshot is not lost.
    Changes {
        full: true,
        ..Default::default()
    }
    .send(sink);
    loop {
        tokio::select! {
            _ = sleep_until(silent) => anyhow::bail!("Event stream timed out"),
            _ = sleep_until(flush) => {
                if Instant::now() >= refresh {
                    changes.full = true;
                    refresh = Instant::now() + Duration::from_secs(60);
                }
                std::mem::take(&mut changes).send(sink);
                // Bound snapshot downloads while an agent streams tokens.
                next_batch = Instant::now() + Duration::from_secs(2);
                flush = refresh;
            }
            piece = body.frame() => {
                let Ok(bytes) = piece.context("Event stream ended")??.into_data() else {continue};
                silent = Instant::now() + Duration::from_secs(45);
                for item in parser.events(&bytes, packed) {
                    changes.add(&item?);
                    let batch = Instant::now() + Duration::from_millis(300);
                    flush = flush.min(batch.max(next_batch));
                }
                ensure!(!parser.oversized(), "Oversized event");
            }
        }
    }
}

#[test]
fn bursts_merge_and_gaps_request_a_full_snapshot() {
    let mut changes = Changes::default();
    for kind in ["session-status", "chat-shell", "chat-thread", "chat-thread"] {
        changes.add(&json!({"type":kind,"threadId":"one"}).to_string());
    }
    assert!(changes.status && changes.chats && !changes.full);
    assert_eq!(changes.threads.len(), 1);
    changes.add(r#"{"type":"reload"}"#);
    assert!(changes.full);
}
