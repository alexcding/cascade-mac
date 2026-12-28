use super::*;
use remote::Op;
pub(super) fn view(m: &Model, t: Theme, height: f32) -> El {
    let f = &m.form;
    let Some(d) = &f.peer else { return el() };
    let mac = m
        .peer(&d.peer)
        .map(|p| field(p, "name"))
        .unwrap_or_default();
    let item = if d.op == Op::Create {
        m.macs
            .get(&d.peer)
            .and_then(|mac| mac.library.projects.iter().find(|p| p.info.id == d.id))
            .map(|p| p.info.name.clone())
    } else {
        m.remote_task(&d.peer, &d.id).map(|s| s.label())
    }
    .unwrap_or_default();
    let mut body = panel(t, Sheet::Peer, d.op.title(), 396., false)
        .padding(20.)
        .gap(12.)
        .child(label(d.op.title(), 16., 620., t.ink))
        .child(label(format!("{item} · {mac}"), 13., 450., t.muted).truncate());
    if d.wait.is_some() {
        return body
            .child(label(tr("Waiting for the other Mac…"), 13., 420., t.muted))
            .child(
                label(
                    tr("Closing this window stops waiting. An accepted action can still finish."),
                    12.,
                    410.,
                    t.muted,
                )
                .wrap(),
            )
            .child(
                row()
                    .w_full()
                    .child(flex())
                    .child(t.button(tr("Close"), Action::Show(Sheet::Closed))),
            );
    }
    let submit = match d.op {
        Op::Create => {
            body = body
                .child(t.segments(
                    tr("Agent"),
                    usize::from(f.agent == Agent::Claude),
                    &[
                        ("remote-codex", "Codex", Action::Agent(Agent::Codex)),
                        ("remote-claude", "Claude", Action::Agent(Agent::Claude)),
                    ],
                ))
                .child(
                    input(t, "peer-prompt", tr("Initial prompt"), |f| &mut f.name, &f.name).autofocus(),
                )
                .child(input(
                    t,
                    "peer-branch",
                    tr("Branch (optional)"),
                    |f| &mut f.base,
                    &f.base,
                ));
            tr("Create Task")
        }
        Op::Handoff(_) => {
            body=body.child(label(tr("The other Mac will switch agents in this worktree and pass the conversation to the next agent. Uncommitted changes stay in place."),13.,420.,t.ink).w_full().wrap());
            d.op.title()
        }
        Op::Preview => tr("Review Removal"),
        Op::Remove => {
            let v = &f.preview;
            let mut text = if v["removesWorktree"] == true {
                tr("This deletes the worktree and its uncommitted changes on the other Mac.")
            } else {
                tr("The project checkout will stay on the other Mac.")
            }
            .to_string();
            text.push_str("\n\nTasks to remove");
            for id in list(&v["sessions"]).iter().filter_map(Value::as_str) {
                text.push_str(&format!(
                    "\n• {}",
                    m.remote_task(&d.peer, id)
                        .map(|t| t.label())
                        .unwrap_or_else(|| id.into())
                ))
            }
            if let Some(n) = v["paneChats"].as_u64().filter(|n| *n > 0) {
                text.push_str(&trf("\nPane chats to remove · %@", &[&n]))
            }
            for name in list(&v["holders"]).iter().filter_map(Value::as_str) {
                text.push_str(&trf("\nOpen in %@", &[&name]))
            }
            body = body.child(
                col()
                    .key("peer-plan")
                    .w_full()
                    .scroll(ScrollSpec::default())
                    .h((height - 260.).clamp(120., 220.))
                    .child(label(text, 13., 440., t.ink).wrap_anywhere()),
            );
            tr("Remove Task")
        }
        op => op.title(),
    };
    body.child(alert(m, t)).child(footer(m, t, submit))
}
