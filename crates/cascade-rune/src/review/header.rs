//! Host controls use the same snapshot the review is showing. A menu outliving
//! the visit, a new head, or a changed stack invalidates an outstanding action.
use super::*;
use cascade_chat_view::review::{ReviewStanding as Standing, ReviewSummary as Summary};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Change {
    Approve,
    Ready,
    Draft,
    Merge,
    Close,
    Reopen,
    Rename,
}
impl Change {
    fn action(self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::Draft => "draft",
            Self::Approve => "approve",
            Self::Merge => "merge",
            Self::Close => "close",
            Self::Reopen => "reopen",
            Self::Rename => "rename",
        }
    }
    fn success(self, answer: &Value) -> &'static str {
        match self {
            Self::Ready => tr("Pull request marked ready"),
            Self::Draft => tr("Pull request converted to draft"),
            Self::Approve => tr("Pull request approved"),
            Self::Merge if answer["mergeOutcome"] == "enqueued" => {
                tr("Pull request added to merge queue")
            }
            Self::Merge => tr("Pull request merged"),
            Self::Close => tr("Pull request closed"),
            Self::Reopen => tr("Pull request reopened"),
            Self::Rename => tr("Title updated"),
        }
    }
    pub fn allowed(self, data: &Summary) -> bool {
        let p = &data.pull;
        let open = p.state == "OPEN";
        match self {
            Self::Approve => {
                open && !p.is_draft
                    && !p.said.viewer_did_author
                    && !data.viewer.login.is_empty()
                    && !p.said.who().eq_ignore_ascii_case(&data.viewer.login)
                    && data.pending.is_none()
            }
            Self::Draft => open && !p.is_draft && (p.said.viewer_did_author || data.can_write),
            Self::Ready => open && p.is_draft && (p.said.viewer_did_author || data.can_write),
            Self::Merge => {
                open && !p.is_draft
                    && !p.head_ref_oid.is_empty()
                    && !data.ways.is_empty()
                    && (data.may_merge(false) || data.may_queue())
                    && data.commits().iter().all(|(_, head)| !head.is_empty())
                    && data.stack.as_ref().is_none_or(|s| !s.merges().is_empty())
            }
            Self::Close => open && p.viewer_can_close,
            Self::Reopen => p.state == "CLOSED" && p.viewer_can_reopen,
            Self::Rename => p.said.viewer_can_update || data.can_write,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Expected {
    visit: Attempt,
    head: String,
    base: String,
    title: String,
    way: String,
    commits: Vec<(u64, String)>,
}
impl Expected {
    fn new(visit: Attempt, data: &Summary, way: &str) -> Self {
        Self {
            visit,
            head: data.pull.head_ref_oid.clone(),
            base: data
                .stack
                .as_ref()
                .map(|s| &s.base_branch)
                .unwrap_or(&data.pull.base_ref_name)
                .clone(),
            title: data.pull.title.clone(),
            way: way.into(),
            commits: data.commits(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Ask(Change),
    Confirm,
    Cancel,
    Edit,
    Save,
    Choose(String),
    Copy,
    Open(bool),
    Stack(u64),
    Agent(String, super::agent::Task),
}
#[derive(Default)]
pub struct Header {
    pub asking: bool,
    pub method: Option<String>,
    pub edit: Option<TextEdit>,
    pub confirming: Option<Change>,
    expected: Option<Expected>,
    pub pending: Option<Change>,
    pub notice: Option<(String, f64)>,
}
impl Header {
    pub fn method<'a>(&'a self, data: &'a Summary) -> &'a str {
        data.way_of(self.method.as_deref())
    }
    pub fn may_save(&self) -> bool {
        self.edit.as_ref().is_some_and(|edit| {
            let title = edit.text.trim();
            !title.is_empty()
                && title.chars().count() <= 256
                && !title.chars().any(char::is_control)
                && self.expected.as_ref().is_some_and(|e| title != e.title)
        })
    }
    fn cancel(&mut self) {
        self.expected = None;
        self.confirming = None;
        self.edit = None;
    }
    fn tell(&mut self, text: &str, tx: &mut Tx) {
        let due = tx.clock() + 3.;
        self.notice = Some((text.into(), due));
        tx.wake_at_key(crate::wakes::REVIEW_NOTICE, due)
    }
    pub fn tick(&mut self, now: f64) -> bool {
        if self.notice.as_ref().is_some_and(|(_, until)| *until <= now) {
            self.notice = None;
            true
        } else {
            false
        }
    }
}

impl Pull {
    pub fn url(&self) -> String {
        format!("https://github.com/{}/pull/{}", self.repo, self.number)
    }
}
pub fn method_title(method: &str) -> &'static str {
    match method {
        "SQUASH" => tr("Squash and merge"),
        "REBASE" => tr("Rebase and merge"),
        _ => tr("Create a merge commit"),
    }
}
pub fn standing(data: &Summary) -> &'static str {
    match data.stand() {
        Standing::Draft => tr("Draft"),
        Standing::Closed => tr("Closed"),
        Standing::Merged => tr("Merged"),
        Standing::Conflicts => tr("Has conflicts"),
        Standing::Queued => tr("Queued"),
        _ => tr("Open"),
    }
}
impl State {
    pub fn review_dirty(&self) -> bool {
        self.review.has_draft() || self.header.edit.is_some() || self.header.pending.is_some()
    }
    pub fn attend_review(&mut self, tx: &mut Tx) {
        if self.visit.is_some() && self.watching() && self.header.pending.is_none() && !self.preview
        {
            self.review.show(self.review.showing_summary());
            self.review.changed(tx);
        }
    }
    pub fn review_action(&mut self, visit: Attempt, command: Command, tx: &mut Tx) {
        use Command::*;
        if self.visit != Some(visit)
            || self.model.form.sheet != Sheet::Closed
            || self.model.requests.busy
        {
            return;
        }
        let Page::Review(pull) = &self.model.page else {
            return;
        };
        if self.header.pending.is_some() || self.header.asking {
            return;
        }
        match &command {
            Cancel => {
                self.header.cancel();
                self.model.error.clear();
                return;
            }
            Copy => {
                tx.copy(pull.url());
                self.header.tell("Link copied", tx);
                return;
            }
            Open(files) => {
                let mut url = pull.url();
                if *files {
                    url.push_str("/files");
                }
                if !self.preview
                    && let Err(error) = tx.open_url(&url)
                {
                    self.model.error = error.to_string();
                }
                return;
            }
            _ => {}
        }
        let Some(data) = self.review.summary_data() else {
            return;
        };
        let change = match command {
            Cancel | Copy | Open(_) => return,
            Choose(method) => {
                if self.header.confirming.is_none() && data.ways.contains(&method) {
                    self.header.method = Some(method);
                }
                return;
            }
            Edit => {
                if Change::Rename.allowed(data)
                    && self.header.edit.is_none()
                    && self.header.confirming.is_none()
                {
                    self.header.expected =
                        Some(Expected::new(visit, data, self.header.method(data)));
                    self.header.edit = Some(TextEdit::new(&data.pull.title));
                    tx.focus_when_shown("pull-title-edit", false)
                }
                return;
            }
            Save if self.header.may_save() => Change::Rename,
            Save => return,
            Ask(Change::Rename) => return,
            Ask(change) if matches!(change, Change::Merge | Change::Close) => {
                if self.header.edit.is_none() && change.allowed(data) && !self.review.writing() {
                    self.header.expected =
                        Some(Expected::new(visit, data, self.header.method(data)));
                    self.header.confirming = Some(change);
                }
                return;
            }
            Ask(change) if self.header.expected.is_none() => change,
            Ask(_) => return,
            Confirm => {
                let Some(change) = self.header.confirming else {
                    return;
                };
                change
            }
            Stack(number) => {
                if number != pull.number
                    && data
                        .stack
                        .as_ref()
                        .is_some_and(|s| s.entries.iter().any(|e| e.number == number))
                {
                    self.act(
                        Action::Select(Page::Review(Pull {
                            number,
                            ..pull.clone()
                        })),
                        tx,
                    )
                }
                return;
            }
            Agent(project, task) => return self.ask_review_agent(visit, project, task, tx),
        };
        if !change.allowed(data)
            || self.review.writing()
            || self.header.expected.as_ref().is_some_and(|expected| {
                *expected != Expected::new(visit, data, self.header.method(data))
            })
        {
            if self.header.edit.is_none() {
                self.header.cancel();
            }
            self.model.error =
                "The pull request changed. Review it again before continuing.".into();
            return;
        }
        if !self.watching() || self.api.is_none() {
            return;
        }
        if !self
            .model
            .pull_projects()
            .any(|p| p.info.id == pull.project && p.info.repo.eq_ignore_ascii_case(&pull.repo))
        {
            self.model.error = "This project no longer matches the pull request.".into();
            return;
        }
        let mut params =
            json!({"projectId":pull.project,"repository":pull.repo,"number":pull.number});
        let method = if change == Change::Rename {
            params["title"] = json!(self.header.edit.as_ref().unwrap().text.trim());
            "pullRequests.editTitle"
        } else {
            params["action"] = json!(change.action());
            if change == Change::Merge {
                let method = self.header.method(data);
                if !matches!(method, "SQUASH" | "MERGE" | "REBASE")
                    || !data.ways.iter().any(|m| m == method)
                {
                    return;
                }
                params["mergeMethod"] = json!(method.to_ascii_lowercase());
            }
            "pullRequests.action"
        };
        self.header.pending = Some(change);
        self.header.confirming = None;
        self.model.error.clear();
        self.issue(api::Request {
            method: "POST",
            path: "/api/pull-requests/rpc".into(),
            body: json!({"method":method,"params":params}),
            target: Target::ReviewChange(visit, change),
        });
    }
    pub fn review_changed(
        &mut self,
        visit: Attempt,
        change: Change,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) -> bool {
        if self.visit != Some(visit) || self.header.pending != Some(change) {
            return false;
        }
        self.header.pending = None;
        match result {
            Ok(answer) => {
                self.header.cancel();
                self.header.tell(change.success(&answer), tx);
                self.review.refresh();
                self.review.changed(tx);
            }
            Err(e) => {
                if change != Change::Rename {
                    self.header.cancel();
                }
                self.model.error = trf("Pull request action failed. %@", &[&e]);
            }
        }
        self.read_pulls(Reason::Echo);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::super::agent::Task;
    use super::*;
    use Command::*;

    fn review() -> (State, Attempt, mpsc::Receiver<api::Request>) {
        let mut s = State::new();
        preview::review(&mut s);
        let visit = s.visit.unwrap();
        let (api, rx) = api::test_client();
        s.api = Some(api);
        s.model.connected = true;
        assert!(s.review.summary_data().is_some());
        (s, visit, rx)
    }
    fn receive(s: &mut State, v: Value, tx: &mut Tx) {
        s.review.refresh();
        while let Ok(msg) = s.interactions.try_recv() {
            if let Interaction::Review(visit, m) = msg
                && m["method"] == "pullRequests.conversation"
            {
                s.review_reply(visit, Response::Call(m["id"].as_u64().unwrap()), Ok(v), tx);
                return;
            }
        }
        panic!("missing conversation read")
    }
    #[test]
    fn merge_rechecks_the_head_base_method_and_stack_before_submitting() {
        for name in ["head", "base", "method", "stack", "permission"] {
            let (mut s, id, rx) = review();
            let mut tx = Tx::default();
            s.review_action(id, Ask(Change::Merge), &mut tx);
            assert_eq!(s.header.confirming, Some(Change::Merge));
            let mut updated = preview::conversation();
            match name {
                "head" => updated["pull"]["headRefOid"] = json!("new-commit"),
                "base" => updated["pull"]["baseRefName"] = json!("release"),
                "method" => updated["way"] = json!("MERGE"),
                "stack" => updated["stackUnknown"] = json!(true),
                _ => updated["canWrite"] = json!(false),
            }
            receive(&mut s, updated, &mut tx);
            s.review_action(id, Confirm, &mut tx);
            assert!(s.model.error.contains("changed"), "{name}");
            assert!(rx.try_recv().is_err());
            assert!(s.header.confirming.is_none());
        }
    }

    #[test]
    fn merge_needs_confirmation_and_only_writes_once() {
        let (mut s, id, rx) = review();
        let mut tx = Tx::default();
        s.review_action(id, Confirm, &mut tx);
        s.review_action(id, Ask(Change::Close), &mut tx);
        s.review_action(id, Cancel, &mut tx);
        s.review_action(id, Choose("REBASE".into()), &mut tx);
        s.review_action(id, Ask(Change::Merge), &mut tx);
        assert!(rx.try_recv().is_err());
        s.review_action(id, Confirm, &mut tx);
        s.review_action(id, Confirm, &mut tx);
        let req = rx.try_recv().unwrap();
        assert_eq!(
            req.body,
            json!({"method":"pullRequests.action","params":{"action":"merge","mergeMethod":"rebase","repository":"atlas/maps","projectId":"Atlas","number":42}})
        );
        assert!(s.review_dirty());
        assert!(rx.try_recv().is_err());
        s.reply(req.target, Ok(json!({"mergeOutcome":"enqueued"})), &mut tx);
        assert!(!s.review_dirty());
        assert!(s.header.notice.as_ref().unwrap().0.contains("queue"));
        assert!(!s.header.tick(2.9));
        assert!(s.header.tick(3.01));
        assert_eq!(rx.try_recv().unwrap().body["params"]["look"], false);
    }

    #[test]
    fn rename_is_bounded_and_keeps_the_edit_after_a_failed_write() {
        let (mut s, id, rx) = review();
        let mut tx = Tx::default();
        s.review_action(id, Edit, &mut tx);
        for title in [" ", "new\nname", &"é".repeat(257)] {
            s.header.edit = Some(TextEdit::new(title));
            s.review_action(id, Save, &mut tx);
            assert!(rx.try_recv().is_err());
        }
        s.header.edit = Some(TextEdit::new("  Improve offline routes  "));
        s.act(Action::Select(Page::Pulls), &mut tx);
        assert_eq!(s.model.page, preview::pull());
        s.review_action(id, Save, &mut tx);
        let req = rx.try_recv().unwrap();
        assert_eq!(req.body["method"], "pullRequests.editTitle");
        assert_eq!(req.body["params"]["title"], "Improve offline routes");
        s.reply(req.target, Err("Permission denied".into()), &mut tx);
        assert!(s.header.may_save() && s.model.error.contains("Permission denied"));
        s.review_action(id, Cancel, &mut tx);
        assert!(!s.review_dirty());
    }

    #[test]
    fn an_old_menu_cannot_act_on_a_new_visit() {
        let (mut s, id, rx) = review();
        let mut tx = Tx::default();
        s.act(Action::Select(Page::Pulls), &mut tx);
        s.act(Action::Select(preview::pull()), &mut tx);
        assert_ne!(s.visit, Some(id));
        s.review_action(id, Ask(Change::Approve), &mut tx);
        s.review_action(id, Agent("Atlas".into(), Task::Open), &mut tx);
        assert!(
            rx.try_iter()
                .all(|r| r.body["method"] == "githubInbox.list")
        );
        assert_eq!(s.model.form.sheet, Sheet::Closed);
    }

    #[test]
    fn agent_action_proposes_the_known_branch_and_only_submit_makes_a_session() {
        let (mut s, id, rx) = review();
        let mut tx = Tx::default();
        s.review_action(id, Agent("Atlas".into(), Task::Open), &mut tx);
        assert_eq!(s.model.form.sheet, Sheet::Task);
        assert_eq!(s.model.form.work_branch, "quiet-hours");
        assert_eq!(
            s.model.form.name.text,
            "https://github.com/atlas/maps/pull/42"
        );
        assert!(s.model.form.linked_pull().is_some());
        for req in rx.try_iter() {
            assert_ne!(req.path, "/api/sessions");
            if req.path.contains("git/refs") {
                s.reply(
                    req.target,
                    Ok(json!({"branches":[],"defaultBranch":"main"})),
                    &mut tx,
                );
            } else {
                s.reply(req.target, Ok(json!({})), &mut tx);
            }
        }
        s.act(Action::Submit, &mut tx);
        let req = rx
            .try_iter()
            .find(|r| r.path == "/api/sessions")
            .expect("task request");
        assert_eq!(req.body["kind"], "github");
        assert_eq!(req.body["createBranch"], false);
        assert_eq!(req.body["branch"], "quiet-hours");
        assert_eq!(req.body["url"], "https://github.com/atlas/maps/pull/42");
    }

    #[test]
    fn agent_reuse_rejects_waiting_changed_or_no_longer_visible_sessions() {
        for mode in ["draft", "changed", "away"] {
            let (mut s, id, rx) = review();
            let mut tx = Tx::default();
            let task = &mut s.model.library.tasks[0];
            task.branch = "quiet-hours".into();
            task.worktree = "/preview/quiet".into();
            task.workspace = "/preview".into();
            let page = Page::Task(task.id.clone());
            if mode == "draft" {
                s.model.drafts.insert(page, TextEdit::new("Wait"));
            }
            s.review_action(id, Agent("Atlas".into(), Task::Fix), &mut tx);
            if mode == "draft" {
                assert!(rx.try_recv().is_err());
                continue;
            }
            let req = rx.try_recv().unwrap();
            assert_eq!(req.path, "/api/tasks");
            if mode == "away" {
                s.act(Action::Select(Page::Pulls), &mut tx);
            } else {
                s.model.library.tasks[0].branch = "different".into();
            }
            s.reply(req.target, Ok(json!(s.model.library.tasks)), &mut tx);
            assert!(s.launching.is_empty() && s.shells.is_empty());
            assert!(!rx.try_iter().any(|r| r.path.contains("/automations/")));
        }
    }
}
