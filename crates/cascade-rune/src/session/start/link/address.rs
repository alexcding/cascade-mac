//! Parse display links, keep comment anchors and derive lookup arguments.
use super::*;
use std::sync::LazyLock;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum PageKind {
    Pull(String, u64),
    Issue(String, u64),
    Jira(String),
    Unsupported,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct PageLink {
    pub(super) url: String,
    pub(super) kind: PageKind,
}

impl PageLink {
    fn parse(raw: &str) -> Option<Self> {
        let url = url::Url::parse(raw).ok()?;
        if !matches!(url.scheme(), "http" | "https")
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return None;
        }
        let parts: Vec<_> = url.path_segments()?.collect();
        if url.host_str() == Some("github.com")
            && url.port().is_none()
            && let [owner, name, page @ ("pull" | "issues"), number, ..] = parts.as_slice()
            && [owner, name].iter().all(|s| {
                !s.is_empty()
                    && !s.starts_with('-')
                    && s.bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
            })
            && number.bytes().all(|c| c.is_ascii_digit())
            && let Ok(n @ 1..) = number.parse::<u64>()
        {
            let repo = format!("{owner}/{name}");
            let kind = if *page == "pull" {
                PageKind::Pull(repo, n)
            } else {
                PageKind::Issue(repo, n)
            };
            return Some(Self {
                url: url.into(),
                kind,
            });
        }
        let key = parts.windows(2).find(|p| p[0] == "browse")?[1].to_ascii_uppercase();
        let (prefix, n) = key.split_once('-')?;
        if prefix.len() < 2
            || !prefix.as_bytes()[0].is_ascii_alphabetic()
            || !prefix.bytes().all(|c| c.is_ascii_alphanumeric())
            || n.is_empty()
            || !n.bytes().all(|c| c.is_ascii_digit())
        {
            return None;
        }
        Some(Self {
            url: url.into(),
            kind: PageKind::Jira(key),
        })
    }

    pub(super) fn find(text: &str) -> Option<Self> {
        static ADDRESS: LazyLock<regex::Regex> = LazyLock::new(|| {
            regex::Regex::new(r"(?i)https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+").unwrap()
        });
        let text = text.trim();
        for item in ADDRESS.find_iter(text) {
            let url = item
                .as_str()
                .trim_end_matches(|c: char| ".,;:!?)]}'".contains(c));
            if let Some(page) = Self::parse(url) {
                return Some(page);
            }
        }
        if ["http://", "https://"].iter().any(|s| {
            text.get(..s.len())
                .is_some_and(|v| v.eq_ignore_ascii_case(s))
        }) && !text.contains(char::is_whitespace)
        {
            Some(Self {
                url: text.to_owned(),
                kind: PageKind::Unsupported,
            })
        } else {
            None
        }
    }

    pub(super) fn check(&self, project: &cascade_backend::Project) -> Result<(), String> {
        match &self.kind {
            PageKind::Unsupported => {
                Err("Not a GitHub pull request, GitHub issue or Jira issue link.".into())
            }
            PageKind::Pull(repo, _) | PageKind::Issue(repo, _)
                if !project.repo.is_empty() && !project.repo.eq_ignore_ascii_case(repo) =>
            {
                Err(trf("This link belongs to %@. Choose its project before creating the session.", &[&repo]))
            }
            _ => Ok(()),
        }
    }

    pub(super) fn request(&self, id: Attempt) -> api::Request {
        let (method, path, body) = match &self.kind {
            PageKind::Pull(repo, n) | PageKind::Issue(repo, n) => {
                // Canonicalize lookup arguments. Keep the full original link,
                // including any comment anchor, in the task and the prompt.
                let (route, name) = if matches!(self.kind, PageKind::Pull(..)) {
                    ("/api/prs/lookup", "pull")
                } else {
                    ("/api/issues/lookup", "issues")
                };
                let canonical = format!("https://github.com/{repo}/{name}/{n}");
                (
                    "GET",
                    api::query(route, &[("url", &canonical)]),
                    Value::Null,
                )
            }
            PageKind::Jira(key) => (
                "POST",
                "/api/jira/search".to_owned(),
                json!({"jql":format!("key = {key}"),"limit":1}),
            ),
            PageKind::Unsupported => unreachable!(),
        };
        api::Request {
            target: Target::TaskPage(id),
            method,
            path,
            body,
        }
    }

    pub(super) fn resolve(&self, v: &Value) -> Result<Plan, String> {
        let (branch, title) = match &self.kind {
            PageKind::Pull(repo, n) => {
                if !field(v, "repo").eq_ignore_ascii_case(repo)
                    || v["number"].as_u64().is_some_and(|number| number != *n)
                {
                    return Err("The lookup did not return the requested pull request.".into());
                }
                if v["fork"] == true {
                    return Err("This pull request is from a fork. Check out its branch in the project before starting a session.".into());
                }
                (
                    field(v, "headRefName").to_owned(),
                    field(v, "title").to_owned(),
                )
            }
            PageKind::Issue(_, n) => {
                let summary = field(v, "summary").trim();
                let slug = slug(summary);
                let branch = if slug.is_empty() {
                    format!("issue-{n}")
                } else {
                    format!("{n}-{slug}")
                };
                (branch, format!("#{n} {summary}").trim_end().to_owned())
            }
            PageKind::Jira(key) => {
                let summary = field(&v["items"][0], "summary").trim();
                let slug = slug(summary);
                let branch = if slug.is_empty() {
                    key.clone()
                } else {
                    format!("{key}-{slug}")
                };
                (branch, format!("{key} {summary}").trim_end().to_owned())
            }
            PageKind::Unsupported => unreachable!(),
        };
        check_branch(&branch)?;
        Ok(Plan {
            branch,
            title,
            reuse: None,
        })
    }
}

fn slug(summary: &str) -> String {
    summary
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join("-")
        .chars()
        .take(40)
        .collect::<String>()
        .to_ascii_lowercase()
}
