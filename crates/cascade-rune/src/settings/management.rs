//! Settings operations use the current snapshot again after confirmation.
//! A dismissed pairing code is never stored in the preferences file.
use super::*;
#[derive(Debug, Clone, PartialEq)]
pub enum Operation {
    Host(bool),
    Open,
    Close,
    Pair,
    Revoke(String),
    Forget(String),
    Hook(String, bool),
    FixForwarder(String),
    Cleanup(Value),
    ClearLogs(String),
}
impl Operation {
    pub fn delete(&self) -> bool {
        matches!(
            self,
            Self::Close | Self::Revoke(_) | Self::Forget(_) | Self::Hook(_, false)
        )
    }
}
#[derive(Clone, Debug, PartialEq)]
pub enum PairTarget {
    Address,
    Nearby(String),
}
impl Settings {
    pub fn cancel_pair(&mut self) {
        self.pair_target = None;
        self.address = TextEdit::default();
        self.code = TextEdit::default();
    }
    pub fn pair_entry(&mut self, target: PairTarget) {
        let closing = self.pair_target.as_ref() == Some(&target);
        self.cancel_pair();
        if closing {
            return;
        }
        if let PairTarget::Nearby(id) = &target {
            let Some(mac) = self.nearby.iter().find(|m| m.id == *id) else {
                return;
            };
            if self.remote["fingerprint"] == *id || list(&self.peers).iter().any(|p| p["id"] == *id)
            {
                return;
            }
            self.address = TextEdit::new(&mac.address);
        }
        self.pair_target = Some(target);
    }
    pub fn pair_code(&self) -> Option<String> {
        let address = self.address.text.trim();
        if address.is_empty() {
            return None;
        }
        if let PairTarget::Nearby(id) = self.pair_target.as_ref()?
            && (self.remote["fingerprint"] == *id
                || list(&self.peers).iter().any(|p| p["id"] == *id)
                || !self
                    .nearby
                    .iter()
                    .any(|m| m.id == *id && m.address == address))
        {
            return None;
        }
        let code: String = self
            .code
            .text
            .chars()
            .filter(char::is_ascii_digit)
            .take(7)
            .collect();
        (code.len() == 6).then_some(code)
    }
}

pub struct Pairing {
    pub remaining: u64,
    pub attempts: Option<u64>,
    pub expires: f64,
    pub code: String,
    pub addresses: String,
    pub qr: Option<rune::OwnedIcon>,
}
impl Pairing {
    pub fn tick(&mut self, now: f64, tx: &mut Tx) -> bool {
        let next = (self.expires - now).ceil().max(0.) as u64;
        let changed = next != self.remaining;
        self.remaining = next;
        if next > 0 {
            tx.wake_at_key(crate::wakes::PAIRING, self.expires - (next - 1) as f64);
        }
        changed
    }

    pub fn new(v: &Value, now: f64) -> Self {
        let link = field(v, "link");
        let addresses = url::Url::parse(link)
            .ok()
            .map(|u| {
                u.query_pairs()
                    .filter(|(k, _)| k == "at")
                    .map(|(_, v)| v.into_owned())
                    .collect::<Vec<_>>()
                    .join(" · ")
            })
            .unwrap_or_default();
        let qr = qrcode::QrCode::new(link.as_bytes())
            .ok()
            .filter(|_| !link.is_empty())
            .map(|qr| {
                let svg = qr
                    .render::<qrcode::render::svg::Color>()
                    .dark_color(qrcode::render::svg::Color("currentColor"))
                    .light_color(qrcode::render::svg::Color("none"))
                    .build();
                rune::OwnedIcon::svg(uuid::Uuid::new_v4().to_string(), svg)
            });
        Self {
            remaining: v["seconds"].as_u64().unwrap_or_default(),
            attempts: None,
            code: field(v, "code").into(),
            addresses,
            qr,
            expires: now + v["seconds"].as_u64().unwrap_or_default() as f64,
        }
    }
}
impl Model {
    pub fn in_settings(&self, section: Section) -> bool {
        self.form.sheet == Sheet::Settings && self.settings.section == section
    }
    pub fn unused(&self, tree: &Value) -> bool {
        let path = field(tree, "path");
        tree["inUse"] == false
            && !path.is_empty()
            && path != field(tree, "workspace")
            && !self.library.tasks.iter().any(|task| task.worktree == path)
    }
    fn management_request(&self, op: &Operation) -> Option<(String, Value)> {
        use Operation::*;
        let s = &self.settings;
        let valid = |id: &str| {
            !id.is_empty()
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        };
        let exists =
            |rows: &Value, id: &str| valid(id) && list(rows).iter().any(|item| item["id"] == id);
        let section = match op {
            Cleanup(_) => Section::Worktrees,
            ClearLogs(_) => Section::Activity,
            Hook(..) | FixForwarder(_) => Section::Integrations,
            _ => Section::Remote,
        };
        let setup_hook = self.form.sheet == Sheet::Welcome
            && self.form.setup_page == 2
            && matches!(op, Hook(..));
        if !self.in_settings(section) && !setup_hook {
            return None;
        }
        Some(match op {
            ClearLogs(category)
                if self.connected
                    && s.activity.category() == category
                    && s.activity.confirmation.as_ref() == Some(category) =>
            {
                ("/api/logs/clear".into(), json!({"category":category}))
            }
            Host(enable) if s.remote["enabled"] == !*enable => (
                format!("/api/remote/{}", if *enable { "enable" } else { "disable" }),
                json!({}),
            ),
            Open if s.remote["enabled"] == true && s.pairing.is_none() => {
                ("/api/remote/pairing".into(), json!({}))
            }
            Close if s.pairing.is_some() => ("/api/remote/pairing".into(), Value::Null),
            Pair => (
                "/api/remote/peers/pair".into(),
                json!({"code":s.pair_code()?,"address":s.address.text.trim()}),
            ),
            Revoke(id) if exists(&s.clients, id) => {
                (format!("/api/remote/clients/{id}"), Value::Null)
            }
            Forget(id) if exists(&s.peers, id) => (format!("/api/remote/peers/{id}"), Value::Null),
            FixForwarder(repo)
                if !repo.is_empty()
                    && s.draft.webhooks
                    && !self.requests.pending.contains_key(&Read::Forwarders)
                    && s.forwarders["forwardWebhooks"] == true
                    && list(&s.forwarders["projects"])
                        .iter()
                        .any(|p| field(p, "repo") == repo && p["state"] == "hookExists") =>
            {
                ("/api/forwarders/fix".into(), json!({"repo":repo}))
            }
            Hook(id, enable)
                if (matches!(id.as_str(), "claude" | "codex")
                    || (!setup_hook && id == "claude-statusline"))
                    && matches!(
                        (field(&s.hooks, id), enable),
                        ("absent" | "outdated", true) | ("installed" | "outdated", false)
                    ) =>
            {
                (
                    format!("/api/agent-hooks/{id}"),
                    if *enable { json!({}) } else { Value::Null },
                )
            }
            Cleanup(tree) if self.unused(tree) && list(&s.worktrees).contains(tree) => {
                if tree["projectId"].is_null() && tree["workspace"].is_null() {
                    (
                        "/api/worktrees/leftover/remove".into(),
                        json!({"path":tree["path"]}),
                    )
                } else if !field(tree, "workspace").is_empty()
                    && !field(tree, "projectId").is_empty()
                {
                    (
                        "/api/worktree/remove".into(),
                        json!({"path":tree["workspace"],"worktree":tree["path"],"projectId":tree["projectId"],"cleanup":true,"force":true}),
                    )
                } else {
                    return None;
                }
            }
            _ => return None,
        })
    }
}
impl State {
    pub fn manage(&mut self, op: Operation) {
        let Some((path, body)) = self.model.management_request(&op) else {
            self.model.error = "The selection changed. Refresh Settings and try again.".into();
            return;
        };
        self.post(Write::Manage(op), &path, body)
    }
    pub fn managed(&mut self, op: Operation, v: Value, tx: &mut Tx) {
        use Operation::*;
        let s = &mut self.model.settings;
        match op {
            ClearLogs(category) => {
                self.model.requests.pending.remove(&Read::Logs);
                self.model.requests.pending.remove(&Read::LogCategories);
                s.activity.confirmation = None;
                s.activity.pending_refresh = false;
                self.model
                    .library
                    .logs
                    .retain(|e| category != "all" && e.category != category);
                if self.model.in_settings(Section::Activity) {
                    self.read(Read::Logs, false);
                }
            }
            Cleanup(_) => self.read(Read::Worktrees, false),
            FixForwarder(_) => {
                self.model.requests.pending.remove(&Read::Forwarders);
                s.forwarders = Value::Null;
                self.read(Read::Forwarders, false);
            }
            Hook(..) => {
                self.model.requests.pending.remove(&Read::Hooks);
                s.hooks = v["status"].clone()
            }
            Host(enabled) => {
                s.remote = v;
                if !enabled {
                    s.pairing = None;
                    self.retire_inputs(tx);
                }
                self.follow_host();
                self.report_host();
                self.read(Read::Remote, false)
            }
            Open => {
                let mut pairing = Pairing::new(&v, tx.clock());
                pairing.tick(tx.clock(), tx);
                s.pairing = Some(pairing);
                self.read(Read::Pairing, false);
            }
            Close => {
                s.pairing = None;
                tx.cancel_wake(crate::wakes::PAIRING);
            }
            Pair | Forget(_) => {
                s.cancel_pair();
                self.read(Read::Peers, false)
            }
            Revoke(_) => {
                self.retire_inputs(tx);
                self.read(Read::Clients, false)
            }
        }
    }
    pub fn leave_remote(&mut self) {
        self.model.settings.cancel_pair();
        self.model.requests.pending.remove(&Read::Pairing);
        if self.model.settings.pairing.take().is_some() {
            self.issue(api::Request {
                target: Target::Hook,
                method: "DELETE",
                path: "/api/remote/pairing".into(),
                body: Value::Null,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pairing_requires_an_open_entry_and_six_digits_at_the_selected_address() {
        let mut s = State::new();
        let m = &mut s.model;
        m.connected = true;
        m.form.sheet = Sheet::Settings;
        m.settings.section = Section::Remote;
        m.settings.address = TextEdit::new("old.local:42");
        m.settings.code = TextEdit::new("111111");
        assert!(m.management_request(&Operation::Pair).is_none());
        m.settings.pair_entry(PairTarget::Address);
        assert!(m.settings.address.text.is_empty() && m.settings.code.text.is_empty());
        m.settings.address = TextEdit::new(" mini.local:6543  ");
        for code in ["", "12345", "1234567", "１２３４５６"] {
            m.settings.code = TextEdit::new(code);
            assert!(m.management_request(&Operation::Pair).is_none());
        }
        m.settings.code = TextEdit::new("023 456");
        let (path, body) = m.management_request(&Operation::Pair).unwrap();
        assert_eq!(path, "/api/remote/peers/pair");
        assert_eq!(body, json!({"code":"023456","address":"mini.local:6543"}));
        assert!(
            !serde_json::to_string(&m.prefs)
                .unwrap()
                .contains("mini.local")
        );
        m.settings.pair_entry(PairTarget::Address);
        assert!(m.settings.pair_target.is_none() && m.settings.code.text.is_empty());
        m.settings.pair_entry(PairTarget::Nearby("gone".into()));
        assert!(m.settings.pair_target.is_none());
        m.reduce(Action::ToggleKeepAwake);
        assert!(!m.prefs.keep_awake);
        m.settings.remote = json!({"enabled":true});
        m.reduce(Action::ToggleKeepAwake);
        assert!(m.prefs.keep_awake);
        m.settings.section = Section::General;
        m.reduce(Action::ToggleKeepAwake);
        assert!(m.prefs.keep_awake);
    }

    #[test]
    fn pairing_tick_skips_redraws_and_shortens_when_backend_expires_earlier() {
        let mut p = Pairing::new(&json!({"code":"012345","seconds":90}), 10.);
        let mut tx = Tx::default();
        assert!(!p.tick(10.01, &mut tx));
        assert!(p.tick(11., &mut tx));
        assert_eq!(p.remaining, 89);
        assert!(!p.tick(11.2, &mut tx));
        p.expires = 14.;
        assert!(p.tick(11.7, &mut tx));
        assert_eq!(p.remaining, 3);
        assert!(p.tick(15., &mut tx));
        assert_eq!(p.remaining, 0);
    }
}
