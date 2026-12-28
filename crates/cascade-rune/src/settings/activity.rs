//! Activity is a bounded local log snapshot. A category and severity select
//! the server read. Text search never leaves the window.
use super::*;
use rune::machine::Effects;

pub const LIMIT: usize = 200;

#[derive(Default)]
pub struct Activity {
    pub categories: Vec<String>,
    pub category: String,
    pub errors_only: bool,
    pub loaded: bool,
    pub confirmation: Option<String>,
    pub pending_refresh: bool,
}
impl Activity {
    pub fn category(&self) -> &str {
        if self.category.is_empty() {
            "event"
        } else {
            &self.category
        }
    }
    pub fn categories(&self) -> impl Iterator<Item = &str> {
        ["all", "event"]
            .into_iter()
            .chain(self.categories.iter().map(String::as_str))
            .chain(std::iter::once(self.category()).filter(|c| {
                !matches!(*c, "all" | "event") && !self.categories.iter().any(|name| name == c)
            }))
    }
    pub fn set_categories(&mut self, mut names: Vec<String>) {
        names.retain(|name| !name.is_empty() && !matches!(name.as_str(), "all" | "event"));
        names.sort_unstable();
        names.dedup();
        self.categories = names;
    }
    pub fn path(&self) -> String {
        let limit = LIMIT.to_string();
        let mut args = vec![("category", self.category()), ("limit", &limit)];
        if self.errors_only {
            args.push(("level", "error"))
        }
        api::query("/api/logs", &args)
    }
}

pub fn category_label(category: &str) -> String {
    match category {
        "event" => tr("Activity"),
        "all" => tr("All logs"),
        "worktree" => tr("Worktrees"),
        "webhook" => tr("Webhooks"),
        "agent" => tr("Agents"),
        _ => return capitalize(category),
    }
    .into()
}
fn capitalize(s: &str) -> String {
    let mut result = s.replace('_', " ");
    if let Some(first) = result.get_mut(..1) {
        first.make_ascii_uppercase()
    }
    result
}

#[derive(Debug)]
pub struct Entry {
    pub seq: i64,
    pub category: String,
    pub level: String,
    pub title: String,
    pub detail: String,
    pub timestamp: String,
    pub link: Option<String>,
    raw: Option<String>,
    date: String,
}
impl Entry {
    pub fn new(mut row: Value) -> Self {
        let category = field(&row, "category").to_owned();
        let level = field(&row, "level").to_owned();
        let date = field(&row, "created_at").to_owned();
        let timestamp = chrono::NaiveDateTime::parse_from_str(&date, "%Y-%m-%d %H:%M:%S")
            .ok()
            .map(|d| {
                d.and_utc()
                    .with_timezone(&chrono::Local)
                    .format("%b %-d, %-I:%M %p")
                    .to_string()
            })
            .unwrap_or_else(|| date.clone());
        let (raw, payload) = match row.get_mut("payload").map(Value::take) {
            Some(Value::String(raw)) => {
                let payload = serde_json::from_str(&raw).unwrap_or(Value::Null);
                (Some(raw), payload)
            }
            Some(data) if !data.is_null() => (Some(data.to_string()), data),
            _ => (None, Value::Null),
        };
        let kind = field(&row, "type");
        let (mut title, mut detail) = desktop::activity_message(kind, &payload);
        if title.is_empty() {
            title = category_label(&category)
        }
        if detail.is_empty() || category == "remote" {
            detail = if payload.is_object() || payload.is_array() {
                serde_json::to_string_pretty(&payload).unwrap_or_default()
            } else {
                raw.clone().unwrap_or_default()
            };
        }
        let link = match kind {
            "pr_opened" | "pr_merged" | "pr_closed" => field(&payload["pr"], "url"),
            "automation_notify" | "issue_status_changed" => field(&payload, "url"),
            _ => "",
        };
        let link = url::Url::parse(link)
            .ok()
            .filter(|u| {
                matches!(u.scheme(), "https" | "http")
                    && u.has_host()
                    && u.username().is_empty()
                    && u.password().is_none()
            })
            .map(String::from);
        Self {
            seq: row["seq"].as_i64().unwrap_or_default(),
            category,
            level,
            title,
            detail,
            link,
            raw,
            date,
            timestamp,
        }
    }
    pub fn matches(&self, needle: &str) -> bool {
        needle.is_empty()
            || [&self.title, &self.detail, &self.category]
                .iter()
                .any(|s| s.to_lowercase().contains(needle))
    }
    pub fn kind(&self) -> String {
        let level = if self.level == "warn" {
            "Warning".into()
        } else {
            capitalize(&self.level)
        };
        format!("{} · {level}", category_label(&self.category))
    }
    pub fn clipboard_text(&self) -> String {
        format!(
            "{} [{}/{}] {}\n{}",
            self.date,
            self.category,
            self.level,
            self.title,
            self.raw.as_deref().unwrap_or(&self.detail)
        )
    }
}

#[derive(Clone, Debug)]
pub enum Command {
    Category(String),
    ErrorsOnly,
    Ask,
    Cancel,
    Confirm(String),
}

impl Model {
    pub fn log_command(&mut self, cmd: Command) -> Effects<Effect> {
        use Command::*;
        let mut effects = Effects::none();
        if !self.in_settings(Section::Activity) {
            return effects;
        }
        let a = &mut self.settings.activity;
        match cmd {
            Category(name) if a.categories().any(|c| c == name) && a.category() != name => {
                a.category = name
            }
            ErrorsOnly => a.errors_only ^= true,
            Ask if self.connected => {
                a.confirmation = Some(a.category().to_owned());
                return effects;
            }
            Cancel => {
                a.confirmation = None;
                self.error.clear();
                return effects;
            }
            Confirm(name)
                if self.connected
                    && a.category() == name
                    && a.confirmation.as_ref() == Some(&name) =>
            {
                effects.push(Effect::Manage(settings::Operation::ClearLogs(name)));
                return effects;
            }
            _ => return effects,
        }
        a.confirmation = None;
        a.pending_refresh = false;
        a.loaded = false;
        self.error.clear();
        self.library.logs.clear();
        self.requests.pending.remove(&Read::Logs);
        effects.push(Effect::Read(Read::Logs, false));
        effects
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn category_level_and_confirmed_clear_are_scoped_and_retire_old_reads() {
        let mut s = State::new();
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.model.connected = true;
        let mut tx = Tx::default();
        s.act(Action::Preferences(Section::Activity), &mut tx);
        let request = |path: &str| {
            requests
                .try_iter()
                .find(|r| r.path == path)
                .unwrap_or_else(|| panic!("missing request {path}"))
        };
        let labels = request("/api/logs/categories");
        let events = request("/api/logs?category=event&limit=200");
        assert_eq!(events.method, "GET");
        s.reply(
            labels.target,
            Ok(json!(["worker + pool", "event", "all", "agent", "agent"])),
            &mut tx,
        );
        assert_eq!(
            s.model.settings.activity.categories().collect::<Vec<_>>(),
            ["all", "event", "agent", "worker + pool"]
        );
        s.act(
            Action::Log(Command::Category("worker + pool".into())),
            &mut tx,
        );
        let unfiltered = request("/api/logs?category=worker+%2B+pool&limit=200");
        s.act(Action::Log(Command::ErrorsOnly), &mut tx);
        let url = "/api/logs?category=worker+%2B+pool&limit=200&level=error";
        let latest = request(url);
        let rows = || {
            Ok(
                json!([{"seq":3,"level":"error","type":"job_error","payload":"failed","category":"worker + pool"}]),
            )
        };
        assert!(!s.reply(events.target, rows(), &mut tx));
        assert!(!s.reply(unfiltered.target, rows(), &mut tx));
        s.reply(latest.target, rows(), &mut tx);
        assert_eq!(s.model.library.logs[0].detail, "failed");
        s.read(Read::Logs, false);
        let before_clear = request(url);
        s.act(
            Action::Log(Command::Confirm("worker + pool".into())),
            &mut tx,
        );
        assert!(requests.try_recv().is_err());
        s.act(Action::Log(Command::Ask), &mut tx);
        s.act(Action::Log(Command::Confirm("all".into())), &mut tx);
        assert!(requests.try_recv().is_err());
        s.act(
            Action::Log(Command::Confirm("worker + pool".into())),
            &mut tx,
        );
        let clear = request("/api/logs/clear");
        assert_eq!(clear.body, json!({"category":"worker + pool"}));
        assert_eq!(clear.method, "POST");
        s.reply(clear.target, Ok(json!({"ok":true})), &mut tx);
        assert!(s.model.library.logs.is_empty());
        assert!(!s.reply(before_clear.target, rows(), &mut tx));
        let after = request(url);
        s.act(Action::Preferences(Section::General), &mut tx);
        assert!(!s.reply(after.target, rows(), &mut tx));
        assert!(s.model.library.logs.is_empty());
    }

    #[test]
    fn activity_titles_and_clipboard_preserve_raw_context() {
        let payload=json!({"repo":"atlas/maps","pr":{"number":43,"title":"Quiet","url":"https://github.com/atlas/maps/pull/43"},"quiet":true}).to_string();
        let row = Entry::new(
            json!({"seq":1,"level":"info","type":"pr_opened","category":"event","created_at":"yesterday","payload":payload}),
        );
        assert!(row.matches("opened in maps") && row.matches("quiet"));
        assert_eq!(row.kind(), "Activity · Info");
        assert!(row.clipboard_text().ends_with(&payload));
        let mut s = State::new();
        preview::dashboard(&mut s);
        assert_eq!(
            review::Pull::from_url(&s.model, row.link.as_ref().unwrap())
                .unwrap()
                .number,
            43
        );
        for bad in [
            "https://github.com@bad.test/atlas/maps/pull/43",
            "https://github.com/atlas/no/pull/43",
            "https://github.com/atlas/maps/issues/43",
            "https://github.com/atlas/maps/pull/0",
        ] {
            assert!(review::Pull::from_url(&s.model, bad).is_none());
        }
    }

    #[test]
    fn activity_clear_cancels_inside_settings_and_filter_actions_work_at_both_sizes() {
        for size in [(760., 480.), (1000., 680.)] {
            let mut rt = app().headless_runtime(size, rune::Env::new(size.0 < 900., 1.));
            rt.update(|s, tx| {
                preview::dashboard(s);
                s.model.connected = true;
                s.act(Action::Preferences(Section::Activity), tx)
            });
            rt.frame(0.);
            rt.frame(0.2);
            rt.click("log-category");
            rt.frame(0.);
            rt.resolve_popup(Some("webhook")).unwrap();
            rt.frame(0.1);
            rt.click("log-errors");
            rt.frame(0.1);
            let a = &rt.state.model.settings.activity;
            assert!(a.errors_only && a.category() == "webhook");
            assert!(rt.find("log-2").is_some());
            rt.click("clear-logs");
            rt.frame(0.1);
            assert!(rt.find("confirm-clear-logs").is_some());
            rt.key(rune::Key::Escape.into());
            rt.frame(0.1);
            assert!(rt.state.model.in_settings(Section::Activity));
            assert!(rt.state.model.settings.activity.confirmation.is_none());
            assert!(rt.find("log-2").is_some());
        }
    }
}
