//! Consume the same pending-review snapshot as the tray. Never trigger a sync.
use super::*;
use std::{
    collections::VecDeque,
    hash::{DefaultHasher, Hash, Hasher},
};

#[derive(Default)]
pub(super) struct Tracker {
    reviews: Option<HashMap<(String, u64), String>>,
    seen: VecDeque<u64>,
}

#[derive(Debug)]
pub struct Notice {
    title: String,
    body: String,
    pull: Option<review::Pull>,
}
impl Notice {
    pub(super) fn notification(self) -> notify::Notification {
        let mut n =
            notify::Notification::new(uuid::Uuid::new_v4().to_string(), self.title).body(self.body);
        if let Some(pr) = self.pull {
            n = n
                .info("repo", pr.repo)
                .info("project", pr.project)
                .info("number", pr.number.to_string())
        }
        n
    }
}

pub(super) fn destination(click: &notify::Click, m: &Model) -> Action {
    if let (Some(project), Some(repo), Some(number)) = (
        click.get("project"),
        click.get("repo"),
        click.get("number").and_then(|v| v.parse::<u64>().ok()),
    ) && number > 0
        && m.library
            .projects
            .iter()
            .any(|p| p.info.id == project && p.info.repo == repo)
    {
        Action::Select(Page::Review(review::Pull {
            project: project.into(),
            repo: repo.into(),
            number,
        }))
    } else if click.get("number").is_some() {
        Action::Show(Sheet::Tray)
    } else {
        Action::Preferences(Section::Activity)
    }
}
impl Status {
    pub fn reviews(&mut self, rows: &[Value]) -> Vec<Notice> {
        let mut next = HashMap::new();
        let mut out = vec![];
        for pr in rows.iter().filter(|pr| tray::pending(pr)) {
            let Some(number) = pr["number"].as_u64() else {
                continue;
            };
            let repo = field(pr, "repo");
            let key = (repo.to_string(), number);
            let marker = field(pr, "requestedAt");
            if next.contains_key(&key) {
                continue;
            }
            if let Some(old) = &self.tracker.reviews
                && old.get(&key).map(String::as_str) != Some(marker)
            {
                out.push(Notice {
                    title: "Review requested".into(),
                    body: format!("PR #{number} {}", field(pr, "title")),
                    pull: Some(review::Pull {
                        project: field(pr, "projectId").into(),
                        repo: repo.into(),
                        number,
                    }),
                });
            }
            next.insert(key, marker.to_owned());
        }
        self.tracker.reviews = Some(next);
        out
    }

    pub fn activity(&mut self, event: &Value, enabled: bool) -> Option<Notice> {
        let kind = field(event, "type");
        if kind.is_empty() {
            return None;
        }
        let parsed;
        let p = if let Some(raw) = event["payload"].as_str() {
            parsed = serde_json::from_str(raw).unwrap_or(Value::Null);
            &parsed
        } else {
            &event["payload"]
        };
        let at = field(event, "created_at");
        if !at.is_empty() {
            let mut hash = DefaultHasher::new();
            (at, kind, p).hash(&mut hash);
            let key = hash.finish();
            let seen = &mut self.tracker.seen;
            if seen.contains(&key) {
                return None;
            }
            if seen.len() == 256 {
                seen.pop_front();
            }
            seen.push_back(key);
        }
        if !enabled || p["quiet"] == true {
            return None;
        }
        let (title, body) = activity_message(kind, p);
        Some(Notice {
            title,
            body,
            pull: None,
        })
    }
}

pub(crate) fn activity_message(kind: &str, p: &Value) -> (String, String) {
    let get = |key: &str| field(p, key);
    let repo = get("repo")
        .rsplit('/')
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or("repository");
    let pr = &p["pr"];
    let agent = settings::tool(get("cli")).map_or(get("cli"), |tool| tool.title);
    let version = get("version");
    let ticket = get("key");
    let automation = if get("automation").is_empty() {
        "Automation"
    } else {
        get("automation")
    };
    match kind {
        "pr_opened" | "pr_closed" | "pr_merged" => (
            trf("Pull request %@ in %@", &[&&kind[3..], &repo]),
            format!(
                "#{} {}",
                pr["number"]
                    .as_u64()
                    .map(|n| n.to_string())
                    .unwrap_or_else(|| "?".into()),
                field(pr, "title")
            )
            .trim()
            .to_owned(),
        ),
        "prs_caught_up" => (
            trf("Pull requests changed in %@", &[&repo]),
            ["opened", "merged", "closed"]
                .into_iter()
                .filter_map(|key| {
                    p[key]
                        .as_u64()
                        .filter(|n| *n > 0)
                        .map(|n| format!("{n} {key}"))
                })
                .collect::<Vec<_>>()
                .join(" · "),
        ),
        "jira_transitioned" | "issue_status_changed" => (
            format!("{ticket} → {}", get("transition")),
            if version.is_empty() {
                String::new()
            } else {
                trf("Fix Version %@", &[&version])
            },
        ),
        "jira_version_created" => (
            trf("Fix Version %@ created", &[&version]),
            get("project").into(),
        ),
        "jira_fixversion_set" => (trf("Fix Version %@ set", &[&version]), ticket.into()),
        "jira_transition_failed" => (
            trf("Failed to transition %@", &[&ticket]),
            get("error").into(),
        ),
        "jira_fixversion_failed" => ("Failed to set Fix Version".into(), get("error").into()),
        "sync_failed" => (trf("Sync failed for %@", &[&repo]), get("error").into()),
        "hooks_updated" => (trf("%@ hooks updated", &[&agent]), String::new()),
        "hooks_update_failed" => (
            trf("Could not update the %@ hooks", &[&agent]),
            get("error").into(),
        ),
        "automation_notify" => (
            if get("title").is_empty() {
                "Automation".into()
            } else {
                get("title").into()
            },
            get("body").into(),
        ),
        "automation_run" => (
            if get("mode") == "dry" {
                trf("Preview completed for %@", &[&automation])
            } else {
                trf("%@ ran", &[&automation])
            },
            get("subject").into(),
        ),
        "automation_failed" => (trf("%@ failed", &[&automation]), get("subject").into()),
        "automation_limited" => (
            trf("%@ held back", &[&automation]),
            ["Over its hourly run limit", get("subject")]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" · "),
        ),
        _ => {
            let mut title = kind.replace('_', " ");
            if let Some(first) = title.get_mut(..1) {
                first.make_ascii_uppercase()
            }
            (
                title,
                if get("error").is_empty() {
                    get("detail")
                } else {
                    get("error")
                }
                .into(),
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seed_then_announce_only_new_pending_requests() {
        let mut d = Status::default();
        let mut item = json!({"state":"OPEN","repo":"atlas/maps","projectId":"Atlas","number":42,"title":"Maps","category":"review","reviewPending":true});
        assert!(d.reviews(&[item.clone()]).is_empty());
        assert!(d.reviews(&[item.clone()]).is_empty());
        item["requestedAt"] = json!("later");
        let fresh = d.reviews(&[item.clone(), item.clone()]);
        assert_eq!(fresh.len(), 1);
        assert_eq!(fresh[0].body, "PR #42 Maps");
        assert_eq!(
            Page::Review(fresh[0].pull.clone().unwrap()),
            preview::pull()
        );
        for (key, value) in [
            ("category", json!("other")),
            ("state", json!("CLOSED")),
            ("reviewPending", json!(false)),
        ] {
            let mut skipped = item.clone();
            skipped[key] = value;
            skipped["awaitingMyReview"] = json!(true);
            assert!(d.reviews(&[skipped]).is_empty());
            assert_eq!(d.reviews(&[item.clone()]).len(), 1);
        }
    }

    #[test]
    fn deduplicate_background_activity_and_respect_quiet_catchup() {
        let mut d = Status::default();
        let mut event = json!({"type":"pr_merged","payload":{"repo":"org/demo","pr":{"number":23,"title":"Speed"}},"created_at":"1"});
        assert!(d.activity(&event, false).is_none());
        event["payload"] = json!(event["payload"].to_string());
        assert!(d.activity(&event, true).is_none());
        event["created_at"] = json!("2");
        assert_eq!(d.activity(&event, true).unwrap().body, "#23 Speed");
        let quiet = json!({"type":"pr_opened","payload":"{\"quiet\":true}"});
        assert!(d.activity(&quiet, true).is_none());
        let counts = json!({"type":"prs_caught_up","payload":{"opened":3,"closed":1,"merged":0}});
        assert_eq!(
            d.activity(&counts, true).unwrap().body,
            "3 opened · 1 closed"
        );
        for n in 0..512 {
            event["created_at"] = json!(format!("t{n}"));
            let _ = d.activity(&event, true);
        }
        assert_eq!(d.tracker.seen.len(), 256);
    }
}
