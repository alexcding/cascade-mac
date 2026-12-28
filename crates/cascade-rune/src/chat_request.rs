//! Local orchestration requests share the terminal question card. Answers go
//! to the issuing thread and generation, never through the terminal hook.
use super::*;
use session::prompt::Prompt;

#[derive(Clone, Debug, PartialEq)]
pub struct Key {
    pub thread: String,
    id: String,
    generation: Option<String>,
    refusals: usize,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Reply {
    Pick(usize, usize),
    Submit(&'static str),
}

pub struct Request {
    pub key: Key,
    pub form: Prompt,
    pub submitted: bool,
}

fn details(payload: &Value) -> String {
    let mut lines = Vec::new();
    if let Some(detail) = payload["detail"].as_str().filter(|s| !s.is_empty()) {
        lines.push(detail.to_owned());
    }
    for param in list(&payload["toolParamsDisplay"]) {
        let name = param["display_name"]
            .as_str()
            .unwrap_or_else(|| field(param, "name"));
        let value = &param["value"];
        let text = value
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| value.to_string());
        lines.push(format!("{name}: {text}"));
    }
    if payload["permissionProfile"].is_object() {
        lines.push(serde_json::to_string_pretty(&payload["permissionProfile"]).unwrap_or_default());
    }
    lines.join("\n")
}

impl Request {
    pub fn refresh(current: &mut Option<Box<Self>>, thread: &Value) {
        let mut open: Vec<(&Value, bool, usize)> = Vec::new();
        for event in list(&thread["activities"]) {
            let p = &event["payload"];
            let id = field(p, "requestId");
            if id.is_empty() {
                continue;
            }
            let matches = |row: &Value| {
                row["requestId"] == id
                    && (p["lifecycleGeneration"].is_null()
                        || row["lifecycleGeneration"].is_null()
                        || p["lifecycleGeneration"] == row["lifecycleGeneration"])
            };
            match field(event, "kind") {
                kind @ ("approval.requested" | "user-input.requested") => {
                    open.retain(|(prev, _, _)| prev["requestId"] != id);
                    let question = kind == "user-input.requested";
                    if !question || !list(&p["questions"]).is_empty() {
                        open.push((p, question, 0))
                    }
                }
                "provider.approval.respond.failed" | "provider.user-input.respond.failed"
                    if p["settlementStatus"] == "retryable" =>
                {
                    if let Some((_, _, n)) = open.iter_mut().find(|(r, _, _)| matches(r)) {
                        *n += 1
                    }
                }
                "approval.resolved"
                | "user-input.resolved"
                | "provider.approval.respond.failed"
                | "provider.user-input.respond.failed" => open.retain(|(r, _, _)| !matches(r)),
                _ => {}
            }
        }
        let Some((p, questions, refusals)) = open.into_iter().find(|(p, _, _)| {
            let rows = list(&thread["pendingInteractions"])
                .iter()
                .rev()
                .filter(|r| r["requestId"] == p["requestId"]);
            rows.clone()
                .find(|r| r["lifecycleGeneration"] == p["lifecycleGeneration"])
                .or_else(|| rows.into_iter().next())
                .is_none_or(|r| matches!(field(r, "status"), "" | "pending" | "retryable"))
        }) else {
            *current = None;
            return;
        };
        let key = Key {
            thread: field(thread, "id").into(),
            id: field(p, "requestId").into(),
            generation: p["lifecycleGeneration"].as_str().map(str::to_owned),
            refusals,
        };
        if current.as_ref().is_some_and(|r| r.key == key) {
            return;
        }
        let request = if questions {
            let qs = list(&p["questions"])
                .iter()
                .filter(|q| !field(q, "id").is_empty() && q["question"].is_string())
                .collect::<Vec<_>>();
            if qs.is_empty() {
                *current = None;
                return;
            }
            json!({"truncated": p["truncated"]==true,"prompt":{"kind":"question","questions":qs,"choices":[{"id":"answer"}]}})
        } else {
            let tool = match field(p, "requestKind") {
                "command" => "a command",
                "file-read" => "a file read",
                "file-change" => "a file change",
                "permissions" => "more permissions",
                _ => p["toolName"].as_str().unwrap_or("a tool"),
            };
            let mut choices = vec![json!({"id":"allow"}), json!({"id":"deny"})];
            if p["sessionApprovalAvailable"] != false {
                choices.push(json!({"id":"allow-always","role":"allow","sessionOnly":true}));
            }
            json!({"tool":tool,"detail":details(p),"truncated":p["truncated"]==true,
              "prompt":{"kind":"approval","choices":choices}})
        };
        let count = list(&request["prompt"]["questions"]).len();
        let form = Prompt {
            id: key.id.clone(),
            run: String::new(),
            page: Page::Chat(key.thread.clone()),
            request,
            selected: vec![vec![]; count],
            other: (0..count).map(|_| TextEdit::default()).collect(),
        };
        *current = Some(Box::new(Self {
            key,
            form,
            submitted: false,
        }));
    }
    fn answers(&self) -> Value {
        let mut answers = json!({});
        for (i, q) in self.form.questions().iter().enumerate() {
            let multi = q["multiSelect"] == true;
            let own = self.form.other[i].text.trim();
            let mut values = Vec::new();
            if own.is_empty() || multi {
                for pick in &self.form.selected[i] {
                    let Some(o) = list(&q["options"]).iter().find(|o| o["label"] == *pick) else {
                        continue;
                    };
                    values.push(o["value"].as_str().unwrap_or(pick));
                }
            }
            if !own.is_empty() {
                let name = field(q, "customAnswerId");
                if name.is_empty() {
                    values.push(own)
                } else {
                    answers[name] = json!(own)
                }
            }
            let id = field(q, "id");
            if multi {
                answers[id] = json!(values)
            } else if let Some(v) = values.first() {
                answers[id] = json!(v)
            }
        }
        answers
    }
    fn command(&self, choice: &str) -> Option<Value> {
        if self.submitted || !self.form.permits(choice) {
            return None;
        }
        let mut cmd = match choice {
            "answer" => json!({"type":"thread.user-input.respond","answers":self.answers()}),
            _ => json!({"type":"thread.approval.respond","decision":match choice {
                "allow"=>"accept","allow-lasting"=>"acceptForSession","deny"=>"decline",_=>return None
            }}),
        };
        cmd["threadId"] = json!(self.key.thread);
        cmd["requestId"] = json!(self.key.id);
        if let Some(g) = &self.key.generation {
            cmd["lifecycleGeneration"] = json!(g)
        }
        Some(cmd)
    }
}
impl State {
    pub fn chat_reply(&mut self, pane: bool, key: Key, reply: Reply) {
        let m = &self.model;
        if m.form.sheet != Sheet::Closed || self.viewer.is_some() {
            return;
        }
        let req = if pane {
            if m.inspector_hidden() || !m.pane_shell().is_some_and(|c| c["id"] == key.thread) {
                return;
            }
            &mut self.pane.approval
        } else {
            if m.page != Page::Chat(key.thread.clone()) {
                return;
            }
            &mut self.model.work.approval
        };
        let Some(r) = req.as_mut().filter(|r| r.key == key && !r.submitted) else {
            return;
        };
        match reply {
            Reply::Pick(i, j) => r.form.pick(i, j),
            Reply::Submit(choice) => {
                if let Some(cmd) = r.command(choice) {
                    self.dispatch(Write::Respond(key), cmd)
                }
            }
        }
    }
}
