//! Derive the visible tickets and their counts from one snapshot. The
//! scrolling view keeps row indices, never a copy of each ticket's JSON.
use super::*;

impl Project {
    fn jira_keys(&self) -> impl Iterator<Item = &str> {
        self.info
            .jira_project_key
            .split(',')
            .map(|k| k.trim_matches(|c: char| c.is_whitespace() || matches!(c, '"' | '\'')))
            .filter(|k| !k.is_empty())
    }
    pub fn has_jira(&self) -> bool {
        self.jira_keys().next().is_some()
    }
    pub fn tracks_tickets(&self) -> bool {
        self.has_jira() || (!self.info.repo.is_empty() && self.info.issues_enabled)
    }
    pub fn owns_ticket(&self, item: &Value) -> bool {
        let repo = field(item, "repo");
        if !repo.is_empty() {
            return self.info.issues_enabled && self.info.repo.eq_ignore_ascii_case(repo);
        }
        field(item, "key")
            .split_once('-')
            .is_some_and(|(prefix, _)| self.jira_keys().any(|key| key.eq_ignore_ascii_case(prefix)))
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Column {
    pub key: &'static str,
    pub label: &'static str,
    pub min: u16,
    pub ideal: u16,
    pub max: u16,
}

const fn col(key: &'static str, label: &'static str, min: u16, ideal: u16, max: u16) -> Column {
    Column {
        key,
        label,
        min,
        ideal,
        max,
    }
}
pub const COLUMNS: &[Column] = &[
    col("summary", "Ticket", 200, 420, 2400),
    col("status", "Status", 90, 150, 240),
    col("type", "Type", 56, 72, 150),
    col("priority", "Priority", 60, 80, 150),
    col("pr", "Pull Request", 72, 92, 170),
    col("session", "Session", 72, 92, 180),
    col("labels", "Labels", 80, 150, 340),
    col("reporter", "Reporter", 80, 110, 220),
    col("project", "Project", 60, 80, 160),
    col("assignee", "Assignee", 80, 110, 220),
];

impl Options {
    pub fn visible(&self) -> Vec<Column> {
        if self.columns.is_empty() {
            return COLUMNS[..4].to_vec();
        }
        let mut order = vec![];
        for name in &self.columns {
            if let Some(c) = COLUMNS.iter().find(|c| c.key == name)
                && !order.iter().any(|a: &Column| a.key == name)
            {
                order.push(*c);
            }
        }
        if !order.iter().any(|c| c.key == "summary") {
            order.insert(0, COLUMNS[0]);
        }
        order
    }
    pub fn toggle(&mut self, key: &str) {
        if key == "reset" {
            self.columns.clear();
            self.widths.clear();
            self.sort.clear();
            self.descending = false;
        } else if COLUMNS.iter().skip(1).any(|c| c.key == key) {
            let mut order = self
                .visible()
                .into_iter()
                .map(|c| c.key.to_owned())
                .collect::<Vec<_>>();
            if order.iter().any(|k| k == key) {
                order.retain(|k| k != key);
                if self.sort == key {
                    self.sort.clear();
                    self.descending = false;
                }
            } else {
                order.push(key.into());
            }
            self.columns = order;
        }
    }
    pub fn move_column(&mut self, from: &str, to: &str) {
        let mut order = self.visible();
        if let (Some(src), Some(dst)) = (
            order.iter().position(|c| c.key == from),
            order.iter().position(|c| c.key == to),
        ) && src != dst
        {
            let moved = order.remove(src);
            order.insert(dst, moved);
            self.columns = order.iter().map(|c| c.key.into()).collect();
        }
    }
    pub fn resize(&mut self, key: &str, width: u16) {
        if let Some(c) = COLUMNS.iter().find(|c| c.key == key) {
            self.widths
                .insert(key.to_owned(), width.clamp(c.min, c.max));
        }
    }

    pub fn layout(&self, available: f32) -> Vec<(Column, f32)> {
        let mut columns = self
            .visible()
            .into_iter()
            .map(|c| {
                let w = self
                    .widths
                    .get(c.key)
                    .copied()
                    .unwrap_or(c.ideal)
                    .clamp(c.min, c.max);
                (c, w as f32)
            })
            .collect::<Vec<_>>();
        // Use spare width for the title and let the horizontal scroll
        // viewport take over once each column has reached its minimum.
        let mut spare = available - columns.iter().map(|(_, w)| w).sum::<f32>();
        for (c, w) in &mut columns {
            if c.key == "summary" && (!self.widths.contains_key("summary") || spare > 0.) {
                let change = spare.max(c.min as f32 - *w);
                *w += change;
                spare -= change;
            }
        }
        for (c, w) in &mut columns {
            if spare >= 0. {
                break;
            }
            if !self.widths.contains_key(c.key) {
                let change = spare.max(c.min as f32 - *w);
                *w += change;
                spare -= change;
            }
        }
        columns
    }
}

pub struct Entry {
    pub id: Row,
    feed: Feed,
    index: usize,
    pub session: Option<usize>,
    pub pull: Option<review::Pull>,
}
impl Entry {
    pub fn item<'a>(&self, m: &'a Model) -> Option<&'a Value> {
        let item = m
            .tickets
            .results
            .get(&self.feed)?
            .get("items")?
            .get(self.index)?;
        self.id.matches(item).then_some(item)
    }

    pub fn text(&self, m: &Model, item: &Value, key: &str) -> String {
        match key {
            "pr" => self
                .pull
                .as_ref()
                .map(|p| format!("#{}", p.number))
                .unwrap_or_default(),
            "session" => self
                .session
                .and_then(|i| m.library.tasks.get(i))
                .map(|s| s.label())
                .unwrap_or_default(),
            "project" => m
                .library
                .projects
                .iter()
                .find(|p| p.info.id == self.id.project)
                .map(|p| p.info.name.clone())
                .unwrap_or_default(),
            "labels" => list(&item["labels"])
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(", "),
            _ => field(item, key).to_owned(),
        }
    }
}
#[derive(Default)]
pub struct Table {
    pub rows: Vec<Entry>,
    pub authors: [usize; 2],
    pub counts: [usize; STAGES.len()],
}
fn found(v: &Value, needle: &str) -> bool {
    needle.is_empty()
        || [
            "key", "summary", "status", "assignee", "repo", "reporter", "priority", "type",
        ]
        .iter()
        .any(|k| field(v, k).to_lowercase().contains(needle))
        || list(&v["labels"])
            .iter()
            .filter_map(Value::as_str)
            .any(|s| s.to_lowercase().contains(needle))
}
impl Table {
    pub fn read(m: &Model) -> Self {
        let mut table = Self::default();
        let mut seen = std::collections::HashSet::new();
        let query = m.tickets.query.text.trim().to_lowercase();
        let options = &m.prefs.tickets;
        let columns = options.visible();
        let session = columns.iter().any(|c| c.key == "session") || options.sort == "session";
        let pull = columns.iter().any(|c| c.key == "pr") || options.sort == "pr";
        let mut links = None;
        for feed in [Feed::Jira, Feed::Assigned, Feed::Others] {
            let Some(data) = m.tickets.results.get(&feed) else {
                continue;
            };
            for (index, item) in list(&data["items"]).iter().enumerate() {
                let Some(id) = Row::owner(m, item) else {
                    continue;
                };
                if (!m.dashboard_project.is_empty() && id.project != m.dashboard_project)
                    || !seen.insert((
                        id.project.clone(),
                        id.repo.to_ascii_lowercase(),
                        id.key.clone(),
                    ))
                {
                    continue;
                }
                let others = feed == Feed::Others;
                table.authors[usize::from(others)] += 1;
                if others != m.tickets.others {
                    continue;
                }
                for (i, (stage, _)) in STAGES.iter().enumerate() {
                    table.counts[i] += usize::from(in_stage(item, stage));
                }
                if !in_stage(item, &m.tickets.filter) || !found(item, &query) {
                    continue;
                }
                let mut row = Entry {
                    id,
                    feed,
                    index,
                    session: None,
                    pull: None,
                };
                if session || pull {
                    let links = links.get_or_insert_with(|| Links::new(m));
                    let key = row.id.identity();
                    if pull {
                        row.pull = links.pull(&row.id.project, &key);
                    }
                    if session {
                        let url = row.id.url(m, item).unwrap_or_default();
                        row.session = links.session_index(&row.id.project, &url, "", &key);
                    }
                }
                table.rows.push(row);
            }
        }
        if options.sort.is_empty() {
            table
                .rows
                .sort_by_key(|r| r.item(m).is_none_or(|v| v["level"] != "urgent"));
        } else {
            table.rows.sort_by_cached_key(|r| {
                r.item(m)
                    .map(|v| r.text(m, v, &options.sort).to_lowercase())
                    .unwrap_or_default()
            });
            if options.descending {
                table.rows.reverse();
            }
        }
        table
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ticket_counts_match_project_and_author_before_status_and_search() {
        let mut s = State::new();
        preview::ticket_list(&mut s);
        let m = &mut s.model;
        m.library.projects[0].info.jira_project_key = " 'Q', \"atl\" ".into();
        m.library.projects[0].info.repo = "ATLAS/maps".into();
        m.tickets.filter = "blocked".into();
        let data = Table::read(m);
        assert_eq!(data.authors, [3, 1]);
        assert_eq!(data.counts, [3, 1, 1, 1, 1, 0]);
        assert_eq!(data.rows.len(), 1);
        assert_eq!(data.rows[0].id.key, "ATL-51");
        m.tickets.query = TextEdit::new("route");
        assert!(Table::read(m).rows.is_empty());
        assert_eq!(Table::read(m).counts, data.counts);
        m.tickets.others = true;
        m.tickets.filter.clear();
        assert_eq!(Table::read(m).counts, [1, 0, 0, 1, 0, 0]);
        assert_eq!(Table::read(m).rows[0].id.key, "#22");
        m.library.projects[0].info.issues_enabled = false;
        assert_eq!(Table::read(m).authors, [2, 0]);
        m.dashboard_project = "Beacon".into();
        assert_eq!(Table::read(m).authors, [0, 0]);
    }

    #[test]
    fn ticket_links_use_visible_open_pr_and_ignore_repeated_keys() {
        let mut s = State::new();
        preview::ticket_list(&mut s);
        let m = &mut s.model;
        m.prefs.tickets.toggle("pr");
        m.prefs.tickets.toggle("session");
        let p = &mut m.library.projects[0];
        for (i, category, state) in [
            (12, "mine", "OPEN"),
            (8, "other", "OPEN"),
            (5, "mine", "MERGED"),
        ] {
            p.prs.push(json!({"url":format!("https://github.com/atlas/maps/pull/{i}"),"number":i,"state":state,"category":category,"jiraKeys":["ATL-42","atl-42"],"headRefName":"another"}));
        }
        m.library.tasks[1].url = "https://github.com/atlas/maps/pull/12".into();
        let table = Table::read(m);
        let row = table.rows.iter().find(|r| r.id.key == "ATL-42").unwrap();
        assert_eq!(row.session, Some(1));
        assert_eq!(row.pull.as_ref().unwrap().number, 12);
        m.library.tasks[0].url = m.library.tasks[1].url.clone();
        m.library.tasks[0].created_at = "2026-12-25".into();
        m.library.tasks[1].created_at = "2026-11-25".into();
        assert_eq!(
            Links::new(m).session_index("Atlas", "", "", "ATL-42"),
            Some(0)
        );
        assert_eq!(
            Links::new(m).session_index("Beacon", "", "", "ATL-42"),
            None
        );
    }

    #[test]
    fn ticket_layout_preserves_dragged_widths_and_column_order() {
        let mut o = Options::default();
        assert_eq!(
            o.visible().iter().map(|c| c.key).collect::<Vec<_>>(),
            ["summary", "status", "type", "priority"]
        );
        o.resize("status", 900);
        o.move_column("status", "priority");
        o.toggle("pr");
        o.resize("pr", 1);
        let saved = serde_json::to_value(&o).unwrap();
        let mut o: Options = serde_json::from_value(saved).unwrap();
        let cols = o.layout(384.);
        assert_eq!(cols[3].0.key, "status");
        assert_eq!(cols[3].1, 240.);
        assert_eq!(cols[4].1, 72.);
        assert!(cols.iter().all(|(c, w)| *w >= c.min as f32));
        assert_eq!(o.layout(960.).iter().map(|(_, w)| w).sum::<f32>(), 960.);
        o.toggle("summary");
        assert_eq!(o.layout(960.).len(), 5);
        o.toggle("reset");
        assert_eq!(o, Options::default());
    }
}
