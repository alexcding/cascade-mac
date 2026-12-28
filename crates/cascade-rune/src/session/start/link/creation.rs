//! Build a session draft from the current branch mode and validated checkout.
use super::*;
impl Form {
    pub fn uses_existing(&self) -> bool {
        self.existing && self.lookup.is_none()
    }
    pub fn names_branch(&self) -> bool {
        let name = self.name.text.trim();
        !self.uses_existing()
            && self.lookup.is_none()
            && self.start_images().is_empty()
            && !name.is_empty()
            && (self.agent == Agent::Shell || self.branches.iter().any(|b| b == name))
    }
}

impl Model {
    pub(super) fn composer_project(&self) -> Option<&cascade_backend::Project> {
        self.library
            .projects
            .iter()
            .find(|p| p.info.id == self.form.project && !p.info.workspace.is_empty())
            .map(|p| &p.info)
    }

    pub fn start_hint(&self) -> Option<(String, bool)> {
        let f = &self.form;
        if f.sheet != Sheet::Task {
            return None;
        }
        if let Some(link) = &f.lookup {
            let branch = match &link.progress {
                Progress::Ready(plan) => Some(plan.branch.as_str()),
                Progress::Manual(input) => Some(input.text.trim()),
                _ => None,
            };
            if branch.is_some_and(|b| !b.is_empty() && self.branch_owner(b).is_some()) {
                return Some(("That branch already has a task.".into(), true));
            }
            return Some(link.hint());
        }
        if f.uses_existing() || f.names_branch() {
            let branch = f.task_branch();
            if branch.is_empty() {
                return Some((tr("Choose the branch to work on.").into(), false));
            }
            if let Err(error) = check_branch(&branch) {
                return Some((error, true));
            }
            if let Some(owner) = self.branch_owner(&branch) {
                let title = if owner.name.is_empty() {
                    &owner.title
                } else {
                    &owner.name
                };
                return Some((trf("“%@” already works on %@", &[&title, &branch]), true));
            }
            if let Some(path) = f.checkouts.get(&branch)
                && let Some(dir) = std::path::Path::new(path).file_name()
            {
                let message = if self
                    .composer_project()
                    .is_some_and(|p| p.workspace == *path)
                {
                    trf("Moves the main checkout off %@ and opens it in its own worktree.", &[&branch])
                } else {
                    trf("Opens %@ in %@", &[&branch, &dir.to_string_lossy()])
                };
                return Some((message, false));
            }
            if f.uses_existing() || f.branches.contains(&branch) {
                return Some((trf("Checks out %@ in a new worktree.", &[&branch]), false));
            }
        }
        (!f.name.text.trim().is_empty())
            .then(|| (trf("New branch · %@", &[&f.task_branch()]), false))
    }

    pub(super) fn creation(&self) -> Result<Value, String> {
        let f = &self.form;
        let project = self
            .composer_project()
            .ok_or("Select a project with a working folder.")?;
        let name = f.name.text.trim();
        let existing = f.uses_existing();
        let mut body = json!({"projectId":f.project,"base":if existing{""}else{f.base.text.trim()},"cli":f.agent.cli()});
        if let Some(link) = &f.lookup {
            if !link.valid(project) {
                return Err("The project changed. Check the link again.".into());
            }
            let plan = link.plan()?;
            if self.branch_owner(&plan.branch).is_some() {
                return Err("That branch already has a task.".into());
            }
            link.fill(&mut body, plan);
            return Ok(body);
        }
        let branch = f.task_branch();
        check_branch(&branch)?;
        if (existing && !f.branches.contains(&branch) && f.linked_pull().is_none())
            || self.branch_owner(&branch).is_some()
        {
            return Err(
                "Choose another branch. This one is unavailable or already has a session.".into(),
            );
        }
        body["branch"] = json!(branch);
        body["createBranch"] =
            json!(!existing && !(f.names_branch() && f.branches.contains(&branch)));
        if let Some(link) = f.linked_pull() {
            if !project.repo.eq_ignore_ascii_case(&link.pull.repo) {
                return Err("This project no longer matches the pull request.".into());
            }
            body["kind"] = json!("github");
            body["url"] = json!(link.pull.url());
            body["title"] = json!(link.title);
            body["jiraKey"] = json!(link.jira);
        } else if !name.is_empty() && !f.names_branch() {
            let line = name.lines().next().unwrap_or_default();
            let title = if line.chars().count() > 80 {
                format!("{}…", line.chars().take(79).collect::<String>())
            } else {
                line.to_owned()
            };
            body["title"] = json!(title);
            body["prompt"] = json!(name);
        }
        Ok(body)
    }
}
