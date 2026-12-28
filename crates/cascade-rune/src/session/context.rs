//! A session can be reached by the page that started it, a checkout branch,
//! or one of the tickets referenced by a pull request on that branch.
use super::*;
use cascade_backend::Session;
use std::collections::HashSet;

#[derive(PartialEq, Eq, Hash)]
enum Identity<'a> {
    Url(&'a str),
    Branch(&'a str),
    Ticket(String),
}
impl Identity<'_> {
    fn score(&self) -> usize {
        match self {
            Self::Url(_) => 4,
            Self::Branch(_) => 2,
            Self::Ticket(_) => 1,
        }
    }
}
#[derive(Default)]
struct Ids<'a>(HashSet<Identity<'a>>);
impl<'a> Ids<'a> {
    fn add(&mut self, url: &'a str, branch: &'a str, key: &str) {
        if !url.is_empty() {
            self.0.insert(Identity::Url(url));
        }
        if !branch.is_empty() {
            self.0.insert(Identity::Branch(branch));
        }
        if !key.is_empty() {
            self.0.insert(Identity::Ticket(key.to_uppercase()));
        }
    }
    fn pr(&mut self, pr: &'a Value) {
        self.add(field(pr, "url"), field(pr, "headRefName"), "");
        for name in ["jiraKeys", "issueKeys"] {
            for key in list(&pr[name]).iter().filter_map(Value::as_str) {
                self.add("", "", key);
            }
        }
    }
}
/// One borrowed index for a set of rows from the same snapshot. A result
/// never outlives its source, even when a sync replaces all sessions.
#[derive(Default)]
pub struct Links<'a> {
    projects: HashMap<&'a str, ProjectLinks<'a>>,
}

#[derive(Default)]
struct ProjectLinks<'a> {
    repo: &'a str,
    by_ticket: HashMap<String, Vec<&'a Value>>,
    by_url: HashMap<&'a str, Vec<&'a Value>>,
    by_branch: HashMap<&'a str, Vec<&'a Value>>,
    sessions: HashMap<Identity<'a>, Vec<(usize, &'a Session)>>,
}

impl<'a> Links<'a> {
    pub fn new(m: &'a Model) -> Self {
        let mut links = Self::default();
        for p in &m.library.projects {
            let group = links.projects.entry(&p.info.id).or_default();
            group.repo = &p.info.repo;
            for pr in &p.prs {
                let url = field(pr, "url");
                if url.is_empty()
                    || (!pr["state"].is_null() && pr["state"] != "OPEN")
                    || !field(pr, "error").is_empty()
                {
                    continue;
                }
                group.by_url.entry(url).or_default().push(pr);
                let head = field(pr, "headRefName");
                if !head.is_empty() {
                    group.by_branch.entry(head).or_default().push(pr);
                }
                for name in ["jiraKeys", "issueKeys"] {
                    for key in list(&pr[name]).iter().filter_map(Value::as_str) {
                        if !key.is_empty() {
                            group
                                .by_ticket
                                .entry(key.to_uppercase())
                                .or_default()
                                .push(pr);
                        }
                    }
                }
            }
        }
        for (index, task) in m.library.tasks.iter().enumerate() {
            let group = links.projects.entry(&task.project_id).or_default();
            let mut ids = Ids::default();
            ids.add(&task.url, &task.branch, &task.jira_key);
            for pr in group
                .by_url
                .get(task.url.as_str())
                .into_iter()
                .chain(group.by_branch.get(task.branch.as_str()))
                .flatten()
            {
                ids.pr(pr);
            }
            for identity in ids.0 {
                group
                    .sessions
                    .entry(identity)
                    .or_default()
                    .push((index, task));
            }
        }
        links
    }

    /// The dashboard shows the lowest-numbered open PR belonging to the
    /// person or in their review group. Other authors can still link a task.
    pub fn pull(&self, project: &str, key: &str) -> Option<review::Pull> {
        let group = self.projects.get(project)?;
        let number = group
            .by_ticket
            .get(&key.to_uppercase())?
            .iter()
            .filter(|pr| {
                pr["category"] == "mine"
                    || pr["awaitingMyReview"] == true
                    || pr["assignedToMe"] == true
            })
            .filter_map(|pr| pr["number"].as_u64())
            .min()?;
        Some(review::Pull {
            project: project.into(),
            repo: group.repo.into(),
            number,
        })
    }

    pub fn session_index(
        &self,
        project: &str,
        url: &str,
        branch: &str,
        key: &str,
    ) -> Option<usize> {
        let group = self.projects.get(project)?;
        if group.sessions.is_empty() {
            return None;
        }
        let mut wanted = Ids::default();
        wanted.add(url, branch, key);
        let matches = if key.is_empty() {
            group.by_url.get(url)
        } else {
            group.by_ticket.get(&key.to_uppercase())
        };
        for pr in matches.into_iter().flatten() {
            wanted.pr(pr);
        }
        // Score each distinct identity once, even when several PRs name
        // the same ticket or both the URL and branch point to one PR.
        let mut scores = HashMap::new();
        for identity in &wanted.0 {
            for &(index, task) in group.sessions.get(identity).into_iter().flatten() {
                scores.entry(index).or_insert((task, 0usize)).1 += identity.score();
            }
        }
        scores
            .into_iter()
            .max_by_key(|(index, (task, score))| (*score, &task.created_at, *index))
            .map(|(index, _)| index)
    }
}

impl Model {
    pub fn session_for_page(
        &self,
        project: &str,
        url: &str,
        branch: &str,
        key: &str,
    ) -> Option<&Session> {
        if project.is_empty() {
            return self
                .library
                .tasks
                .iter()
                .find(|t| !url.is_empty() && t.url == url);
        }
        self.library
            .tasks
            .get(Links::new(self).session_index(project, url, branch, key)?)
    }
}

#[test]
fn a_ticket_and_pull_reach_the_same_project_session() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let m = &mut s.model;
    let url = "https://github.com/atlas/maps/pull/42";
    m.library.projects[0].prs = vec![
        json!({"headRefName":"quiet-hours","url":url,"jiraKeys":["ATL-42"],"issueKeys":["atlas/maps#60"]}),
    ];
    m.library.tasks[0].branch = "quiet-hours".into();
    m.library.tasks[1].jira_key = "ATL-42".into();
    m.library.tasks[2].url = url.into();
    for (link, key) in [(url, ""), ("", "atl-42"), ("", "atlas/maps#60")] {
        let task = m.session_for_page("Atlas", link, "", key).unwrap();
        assert_eq!(task.id, "Saved routes");
    }
    assert!(
        m.session_for_page("Orbit", url, "quiet-hours", "ATL-42")
            .is_none()
    );
    m.library.projects[0].prs[0]["state"] = json!("CLOSED");
    assert_eq!(
        m.session_for_page("Atlas", "", "", "ATL-42").unwrap().id,
        "Offline map downloads"
    );
    assert!(m.session_for_page("Atlas", url, "", "").is_none());
}
