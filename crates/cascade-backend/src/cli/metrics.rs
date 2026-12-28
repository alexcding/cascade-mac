//! Process-local counts for one backend's System inspector. Never retain
//! arguments, paths, repository names, credentials or command output.
use serde_json::{Value, json};
use std::{
    future::Future,
    sync::{Arc, Mutex},
    time::Instant,
};

#[derive(Default)]
struct Counts {
    calls: u64,
    failures: u64,
    total_us: u64,
    maximum_us: u64,
    refreshing: u64,
    combined: u64,
}

#[derive(Default)]
pub(crate) struct Metrics(Mutex<Counts>);

tokio::task_local! {
    static ACTIVE: Arc<Metrics>;
}

impl Metrics {
    /// The task that actually calls the CLI can be a request, a detached
    /// search or a sync scheduled by the engine. Nested scopes count once.
    pub(crate) fn scope<F: Future>(
        self: &Arc<Self>,
        work: F,
    ) -> impl Future<Output = F::Output> + use<F> {
        ACTIVE.scope(self.clone(), work)
    }

    pub(crate) fn snapshot(&self) -> Value {
        let c = self.0.lock().unwrap();
        json!({
            "calls": c.calls, "errors": c.failures, "totalMs": c.total_us / 1000,
            "avgMs": c.total_us.checked_div(c.calls).unwrap_or(0) / 1000,
            "maxMs": c.maximum_us / 1000, "slowest": null,
            "inflight": c.refreshing, "coalesced": c.combined,
        })
    }

    pub(crate) fn combined(&self) {
        self.0.lock().unwrap().combined += 1;
    }

    pub(crate) fn refreshing(self: &Arc<Self>) -> Refresh {
        self.0.lock().unwrap().refreshing += 1;
        Refresh(self.clone())
    }
}

/// A cancelled or panicking refresh must also bring down the live count.
pub(crate) struct Refresh(Arc<Metrics>);
impl Drop for Refresh {
    fn drop(&mut self) {
        self.0.0.lock().unwrap().refreshing -= 1;
    }
}

pub(super) fn inherited() -> Option<Arc<Metrics>> {
    ACTIVE.try_with(Arc::clone).ok()
}

pub(super) fn record(started: Instant, failed: bool) {
    let elapsed = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);
    let _ = ACTIVE.try_with(|metrics| {
        let mut c = metrics.0.lock().unwrap();
        c.calls += 1;
        c.failures += u64::from(failed);
        c.total_us = c.total_us.saturating_add(elapsed);
        c.maximum_us = c.maximum_us.max(elapsed);
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::{ScriptedRunner, run, scoped};
    use std::time::Duration;

    #[tokio::test]
    async fn scopes_count_only_their_github_calls_and_keep_no_arguments() {
        let first = Arc::new(Metrics::default());
        let second = Arc::new(Metrics::default());
        let runner = Arc::new(
            ScriptedRunner::new()
                .on("gh", |args| {
                    Some(if args.is_empty() {
                        Err("failed".into())
                    } else {
                        Ok(vec![])
                    })
                })
                .on("git", |_| Some(Ok(vec![]))),
        );
        let delay = Duration::from_secs(1);
        scoped(
            runner,
            first.scope(async {
                run("git", ["status"], delay).await.unwrap();
                run("gh", ["secret"], delay).await.unwrap();
                second.scope(run("gh", [""; 0], delay)).await.unwrap_err();
                let guard = first.refreshing();
                assert_eq!(first.snapshot()["inflight"], 1);
                drop(guard);
            }),
        )
        .await;
        let metrics = first.snapshot();
        assert_eq!(metrics["calls"], 1);
        assert_eq!(metrics["errors"], 0);
        assert_eq!(metrics["inflight"], 0);
        assert!(!metrics.to_string().contains("secret"));
        assert_eq!(second.snapshot()["calls"], 1);
        assert_eq!(second.snapshot()["errors"], 1);
    }
}
