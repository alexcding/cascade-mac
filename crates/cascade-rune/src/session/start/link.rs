//! Recognize a page anywhere in the prompt. Looking it up and checking for an
//! existing checkout are read-only. Only Create can move a checkout or start a CLI.
use super::*;
use rune::machine::Attempt;
mod address;
mod creation;
use address::{PageKind, PageLink};

fn check_branch(branch: &str) -> Result<(), String> {
    if branch.is_empty()
        || branch == "@"
        || branch.starts_with('-')
        || branch.ends_with('.')
        || branch
            .split('/')
            .any(|s| s.is_empty() || s.starts_with('.') || s.ends_with(".lock"))
        || branch
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || r"~^:?*[\|".contains(c))
        || branch.contains("..")
        || branch.contains("@{")
    {
        Err(
            "Enter a valid Git branch name without spaces, a leading dash or empty path segments."
                .into(),
        )
    } else {
        Ok(())
    }
}

#[derive(Debug)]
struct Plan {
    branch: String,
    title: String,
    reuse: Option<String>,
}

enum Progress {
    Scheduled(f64),
    Looking(Attempt),
    Checkout(Attempt, Plan),
    Ready(Plan),
    Manual(TextEdit),
    Invalid(String),
    Failed(String),
}

/// The page and the project jointly own both reads. A project change can
/// invalidate a checkout even when the PR address didn't change.
pub struct Lookup {
    page: PageLink,
    project: String,
    workspace: String,
    repo: String,
    progress: Progress,
    submit: Option<Intent>,
}

#[derive(PartialEq)]
struct Intent {
    text: String,
    agent: Agent,
    base: String,
    choice: Option<Preset>,
}

impl Intent {
    fn new(m: &Model) -> Self {
        let f = &m.form;
        Self {
            text: f.task_message(),
            agent: f.agent,
            base: f.base.text.clone(),
            choice: m.start_selection(f.agent),
        }
    }
}

impl Lookup {
    fn valid(&self, project: &cascade_backend::Project) -> bool {
        self.project == project.id
            && self.repo == project.repo
            && self.workspace == project.workspace
    }
    pub fn manual(&self) -> Option<&TextEdit> {
        if let Progress::Manual(edit) = &self.progress {
            Some(edit)
        } else {
            None
        }
    }
    pub fn manual_mut(&mut self) -> Option<&mut TextEdit> {
        if let Progress::Manual(edit) = &mut self.progress {
            Some(edit)
        } else {
            None
        }
    }
    pub fn retry(&self) -> bool {
        matches!(self.progress, Progress::Failed(_))
    }
    pub fn actionable(&self) -> bool {
        match &self.progress {
            Progress::Failed(_) | Progress::Ready(_) => true,
            Progress::Manual(edit) => check_branch(edit.text.trim()).is_ok(),
            _ => false,
        }
    }
    pub fn hint(&self) -> (String, bool) {
        match &self.progress {
            Progress::Scheduled(_) | Progress::Looking(_) | Progress::Checkout(..) => {
                ("Looking it up…".into(), false)
            }
            Progress::Ready(plan) => {
                let branch = &plan.branch;
                let name = if plan.title.is_empty() {
                    tr("Pull Request")
                } else {
                    &plan.title
                };
                let path = plan
                    .reuse
                    .as_ref()
                    .and_then(|p| std::path::Path::new(p).file_name())
                    .map(|file| format!(" ({})", file.to_string_lossy()))
                    .unwrap_or_default();
                (trf("Opens %@%@ on %@", &[&name, &path, &branch]), false)
            }
            Progress::Manual(edit) => {
                if edit.text.is_empty() {
                    (
                        tr("Could not look up that pull request. Name its branch to continue.").into(),
                        false,
                    )
                } else if let Err(e) = check_branch(edit.text.trim()) {
                    (e, true)
                } else {
                    (
                        trf("Opens the pull request on %@", &[&edit.text.trim()]),
                        false,
                    )
                }
            }
            Progress::Failed(error) | Progress::Invalid(error) => (error.clone(), true),
        }
    }
    fn receive(
        &mut self,
        id: Attempt,
        value: Result<Value, String>,
        seq: &mut rune::machine::Seq,
    ) -> Option<api::Request> {
        match &mut self.progress {
            Progress::Looking(lookup) if *lookup == id => {
                let v = value.unwrap_or_default();
                if matches!(self.page.kind, PageKind::Pull(..))
                    && field(&v, "headRefName").is_empty()
                {
                    self.progress = Progress::Manual(TextEdit::default());
                    return None;
                }
                let plan = match self.page.resolve(&v) {
                    Ok(plan) => plan,
                    Err(e) => {
                        self.progress = Progress::Invalid(e);
                        return None;
                    }
                };
                let by = match &self.page.kind {
                    PageKind::Jira(key) => ("key", key.as_str()),
                    _ => ("branch", plan.branch.as_str()),
                };
                let path = api::query(
                    "/api/worktree",
                    &[("path", &self.workspace), ("strict", "1"), by],
                );
                let tree = seq.next();
                self.progress = Progress::Checkout(tree, plan);
                return Some(api::Request {
                    target: Target::TaskPage(tree),
                    method: "GET",
                    path,
                    body: Value::Null,
                });
            }
            Progress::Checkout(tree, _) if *tree == id => {
                let Progress::Checkout(_, mut plan) = std::mem::replace(
                    &mut self.progress,
                    Progress::Failed("Could not check that worktree. Send to try again.".into()),
                ) else {
                    unreachable!()
                };
                let v = match value {
                    Ok(v) if v["matched"].is_boolean() => v,
                    Err(e) => {
                        self.progress = Progress::Failed(e);
                        return None;
                    }
                    _ => return None,
                };
                if v["matched"] == true {
                    let branch = field(&v, "branch");
                    if !v["isWorktree"].is_boolean()
                        || check_branch(branch).is_err()
                        || (!matches!(self.page.kind, PageKind::Jira(_)) && branch != plan.branch)
                    {
                        return None;
                    }
                    if v["isWorktree"] == true {
                        let path = field(&v, "path");
                        if !std::path::Path::new(path).is_absolute() || path == self.workspace {
                            return None;
                        }
                        plan.branch = branch.into();
                        plan.reuse = Some(path.into());
                    }
                }
                self.progress = Progress::Ready(plan);
            }
            _ => {}
        }
        None
    }

    fn plan(&self) -> Result<Plan, String> {
        match &self.progress {
            Progress::Ready(plan) => Ok(Plan {
                title: plan.title.clone(),
                branch: plan.branch.clone(),
                reuse: plan.reuse.clone(),
            }),
            Progress::Manual(input) => {
                let branch = input.text.trim();
                check_branch(branch)?;
                Ok(Plan {
                    branch: branch.to_owned(),
                    title: String::new(),
                    reuse: None,
                })
            }
            _ => Err(self.hint().0),
        }
    }

    fn fill(&self, body: &mut Value, plan: Plan) {
        let (kind, key) = match &self.page.kind {
            PageKind::Pull(..) => ("github", String::new()),
            PageKind::Jira(key) => ("jira", key.clone()),
            PageKind::Issue(repo, number) => {
                ("issue", format!("{repo}#{number}").to_ascii_lowercase())
            }
            PageKind::Unsupported => unreachable!(),
        };
        body["url"] = json!(self.page.url);
        body["kind"] = json!(kind);
        body["jiraKey"] = json!(key);
        body["title"] = json!(plan.title);
        body["branch"] = json!(plan.branch);
        body["createBranch"] = json!(kind != "github" && plan.reuse.is_none());
        if let Some(path) = plan.reuse {
            body["reuseWorktree"] = json!(path);
        }
    }
}

impl State {
    /// A click in Tickets or Board already has the ticket summary. Use
    /// the pasted-link composer, skipping its redundant title lookup.
    pub fn open_ticket_task(
        &mut self,
        row: &tickets::Row,
        url: String,
        summary: &str,
        tx: &mut Tx,
    ) {
        let m = &mut self.model;
        let matches = PageLink::find(&url).is_some_and(|page| match page.kind {
            PageKind::Jira(key) => row.jira() && row.key.eq_ignore_ascii_case(&key),
            PageKind::Issue(repo, number) => {
                row.repo.eq_ignore_ascii_case(&repo)
                    && row
                        .key
                        .strip_prefix('#')
                        .and_then(|s| s.parse::<u64>().ok())
                        == Some(number)
            }
            _ => false,
        });
        if !matches {
            m.error = "This ticket’s link does not match its key or repository.".into();
            return;
        }
        if !m
            .library
            .projects
            .iter()
            .any(|p| p.info.id == row.project && !p.info.workspace.is_empty())
        {
            m.error = "No project with a workspace matches this page.".into();
            return;
        }
        self.act(Action::NewTaskFor(row.project.clone()), tx);
        let f = &mut self.model.form;
        if f.sheet != Sheet::Task || f.project != row.project {
            return;
        }
        f.name = TextEdit::new(&url);
        self.edit_task(tx);
        let m = &mut self.model;
        let Some(link) = m.form.lookup.as_mut() else {
            return;
        };
        if !matches!(link.progress, Progress::Scheduled(_)) {
            return;
        }
        let value = if row.jira() {
            json!({"items":[{"summary":summary}]})
        } else {
            json!({"summary":summary})
        };
        if self.preview {
            link.progress = match link.page.resolve(&value) {
                Ok(plan) => Progress::Ready(plan),
                Err(e) => Progress::Invalid(e),
            };
        } else if self.api.is_some() {
            let id = m.requests.serial.next();
            link.progress = Progress::Looking(id);
            self.task_link_reply(id, Ok(value), tx);
        }
    }
    pub fn edit_task(&mut self, tx: &mut Tx) {
        if !self.model.form.start() || self.model.requests.busy {
            return;
        }
        self.model.error.clear();
        if let Some(link) = &mut self.model.form.lookup {
            link.submit = None;
        }
        self.sync_task_link(tx);
    }

    pub fn sync_task_link(&mut self, tx: &mut Tx) {
        let m = &mut self.model;
        if m.form.sheet != Sheet::Task {
            return;
        }
        let Some(page) = PageLink::find(&m.form.name.text) else {
            m.form.lookup = None;
            return;
        };
        // A handoff from the review already has a validated head and title.
        if let Some(explicit) = m.form.linked_pull()
            && matches!(&page.kind,PageKind::Pull(repo,n) if explicit.pull.repo.eq_ignore_ascii_case(repo) && *n==explicit.pull.number)
        {
            m.form.lookup = None;
            return;
        }
        let Some(project) = m.composer_project() else {
            m.form.lookup = None;
            return;
        };
        if let Some(link) = &m.form.lookup
            && link.page == page
            && link.valid(project)
        {
            return;
        }
        let progress = match page.check(project) {
            Err(error) => Progress::Invalid(error),
            Ok(()) => {
                let due = tx.clock() + 0.16;
                tx.wake_at_key(wakes::TASK_PAGE, due);
                Progress::Scheduled(due)
            }
        };
        let link = Lookup {
            page,
            project: project.id.clone(),
            repo: project.repo.clone(),
            workspace: project.workspace.clone(),
            progress,
            submit: None,
        };
        if m.form.pull.take().is_some() {
            m.form.work_branch.clear();
            m.form.existing = false;
        }
        m.form.lookup = Some(Box::new(link));
    }

    pub fn poll_task_link(&mut self, now: f64) -> bool {
        if self.model.form.sheet != Sheet::Task {
            return false;
        }
        let Some(link) = &mut self.model.form.lookup else {
            return false;
        };
        if !matches!(link.progress, Progress::Scheduled(due) if now >= due) {
            return false;
        }
        if self.api.is_none() {
            link.progress = Progress::Failed("The backend is offline. Send to try again.".into());
            link.submit = None;
            return true;
        }
        let id = self.model.requests.serial.next();
        let request = link.page.request(id);
        link.progress = Progress::Looking(id);
        self.issue(request);
        false
    }

    pub fn task_link_reply(
        &mut self,
        id: Attempt,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) -> bool {
        let f = &self.model.form;
        if f.sheet != Sheet::Task {
            return false;
        }
        let Some(link) = &f.lookup else {
            return false;
        };
        if !matches!(link.progress, Progress::Looking(a)|Progress::Checkout(a,_) if a==id) {
            return false;
        }
        if !self.model.composer_project().is_some_and(|p| link.valid(p))
            || PageLink::find(&f.name.text).as_ref() != Some(&link.page)
        {
            self.sync_task_link(tx);
            return true;
        }
        let m = &mut self.model;
        let link = m.form.lookup.as_mut().unwrap();
        if let Some(request) = link.receive(id, result, &mut m.requests.serial) {
            self.issue(request);
            return false;
        }
        let wanted = link.submit.take();
        if matches!(link.progress, Progress::Ready(_))
            && wanted.is_some_and(|a| a == Intent::new(m))
        {
            self.submit_task(tx);
        }
        true
    }

    pub fn submit_task(&mut self, tx: &mut Tx) {
        let m = &self.model;
        if m.form.sheet != Sheet::Task
            || m.requests.busy
            || m.form.chooser.open
            || m.form.branch_picker
            || m.form.staging()
            || (m.form.agent == Agent::Shell && !m.form.start_images().is_empty())
            || m.requests.pending.contains_key(&Read::Branches)
            || m.waiting_for_launch()
        {
            return;
        }
        self.sync_task_link(tx);
        let m = &mut self.model;
        if m.form.lookup.as_ref().is_some_and(|link| {
            matches!(
                link.progress,
                Progress::Scheduled(_)
                    | Progress::Looking(_)
                    | Progress::Checkout(..)
                    | Progress::Failed(_)
            )
        }) {
            let intent = Intent::new(m);
            let link = m.form.lookup.as_mut().unwrap();
            link.submit = Some(intent);
            if matches!(link.progress, Progress::Scheduled(_) | Progress::Failed(_)) {
                link.progress = Progress::Scheduled(tx.clock());
                self.poll_task_link(tx.clock());
            }
            return;
        }
        match m.creation() {
            Ok(body) => self.post(
                Write::Task(Box::new(self.model.task_launch())),
                "/api/sessions",
                body,
            ),
            Err(e) => m.error = e,
        }
    }
}

#[cfg(test)]
mod tests;

pub fn preview_link(s: &mut State) {
    preview::dashboard(s);
    let mut tx = Tx::default();
    s.act(Action::NewTaskFor("Atlas".into()), &mut tx);
    s.model.form.name = TextEdit::new("Review https://github.com/atlas/maps/pull/42");
    s.edit_task(&mut tx);
    if let Some(link) = s.model.form.lookup.as_mut() {
        link.progress = Progress::Ready(Plan {
            branch: "quiet-hours".into(),
            title: "Respect quiet hours across midnight".into(),
            reuse: None,
        });
    }
}
pub fn preview_branch(s: &mut State) {
    preview_link(s);
    if let Some(link) = s.model.form.lookup.as_mut() {
        link.progress = Progress::Manual(TextEdit::default());
    }
}
