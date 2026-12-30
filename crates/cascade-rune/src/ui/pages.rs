use super::*;
pub(super) mod automation;
fn section(t: Theme, name: &str) -> El {
    label(name, 15., 620., t.ink).pt(12.).role("heading")
}
fn table(t: Theme) -> El {
    if !t.classic {
        return col().w_full();
    }
    col()
        .w_full()
        .radius(shape::CARD)
        .continuous_corners()
        .border(t.hairline(), t.rule)
        .fill(t.ink.alpha(0.018))
        .clip_rounded(shape::CARD)
}
fn line(t: Theme) -> El {
    row()
        .w_full()
        .h(39.)
        .px(14.)
        .center_y()
        .gap(10.)
        .border_sides([0., 0., if t.classic { 0.6 } else { 0.5 }, 0.], if t.classic { t.rule } else { t.ink.alpha(0.06) })
}
fn title(t: Theme, name: &str) -> El {
    label(name, 13., 520., t.ink).grow(1.).min_w(0.).truncate()
}
fn note(t: Theme, s: &str) -> El {
    label(s, 13., 430., t.muted).wrap()
}
pub(super) fn assigned(pr: &Value) -> bool {
    pr["category"] != "mine" && (pr["awaitingMyReview"] == true || pr["assignedToMe"] == true)
}
fn search(m: &Model, t: Theme) -> El {
    let (value, hint, key) = (
        &m.automation_query,
        tr("Search automations"),
        "automation-search",
    );
    row()
        .w_full()
        .h(34.)
        .px(10.)
        .center_y()
        .gap(6.)
        .radius(8.)
        .border(t.hairline(), t.rule)
        .fill(t.ink.alpha(0.02))
        .child(glyph("magnifying-glass", 16., t.muted))
        .child(
            text_input(value, TextStyle::new(13., 420.))
                .key(key)
                .label(hint)
                .placeholder(hint, t.muted)
                .color(t.ink)
                .single_line()
                .min_w(0.)
                .grow(1.)
                .on_edit(|s: &mut State| &mut s.model.automation_query),
        )
}
pub fn view(m: &Model, t: Theme, width: f32, dragging: bool) -> El {
    let data = &m.library;
    let mut page = col().w_full().px(28.).pt(12.).pb(40.).gap(12.);
    if m.page.tickets() || m.page == Page::Dashboard {
        page = page.child(dashboard::tabs(m, t, width))
    }
    match m.page {
        Page::Tickets => {
            return page
                .grow(1.)
                .min_h(0.)
                .pb(14.)
                .child(ticket_table::tickets(m, t, width - 56.));
        }
        Page::Board(_) => {
            return page
                .grow(1.)
                .min_h(0.)
                .pb(12.)
                .child(ticket_table::board(m, t, dragging));
        }
        Page::Dashboard => {
            if data.projects.is_empty() {
                page = page.child(
                    col()
                        .w_full()
                        .py(64.)
                        .center()
                        .gap(5.)
                        .child(
                            row()
                                .size(44., 44.)
                                .center()
                                .radius(shape::CARD)
                                .continuous_corners()
                                .border(t.hairline(), t.rule)
                                .child(glyph("folder-2", 22., t.muted)),
                        )
                        .child(label(tr("No projects yet"), 13., 620., t.muted).pt(9.))
                        .child(
                            note(
                                t,
                                tr("Add one with New Project to track its pull requests and tickets."),
                            )
                            .max_w(260.),
                        ),
                );
            } else {
                for warning in dashboard::warnings(m) {
                    page = page.child(
                        row()
                            .w_full()
                            .center_y()
                            .gap(8.)
                            .px(14.)
                            .py(9.)
                            .min_h(35.)
                            .radius(shape::CARD)
                            .fill(t.warn.alpha(0.14))
                            .child(glyph("warning", 15., t.warn))
                            .child(label(warning, 13., 460., t.ink).grow(1.).min_w(0.).wrap()),
                    );
                }
                page = page.child(dashboard::totals(m, t, width));
            }
            if let Some(usage) = usage::overview(m, t, width, table(t)) {
                page = page
                    .child(
                        row()
                            .w_full()
                            .center_y()
                            .pt(11.)
                            .child(section(t, tr("AI usage")).pt(0.))
                            .child(flex())
                            .child(
                                t.icon("tray", tr("Reviews & Usage"), Action::Show(Sheet::Tray))
                                    .key("reviews-usage"),
                            ),
                    )
                    .child(usage)
            }
            if !data.projects.is_empty() {
                page = page.child(dashboard::sessions(m, t, width));
            }
        }
        Page::Automation => {
            if let Some(item) = &m.automation.deleting {
                return automation::deletion(t, item, width);
            }
            if (m.automation.draft.is_some() || m.automation.history.is_some())
                && let Some(editor) =
                    automation::editor(m, t, col().w_full().px(22.).pt(12.).pb(36.).gap(10.))
            {
                return editor;
            }
            page = automation::library_view(m, t, width);
        }
        _ => {}
    }
    scroll(&format!("page-{:?}", m.page)).child(page)
}

fn warnings(mut page: El, data: &Value, t: Theme) -> El {
    for message in ["error", "warning"]
        .map(|k| field(data, k))
        .into_iter()
        .filter(|v| !v.is_empty())
    {
        page = page.child(label(message, 13., 460., t.danger).wrap_anywhere())
    }
    page
}
mod ticket_table;
