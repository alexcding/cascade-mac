use super::*;
use crate::automation::{
    Command::{self, *},
    Draft, node,
};
use Action::Pipeline;
use rune::{PopupItem, PopupMenu};

fn menu(t: Theme, key: &str, name: &str, items: Vec<(String, Command, bool)>) -> El {
    let menu_key = key.to_owned();
    let mut popup = PopupMenu::new();
    for (i, (name, _, checked)) in items.iter().enumerate() {
        popup = popup.item(PopupItem::new(i.to_string(), name).checked(*checked))
    }
    row()
        .key(key)
        .role("button")
        .label(name)
        .h(28.)
        .px(10.)
        .center_y()
        .gap(5.)
        .radius(shape::capsule(28.))
        .fill(t.hover)
        .hover(t.selected)
        .child(label(name, 12.5, 490., t.ink).truncate().min_w(0.).shrink())
        .child(glyph("down", 11., t.muted))
        .min_w(0.)
        .shrink()
        .disabled(items.is_empty())
        .hit()
        .focusable(true)
        .on_press(move |_: &mut State, tx: &mut Tx| {
            let items = items.clone();
            tx.popup_menu(
                popup.clone(),
                menu_key.clone(),
                move |s: &mut State, pick, tx| {
                    if let Some(i) = pick.and_then(|p| p.parse::<usize>().ok())
                        && let Some((_, cmd, _)) = items.get(i)
                    {
                        s.act(Pipeline(cmd.clone()), tx)
                    }
                },
            )
        })
}
mod listing;
mod runs;
mod schedule;
pub(in crate::ui) use listing::{deletion, library_view, start};

fn controls(t: Theme, d: &Draft, prefix: &str, mut panel: El, busy: bool) -> El {
    for (i, p) in d
        .fields
        .iter()
        .enumerate()
        .filter(|(_, p)| p.key.starts_with(prefix) && d.shown(&p.key))
    {
        if d.schedule()
            && let Some(control) = schedule::choice(t, d, p)
        {
            panel = panel.child(control.disabled(busy));
            continue;
        }
        let v = &p.edit.text;
        let key = if let Some(part) = p.key.strip_prefix("/schedule/") {
            format!(
                "automation-{}",
                if part == "acpCheck" {
                    "test-command"
                } else {
                    part
                }
            )
        } else {
            format!("param-{}", p.key)
        };
        let title = if matches!(p.kind.as_str(), "list" | "days") {
            trf("%@ · comma separated", &[&p.label])
        } else {
            p.label.clone()
        };
        let text = label(title, 12.5, 490., t.muted).min_w(0.).wrap();
        if p.kind == "bool" {
            panel = panel.child(
                row().w_full().center_y().child(text).child(flex()).child(
                    t.switch(
                        v == "true",
                        Pipeline(Set(p.key.clone(), (v != "true").to_string())),
                        busy,
                    )
                    .key(key)
                    .label(&p.label),
                ),
            )
        } else if p.kind == "enum" {
            let current = p
                .options
                .iter()
                .find(|(value, _)| value == v)
                .map_or(tr("Choose…"), |(_, s)| s.as_str());
            let values = p
                .options
                .iter()
                .map(|(value, name)| (name.clone(), Set(p.key.clone(), value.clone()), value == v))
                .collect();
            panel = panel.child(
                row()
                    .w_full()
                    .center_y()
                    .gap(8.)
                    .child(text)
                    .child(flex())
                    .child(menu(t, &key, current, values)),
            )
        } else {
            let multi = matches!(p.kind.as_str(), "template" | "script" | "jql")
                && p.key != "/schedule/acpCheck";
            let input = text_input(&p.edit, TextStyle::new(13., 430.))
                .key(key)
                .label(&p.label)
                .w_full()
                .padding(7.)
                .radius(shape::FIELD)
                .continuous_corners()
                .fill(t.control)
                .border(0.7, t.rule)
                .focus_border(t.accent)
                .color(t.ink)
                .disabled(busy)
                .on_edit(move |s: &mut State| {
                    let draft = s.model.automation.draft.as_mut().unwrap();
                    draft.result = None;
                    if draft.fields[i].key == "/trigger/params/jql" {
                        draft.samples = None;
                        s.model.requests.pending.remove(&Read::Samples);
                    }
                    &mut draft.fields[i].edit
                });
            panel = panel.child(text).child(if multi {
                input.h(75.).wrap_anywhere()
            } else {
                input.single_line().h(30.)
            })
        }
    }
    panel
}
fn panel(t: Theme) -> El {
    col()
        .w_full()
        .padding(13.)
        .gap(9.)
        .radius(shape::CARD)
        .continuous_corners()
        .fill(t.surface)
        .border(0.7, t.rule)
}
fn trace(t: Theme, v: &Value) -> El {
    let mut body = panel(t)
        .child(title(t, field(v, "subject")))
        .child(note(t, said(v, "status")))
        .child(note(t, said(v, "triggerDetail")));
    for step in list(&v["steps"]) {
        body = body
            .child(
                row()
                    .w_full()
                    .child(title(t, said(step, "label")))
                    .child(note(t, said(step, "status"))),
            )
            .child(
                label(field(step, "detail"), 12., 420., t.muted)
                    .w_full()
                    .wrap_anywhere(),
            );
        for command in list(&step["commands"]) {
            body = body.child(
                label(command.as_str().unwrap_or_default(), 12., 450., t.ink)
                    .w_full()
                    .wrap_anywhere(),
            )
        }
    }
    body
}
pub(super) fn editor(m: &Model, t: Theme, page: El) -> Option<El> {
    let ui = &m.automation;
    if let Some(v) = &ui.history {
        return Some(
            scroll("run-trace").child(
                page.child(t.button(tr("Back"), Pipeline(Cancel)))
                    .child(trace(t, v)),
            ),
        );
    }
    let d = ui.draft.as_ref()?;
    let busy = m.requests.busy;
    let mut buttons = row()
        .w_full()
        .center_y()
        .gap(6.)
        .child(
            t.button(tr("Back"), Pipeline(Back))
                .key("pipeline-cancel")
                .disabled(busy),
        )
        .child(flex());
    let mut save = vec![(tr("Save Disabled").into(), Save(false), false)];
    let supports_live = d.supports_live();
    if supports_live {
        save.push((tr("Save and Enable Live Actions").into(), Save(true), false))
    }
    if !field(&d.base, "id").is_empty() {
        buttons = buttons.child(
            t.button(tr("Delete…"), Pipeline(AskDelete(d.key.clone())))
                .key("delete-pipeline")
                .disabled(busy),
        )
    }
    if d.dirty() || !d.current(&m.library) {
        buttons = buttons.child(
            t.button(
                if d.fresh() { tr("Discard") } else { tr("Revert") },
                Pipeline(Revert),
            )
            .key("revert-pipeline")
            .disabled(busy),
        )
    }
    buttons = buttons.child(
        menu(t, "save-pipeline", tr("Save…"), save)
            .disabled(busy || d.needs_test() || !d.current(&m.library)),
    );
    let mut body = page
        .child(buttons)
        .child(controls(t, d, "/name", panel(t), busy));
    if !d.fresh() {
        body = body.child(runs::tabs(d, t));
        if let Some(history) = &d.runs {
            return Some(runs::view(m, d, t, body, history));
        }
    }
    if !d.current(&m.library) {
        body = body.child(note(t, crate::automation::library::CHANGED));
    }
    if d.schedule() {
        body = body.child(section(
            t,
            if d.data["schedule"]["acpCheck"].is_null() {
                tr("Schedule")
            } else {
                tr("Project run")
            },
        ));
        if d.needs_test() {
            body = body.child(note(
                t,
                tr("Enter the test command the agent should run and repair before saving."),
            ));
        }
        if !supports_live {
            body = body.child(note(
                t,
                tr("Project checks need a fresh session in a new worktree."),
            ))
        }
        if d.fields
            .iter()
            .any(|p| p.key == "/schedule/session" && p.edit.text == "reuse")
        {
            body=body.child(note(t,tr("Reuse resumes a stopped conversation or sends to its idle agent. A busy terminal or unsent draft skips the run.")))
        }
        body = body.child(controls(t, d, "/schedule/", panel(t), busy));
    } else {
        let trigger = &d.data["trigger"];
        let types = list(&trigger["types"]);
        let projects = list(&trigger["projects"]);
        let triggers = list(&ui.catalog["triggers"])
            .iter()
            .map(|spec| {
                (
                    said(spec, "label").to_owned(),
                    Trigger(field(spec, "type").into()),
                    types.contains(&spec["type"]),
                )
            })
            .collect();
        let scope = m
            .library
            .projects
            .iter()
            .map(|p| {
                (
                    p.info.name.clone(),
                    Project(p.info.id.clone()),
                    projects.iter().any(|x| *x == p.info.id),
                )
            })
            .collect();
        let selected = types
            .iter()
            .filter_map(Value::as_str)
            .map(|kind| node(&ui.catalog, "triggers", kind).map_or(kind, |v| said(v, "label")))
            .collect::<Vec<_>>()
            .join(", ");
        let summary = if projects.is_empty() {
            tr("All projects").into()
        } else {
            trf("%@ selected", &[&projects.len()])
        };
        let mut when = panel(t).child(
            row()
                .w_full()
                .gap(8.)
                .child(menu(t, "pipeline-trigger", tr("Triggers"), triggers))
                .child(menu(t, "pipeline-projects", &summary, scope)),
        );
        when = when.child(note(
            t,
            if selected.is_empty() {
                tr("Choose at least one trigger.")
            } else {
                &selected
            },
        ));
        body = body
            .child(section(t, tr("When")))
            .child(controls(t, d, "/trigger/", when, busy))
            .child(section(t, tr("Steps")));
        let steps = list(&d.data["steps"]);
        for (i, step) in steps.iter().enumerate() {
            let section = if step["kind"] == "filter" {
                "filters"
            } else {
                "actions"
            };
            let kind = field(step, "type");
            let spec = node(&ui.catalog, section, kind);
            let mut operations = vec![];
            if i > 0 {
                operations.push(("Move up".into(), Move(i, i - 1), false))
            }
            if i + 1 < steps.len() {
                operations.push(("Move down".into(), Move(i, i + 1), false))
            }
            operations.push((tr("Remove Step").into(), Remove(i), false));
            let mut card = panel(t).key(format!("step-{i}")).child(
                row()
                    .w_full()
                    .center_y()
                    .child(title(
                        t,
                        &format!("{}. {}", i + 1, spec.map_or(kind, |v| said(v, "label"))),
                    ))
                    .child(menu(t, &format!("move-{i}"), tr("Edit"), operations)),
            );
            if let Some(spec) = spec {
                card = card.child(note(t, said(spec, "summary")))
            }
            body = body.child(controls(t, d, &format!("/steps/{i}/"), card, busy))
        }
        let mut add = row().gap(8.);
        for (key, name) in [("filters", tr("Add Filter")), ("actions", tr("Add Action"))] {
            let nodes = list(&ui.catalog[key])
                .iter()
                .enumerate()
                .map(|(i, spec)| {
                    (
                        format!("{} · {}", said(spec, "group"), said(spec, "label")),
                        Add(key, i),
                        false,
                    )
                })
                .collect();
            add = add.child(menu(t, key, name, nodes))
        }
        body = body
            .child(add)
            .child(section(t, tr("Dry run")))
            .child(note(
                t,
                tr("Preview the steps against a sample. This does not run actions or save the draft."),
            ))
            .child(t.push_button(
                tr("Load Samples"),
                Pipeline(Samples),
                false,
                types.is_empty() || m.requests.pending.contains_key(&Read::Samples) || busy,
            ));
        if let Some(samples) = &d.samples {
            if list(samples).is_empty() {
                body = body.child(note(t, tr("No matching samples.")))
            } else {
                let choices = list(samples)
                    .iter()
                    .enumerate()
                    .map(|(i, v)| (said(v, "label").into(), Dry(i), false))
                    .collect();
                body = body.child(menu(t, "run-preview", tr("Dry Run With…"), choices))
            }
        }
    }
    if let Some(v) = &d.result {
        body = body.child(trace(t, v))
    }
    let id = field(&d.base, "id");
    if let Some(worker) = d.worker(&m.library) {
        body = body.child(
            t.push_button(
                tr("Stop Run"),
                Pipeline(StopRun(id.into(), field(worker, "eventKey").into())),
                false,
                busy,
            )
            .key("stop-run"),
        )
    } else if supports_live
        && d.saved(&m.library)
        && (d.schedule() || d.result.is_some() && d.preview_sample.is_some())
    {
        let sample = d.preview_sample.clone().unwrap_or(Value::Null);
        let target = if d.schedule() {
            field(&d.base, "name")
        } else {
            field(&sample, "label")
        };
        let warning = trf("Run “%@” now? This will perform the saved actions, even when the automation is disabled.", &[&target]);
        body = body
            .child(section(t, tr("Live run")))
            .child(note(t, &warning))
            .child(
                menu(
                    t,
                    "run-live",
                    tr("Run Now…"),
                    vec![
                        (tr("Cancel").into(), Set(String::new(), String::new()), false),
                        (
                            tr("Run Saved Actions Now").into(),
                            Run(id.into(), sample),
                            false,
                        ),
                    ],
                )
                .disabled(busy),
            );
    }
    Some(scroll("automation-editor").child(body))
}
