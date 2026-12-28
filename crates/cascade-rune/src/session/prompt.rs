//! A prompt is bound to a specific hook request, run and page. Anything
//! the chat cannot show goes back to the CLI without making a decision.
use super::*;

pub fn summary(r: &Value) -> String {
    let p = &r["prompt"];
    if let Some(q) = list(&p["questions"])
        .first()
        .map(|q| field(q, "question"))
        .filter(|q| !q.is_empty())
    {
        return q.to_string();
    }
    if p["kind"] == "plan" {
        return "Plan ready to review".into();
    }
    let line = field(r, "detail").lines().next().unwrap_or_default();
    match field(r, "kind") {
        "run" if !line.is_empty() => trf("Wants to run %@", &[&line]),
        "edit" | "create" if !line.is_empty() => trf("Wants to edit %@", &[&std::path::Path::new(line)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()]),
        "patch" => "Wants to edit files".into(),
        _ => field(r, "tool")
            .rsplit("__")
            .next()
            .filter(|t| !t.is_empty())
            .map(|t| trf("Wants to use %@", &[&t.replace('_', " ")]))
            .unwrap_or_default(),
    }
}
pub struct Prompt {
    pub id: String,
    pub run: String,
    pub page: Page,
    pub request: Value,
    pub selected: Vec<Vec<String>>,
    pub other: Vec<TextEdit>,
}
impl Prompt {
    pub fn from_event(e: &Value, page: Page) -> Option<Self> {
        let r = &e["request"];
        let p = &r["prompt"];
        let questions = list(&p["questions"]);
        if field(e, "id").is_empty()
            || field(e, "runId").is_empty()
            || !matches!(field(p, "kind"), "approval" | "question")
            || (p["kind"] == "question" && questions.is_empty())
        {
            return None;
        }
        Some(Self {
            id: field(e, "id").into(),
            run: field(e, "runId").into(),
            page,
            request: r.clone(),
            selected: vec![Vec::new(); questions.len()],
            other: questions.iter().map(|_| TextEdit::default()).collect(),
        })
    }
    pub fn questions(&self) -> &[Value] {
        list(&self.request["prompt"]["questions"])
    }
    pub fn pick(&mut self, i: usize, j: usize) {
        let Some(q) = self.questions().get(i) else {
            return;
        };
        let Some(o) = list(&q["options"]).get(j) else {
            return;
        };
        let name = field(o, "label").to_string();
        let multi = q["multiSelect"] == true;
        let values = &mut self.selected[i];
        if let Some(at) = values.iter().position(|v| *v == name) {
            values.remove(at);
        } else {
            if !multi {
                values.clear();
                self.other[i] = TextEdit::default()
            }
            values.push(name)
        }
    }
    pub fn permits(&self, choice: &str) -> bool {
        let p = &self.request["prompt"];
        let offered = list(&p["choices"]).iter().any(|c| c["id"] == choice);
        if choice == "deny" {
            return offered;
        }
        if self.request["truncated"] != false {
            return false;
        }
        match choice {
            "allow" => offered && p["kind"] == "approval",
            "allow-lasting" => {
                p["kind"] == "approval"
                    && list(&p["choices"])
                        .iter()
                        .any(|c| c["role"] == "allow" && c["sessionOnly"] == true)
            }
            "answer" => {
                offered
                    && p["kind"] == "question"
                    && self.questions().iter().enumerate().all(|(i, _)| {
                        !self.selected[i].is_empty() || !self.other[i].text.trim().is_empty()
                    })
            }
            _ => false,
        }
    }
    pub fn answer(&self, choice: &str) -> Value {
        if choice != "answer" {
            return json!({"id":self.id,"decision":choice});
        }
        let mut answers = json!({});
        for (i, q) in self.questions().iter().enumerate() {
            let mut options = self.selected[i].clone();
            let other = self.other[i].text.trim();
            if !other.is_empty() {
                if q["multiSelect"] != true {
                    options.clear()
                }
                options.push(other.into())
            }
            answers[field(q, "id")] = json!(options)
        }
        json!({"id":self.id,"reply":{"choice":"answer","answers":answers}})
    }
}
impl State {
    pub fn request_visible(&self, p: &Prompt) -> bool {
        (self.viewer.is_none() || !self.model.compact() && !self.model.work.maximized)
            && self.model.page == p.page
            && self.model.form.sheet == Sheet::Closed
            && !self.model.work.terminal
            && self.visible
            && self
                .shells
                .get(&p.page)
                .is_some_and(|sh| sh.ended.is_none() && sh.run == p.run)
    }
    pub fn release_hidden_prompt(&mut self) -> bool {
        if self
            .model
            .agent_prompt
            .as_ref()
            .is_some_and(|p| !self.request_visible(p))
        {
            let prompt = self.model.agent_prompt.take().unwrap();
            self.send_permission(prompt.answer("pass"));
            return true;
        }
        false
    }
    pub fn send_permission(&mut self, body: Value) {
        self.issue(api::Request {
            target: Target::Hook,
            method: "POST",
            path: "/api/agent/permission".into(),
            body,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_a_visible_matching_run_can_approve_and_questions_keep_their_ids() {
        let mut s = State::new();
        preview::dashboard(&mut s);
        let page = Page::Task("Saved routes".into());
        let mut tx = Tx::default();
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.visible = true;
        s.model.page = page.clone();
        s.model.work.terminal = false;
        s.shells.insert(
            page,
            Terminal {
                run: "run".into(),
                ..Terminal::fixture(b"")
            },
        );
        let mut event = json!({"type":"agent-permission","cli":"codex","id":"a","runId":"run","request":{"tool":"Shell","detail":"pwd","truncated":true,"prompt":{"kind":"approval","choices":[{"id":"allow"},{"id":"deny"}]}}});
        s.hook(&event);
        s.act(Action::Permission("a".into(), "allow"), &mut tx);
        assert!(requests.try_recv().is_err());
        s.model.work.terminal = true;
        assert!(s.release_hidden_prompt());
        assert_eq!(
            requests.recv().unwrap().body,
            json!({"id":"a","decision":"pass"})
        );
        s.model.work.terminal = false;
        event["id"] = json!("b");
        event["request"]["truncated"] = json!(false);
        s.hook(&event);
        s.act(Action::Permission("a".into(), "allow"), &mut tx);
        s.act(Action::Permission("b".into(), "allow-lasting"), &mut tx);
        assert!(requests.try_recv().is_err());
        s.act(Action::Permission("b".into(), "allow"), &mut tx);
        assert_eq!(
            requests.recv().unwrap().body,
            json!({"id":"b","decision":"allow"})
        );
        event["id"] = json!("c");
        event["request"]["prompt"] = json!({"kind":"question","choices":[{"id":"answer"},{"id":"deny"}],"questions":[{"id":"q-0","options":[{"label":"A"},{"label":"B"}],"multiSelect":true},{"id":"q-1","options":[]}]});
        s.hook(&event);
        for j in 0..2 {
            s.act(Action::AnswerOption("c".into(), 0, j), &mut tx)
        }
        s.act(Action::Permission("c".into(), "answer"), &mut tx);
        assert!(requests.try_recv().is_err());
        s.model.agent_prompt.as_mut().unwrap().other[1] = TextEdit::new("manual");
        s.act(Action::Permission("c".into(), "answer"), &mut tx);
        assert_eq!(
            requests.recv().unwrap().body,
            json!({"id":"c","reply":{"choice":"answer","answers":{"q-0":["A","B"],"q-1":["manual"]}}})
        );
        s.hook(&event);
        s.hook(&json!({"type":"agent-permission-done","id":"c","runId":"run"}));
        assert!(s.model.agent_prompt.is_none());
    }
}
