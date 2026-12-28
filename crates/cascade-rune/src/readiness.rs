//! What the backend says about the world around a session: a service that does
//! not answer, a worktree its IDE still prepares, a simulator an agent drives.
use super::*;

/// A worktree's IDE preparation, kept only while there is something to say.
#[derive(Clone, Debug, PartialEq)]
pub struct Warmup {
    pub failed: bool,
    pub label: String,
}
impl Model {
    fn receive_warmup(&mut self, v: &Value) {
        let root = field(v, "worktree");
        if root.is_empty() {
            return;
        }
        match field(v, "status") {
            status @ ("running" | "failed") => {
                self.warmups.insert(
                    root.into(),
                    Warmup {
                        failed: status == "failed",
                        label: field(v, "label").into(),
                    },
                );
            }
            _ => {
                self.warmups.remove(root);
            }
        }
    }
    /// What stands beside the session's title.
    pub fn warmup(&self) -> Option<(bool, String)> {
        let w = self.warmups.get(&self.task()?.worktree)?;
        Some((
            w.failed,
            if w.failed { trf("%@ failed", &[&w.label]) } else { trf("%@…", &[&w.label]) },
        ))
    }
}
impl State {
    /// Prepares the checkout being opened. The backend joins repeated asks, and
    /// a build under way resolves the same packages itself.
    pub fn warm_ide(&mut self) {
        let (Some(task), Some(project)) = (self.model.task(), self.model.task_project()) else {
            return;
        };
        let root = task.worktree.clone();
        let kind = Read::Warmup(root.clone());
        if root.is_empty()
            || project.ide.is_empty()
            || self.api.is_none()
            || self.product.active() && self.product.root == root
            || self.model.warmups.get(&root).is_some_and(|w| !w.failed)
            || self.model.requests.pending.contains_key(&kind)
        {
            return;
        }
        let body = json!({"path":root,"rel":project.ide_target,"ide":project.ide});
        self.start_read(kind, "/api/ide/warmup".into(), body)
    }
    /// Handles the reports that are about readiness. False for any other.
    pub fn readiness_event(&mut self, e: &Value, tx: &mut Tx) -> bool {
        match field(e, "type") {
            "control" => self.control(e),
            "upstream" => self.read(Read::Upstreams, false),
            "ide-warmup" => self.model.receive_warmup(e),
            "device-open-pane" => {
                let (owner, udid) = (field(e, "owner"), field(e, "udid"));
                if !owner.is_empty() && !udid.is_empty() {
                    self.agent_devices.insert(owner.into(), udid.into());
                    self.open_agent_device(tx)
                }
            }
            _ => return false,
        }
        true
    }
    /// Shows the simulator an agent drove, now or once its session is opened.
    pub fn open_agent_device(&mut self, tx: &mut Tx) {
        if self.agent_devices.is_empty() || self.model.form.sheet != Sheet::Closed {
            return;
        }
        let folder = self.model.folder();
        let resolved = std::fs::canonicalize(folder)
            .ok()
            .and_then(|p| p.to_str().map(str::to_owned));
        let udid = self
            .agent_devices
            .remove(folder)
            .or_else(|| self.agent_devices.remove(&resolved?));
        if let Some(udid) = udid {
            self.show_device(udid, tx)
        }
    }
    pub fn readiness_received(&mut self, kind: &Read, result: Result<Value, String>) {
        match (kind, result) {
            // A reply that did not come says nothing about GitHub.
            (Read::Upstreams, Ok(v)) => self.model.github_down = !v["github"].is_null(),
            (Read::Warmup(root), Ok(mut v)) => {
                // Events name the resolved folder, the session the one it was given.
                if v.is_object() {
                    v["worktree"] = json!(root)
                }
                self.model.receive_warmup(&v)
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session() -> (State, mpsc::Receiver<api::Request>, Tx) {
        let mut s = State::new();
        let mut tx = Tx::default();
        preview::dashboard(&mut s);
        let task = &mut s.model.library.tasks[0];
        task.worktree = "/work/one".into();
        let (id, project) = (task.id.clone(), task.project_id.clone());
        let p = s.model.library.projects.iter_mut().find(|p| p.info.id == project).unwrap();
        p.info.ide = "xcode".into();
        p.info.ide_target = "App.xcodeproj".into();
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.model.connected = true;
        s.visible = true;
        s.focused = true;
        s.act(Action::Select(Page::Task(id)), &mut tx);
        (s, requests, tx)
    }
    #[test]
    fn opening_a_session_warms_its_ide_once_and_says_how_it_goes() {
        let (mut s, requests, mut tx) = session();
        let ask = requests.try_iter().find(|r| r.path == "/api/ide/warmup").unwrap();
        assert_eq!(
            ask.body,
            json!({"path":"/work/one","rel":"App.xcodeproj","ide":"xcode"})
        );
        s.warm_ide();
        assert!(requests.try_iter().all(|r| r.path != "/api/ide/warmup"));
        let label = "Resolving Swift packages";
        s.reply(
            ask.target,
            Ok(json!({"worktree":"/private/work/one","status":"running","label":label})),
            &mut tx,
        );
        assert_eq!(s.model.warmup(), Some((false, format!("{label}…"))));
        let mut event = json!({"type":"ide-warmup","worktree":"/work/one","status":"failed","label":label});
        s.event(event.clone(), &mut tx);
        assert_eq!(s.model.warmup(), Some((true, format!("{label} failed"))));
        event["status"] = json!("ready");
        s.event(event, &mut tx);
        assert_eq!(s.model.warmup(), None);
    }
    #[test]
    fn an_outage_is_told_until_github_answers() {
        let (mut s, requests, mut tx) = session();
        let mut hear = |v: Value| {
            s.event(json!({"type":"upstream","name":"github","reachable":v.is_null()}), &mut tx);
            let ask = requests.try_iter().find(|r| r.path == "/api/upstreams").unwrap();
            s.reply(ask.target, Ok(json!({"github":v,"jira":null})), &mut tx);
            ui::dashboard_warnings(&s.model)
        };
        let told = hear(json!({"retryIn":30}));
        assert_eq!(told[0], "GitHub is not answering. Showing saved pull requests.");
        assert!(!hear(Value::Null).contains(&told[0]));
    }
    #[test]
    fn a_driven_simulator_opens_in_its_own_session_only() {
        let (mut s, _requests, mut tx) = session();
        s.event(
            json!({"type":"device-open-pane","owner":"/work/two","udid":"B","reason":"agent-tool"}),
            &mut tx,
        );
        assert!(s.viewer.is_none());
        s.event(
            json!({"type":"device-open-pane","owner":"/work/one","udid":"A","reason":"agent-tool"}),
            &mut tx,
        );
        assert!(s.viewer.is_some());
        s.model.library.tasks[1].worktree = "/work/two".into();
        let other = Page::Task(s.model.library.tasks[1].id.clone());
        s.act(Action::Select(other), &mut tx);
        assert!(s.viewer.is_some());
        assert!(s.agent_devices.is_empty());
    }
}
