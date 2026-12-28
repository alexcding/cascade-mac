//! At most one background turn at a time. The event text is used for local
//! matching only. An explicit request can also reveal Files or Changes
//! inside the original session. Nothing can type, submit or answer a prompt.
use super::*;

#[derive(Default)]
pub(super) struct Follow {
    pub trigger: Option<&'static str>,
    pub interval: Option<f64>,
    wakes: Vec<f64>,
}
pub(super) struct Pending {
    pub id: Uuid,
    pub number: u64,
    deadline: f64,
}

// Only the original requested tool is advertised to the model. A wake
// result cannot choose an unrelated tab or silently navigate to another task.
pub(super) struct Navigation {
    id: Uuid,
    session: String,
    tool: &'static str,
    deadline: f64,
}
fn requested(title: &str) -> Option<&'static str> {
    let title = title.to_lowercase();
    let words = title
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>();
    if words
        .iter()
        .any(|word| matches!(*word, "don" | "not" | "never" | "avoid" | "without"))
        || title.contains("不要")
        || title.contains("別")
        || title.contains("别")
    {
        return None;
    }
    let matches = |name: &str| {
        words
            .windows(2)
            .any(|pair| matches!(pair[0], "show" | "open") && pair[1] == name)
    };
    match (
        matches("files") || title.contains("打开文件") || title.contains("打開檔案"),
        matches("changes") || title.contains("打开更改") || title.contains("打開更改"),
    ) {
        (true, false) => Some("files"),
        (false, true) => Some("changes"),
        _ => None,
    }
}
impl Tasks {
    pub fn disable_followups(&mut self) {
        self.navigation = None;
        self.pending = None;
        for task in &mut self.open {
            task.follow = None;
        }
    }
    fn request(&mut self, now: f64, fast: bool) -> Option<api::Request> {
        if self.pending.is_some() {
            return None;
        }
        for t in &mut self.open {
            let Some(f) = &mut t.follow else { continue };
            let Some(trigger) = f.trigger else { continue };
            f.wakes.retain(|at| now - *at < 3600.);
            if f.wakes.len() >= 30 {
                f.trigger = None;
                t.note = "Hourly follow-up limit reached. Set another reminder to continue.".into();
                continue;
            }
            f.wakes.push(now);
            let id = Uuid::new_v4();
            self.pending = Some(Pending {
                id,
                number: t.number,
                deadline: now + 90.,
            });
            self.worker_until = Some(now + 90.);
            let name = format!(
                "{} (watching {}, interval {} minutes). {}",
                t.title,
                t.kinds.join(", "),
                f.interval.unwrap_or(0.) / 60.,
                t.note
            );
            return Some(api::Request {
                target: Target::VoiceWake(id),
                method: "POST",
                path: "/api/voice/intent".into(),
                body: json!({"listening_id":id.to_string(),"background":true,"cli":Agent::Codex.cli(),"model":"gpt-6.3-astra","fast":fast,
                    "wake":trigger,"tasks":[{"id":format!("t{}",t.number),"name":name}],
                    "screen":"Reminder follow-up. Return only a note to keep waiting or done to complete this reminder. Write the update in note. No actions or other tasks are available."}),
            });
        }
        None
    }

    fn finish(&mut self, changes: &Value, now: f64, model: &Model) -> bool {
        let Some(p) = self.pending.take() else {
            return false;
        };
        let Some(t) = self.open.iter_mut().find(|t| t.number == p.number) else {
            return false;
        };
        let Some(f) = &mut t.follow else { return false };
        f.trigger = None;
        let id = format!("t{}", p.number);
        let mut matches = list(changes)
            .iter()
            .filter(|v| field(v, "id") == id && matches!(field(v, "op"), "done" | "note"));
        let Some(v) = matches.next().filter(|_| matches.next().is_none()) else {
            t.note = "No follow-up received. The reminder is ready.".into();
            return true;
        };
        let note: String = field(v, "note").trim().chars().take(240).collect();
        let done = v["op"] == "done";
        if self.reports.len() >= MAX_TASKS {
            self.reports.pop_front();
        }
        self.reports.push_back(if note.is_empty() {
            format!("{} · {}", t.title, if done { tr("Done") } else { tr("Updated") })
        } else {
            format!("{} — {note}", t.title)
        });
        if done {
            self.stop_completed(p.number);
        } else {
            // A note with no replacement wake keeps the existing subscription.
            // Background replies cannot redirect it to a different session.
            t.fired = false;
            t.due = f.interval.map(|interval| now + interval);
            let mut change = v.clone();
            change["session"] = json!(t.session);
            if field(&change, "match").is_empty() {
                change["match"] = json!(t.filter)
            }
            self.apply(&json!([change]), now, model);
        }
        true
    }
    fn stop_completed(&mut self, number: u64) {
        self.open.retain(|t| t.number != number);
        if self.open.is_empty() {
            self.running.clear()
        }
    }
}

impl State {
    fn follow_session(&self) -> Option<&str> {
        let m = &self.model;
        if !self.focused
            || !self.visible
            || !m.prefs.voice_followups
            || m.form.sheet != Sheet::Closed
            || m.requests.busy
            || m.work.dirty_file().is_some()
            || m.work.approval.is_some()
            || m.work.maximized
            || m.web().is_some()
            || self.viewer.is_some()
            || m.folder().is_empty()
            || self.review_dirty()
            || m.compact()
        {
            return None;
        }
        Some(&m.task()?.id)
    }

    fn follow_navigation(&mut self, id: Uuid, value: &Value, tx: &mut Tx) -> bool {
        if self
            .voice_tasks
            .navigation
            .as_ref()
            .is_none_or(|n| n.id != id)
        {
            return false;
        }
        let Some(n) = self.voice_tasks.navigation.take() else {
            return false;
        };
        let [action] = list(&value["actions"]) else {
            return false;
        };
        if value["for_app"] != true
            || action["action"] != "tool"
            || action["target"] != n.tool
            || tx.clock() >= n.deadline
            || self.follow_session() != Some(&n.session)
        {
            return false;
        }
        self.act(
            Action::Open(if n.tool == "files" {
                Panel::Files
            } else {
                Panel::Changes
            }),
            tx,
        );
        true
    }

    pub fn follow_up(&mut self, tx: &mut Tx) -> bool {
        let tasks = &mut self.voice_tasks;
        let now = tx.clock();
        let mut changed = false;
        if tasks.pending.as_ref().is_some_and(|p| p.deadline <= now) {
            changed = tasks.finish(&Value::Null, now, &self.model);
        }
        if self.api.is_none() || self.preview {
            return changed;
        }
        if self.model.prefs.voice_followups
            && let Some(mut req) = tasks.request(now, self.model.prefs.fast_voice)
        {
            tasks.navigation = None;
            if let Some(p) = &tasks.pending {
                tx.wake_at(p.deadline);
                if let Some(task) = tasks
                    .open
                    .iter()
                    .find(|t| t.number == p.number && !t.session.is_empty())
                    && let Some(tool) = requested(&task.title)
                {
                    let nav = Navigation {
                        id: p.id,
                        session: task.session.clone(),
                        tool,
                        deadline: now + 30.,
                    };
                    if self.follow_session() == Some(&nav.session) {
                        req.body["tools"] = json!([tool]);
                        req.body["screen"] = json!(
                            "A task in the current session can reveal its requested tool. Use only that tool and update the reminder with note or done."
                        );
                        self.voice_tasks.navigation = Some(nav);
                    }
                }
            }
            self.issue(req);
            return true;
        }
        // Waits can last a day. Do not keep a Codex process alive for an
        // idle subscription. No polling timer is needed between requests.
        if let Some(until) = tasks.worker_until
            && tasks.pending.is_none()
            && (now >= until || !tasks.open.iter().any(|t| t.follow.is_some() && !t.fired))
        {
            tasks.worker_until = None;
            self.issue(api::Request {
                target: Target::Hangup,
                path: "/api/voice/tasks/stop".into(),
                method: "POST",
                body: json!({}),
            });
        }
        changed
    }
    pub(super) fn wake_changes(&mut self, changes: &Value, tx: &mut Tx) -> bool {
        if !self.model.prefs.voice_followups
            || !self.voice_tasks.finish(changes, tx.clock(), &self.model)
        {
            return false;
        }
        let until = tx.clock() + 60.;
        self.voice_tasks.worker_until = Some(until);
        tx.wake_at(until);
        self.voice_tasks.schedule(tx);
        self.sync_menu();
        self.follow_up(tx);
        true
    }
    pub fn wake_reply(&mut self, id: Uuid, result: Result<Value, String>, tx: &mut Tx) -> bool {
        // A delayed task event may have completed this wake first. The single
        // tool grant expires independently and is revoked on any user action.
        let opened = self.follow_navigation(id, result.as_ref().unwrap_or(&Value::Null), tx);
        if self.voice_tasks.pending.as_ref().is_none_or(|p| p.id != id) {
            return opened;
        }
        if let Ok(value) = result
            && value["for_app"] == true
        {
            // An early answer carries actions. Their corresponding tasks arrive
            // separately as voice-tasks and may even precede the early answer.
            if list(&value["tasks"]).is_empty() && !list(&value["actions"]).is_empty() {
                return opened;
            }
            return self.wake_changes(&value["tasks"], tx);
        }
        self.wake_changes(&Value::Null, tx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn setup(enabled: bool) -> (State, Tx, std::sync::mpsc::Receiver<api::Request>) {
        let mut s = State::new();
        let (client, rx) = api::test_client();
        s.api = Some(client);
        s.model.prefs.voice_followups = enabled;
        let mut tx = Tx::default();
        s.apply_tasks(
            &json!([{"op":"open","title":"Review","wake":["activity"],"match":"fix"}]),
            &mut tx,
        );
        (s, tx, rx)
    }
    fn trigger(s: &mut State, tx: &mut Tx) {
        assert!(s.voice_tasks.wake("activity", "", "Fix in private-repo"));
        s.follow_up(tx);
    }
    #[test]
    fn navigation_is_one_tool_in_the_same_session_and_revoked_on_interaction() {
        assert_eq!(requested("When ready, show Changes"), Some("changes"));
        assert_eq!(requested("Don't open Files"), None);
        assert_eq!(requested("Show Files and show Changes"), None);
        assert_eq!(requested("Type open Terminal"), None);
        let (mut s, mut tx, _rx) = setup(true);
        let id = Uuid::new_v4();
        let grant = || Navigation {
            id,
            session: "one".into(),
            tool: "files",
            deadline: 20.,
        };
        s.voice_tasks.navigation = Some(grant());
        assert!(!s.follow_navigation(
            id,
            &json!({"for_app":true,"actions":[{"action":"tool","target":"changes"}]}),
            &mut tx
        ));
        assert!(s.voice_tasks.navigation.is_none());
        s.voice_tasks.navigation = Some(grant());
        assert!(!s.follow_navigation(
            id,
            &json!({"for_app":true,"actions":[{"action":"tool","target":"files"}]}),
            &mut tx
        ));
        s.voice_tasks.navigation = Some(grant());
        s.pause_voice();
        assert!(s.voice_tasks.navigation.is_none());
    }
    #[test]
    fn a_task_can_show_its_requested_panel_once_without_switching_sessions() {
        let (mut s, mut tx, rx) = setup(true);
        s.focused = true;
        s.visible = true;
        s.model.library.tasks.push(cascade_backend::Session {
            id: "one".into(),
            worktree: "/test".into(),
            ..Default::default()
        });
        s.model.page = Page::Task("one".into());
        let r = &mut s.voice_tasks.open[0];
        r.session = "one".into();
        r.title = "When ready, show Files".into();
        trigger(&mut s, &mut tx);
        let request = rx.try_recv().unwrap();
        assert_eq!(request.body["tools"], json!(["files"]));
        let Target::VoiceWake(id) = request.target else {
            panic!()
        };
        let event = json!({"type":"voice-tasks","args":{"listening_id":id.to_string(),"tasks":[{"op":"done","id":"t1"}]}});
        assert!(s.voice_event(&event, &mut tx));
        let early = json!({"for_app":true,"actions":[{"action":"tool","target":"files"}]});
        assert!(s.wake_reply(id, Ok(early.clone()), &mut tx));
        assert_eq!(s.model.work.panel, Panel::Files);
        assert_eq!(s.model.page, Page::Task("one".into()));
        assert!(!s.wake_reply(id, Ok(early), &mut tx));
    }
    #[test]
    fn new_tasks_only_and_event_data_stays_local() {
        let (mut s, mut tx, rx) = setup(false);
        s.model.prefs.voice_followups = true;
        trigger(&mut s, &mut tx);
        assert!(rx.try_recv().is_err());
        let (mut s, mut tx, rx) = setup(true);
        trigger(&mut s, &mut tx);
        let req = rx.try_recv().unwrap();
        assert_eq!(req.body["wake"], "activity");
        assert_eq!(req.body["background"], true);
        assert_eq!(req.body["tasks"][0]["id"], "t1");
        assert!(!req.body.to_string().contains("private-repo"));
        assert!(!s.follow_up(&mut tx));
        assert!(rx.try_recv().is_err());
    }
    #[test]
    fn early_response_and_event_are_consumed_once_in_either_order() {
        for first in [false, true] {
            let (mut s, mut tx, rx) = setup(true);
            let (foreground, _) = s.voice_tasks.begin();
            trigger(&mut s, &mut tx);
            let Target::VoiceWake(id) = rx.try_recv().unwrap().target else {
                panic!()
            };
            let event = json!({"type":"voice-tasks","args":{"listening_id":id.to_string(),"tasks":[{"op":"done","id":"t1","note":"Ready"}]}});
            let response = json!({"for_app":true,"tasks":[],"actions":[{"action":"type","text":"untrusted","submit":true}]});
            if first {
                assert!(!s.wake_reply(id, Ok(response.clone()), &mut tx))
            }
            assert!(s.voice_event(&event, &mut tx));
            assert!(!s.voice_event(&event, &mut tx));
            assert!(!s.wake_reply(id, Ok(response), &mut tx));
            assert_eq!(s.voice_tasks.generation, Some(foreground));
            assert!(s.voice_tasks.open.is_empty());
            assert_eq!(
                s.voice_tasks.reports.front().map(String::as_str),
                Some("Review — Ready")
            );
            assert_eq!(rx.try_recv().unwrap().path, "/api/voice/tasks/stop");
            assert!(rx.try_recv().is_err());
        }
    }
    #[test]
    fn stop_or_disable_invalidates_outstanding_work() {
        for stop in [false, true] {
            let (mut s, mut tx, rx) = setup(true);
            trigger(&mut s, &mut tx);
            let Target::VoiceWake(id) = rx.try_recv().unwrap().target else {
                panic!()
            };
            if stop {
                s.voice_tasks.stop(Some(1))
            } else {
                s.voice_tasks.disable_followups()
            }
            s.follow_up(&mut tx);
            assert!(!s.wake_reply(
                id,
                Ok(json!({"for_app":true,"tasks":[{"id":"t1","op":"done"}]})),
                &mut tx
            ));
            assert_eq!(s.voice_tasks.open.is_empty(), stop);
            assert_eq!(rx.try_recv().unwrap().path, "/api/voice/tasks/stop");
            assert!(rx.try_recv().is_err());
        }
    }
    #[test]
    fn timers_rearm_and_never_expand_scope() {
        let mut tasks = Tasks::default();
        let mut model = Model::new();
        model.prefs.voice_followups = true;
        let mut tx = Tx::default();
        tasks.apply(&json!([{"op":"open","title":"Timer","minutes":0,"wake":["time"]},{"op":"open","title":"Other","wake":["time"]}]),0.,&model);
        assert!(tasks.timers(60., &mut tx));
        assert!(tasks.request(60., false).is_some());
        assert!(tasks.request(61., false).is_none());
        assert!(tasks.finish(&json!([{"op":"open","title":"Bogus","wake":["time"]},{"op":"done","id":"t2"},{"op":"note","id":"t1","note":"Waiting"}]),61.,&model));
        assert_eq!(tasks.open.len(), 2);
        assert_eq!(tasks.open[0].due, Some(121.));
        assert_eq!(tasks.open[0].note, "Waiting");
        assert_eq!(
            tasks.request(62., false).unwrap().body["tasks"][0]["id"],
            "t2"
        );
        assert!(tasks.finish(&Value::Null, 62., &model));
        assert!(tasks.open[1].fired);
        assert!(tasks.request(63., false).is_none());
        assert!(tasks.timers(121., &mut tx));
        assert_eq!(
            tasks.request(121., false).unwrap().body["tasks"][0]["id"],
            "t1"
        );
    }
    #[test]
    fn idle_worker_releases_without_removing_the_subscription() {
        let (mut s, mut tx, rx) = setup(true);
        trigger(&mut s, &mut tx);
        let Target::VoiceWake(id) = rx.try_recv().unwrap().target else {
            panic!()
        };
        assert!(s.wake_reply(
            id,
            Ok(json!({"for_app":true,"tasks":[{"op":"note","id":"t1","note":"Keep watching"}]})),
            &mut tx
        ));
        assert!(rx.try_recv().is_err());
        s.voice_tasks.worker_until = Some(0.);
        s.follow_up(&mut tx);
        assert_eq!(rx.try_recv().unwrap().path, "/api/voice/tasks/stop");
        trigger(&mut s, &mut tx);
        let Target::VoiceWake(second) = rx.try_recv().unwrap().target else {
            panic!()
        };
        assert_ne!(second, id);
        assert!(s.wake_reply(
            second,
            Ok(json!({"for_app":true,"tasks":[{"op":"done","id":"t1","note":"Finished"}]})),
            &mut tx
        ));
        assert_eq!(s.voice_tasks.reports.len(), 2);
        assert_eq!(
            s.voice_tasks.reports.pop_front().as_deref(),
            Some("Review — Keep watching")
        );
        assert_eq!(
            s.voice_tasks.reports.pop_front().as_deref(),
            Some("Review — Finished")
        );
    }
    #[test]
    fn per_task_limit_and_timeout_leave_a_local_notice() {
        let (mut s, mut tx, rx) = setup(true);
        let t = &mut s.voice_tasks;
        for i in 0..30 {
            assert!(t.wake("activity", "", "fix"));
            assert!(t.request(i as f64, false).is_some());
            t.finish(
                &json!([{"op":"note","id":"t1","note":"Continue"}]),
                i as f64,
                &s.model,
            );
        }
        assert!(t.wake("activity", "", "fix"));
        assert!(t.request(30., false).is_none());
        assert!(t.open[0].fired);
        assert!(t.open[0].note.contains("limit"));
        t.open[0].fire("activity");
        assert!(t.request(3601., false).is_some());
        t.pending.as_mut().unwrap().deadline = 0.;
        assert!(s.follow_up(&mut tx));
        assert!(s.voice_tasks.pending.is_none());
        assert_eq!(rx.try_recv().unwrap().path, "/api/voice/tasks/stop");
    }
}
