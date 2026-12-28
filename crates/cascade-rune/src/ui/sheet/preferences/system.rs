//! Diagnostics are a view of the latest successful reads, even when a
//! subsequent refresh fails. There is only one scroll area for this page.
use super::*;
use resources::{Monitor, cpu, memory};

fn heading(t: Theme, title: &str, refresh: El) -> El {
    row()
        .w_full()
        .px(10.)
        .center_y()
        .child(label(title, 13., 620., t.ink))
        .child(flex())
        .child(refresh)
}

fn cells(t: Theme, values: [&str; 5], header: bool) -> El {
    let mut line = row()
        .w_full()
        .center_y()
        .gap(6.)
        .px(8.)
        .h(if header { 28. } else { 24. });
    for (i, text) in values.into_iter().enumerate() {
        let content = label(text, 12., if header { 510. } else { 425. }, t.ink).truncate();
        let cell = match i {
            0 => content.w(82.),
            1 => content.min_w(0.).grow(1.).help(text),
            2 => content.w(46.),
            3 => content.w(74.),
            _ => content.w(72.),
        };
        if header && i > 0 {
            line = line.child(el().size(1., 15.).fill(t.rule));
        }
        line = line.child(cell);
    }
    line
}

fn table(t: Theme, stats: &Monitor) -> El {
    let mut table = col()
        .w_full()
        .key("resources-processes")
        .child(cells(
            t,
            [tr("Component"), tr("Process"), tr("PID"), tr("Memory"), tr("CPU")],
            true,
        ))
        .child(rule(t));
    let rows = stats.sample.as_ref().map_or(&[][..], |s| &s.rows);
    for i in 0..rows.len().max(3) {
        let mut entry = if let Some(p) = rows.get(i) {
            let id = (p.pid, p.started);
            let selected = stats.selected == Some(id);
            let mem = memory(p.bytes);
            let usage = cpu(p.cpu);
            let pid = p.pid.to_string();
            let values = [p.group.title(), p.name.as_str(), &pid, &mem, &usage];
            let mut row = cells(t, values, false)
                .key(format!("process-{}-{}", p.pid, p.started))
                .label(values.join(", "))
                .a11y_selected(selected)
                .hit()
                .hover(t.hover)
                .on_press(move |s: &mut State, tx: &mut Tx| {
                    s.resources.selected = (s.resources.selected != Some(id)).then_some(id);
                    tx.instant()
                });
            if selected {
                row = row.fill(t.accent.alpha(0.18))
            }
            row
        } else {
            el().w_full().h(24.)
        };
        if i % 2 == 1
            && !rows
                .get(i)
                .is_some_and(|p| stats.selected == Some((p.pid, p.started)))
        {
            entry = entry.fill(t.ink.alpha(0.024));
        }
        table = table.child(entry)
    }
    table
}

fn usage(t: Theme, stats: &Monitor) -> El {
    let sample = stats.sample.as_ref();
    let mut content = card(t);
    for (name, key, value) in [
        (
            tr("Cascade memory"),
            "resources-memory",
            sample.map(|s| memory(s.memory(false))),
        ),
        (
            tr("Running in terminals"),
            "resources-terminal-memory",
            sample.map(|s| memory(s.memory(true))),
        ),
        (tr("Listed CPU"), "resources-cpu", sample.map(|s| s.cpu())),
    ] {
        let value = value.as_deref().unwrap_or(tr("Sampling…"));
        content = content.child(
            label(format!("{}: {value}", tr(name)), 13., 435., t.ink)
                .key(key)
                .selectable(true),
        );
    }
    content = content.child(rule(t))
        .child(hint(t,tr("CPU updates every 3 seconds while this view is active. 100% means one CPU core. Memory uses physical footprint when available.")))
        .child(rule(t))
        .child(hint(t,tr("Includes the app, connected backend, PTY helper and their descendants, plus the WebKit and other helper processes macOS runs for the app. Totals cover only listed processes.")));
    if !stats.error.is_empty() {
        content = content.child(
            label(&stats.error, 12., 445., t.danger)
                .wrap_anywhere()
                .w_full()
                .selectable(true),
        );
        if sample.is_some() {
            content = content.child(hint(t, tr("Showing the last successful sample.")));
        }
    }
    if let Some(sample) = sample {
        for note in &sample.notes {
            content = content.child(hint(t, note));
        }
    }
    content = content.child(table(t, stats));
    if let Some(sample) = sample {
        content = content.child(hint(t, &trf("Sampled %@", &[&sample.time])));
    }
    content
}

fn cache_summary(cache: &Value, key: &str, count_label: &str) -> (String, String) {
    let count = if cache.is_object() {
        format!("{}: {}", tr(count_label), cache[key].as_u64().unwrap_or(0))
    } else {
        tr("No snapshot").into()
    };
    let date = field(cache, "lastSynced");
    let synced = if date.is_empty() {
        tr("Never synced").into()
    } else {
        let value = chrono::DateTime::parse_from_rfc3339(date)
            .map(|d| {
                d.with_timezone(&chrono::Local)
                    .format("%b %-d, %Y, %H:%M")
                    .to_string()
            })
            .unwrap_or_else(|_| date.to_owned());
        trf("Last synced: %@", &[&value])
    };
    (count, synced)
}

fn subgroup(t: Theme) -> El {
    col()
        .w_full()
        .padding(7.)
        .gap(7.)
        .radius(6.)
        .fill(t.ink.alpha(0.035))
}
fn project(t: Theme, data: &Value, p: &Value) -> El {
    let id = field(p, "id");
    let repo = field(p, "repo");
    let mut group = subgroup(t).child(
        value(
            t,
            if repo.is_empty() {
                tr("No GitHub repository")
            } else {
                repo
            },
        )
        .selectable(true),
    );
    let board = format!("board:{id}");
    for (name, title, cache, key, caption) in [
        (
            "github",
            "GitHub",
            &data["snapshots"][id],
            "open",
            tr("Open PRs"),
        ),
        (
            "board",
            tr("Sprint board"),
            &data["jiraSnapshots"][&board],
            "tickets",
            tr("Tickets"),
        ),
    ] {
        let (count, synced) = cache_summary(cache, key, caption);
        let line = row()
            .w_full()
            .center_y()
            .gap(8.)
            .child(label(title, 12.5, 535., t.ink).w(95.))
            .child(label(count, 12.5, 425., t.ink).selectable(true))
            .child(flex())
            .child(value(t, &synced).min_w(0.).help(&synced));
        group = group.child(line.key(format!("diagnostics-cache-{id}-{name}")));
        let error = field(cache, "error");
        if !error.is_empty() {
            group = group.child(
                label(error, 12., 440., t.danger)
                    .w_full()
                    .wrap_anywhere()
                    .selectable(true),
            )
        };
    }
    col()
        .w_full()
        .gap(4.)
        .key(format!("cache-{id}"))
        .child(
            label(field(p, "name"), 13., 610., t.ink)
                .truncate()
                .selectable(true),
        )
        .child(group)
}

fn database(s: &State, t: Theme) -> El {
    let data = &s.model.settings.database;
    let mut info = card(t).child(hint(t,tr("Reads the saved snapshots. Refreshing this inspector does not run GitHub or Jira commands."))).child(rule(t));
    if !s.resources.database_error.is_empty() {
        info = info.child(
            label(tr(&s.resources.database_error), 12., 440., t.danger)
                .w_full()
                .wrap_anywhere()
                .selectable(true),
        );
        if data.is_object() {
            info = info.child(hint(t, tr("Showing the last successful read.")));
        }
    }
    if !data.is_object() {
        if s.resources.database_error.is_empty() {
            let waiting = if s.model.requests.pending.contains_key(&Read::Database) {
                tr("Reading database…")
            } else {
                tr("Waiting for backend")
            };
            info = info.child(
                col()
                    .w_full()
                    .h(120.)
                    .center()
                    .gap(4.)
                    .child(glyph("drive", 28., t.muted))
                    .child(label(waiting, 13., 600., t.muted)),
            );
        }
        return info;
    }
    let counts = &data["counts"];
    let gh = &data["ghStats"];
    let words = |line: String| {
        label(line, 13., 425., t.ink)
            .w_full()
            .wrap()
            .selectable(true)
    };
    let number = |v: &Value| {
        v.as_u64()
            .map(|n| n.to_string())
            .unwrap_or_else(|| "—".into())
    };
    let counts = col()
        .w_full()
        .gap(4.)
        .key("diagnostics-counts")
        .child(words(trf("Projects: %@", &[&number(&counts["projects"])])))
        .child(words(trf("PR–Jira links: %@", &[&number(&counts["links"])])))
        .child(words(trf("Recent events: %@", &[&number(&counts["events"])])));
    let calls = subgroup(t)
        .gap(4.)
        .child(words(trf("Calls: %@ · Errors: %@", &[&number(&gh["calls"]), &number(&gh["errors"])])))
        .child(words(trf("Average: %@ ms · Maximum: %@ ms", &[&number(&gh["avgMs"]), &number(&gh["maxMs"])])))
        .child(words(trf("Active refreshes: %@ · Combined requests: %@", &[&number(&gh["inflight"]), &number(&gh["coalesced"])])));
    info = info
        .child(counts)
        .child(hint(t, tr("GitHub CLI · since backend startup")))
        .child(calls);
    if list(&data["projects"]).is_empty() {
        info = info.child(value(t, tr("No projects configured.")));
    }
    for p in list(&data["projects"]) {
        info = info.child(project(t, data, p));
    }
    if let Some(updated) = &s.resources.updated {
        info = info.child(hint(t, &trf("Inspector updated %@", &[&updated])));
    }
    info
}

pub(super) fn view(s: &State, t: Theme, body: El) -> El {
    let stats = &s.resources;
    let loading = s.model.requests.pending.contains_key(&Read::Database);
    let mut body = body
        .child(heading(
            t,
            tr("Resource usage"),
            tap(
                t,
                "resources-refresh",
                if stats.loading {
                    tr("Sampling…")
                } else {
                    tr("Refresh")
                },
                |s, tx| s.sample_resources(tx),
            )
            .disabled(stats.loading),
        ))
        .child(usage(t, stats))
        .child(
            heading(
                t,
                tr("Database"),
                tap(
                    t,
                    "diagnostics-refresh",
                    if loading { tr("Reading…") } else { tr("Refresh") },
                    |s, _| s.read(Read::Database, false),
                )
                .disabled(loading || !s.model.connected),
            )
            .pt(18.),
        )
        .child(database(s, t));
    if s.model.connected || s.model.settings.database.is_object() {
        body = body.child(section(t, tr("Diagnostics"))).child(
            card(t)
                .child(line(
                    t,
                    tr("Backend"),
                    "",
                    value(
                        t,
                        if s.model.connected {
                            tr("Connected")
                        } else {
                            tr("Offline")
                        },
                    ),
                ))
                .child(line(
                    t,
                    tr("Data directory"),
                    "",
                    tap(t, "show-data", tr("Show Folder"), |s, tx| {
                        if let Err(e) = tx.open_path(api::data_dir()) {
                            s.model.error = e.to_string()
                        }
                    }),
                )),
        );
    }
    body
}

#[test]
fn missing_and_unsynced_caches_are_distinct() {
    assert_eq!(
        cache_summary(&Value::Null, "open", tr("Open PRs")),
        (tr("No snapshot").into(), tr("Never synced").into())
    );
    assert_eq!(
        cache_summary(
            &json!({"tickets":0,"lastSynced":"Earlier today"}),
            "tickets",
            tr("Tickets")
        ),
        ("Tickets: 0".into(), "Last synced: Earlier today".into())
    );
}
