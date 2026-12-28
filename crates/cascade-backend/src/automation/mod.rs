//! Automation pipelines: a trigger, then filters and actions, across every project.
//!
//! Events come from the sync loops that already run — the poller's PR sync (`observe_prs`),
//! merge detection by poll or webhook (`merged`), and each pipeline's own JQL (`poll_jira`).
//! Nothing here adds a `gh` call to a request handler except dry runs, which plan against a
//! sample on demand.

mod acp;
pub mod actions;
pub mod catalog;
pub mod context;
pub mod filters;
pub mod model;
pub mod routes;
pub mod runner;
pub mod schedule;
pub mod store;
pub mod triggers;
mod version;

use std::collections::HashSet;

use chrono::{DateTime, Duration, Utc};
use serde_json::Value;

use model::{Automation, Event, Kind, Mode, RunMode};
pub(crate) use acp::WorkerStops;
pub use runner::Limits;
pub use triggers::{observe_prs, poll_jira};

use crate::AppState;
use crate::Project;

pub const PAUSED: &str = "automation_paused";
pub const FORWARD_WEBHOOKS: &str = "automation_forward_webhooks";

/// Once at startup, before the first sync.
pub async fn start(app: &AppState) {
    // A scheduled run's launch waits in memory for the app; one the last session never settled won't be.
    acp::recover(&app.db).await;
    let _ = store::settle_stale_launches(&app.db).await;
}

pub async fn paused(app: &AppState) -> bool {
    app.db.config_value(PAUSED).await.ok().flatten().as_deref() == Some("true")
}

pub async fn forwarding(app: &AppState) -> bool {
    app.db.config_value(FORWARD_WEBHOOKS).await.ok().flatten().as_deref() != Some("false")
}

/// The pipelines that react to events right now: none while paused.
pub async fn armed(app: &AppState) -> Vec<Automation> {
    if paused(app).await {
        return Vec::new();
    }
    let mut automations = store::list(&app.db).await.unwrap_or_default();
    automations.retain(|a| a.mode != Mode::Off);
    automations
}

/// Offer an event to every armed pipeline.
pub async fn emit(app: &AppState, event: Event) {
    offer(app, &armed(app).await, event).await;
}

/// Offer an event to pipelines already loaded with `armed`.
pub async fn offer(app: &AppState, armed: &[Automation], event: Event) {
    for automation in armed {
        fire(app, automation, event.clone()).await;
    }
}

/// A merged PR, from the poll loop or the webhook, whichever reports it first.
pub async fn merged(app: &AppState, project: &Project, pr: &Value) {
    emit(app, triggers::merge_event(app, project, pr).await).await;
}

/// Run `automation` for `event` if it matches and has not already fired for it.
pub async fn fire(app: &AppState, automation: &Automation, event: Event) {
    if automation.kind != Kind::Event || automation.mode == Mode::Off || !trigger_check(automation, &event).0 || paused(app).await {
        return;
    }
    if !armed_for(automation, &event) {
        return;
    }
    if !store::claim(&app.db, &automation.id, &event.key).await.unwrap_or(false) {
        return;
    }
    let (app, automation) = (app.clone(), automation.clone());
    tokio::spawn(app.gh_metrics.clone().scope(async move {
        runner::run_and_record(&app, &automation, &event, RunMode::Live).await;
    }));
}

/// Whether the event is one this pipeline listens for, in a project it covers.
pub fn trigger_check(automation: &Automation, event: &Event) -> (bool, String) {
    let trigger = &automation.trigger;
    if !trigger.types.iter().any(|t| *t == event.kind) {
        return (
            false,
            format!("{} is not one of this pipeline's triggers", catalog::label("triggers", &event.kind)),
        );
    }
    // Jira triggers are scoped by their JQL; the project list scopes PR events.
    if event.pr.is_some() && !trigger.projects.is_empty() {
        let id = event.project.as_ref().map(|project| project.id.as_str()).unwrap_or("");
        if !trigger.projects.iter().any(|p| p == id) {
            let name = event.project.as_ref().map(|project| project.name.as_str()).unwrap_or(id);
            return (false, format!("{name} is not in this pipeline's projects"));
        }
    }
    if event.kind == "pr.stale" {
        let Some(updated) = stale_since(event) else {
            return (false, "the PR has no update time".into());
        };
        let days = stale_days(automation);
        if Utc::now() - updated < Duration::days(days) {
            return (false, format!("last updated {} — not yet {days} days", updated.format("%Y-%m-%d")));
        }
    }
    (true, format!("{} on {}", catalog::label("triggers", &event.kind), event.subject()))
}

fn stale_days(automation: &Automation) -> i64 {
    match automation.trigger.params.get("days") {
        Some(Value::Number(n)) => n.as_i64(),
        Some(Value::String(s)) => s.trim().parse().ok(),
        _ => None,
    }
    .unwrap_or(7)
    .max(1)
}

fn stale_since(event: &Event) -> Option<DateTime<Utc>> {
    let raw = event.pr.as_ref()?["updatedAt"].as_str()?;
    DateTime::parse_from_rfc3339(raw).ok().map(|v| v.with_timezone(&Utc))
}

/// Events from before the pipeline was switched on never fire it. For a stale PR the moment
/// that counts is when it became stale, not when this sync noticed.
fn armed_for(automation: &Automation, event: &Event) -> bool {
    let Some(armed) = automation
        .armed_at
        .as_deref()
        .and_then(|v| DateTime::parse_from_rfc3339(v).ok())
        .map(|v| v.with_timezone(&Utc))
    else {
        return true;
    };
    let at = if event.kind == "pr.stale" {
        match stale_since(event) {
            Some(updated) => updated + Duration::days(stale_days(automation)),
            None => return false,
        }
    } else {
        event.at
    };
    at >= armed
}

/// The projects a pull request pipeline that is on covers, by id.
pub async fn pr_covered(app: &AppState, projects: &[Project]) -> HashSet<String> {
    let mut covered = HashSet::new();
    for automation in store::list(&app.db).await.unwrap_or_default() {
        if automation.mode == Mode::Off || !automation.trigger.types.iter().any(|t| t.starts_with("pr.")) {
            continue;
        }
        for project in projects {
            if automation.trigger.projects.is_empty() || automation.trigger.projects.contains(&project.id) {
                covered.insert(project.id.clone());
            }
        }
    }
    covered
}

/// Whether a project forwards its repo's webhooks: on unless turned off in its settings.
pub fn forwards(project: &Project) -> bool {
    project.forward_webhooks && !project.repo.is_empty()
}

/// Repos whose webhooks are forwarded: every project that forwards. A forwarded pull request
/// event is what refreshes the project's snapshot while nobody is looking at it
/// (`Poller::changed`), whether or not a pipeline also waits for it.
pub async fn forward_repos(app: &AppState) -> HashSet<String> {
    if !forwarding(app).await {
        return HashSet::new();
    }
    forwarded(&app.db.projects().await.unwrap_or_default())
}

/// The repos of the forwarding projects, for a caller that has the projects already.
pub fn forwarded(projects: &[Project]) -> HashSet<String> {
    projects.iter().filter(|p| forwards(p)).map(|p| p.repo.clone()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn projects_turned_off_are_not_forwarded() {
        let directory = tempfile::tempdir().unwrap();
        let db = crate::Database::open(directory.path()).unwrap();
        db.add_project(json!({"name":"On","repo":"a/on"}).as_object().unwrap()).await.unwrap();
        db.add_project(json!({"name":"Off","repo":"a/off","forwardWebhooks":false}).as_object().unwrap()).await.unwrap();
        let app = crate::AppState::new(db, None);
        assert_eq!(forward_repos(&app).await.into_iter().collect::<Vec<_>>(), vec!["a/on".to_owned()]);
    }

    fn automation(types: &[&str], projects: &[&str]) -> Automation {
        Automation {
            id: "a".into(),
            mode: Mode::Live,
            trigger: model::Trigger {
                types: types.iter().map(|t| t.to_string()).collect(),
                projects: projects.iter().map(|p| p.to_string()).collect(),
                params: Default::default(),
            },
            ..Default::default()
        }
    }

    fn event(kind: &str, project: &str, at: DateTime<Utc>, pr: Value) -> Event {
        let project = Project { id: project.into(), repo: "a/b".into(), ..Default::default() };
        Event { kind: kind.into(), key: "k".into(), at, project: Some(project), pr: Some(pr), ticket: None }
    }

    #[test]
    fn triggers_match_on_kind_and_project_scope() {
        let now = Utc::now();
        let pipeline = automation(&["pr.opened"], &["p1"]);
        assert!(trigger_check(&pipeline, &event("pr.opened", "p1", now, json!({"number":1}))).0);
        assert!(!trigger_check(&pipeline, &event("pr.opened", "p2", now, json!({"number":1}))).0);
        assert!(!trigger_check(&pipeline, &event("pr.merged", "p1", now, json!({"number":1}))).0);
        assert!(trigger_check(&automation(&["pr.opened"], &[]), &event("pr.opened", "p2", now, json!({"number":1}))).0);
    }

    #[test]
    fn events_before_arming_never_fire() {
        let now = Utc::now();
        let mut pipeline = automation(&["pr.merged"], &[]);
        pipeline.armed_at = Some(now.to_rfc3339());
        assert!(!armed_for(&pipeline, &event("pr.merged", "p", now - Duration::hours(1), json!({}))));
        assert!(armed_for(&pipeline, &event("pr.merged", "p", now + Duration::seconds(1), json!({}))));
    }

    #[test]
    fn stale_fires_only_after_the_threshold_and_only_if_it_was_crossed_after_arming() {
        let now = Utc::now();
        let mut pipeline = automation(&["pr.stale"], &[]);
        pipeline.trigger.params.insert("days".into(), json!(3));
        pipeline.armed_at = Some((now - Duration::days(1)).to_rfc3339());
        let pr = |days_ago: i64| json!({"number":1,"updatedAt":(now - Duration::days(days_ago)).to_rfc3339()});
        // Quiet for two days: not stale yet.
        assert!(!trigger_check(&pipeline, &event("pr.stale", "p", now, pr(2))).0);
        // Quiet for three and a half days: crossed the threshold after arming.
        let fresh = event("pr.stale", "p", now, json!({"number":1,"updatedAt":(now - Duration::hours(84)).to_rfc3339()}));
        assert!(trigger_check(&pipeline, &fresh).0 && armed_for(&pipeline, &fresh));
        // Quiet for ten days: it was already stale before the pipeline was switched on.
        let old = event("pr.stale", "p", now, pr(10));
        assert!(trigger_check(&pipeline, &old).0 && !armed_for(&pipeline, &old));
    }
}
