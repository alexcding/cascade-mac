//! A paired client addresses a local session by task and run. Reuse the
//! foreground check and screen-driven model picker without selecting it or
//! giving the client the terminal text.
use super::*;
const UNAVAILABLE: &str = "The task changed or the Mac could not verify the agent. Check Terminal.";

pub(crate) struct ModelRequest {
    recipient: Recipient,
    key: String,
    preset: menu::Preset,
}
pub(crate) struct Control {
    recipient: Recipient,
    key: String,
    action: ControlAction,
    ack: mpsc::Receiver<bool>,
}
enum ControlAction {
    Prompt(Option<String>),
    Stop,
    Stopping,
    Switch(menu::Preset),
}

impl State {
    fn host_agent_recipient(&self, page: &Page) -> Option<Recipient> {
        let Page::Task(id) = page else { return None };
        if self.model.settings.remote["enabled"] != true
            || self.stopping.is_some()
            || self.model.requests.busy
        {
            return None;
        }
        let task = self
            .model
            .library
            .tasks
            .iter()
            .find(|task| &task.id == id)?;
        let sh = self.shells.get(page)?;
        if sh.service.is_none()
            || sh.run.is_empty()
            || sh.ended.is_some()
            || sh.disconnected
            || sh.delivery.is_some()
        {
            return None;
        }
        Some(Recipient {
            agent: Agent::for_cli(&task.cli)?,
            page: page.clone(),
            mount: sh.mount,
            run: sh.run.clone(),
            pid: sh.pid?,
            input: sh.input_revision,
        })
    }
    pub(super) fn host_model_recipient(&self, page: &Page) -> Option<Recipient> {
        let Page::Task(id) = page else { return None };
        if !self.available_for_agent_input(id, page) || self.model.form.sheet != Sheet::Closed {
            return None;
        }
        self.host_agent_recipient(page)
    }
    pub(crate) fn control_agent(&mut self, key: &str, page: &Page, op: &str, args: &Value) {
        let fail = |s: &mut State| s.answer_host(key, Err(UNAVAILABLE.into()));
        let Some(recipient) = self.host_agent_recipient(page).filter(|target| {
            args["runId"] == target.run
                && !self.host.controls.contains_key(page)
                && !self.switching.as_ref().is_some_and(|sw| sw.uses(page))
        }) else {
            return fail(self);
        };
        let action = match op {
            "interrupt" => ControlAction::Stop,
            "agent-prompt" => ControlAction::Prompt(args["pasted"].as_str().map(str::to_owned)),
            "switch-model" if !field(args, "model").is_empty() => ControlAction::Switch(
                menu::Preset::new(recipient.agent.provider(), field(args, "model"))
                    .with_effort(field(args, "effort")),
            ),
            _ => return fail(self),
        };
        let Some(ack) = self.shells[page].guarded_input(recipient.agent, AgentInput::Verify) else {
            return fail(self);
        };
        self.host.controls.insert(
            page.clone(),
            Control {
                recipient,
                key: key.into(),
                action,
                ack,
            },
        );
    }
    pub(crate) fn check_controls(&mut self) {
        if self.host.controls.is_empty() {
            return;
        }
        let ready: Vec<_> = self
            .host
            .controls
            .iter()
            .filter_map(|(page, probe)| match probe.ack.try_recv() {
                Err(mpsc::TryRecvError::Empty) => None,
                result => Some((page.clone(), result.unwrap_or(false))),
            })
            .collect();
        for (page, ok) in ready {
            let mut probe = self.host.controls.remove(&page).unwrap();
            let id = &probe.key;
            let target = &probe.recipient;
            if !ok || self.host_agent_recipient(&page).as_ref() != Some(target) {
                self.answer_host(id, Err(UNAVAILABLE.into()));
                continue;
            }
            if matches!(probe.action, ControlAction::Stopping) {
                self.answer_host(id, Ok(Value::Null));
                continue;
            }
            let sh = &self.shells[&page];
            let Page::Task(task) = &page else {
                unreachable!()
            };
            let busy = self.model.busy_agent(task);
            let asking = self
                .model
                .library
                .activity
                .get(&page)
                .is_some_and(|a| a.status == sidebar::Status::Waiting)
                || self
                    .model
                    .agent_prompt
                    .as_ref()
                    .is_some_and(|p| p.run == target.run);
            let line = sh.composer_line(target.agent);
            let working = line.as_ref().is_some_and(|l| l.working);
            let idle = line
                .as_ref()
                .is_some_and(|l| l.draft.is_empty() && !l.working);
            match probe.action {
                ControlAction::Prompt(pasted) => {
                    let draft = line.as_ref().is_some_and(|l| !l.draft.is_empty());
                    let matches = line.as_ref().is_some_and(|l| match &pasted {
                        Some(text) => {
                            !text.trim().is_empty()
                                && l.draft.split_whitespace().eq(text.split_whitespace())
                        }
                        None => l.draft.is_empty(),
                    });
                    let ready = matches && !asking && (pasted.is_some() || working == busy);
                    let revision =
                        format!("{}-{}-{}", target.mount, target.input, sh.screen_revision);
                    let result = json!({"runId":target.run,"agentPgid":target.pid,"ready":ready,"screenWorking":working,
                        "draft":draft && pasted.is_none(),"revision":revision,"busy":busy && !asking,"asking":asking || line.is_none(),
                        "atPrompt":!busy && !asking && idle});
                    self.answer_host(id, Ok(result));
                }
                ControlAction::Stop => {
                    if idle && !asking {
                        self.answer_host(id, Ok(Value::Null));
                        continue;
                    }
                    if asking || !working || !busy || line.is_none_or(|l| !l.draft.is_empty()) {
                        self.answer_host(
                            id,
                            Err(
                                "Check Terminal for a question, unfinished message or idle prompt."
                                    .into(),
                            ),
                        );
                        continue;
                    }
                    if let Some(ack) = sh.guarded_input(target.agent, AgentInput::Keys(vec![0x1b]))
                    {
                        probe.ack = ack;
                        probe.action = ControlAction::Stopping;
                        self.host.controls.insert(page, probe);
                    } else {
                        self.answer_host(id, Err(UNAVAILABLE.into()))
                    }
                }
                ControlAction::Switch(preset) => {
                    if self.switching.is_some()
                        || !idle
                        || self.host_model_recipient(&page).as_ref() != Some(target)
                    {
                        self.answer_host(id, Err(UNAVAILABLE.into()));
                        continue;
                    }
                    self.issue(api::Request {
                        method: "GET",
                        path: api::query("/api/agent/catalog", &[("cli", target.agent.cli())]),
                        target: Target::HostModels(Box::new(ModelRequest {
                            recipient: probe.recipient,
                            key: probe.key,
                            preset,
                        })),
                        body: Value::Null,
                    })
                }
                ControlAction::Stopping => unreachable!(),
            }
        }
    }
    pub(crate) fn control_models(
        &mut self,
        request: ModelRequest,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) {
        let ModelRequest {
            recipient,
            key,
            preset,
        } = request;
        if self.switching.is_some()
            || self.host_model_recipient(&recipient.page).as_ref() != Some(&recipient)
        {
            return self.answer_host(&key, Err(UNAVAILABLE.into()));
        }
        let data = match result {
            Ok(v) => v,
            Err(e) => return self.answer_host(&key, Err(e)),
        };
        match self.prepare_switch(
            recipient,
            list(&data["models"]),
            preset,
            Some(key.clone()),
            tx.clock(),
        ) {
            Ok(change) => self.begin_switch(change, tx),
            Err(e) => self.answer_host(&key, Err(e.into())),
        }
    }
}
