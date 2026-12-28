//! Complete only from the requested session's CLI and checkout. The device
//! supplies a search term, never a command to execute or a filesystem root.
use super::*;

#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum Operation {
    Commands,
    Files,
    Edit,
}
#[derive(Deserialize)]
pub(super) struct Query {
    target: Destination,
    action: Operation,
    text: String,
    tool: Option<String>,
}
pub struct Completions {
    query: Query,
    mount: Uuid,
    epoch: u64,
    reply: Reply,
}
fn edit(q: &Query) -> Answer {
    if q.target.mode != Mode::Chat || !valid_text(&q.text) {
        return Err(CHANGED.into());
    }
    let mut draft = q.text.clone();
    let mut back = 0;
    match q.tool.as_deref() {
        Some("commands") if draft.is_empty() => draft.push('/'),
        Some("mention") => {
            if !draft.is_empty() && !draft.ends_with(char::is_whitespace) {
                draft.push(' ')
            }
            draft.push('@')
        }
        Some("code") => {
            if !draft.is_empty() {
                draft.push('\n')
            }
            let fence = "\x60\x60\x60";
            draft.push_str(&format!("{fence}\n\n{fence}"));
            back = 4;
        }
        Some("clear") => draft.clear(),
        _ => return Err("This action is unavailable for the current draft.".into()),
    }
    if !valid_text(&draft) {
        return Err(CHANGED.into());
    }
    Ok(json!({"items":[],"draft":draft,"caret":draft.encode_utf16().count()-back}).to_string())
}
fn rows(q: &Query, value: Value) -> String {
    let mut items = vec![];
    match q.action {
        Operation::Commands => {
            let term = q.text.trim_start_matches('/').to_lowercase();
            let mut later = vec![];
            for row in list(&value["commands"]) {
                let name = field(row, "name").trim_start_matches('/');
                let lower = name.to_lowercase();
                if name.is_empty()
                    || name.chars().any(|c| c.is_control() || c.is_whitespace())
                    || !lower.contains(&term)
                {
                    continue;
                }
                let detail = [field(row, "hint"), field(row, "description")]
                    .into_iter()
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
                    .join(" ");
                let entry = json!({"title":format!("/{name}"),"detail":detail,"insert":format!("/{name} "),"kind":"command"});
                if lower.starts_with(&term) {
                    items.push(entry)
                } else if later.len() < 40 {
                    later.push(entry)
                }
                if items.len() == 40 {
                    break;
                }
            }
            items.extend(later);
            items.truncate(40);
        }
        Operation::Files => {
            for row in list(&value["entries"]).iter().take(40) {
                let path = field(row, "path");
                if path.is_empty() || path.chars().any(char::is_control) {
                    continue;
                }
                let mut token = match q.target.mode {
                    Mode::Chat => crate::composer::mentions(vec![path.into()]),
                    Mode::Terminal => {
                        let mut escaped = String::from("@");
                        for ch in path.chars() {
                            if !ch.is_alphanumeric() && !"/._-".contains(ch) {
                                escaped.push('\\')
                            }
                            escaped.push(ch)
                        }
                        escaped
                    }
                };
                token.push(' ');
                let name = path
                    .trim_end_matches('/')
                    .rsplit('/')
                    .next()
                    .unwrap_or(path);
                items.push(json!({"title":name,"detail":path,"insert":token,"kind":if row["kind"]=="directory"{"folder"}else{"file"}}));
            }
        }
        Operation::Edit => {}
    }
    json!({"items":items}).to_string()
}
impl State {
    pub(super) fn compose_input(&mut self, q: Query, reply: Reply) {
        let Some(sh) = q.target.resolve(self) else {
            let _ = reply.send(Err(GONE.into()));
            return;
        };
        let task = self
            .model
            .library
            .tasks
            .iter()
            .find(|t| t.id == q.target.task)
            .unwrap();
        if Agent::for_cli(&task.cli).is_none()
            || !std::path::Path::new(&task.worktree).is_absolute()
        {
            let _ = reply.send(Err(GONE.into()));
            return;
        }
        if matches!(q.action, Operation::Edit) {
            let _ = reply.send(edit(&q));
            return;
        }
        if q.text.len() > 512 || q.text.chars().any(char::is_control) {
            let _ = reply.send(Err("Invalid search term.".into()));
            return;
        }
        let (path, body) = match q.action {
            Operation::Commands => (
                api::query(
                    "/api/agent/commands",
                    &[("cli", &task.cli), ("worktree", &task.worktree)],
                ),
                Value::Null,
            ),
            Operation::Files => api::rpc(
                "projects.searchEntries",
                json!({"cwd":task.worktree,"query":q.text,"limit":40}),
            ),
            Operation::Edit => unreachable!(),
        };
        self.issue(api::Request {
            path,
            method: if body.is_null() { "GET" } else { "POST" },
            body,
            target: Target::Completions(Box::new(Completions {
                query: q,
                mount: sh.mount,
                epoch: self.host.input.epoch,
                reply,
            })),
        });
    }
    pub fn complete_input(&self, request: Completions, result: Result<Value, String>) {
        let answer = if request.epoch == self.host.input.epoch
            && request
                .query
                .target
                .resolve(self)
                .is_some_and(|sh| sh.mount == request.mount)
        {
            result.map(|data| rows(&request.query, data))
        } else {
            Err(GONE.into())
        };
        let _ = request.reply.send(answer);
    }
}
