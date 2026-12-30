//! The list and template picker share the same catalog and section order.
use super::*;
use crate::automation::library::{Item, Section as Group};

pub(in crate::ui) fn start(m: &Model, t: Theme) -> El {
    t.popup(
        "new-automation",
        tr("New Automation"),
        t.pill()
            .px(12.)
            .gap(5.)
            .child(glyph("plus-medium", 17., t.ink))
            .child(label(tr("New Automation"), 13., 460., t.ink))
            .child(glyph("down", 11., t.muted)),
        |m, tx| {
            let mut menu = PopupMenu::new()
                .item(PopupItem::new("project", tr("Project Automation")))
                .item(PopupItem::new("schedule", tr("Scheduled Automation")))
                .item(PopupItem::new("event", tr("Event Automation")));
            for (scheduled, name) in [(true, tr("Scheduled Templates")), (false, tr("Event Templates"))] {
                let mut offers = PopupMenu::new();
                let mut any = false;
                for (i, v) in list(&m.automation.catalog["templates"]).iter().enumerate() {
                    if (v["automation"]["kind"] == "schedule") == scheduled {
                        offers = offers.item(PopupItem::new(i.to_string(), said(v, "name")));
                        any = true;
                    }
                }
                if any {
                    menu = menu.submenu(name, offers)
                }
            }
            tx.popup_menu(menu, "new-automation", |s: &mut State, pick, tx| {
                let Some(pick) = pick else { return };
                let command = match pick {
                    "project" => Schedule(true),
                    "schedule" => Schedule(false),
                    "event" => New,
                    value => {
                        if let Ok(i) = value.parse::<usize>() {
                            Template(i)
                        } else {
                            return;
                        }
                    }
                };
                s.act(Pipeline(command), tx)
            });
        },
    )
    .disabled(m.automation.catalog.is_null() || m.requests.busy)
}

pub(in crate::ui) fn deletion(t: Theme, item: &Value, width: f32) -> El {
    let name = field(item, "name");
    let msg = if name.is_empty() {
        tr("Delete this automation?").to_owned()
    } else {
        trf("Delete “%@”?", &[&name])
    };
    col().w_full().grow(1.).center().child(
        col()
            .w((width - 32.).min(370.))
            .padding(20.)
            .gap(12.)
            .radius(shape::SHEET)
            .continuous_corners()
            .border(t.hairline(), t.rule)
            .fill(t.surface)
            .key("automation-delete-confirm")
            .child(label(msg, 15., 620., t.ink).wrap_anywhere().max_lines(4))
            .child(note(t, tr("Existing Activity entries are kept.")))
            .child(
                row()
                    .w_full()
                    .gap(8.)
                    .child(flex())
                    .child(t.button(tr("Cancel"), Pipeline(Keep)).key("automation-keep"))
                    .child(
                        click(
                            row()
                                .h(28.)
                                .radius(14.)
                                .px(12.)
                                .center()
                                .fill(t.danger)
                                .child(label(tr("Delete"), 13., 540., t.surface)),
                            tr("Delete"),
                            Pipeline(ConfirmDelete),
                        )
                        .key("automation-delete"),
                    ),
            ),
    )
}

fn icon(item: &Item) -> &'static str {
    if item.project_run {
        "check-check"
    } else if item.schedule {
        "clock"
    } else {
        "bolt"
    }
}

fn templates(mut view: El, t: Theme, width: f32, groups: &[Group]) -> El {
    let count = ((width + 10.) / 245.).floor().max(1.) as usize;
    let w = (width - 10. * (count - 1) as f32) / count as f32;
    view = view.child(section(t, tr("Templates")));
    for group in groups {
        view = view.child(label(tr(group.name), 12., 570., t.muted));
        for cards in group.items.chunks(count) {
            let mut line = row().w_full().gap(10.);
            for item in cards {
                let Some(index) = item.template else { continue };
                let card = col()
                    .w(w)
                    .h(116.)
                    .padding(12.)
                    .gap(6.)
                    .radius(10.)
                    .border(t.hairline(), t.rule)
                    .fill(t.card_fill())
                    .hover(t.hover)
                    .press_scale(0.988)
                    .child(
                        row()
                            .w_full()
                            .gap(6.)
                            .center_y()
                            .child(glyph(icon(item), 14., t.accent))
                            .child(
                                label(item.title, 13., 560., t.ink)
                                    .grow(1.)
                                    .min_w(0.)
                                    .truncate()
                                    .help(item.title),
                            ),
                    )
                    .child(
                        label(&item.summary, 12., 430., t.muted)
                            .wrap_anywhere()
                            .max_lines(4)
                            .help(&item.summary),
                    );
                line = line.child(
                    click(card, item.title, Pipeline(Template(index)))
                        .key(format!("automation-template-{}", item.key)),
                );
            }
            view = view.child(line);
        }
    }
    view
}
fn row_actions(item: &Item) -> PopupMenu {
    let menu = PopupMenu::new().item(PopupItem::new("open", tr("Open")));
    if item.fresh {
        menu.separator().item(PopupItem::new("discard", tr("Discard")))
    } else {
        menu.item(PopupItem::new(
            if item.live { "off" } else { "on" },
            if item.live { tr("Turn Off") } else { tr("Turn On") },
        ))
        .separator()
        .item(PopupItem::new("delete", tr("Delete…")))
    }
}
fn picked(s: &mut State, pick: Option<&str>, id: String, tx: &mut Tx) {
    let command = match pick {
        Some("open") => Open(id),
        Some("discard") => Discard(id),
        Some("on") => Mode(id, true),
        Some("off") => Mode(id, false),
        Some("delete") => AskDelete(id),
        _ => return,
    };
    s.act(Pipeline(command), tx)
}

fn cells(
    t: Theme,
    width: f32,
    mut line: El,
    summary: &str,
    project: &str,
    next: &str,
    last: &str,
    header: bool,
) -> El {
    for (limit, w, value) in [
        (562., 122., summary),
        (712., 104., project),
        (820., 93., next),
        (486., 71., last),
    ] {
        if width >= limit {
            let v = if value.is_empty() { "—" } else { value };
            line = line.child(
                label(
                    v,
                    if header { 11.5 } else { 12.5 },
                    if header { 540. } else { 420. },
                    t.muted,
                )
                .w(w)
                .truncate()
                .help(v),
            );
        }
    }
    line
}
fn item_row(t: Theme, width: f32, item: &Item, disabled: bool) -> El {
    let name = if item.fresh {
        format!("{} · New", item.title)
    } else if item.edited {
        format!("{} · Edited", item.title)
    } else {
        item.title.to_owned()
    };
    let key = item.key.to_owned();
    let anchor = format!("automation-row-menu-{key}");
    let actions = row_actions(item);
    let (menu, id, btn) = (actions.clone(), key.clone(), anchor.clone());
    let more = row()
        .size(28., 28.)
        .center()
        .radius(7.)
        .hover(t.selected)
        .key(anchor)
        .role("button")
        .label(tr("More"))
        .help(tr("More"))
        .hit()
        .focusable(true)
        .child(glyph("ellipsis", 16., t.muted))
        .on_press(move |_: &mut State, tx: &mut Tx| {
            let id = id.clone();
            tx.popup_menu(menu.clone(), btn.clone(), move |s: &mut State, p, tx| {
                picked(s, p, id, tx)
            })
        });
    let next = if !item.schedule {
        "—".into()
    } else if !item.live {
        tr("Off").into()
    } else {
        chrono::DateTime::parse_from_rfc3339(item.next)
            .map(|ts| {
                ts.with_timezone(&chrono::Local)
                    .format("%a %H:%M")
                    .to_string()
            })
            .unwrap_or_else(|_| item.next.to_owned())
    };
    let last = sidebar::age(
        sidebar::timestamp(field(item.last, "finishedAt")),
        sidebar::now(),
    );
    let status = field(item.last, "status");
    let last = if last.is_empty() {
        status.to_owned()
    } else {
        last
    };
    let line = line(t)
        .gap(8.)
        .hover(t.hover)
        .child(glyph(icon(item), 14., t.muted))
        .child(
            label(name, 13., 510., t.ink)
                .grow(1.)
                .min_w(0.)
                .truncate()
                .help(format!(
                    "{}\n{}\n{}",
                    item.title, item.summary, item.project
                )),
        );
    let line = cells(
        t,
        width,
        line,
        &item.summary,
        &item.project,
        &next,
        &last,
        false,
    );
    let switch = row()
        .w(62.)
        .center_y()
        .gap(5.)
        .child(el().size(6., 6.).radius(3.).fill(if item.live {
            t.good
        } else {
            t.muted.alpha(0.5)
        }))
        .child(label(
            if item.live { tr("On") } else { tr("Off") },
            12.5,
            450.,
            t.ink,
        ));
    let open = click(
        line.child(switch).child(more),
        item.title,
        Pipeline(Open(key.clone())),
    )
    .key(format!("automation-row-{key}"))
    .disabled(disabled);
    open.on_secondary_press(move |_: &mut State, at, tx| {
        let key = key.clone();
        tx.popup_menu(actions.clone(), at, move |s: &mut State, p, tx| {
            picked(s, p, key, tx)
        })
    })
}

pub(in crate::ui) fn library_view(m: &Model, t: Theme, width: f32) -> El {
    let width = width - 40.;
    let mut tabs = row().w_full().center_y().gap(4.);
    for (key, name, index) in [
        ("automation-on", tr("On"), 1),
        ("automation-off", tr("Off"), 2),
        ("automation-all", tr("All"), 0),
    ] {
        let active = m.automation_filter == index;
        let chip = row()
            .h(30.)
            .center_y()
            .px(10.)
            .radius(15.)
            .fill(if active { t.hover } else { t.ink.alpha(0.) })
            .hover(t.hover)
            .press_scale(0.97)
            .child(label(name, 14., 430., if active { t.ink } else { t.muted }));
        tabs = tabs.child(
            click(chip, name, Action::AutomationFilter(index))
                .key(key)
                .a11y_selected(active),
        );
    }
    let mut page = col()
        .w_full()
        .px(20.)
        .pt(16.)
        .pb(40.)
        .gap(12.)
        .child(tabs)
        .child(search(m, t));
    if m.settings.forwarders["paused"] == true {
        page = page.child(
            row()
                .w_full()
                .center_y()
                .padding(10.)
                .gap(8.)
                .radius(8.)
                .fill(t.warn.alpha(0.1))
                .child(
                    label(
                        tr("Automatic runs are paused. Manual runs are still available."),
                        12.5,
                        440.,
                        t.ink,
                    )
                    .grow(1.)
                    .min_w(0.)
                    .wrap(),
                )
                .child(
                    t.button(tr("Resume"), Pipeline(Resume))
                        .key("automation-resume")
                        .disabled(m.requests.busy),
                ),
        );
    }
    let query = m.automation_query.text.trim();
    let groups = m.automation_sections();
    if m.library.automations.is_empty() && m.automation.aside.is_empty() {
        if m.requests.pending.contains_key(&Read::Automations) {
            return page.child(note(t, tr("Loading automations…")));
        }
        if m.error.is_empty() {
            page = page.child(note(t, tr("No automations yet")).key("automation-empty"))
        }
        if !groups.is_empty() {
            return templates(page, t, width, &groups);
        }
        if !query.is_empty() && !list(&m.automation.catalog["templates"]).is_empty() {
            page = page.child(note(t, &trf("No templates match “%@”.", &[&query])));
        }
        return page;
    }
    let head = line(t)
        .h(30.)
        .gap(8.)
        .child(label(tr("Name"), 12., if t.classic { 540. } else { 450. }, t.muted).grow(1.).min_w(0.));
    let header = cells(
        t, width, head, tr("Runs"), tr("Project"), tr("Next Run"), tr("Last Run"), true,
    )
    .child(label(tr("Status"), 12., if t.classic { 540. } else { 450. }, t.muted).w(62.))
    .child(el().w(28.));
    let mut grid = table(t).key("automation-list").child(header);
    if groups.is_empty() {
        let hint = if !query.is_empty() {
            trf("No automations match “%@”.", &[&query])
        } else if m.automation_filter == 1 {
            tr("No automations are on.").into()
        } else {
            tr("No automations are off.").into()
        };
        grid = grid.child(row().w_full().py(24.).center().child(note(t, &hint)));
    }
    for group in groups {
        grid = grid.child(
            line(t)
                .h(30.)
                .gap(6.)
                .fill(t.card_fill())
                .key(format!("automation-section-{}", group.name))
                .child(label(tr(group.name), 12., 580., t.ink))
                .child(label(group.items.len().to_string(), 12., 420., t.muted)),
        );
        for item in group.items {
            grid = grid.child(item_row(
                t,
                width,
                &item,
                m.automation.catalog.is_null() || m.requests.busy,
            ));
        }
    }
    page = page.child(grid);
    if !m.library.runs.is_empty() {
        page = page.child(section(t, tr("Recent runs")))
    }
    for (i, run) in m.library.runs.iter().enumerate() {
        let name = field(run, "automationName");
        if !query.is_empty() && !name.to_lowercase().contains(&query.to_lowercase()) {
            continue;
        }
        let at = field(run, "finishedAt");
        page = page.child(click(
            line(t)
                .key(format!("run-{i}"))
                .hover(t.hover)
                .child(title(t, name))
                .child(note(t, said(run, "status")))
                .child(label(at, 12., 430., t.muted).max_w(width * 0.35).truncate()),
            name,
            Pipeline(Trace(i)),
        ));
    }
    page
}
