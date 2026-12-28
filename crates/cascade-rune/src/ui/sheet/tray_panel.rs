use super::*;

pub(super) fn view(m: &Model, t: Theme, height: f32) -> El {
    let agent = m.prefs.usage_agent;
    let selected = usize::from(agent == Agent::Claude);
    let picker = t.segments(
        tr("Usage agent"),
        selected,
        &[
            ("usage-codex", "Codex", Action::UsageAgent(Agent::Codex)),
            (
                "usage-claude",
                "Claude Code",
                Action::UsageAgent(Agent::Claude),
            ),
        ],
    );
    let mut body = col().w_full().gap(10.).padding(14.);
    if !m.library.reviews.is_empty() {
        body = body.child(label(tr("Review requested"), 12., 560., t.muted));
        for pr in &m.library.reviews {
            let Some(number) = pr["number"].as_u64() else {
                continue;
            };
            let project = field(pr, "projectId");
            let repo = field(pr, "repo");
            let title = format!("PR #{number} {}", field(pr, "title"));
            let pull = review::Pull {
                project: project.into(),
                repo: repo.into(),
                number,
            };
            let link = row()
                .w_full()
                .center_y()
                .h(38.)
                .gap(9.)
                .radius(6.)
                .hover(t.hover)
                .child(glyph("pull-request", 15., t.muted))
                .child(
                    col()
                        .grow(1.)
                        .min_w(0.)
                        .child(label(&title, 13., 510., t.ink).truncate())
                        .child(
                            label(
                                format!(
                                    "{} · {}",
                                    field(pr, "projectName"),
                                    field(&pr["author"], "login")
                                ),
                                11.,
                                420.,
                                t.muted,
                            )
                            .truncate(),
                        ),
                );
            body = body.child(
                click(link, &title, Action::Select(Page::Review(pull)))
                    .key(format!("review-{project}-{number}")),
            )
        }
        body = body.child(rule(t))
    }
    let data = &m.library.usage["agents"][agent.cli()];
    body = usage::details(m, t, agent, data, body);
    panel(t, Sheet::Tray, tr("Reviews & Usage"), 340., true)
        .max_h(height - 48.)
        .child(
            row()
                .w_full()
                .px(12.)
                .h(54.)
                .center_y()
                .child(picker)
                .child(flex())
                .child(
                    t.icon("cross-small", tr("Close"), Action::Show(Sheet::Closed))
                        .key("cancel"),
                ),
        )
        .child(rule(t))
        .child(alert(m, t))
        .child(
            col()
                .w_full()
                .max_h(height - 188.)
                .scroll(ScrollSpec::default())
                .child(body),
        )
        .child(rule(t))
        .child(
            row()
                .w_full()
                .h(44.)
                .px(15.)
                .center_y()
                .hover(t.hover)
                .role("button")
                .label(tr("Quit Cascade"))
                .focusable(true)
                .hit()
                .on_press(|_: &mut State, tx: &mut Tx| tx.request_quit())
                .child(label(tr("Quit Cascade"), 13., 440., t.ink)),
        )
}
