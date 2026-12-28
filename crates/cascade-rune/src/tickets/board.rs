//! Sprint filters and tentative transitions belong to the open project.
//! Keep the server snapshot intact so a denied transition can roll back.
use super::*;
use chrono::{Datelike, Local, NaiveDate};
use std::time::{Duration, Instant};

#[derive(Default)]
pub struct Board {
    pub query: TextEdit,
    baseline: String,
    pending: HashMap<String, Transition>,
}
struct Transition {
    status: String,
    id: String,
    sent: Instant,
}
pub struct Group<'a> {
    pub name: &'a str,
    pub lanes: Vec<Lane<'a>>,
}
#[derive(Default)]
pub struct Lane<'a> {
    pub name: &'a str,
    pub items: Vec<&'a Value>,
}

fn rank(item: &Value) -> usize {
    match field(item, "statusCategory") {
        "new" => 0,
        "done" => 2,
        _ => 1,
    }
}

impl Board {
    pub fn receive(&mut self, snapshot: &Value) {
        let value = field(snapshot, "query");
        if self.query.text == self.baseline && value != self.baseline {
            self.query = TextEdit::new(value);
        }
        self.baseline = value.to_owned();
        self.pending.retain(|key, change| {
            change.sent.elapsed() <= Duration::from_secs(300)
                && !list(&snapshot["items"]).iter().any(|v| {
                    v["key"] == *key
                        && (v["status"] == change.status
                            || !change.id.is_empty() && v["statusId"] == change.id)
                })
        });
    }
    pub fn apply(&mut self) -> Option<String> {
        let clause = self.query.text.trim().to_owned();
        self.query = TextEdit::new(&clause);
        (clause != self.baseline).then_some(clause)
    }
    pub fn moved(&mut self, key: &str, status: &str, id: String) {
        self.pending.insert(
            key.to_owned(),
            Transition {
                status: status.into(),
                id,
                sent: Instant::now(),
            },
        );
    }
    pub fn reject(&mut self, key: &str) {
        self.pending.remove(key);
    }
    pub fn status<'a>(&'a self, v: &'a Value) -> (&'a str, &'a str) {
        if let Some(p) = self.pending.get(field(v, "key")) {
            (&p.status, &p.id)
        } else {
            (field(v, "status"), field(v, "statusId"))
        }
    }
    pub fn groups<'a>(&'a self, data: &'a Value, assigned: &str) -> Vec<Group<'a>> {
        let items = list(&data["items"]);
        let columns = list(&data["columns"]);
        let visible = items.iter().filter(|v| {
            let id = field(v, "assigneeId");
            match assigned {
                "" => true,
                "none" => id.is_empty(),
                _ => assigned == id,
            }
        });
        if columns.is_empty() {
            let mut by_name = HashMap::<&str, Lane>::new();
            for v in visible {
                let name = self.status(v).0;
                by_name
                    .entry(name)
                    .or_insert_with(|| Lane {
                        name,
                        ..Default::default()
                    })
                    .items
                    .push(v);
            }
            let mut lanes: Vec<_> = by_name.into_values().collect();
            lanes.sort_by_cached_key(|l| (rank(l.items[0]), l.name.to_lowercase()));
            return lanes
                .into_iter()
                .map(|lane| Group {
                    name: if lane.name.is_empty() {
                        "—"
                    } else {
                        lane.name
                    },
                    lanes: vec![lane],
                })
                .collect();
        }
        let mut names = HashMap::new();
        for v in columns.iter().flat_map(|c| list(&c["statuses"])) {
            if !field(v, "name").is_empty() {
                names.insert(field(v, "id"), field(v, "name"));
            }
        }
        for v in items {
            names
                .entry(field(v, "statusId"))
                .or_insert_with(|| field(v, "status"));
        }
        let mut indices = HashMap::new();
        let mut groups: Vec<_> = columns
            .iter()
            .enumerate()
            .map(|(col, c)| {
                let lanes = list(&c["statusIds"])
                    .iter()
                    .filter_map(Value::as_str)
                    .enumerate()
                    .map(|(i, id)| {
                        indices.entry(id).or_insert((col, i));
                        Lane {
                            name: names.get(id).copied().unwrap_or_default(),
                            ..Default::default()
                        }
                    })
                    .collect();
                Group {
                    name: field(c, "name"),
                    lanes,
                }
            })
            .collect();
        let mut other = Lane::default();
        for v in visible {
            let (_, id) = self.status(v);
            if let Some(&(group, lane)) = indices.get(id) {
                groups[group].lanes[lane].items.push(v)
            } else {
                other.items.push(v)
            }
        }
        if !other.items.is_empty() {
            groups.push(Group {
                name: "Other",
                lanes: vec![other],
            });
        }
        groups
    }
}

fn business_days(today: NaiveDate, end: &str) -> i64 {
    let Some(end) = chrono::DateTime::parse_from_rfc3339(end)
        .ok()
        .map(|d| d.with_timezone(&Local).date_naive())
        .or_else(|| end.parse::<NaiveDate>().ok())
    else {
        return 0;
    };
    let days = (end - today).num_days().max(0);
    let weekday = i64::from(today.weekday().num_days_from_monday());
    5 * (days / 7) + (1..=days % 7).filter(|d| (weekday + d) % 7 < 5).count() as i64
}
pub fn sprint_title(sprint: &Value) -> String {
    let name = field(sprint, "name");
    let days = business_days(Local::now().date_naive(), field(sprint, "endDate"));
    if name.is_empty() || days == 0 {
        name.into()
    } else {
        trf("%@ · %@d left", &[&name, &days])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tickets::Command::*;
    fn data() -> Value {
        json!({"query":"component = iOS","columns":[
            {"name":"Doing","statusIds":["2","3"],"statuses":[{"id":"2","name":"Coding"},{"id":"3","name":"Review"}]}],
            "items":[{"key":"ATL-1","statusId":"2","status":"Coding","assigneeId":"a","assignee":"Someone"},
                     {"key":"ATL-2","statusId":"4","status":"Done","assignee":"Former user","statusCategory":"done"}]})
    }
    #[test]
    fn return_saves_only_this_projects_clause_and_late_reads_keep_new_edits() {
        let mut s = State::new();
        preview::dashboard(&mut s);
        s.model.page = Page::Board("Atlas".into());
        s.model.tickets.reduce(Feed::Board, data());
        s.preview = false;
        s.model.connected = true;
        let (api, requests) = api::test_client();
        s.api = Some(api);
        let tx = &mut Tx::default();
        let apply = Action::Ticket(ApplyBoardQuery);
        assert_eq!(s.model.tickets.board.query.text, "component = iOS");
        s.act(apply.clone(), tx);
        assert!(requests.try_recv().is_err());
        s.model.tickets.board.query = TextEdit::new("  labels = ui  ");
        s.act(apply.clone(), tx);
        let req = requests.try_recv().unwrap();
        assert_eq!((req.method, req.path.as_str()), ("POST", "/api/config"));
        assert_eq!(req.body, json!({"board_query_Atlas":"labels = ui"}));
        s.reply(req.target, Err("Write failed".into()), tx);
        assert!(requests.try_recv().is_err());
        s.act(apply.clone(), tx);
        s.reply(
            requests.try_recv().unwrap().target,
            Ok(json!({"ok":true})),
            tx,
        );
        let r = requests.try_recv().unwrap();
        assert_eq!(r.path, "/api/projects/Atlas/board?refresh=1");
        s.model.tickets.board.query = TextEdit::new("labels = other");
        s.reply(r.target, Ok(json!({"items":[],"query":"labels = ui"})), tx);
        assert_eq!(s.model.tickets.board.query.text, "labels = other");
        s.model.tickets.board.query = TextEdit::default();
        s.act(apply, tx);
        assert_eq!(
            requests.try_recv().unwrap().body,
            json!({"board_query_Atlas":""})
        );
    }
    #[test]
    fn grouped_lane_targets_survive_filtered_cards_and_slow_jira_indexing() {
        let mut board = Board::default();
        let mut snapshot = data();
        board.receive(&snapshot);
        let mine = board.groups(&snapshot, "a");
        assert_eq!(mine.len(), 1);
        assert_eq!(mine[0].lanes.len(), 2);
        assert_eq!(mine[0].lanes[1].name, "Review");
        assert_eq!(board.groups(&snapshot, "none")[1].name, "Other");
        board.moved("ATL-1", "Review", "3".into());
        board.receive(&snapshot);
        assert_eq!(board.groups(&snapshot, "a")[0].lanes[1].items.len(), 1);
        board.reject("ATL-1");
        assert_eq!(board.groups(&snapshot, "a")[0].lanes[0].items.len(), 1);
        board.moved("ATL-1", "Review", "3".into());
        snapshot["items"][0]["statusId"] = json!("3");
        snapshot["items"][0]["status"] = json!("Review");
        board.receive(&snapshot);
        assert!(board.pending.is_empty());
        snapshot["columns"] = Value::Null;
        let groups = board.groups(&snapshot, "");
        assert_eq!(
            groups.iter().map(|g| g.name).collect::<Vec<_>>(),
            ["Review", "Done"]
        );
    }
    #[test]
    fn business_days_skip_weekends_and_exclude_today() {
        let fri = "2026-12-25".parse().unwrap();
        assert_eq!(business_days(fri, "2026-12-28"), 1);
        assert_eq!(business_days(fri, "2027-01-01"), 5);
        assert_eq!(business_days(fri, "2026-12-24"), 0);
        assert_eq!(business_days(fri, "-"), 0);
    }
}
