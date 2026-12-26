//! One subscription per visible Mac. Events invalidate snapshots, never deliver
//! commands or replace the host's authoritative state.
use super::{client, pool, roads, Mac, Sink};
use anyhow::{ensure, Context, Result};
use futures_util::FutureExt;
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
    fn add(&mut self, event: &Value) {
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

    fn send(self, mac: &Mac, sink: &Sink) {
        sink.send(Ok(json!({"full":self.full,"status":self.status,"chats":self.chats,"threads":self.threads, "road":roads::current(&mac.id)})));
    }
}

/// A stream that was open ended: by which way it came, for how long it was up, and why, which is the
/// error this wraps. Swift keeps it for the connection's history (`ConnectionLog`).
#[derive(Debug)]
pub(super) struct Dropped {
    pub road: &'static str,
    pub seconds: u64,
}

impl std::fmt::Display for Dropped {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("The connection to the Mac was lost.")
    }
}

impl std::error::Error for Dropped {}

pub(super) async fn listen(mac: Mac, sink: &Sink) -> Result<()> {
    // Heard from before it connects: a network left meanwhile is not missed.
    let moved = roads::until_moved();
    tokio::pin!(moved);
    let opening = async {
        let (road, dialled) = roads::dial(&mac).await?;
        let channel = client::converse(dialled).await?;
        Ok((road, channel.open(Method::GET, "/api/stream?changes=true", Some(&mac.token), None).await?))
    };
    let connect = || roads::channel(&mac).boxed();
    let (road, open) = tokio::select! {
        opened = pool::ready(&mac.id, &connect, opening) => opened?,
        _ = &mut moved => anyhow::bail!("this device changed network"),
    };
    ensure!(open.response.status().is_success(), "Event stream unavailable");
    let up = Instant::now();
    let ended = tokio::select! {
        ended = follow(&mac, client::Events::new(open), sink) => ended,
        _ = &mut moved => Err(anyhow::anyhow!("this device changed network")),
    };
    ended.context(Dropped { road, seconds: up.elapsed().as_secs() })
}

async fn follow(mac: &Mac, mut events: client::Events, sink: &Sink) -> Result<()> {
    let mut changes = Changes::default();
    let mut refresh = Instant::now() + Duration::from_secs(60);
    let mut flush = refresh;
    let mut next_batch = Instant::now();
    // Subscribe before fetching so a change during a snapshot is not lost.
    Changes {
        full: true,
        ..Default::default()
    }
    .send(mac, sink);
    loop {
        tokio::select! {
            _ = sleep_until(flush) => {
                if Instant::now() >= refresh {
                    changes.full = true;
                    refresh = Instant::now() + Duration::from_secs(60);
                }
                std::mem::take(&mut changes).send(mac, sink);
                // Bound snapshot downloads while an agent streams tokens. Less so where each is what changed.
                next_batch = Instant::now() + if pool::brief(&mac.id) == Some(true) { Duration::from_millis(400) } else { Duration::from_secs(2) };
                flush = refresh;
            }
            event = events.next() => {
                changes.add(&event?);
                // The first is told at once, with what came along with it.
                flush = flush.min((Instant::now() + Duration::from_millis(30)).max(next_batch));
            }
        }
    }
}

#[test]
fn bursts_merge_and_gaps_request_a_full_snapshot() {
    let mut changes = Changes::default();
    for kind in ["session-status", "chat-shell", "chat-thread", "chat-thread"] {
        changes.add(&json!({"type":kind,"threadId":"one"}));
    }
    assert!(changes.status && changes.chats && !changes.full);
    assert_eq!(changes.threads.len(), 1);
    changes.add(&json!({"type":"reload"}));
    assert!(changes.full);
}
