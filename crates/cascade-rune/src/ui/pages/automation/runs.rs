use super::*;
pub(super) fn tabs(d: &Draft, t: Theme) -> El {
    t.segments(
        "automation-panels",
        usize::from(d.runs.is_some()),
        &[
            (
                "automation-editor-tab",
                if d.schedule() { tr("Schedule") } else { tr("Editor") },
                Pipeline(ShowRuns(false)),
            ),
            ("automation-runs-tab", tr("Runs"), Pipeline(ShowRuns(true))),
        ],
    )
    .h(32.)
}
pub(super) fn view(
    m: &Model,
    d: &Draft,
    t: Theme,
    mut body: El,
    runs: &crate::automation::library::Runs,
) -> El {
    let loading = m
        .requests
        .pending
        .contains_key(&Read::RunHistory(d.key.clone()));
    let title = if loading {
        tr("Loading runs…").into()
    } else if runs.items.is_empty() {
        tr("Automatic and manual runs").into()
    } else {
        trf("%@ recorded, newest first", &[&runs.items.len()])
    };
    body = body.child(
        row()
            .w_full()
            .center_y()
            .gap(8.)
            .child(label(title, 13., 480., t.muted).grow(1.).truncate())
            .child(
                t.icon("refresh", tr("Refresh Runs"), Pipeline(ShowRuns(true)))
                    .key("refresh-automation-runs")
                    .disabled(loading),
            ),
    );
    if runs.items.is_empty() && !loading {
        body = body.child(note(t, tr("No runs yet.")));
    }
    let mut history = col().w_full().key("automation-runs");
    for run in &runs.items {
        let Some(id) = run["id"].as_i64() else {
            continue;
        };
        let open = runs.expanded.contains(&id);
        let name = field(run, "subject");
        let status = field(run, "status");
        let ink = match status {
            "passed" | "completed" | "done" => t.good,
            "planned" | "launching" | "running" => t.accent,
            "error" | "failed" => t.danger,
            _ => t.muted,
        };
        let at = field(run, "finishedAt");
        let date = chrono::DateTime::parse_from_rfc3339(at)
            .map(|d| {
                d.with_timezone(&chrono::Local)
                    .format("%b %e, %H:%M")
                    .to_string()
            })
            .unwrap_or_default();
        let line = line(t)
            .hover(t.hover)
            .child(glyph(
                if open { "down" } else { "chevron-right" },
                12.,
                t.muted,
            ))
            .child(
                label(
                    if name.is_empty() {
                        field(run, "eventKind")
                    } else {
                        name
                    },
                    13.,
                    510.,
                    t.ink,
                )
                .grow(1.)
                .min_w(0.)
                .truncate()
                .help(name),
            )
            .child(label(status, 12., 510., ink).max_w(90.).truncate())
            .child(label(date, 11.5, 410., t.muted).help(at));
        history = history.child(
            click(line, tr("Show Run Details"), Pipeline(ExpandRun(id)))
                .key(format!("automation-run-{id}"))
                .a11y_selected(open),
        );
        if open {
            history = history.child(trace(t, run).key(format!("automation-trace-{id}")));
        }
    }
    scroll("automation-history").child(body.child(history))
}
