use super::*;
use Action::Log;
use settings::activity::{Command as C, Entry, category_label};

fn logs_confirmation(m: &Model, t: Theme, name: &str) -> El {
    let note = if name == "all" {
        tr("This deletes all logs, including entries hidden by search or Errors only.")
    } else {
        tr("This deletes every entry in this category, including entries hidden by search or Errors only.")
    };
    let busy = m.requests.busy;
    let confirm = click(
        row()
            .h(28.)
            .px(12.)
            .center()
            .radius(shape::FIELD)
            .fill(t.danger)
            .child(label(
                if busy { tr("Clearing…") } else { tr("Clear Logs") },
                13.,
                550.,
                t.surface,
            )),
        tr("Clear Logs"),
        Log(C::Confirm(name.into())),
    )
    .key("confirm-clear-logs")
    .disabled(busy || !m.connected);
    col().w_full().center().py(18.).child(
        card(t)
            .max_w(460.)
            .padding(24.)
            .gap(16.)
            .key("logs-confirmation")
            .role("dialog")
            .label(tr("Clear Logs?"))
            .child(label(tr("Clear Logs?"), 14., 650., t.ink))
            .child(line(t, tr("Category"), "", value(t, &category_label(name))))
            .child(hint(t, note))
            .child(
                row()
                    .w_full()
                    .center_y()
                    .child(
                        t.button(tr("Cancel"), Log(C::Cancel))
                            .key("cancel-clear-logs")
                            .disabled(busy),
                    )
                    .child(flex())
                    .child(confirm),
            ),
    )
}

fn entry(m: &Model, t: Theme, e: &Entry) -> El {
    let seq = e.seq;
    let mut actions = row().w_full().center_y().gap(6.).child(
        label(e.kind(), 11., 440., t.muted)
            .truncate()
            .min_w(0.)
            .grow(1.),
    );
    if let Some(url) = &e.link {
        let pull = review::Pull::from_url(m, url);
        let link = url.clone();
        let name = if pull.is_some() {
            tr("Open Pull Request")
        } else {
            tr("Open Link")
        };
        actions = actions.child(
            tap(t, "log-open", name, move |s, tx| {
                if !current(&s.model, seq).is_some_and(|entry| entry.link.as_ref() == Some(&link)) {
                    return;
                }
                if let Some(pull) = review::Pull::from_url(&s.model, &link) {
                    s.act(Action::Select(Page::Review(pull)), tx)
                } else {
                    let _ = tx.open_url(&link);
                }
            })
            .help(url),
        );
    }
    let copy = row()
        .key("copy-entry")
        .size(28., 25.)
        .center()
        .radius(6.)
        .hover(t.hover)
        .role("button")
        .label(tr("Copy entry"))
        .help(tr("Copy entry"))
        .hit()
        .focusable(true)
        .on_press(move |s: &mut State, tx: &mut Tx| {
            if let Some(e) = current(&s.model, seq) {
                tx.copy(e.clipboard_text())
            }
        })
        .child(glyph("copy", 15., t.ink));
    let error = e.level == "error";
    col()
        .w_full()
        .gap(6.)
        .pb(16.)
        .child(
            row()
                .w_full()
                .center_y()
                .gap(6.)
                .child(glyph(
                    if error { "warning" } else { "clock" },
                    15.,
                    if error { t.danger } else { t.muted },
                ))
                .child(
                    label(&e.title, 13., 610., t.ink)
                        .truncate()
                        .min_w(0.)
                        .grow(1.),
                )
                .child(label(&e.timestamp, 11., 420., t.muted)),
        )
        .child(label(&e.detail, 12., 420., t.ink).wrap_anywhere().w_full())
        .child(actions.child(copy).pb(10.))
        .child(rule(t))
}
fn current(m: &Model, seq: i64) -> Option<&Entry> {
    if !m.in_settings(Section::Activity) || m.settings.activity.confirmation.is_some() {
        return None;
    }
    let query = m.settings.query.text.trim().to_lowercase();
    m.library
        .logs
        .iter()
        .find(|e| e.seq == seq && e.matches(&query))
}
pub(super) fn view(m: &Model, t: Theme) -> El {
    let a = &m.settings.activity;
    if let Some(category) = &a.confirmation {
        return scroll("preferences-Activity")
            .padding(16.)
            .child(logs_confirmation(m, t, category));
    }
    let category = picker(t, "log-category", &category_label(a.category()), |m, tx| {
        let a = &m.settings.activity;
        let menu = PopupMenu::new().items(
            a.categories()
                .map(|c| PopupItem::new(c, category_label(c)).checked(c == a.category())),
        );
        tx.popup_menu(menu, "log-category", |s: &mut State, pick, tx| {
            if let Some(name) = pick {
                s.act(Log(C::Category(name.into())), tx)
            }
        });
    });
    let search = text_input(&m.settings.query, TextStyle::new(13., 420.))
        .key("activity-filter")
        .label(tr("Search loaded logs"))
        .placeholder(tr("Search loaded logs"), t.muted)
        .single_line()
        .h(26.)
        .px(7.)
        .w_full()
        .fill(t.control)
        .border(0.6, t.rule)
        .color(t.ink)
        .radius(6.)
        .on_edit(|s: &mut State| &mut s.model.settings.query);
    let mut body = col()
        .key("preferences-Activity")
        .w_full()
        .grow(1.)
        .min_h(0.)
        .px(20.)
        .pb(16.)
        .pt(12.)
        .gap(14.)
        .child(
            row()
                .w_full()
                .gap(8.)
                .center_y()
                .child(label(tr("Category"), 13., 450., t.ink))
                .child(category),
        )
        .child(
            row()
                .w_full()
                .center_y()
                .gap(8.)
                .child(
                    t.checkbox(tr("Errors only"), a.errors_only, Log(C::ErrorsOnly), false)
                        .key("log-errors"),
                )
                .child(flex())
                .child(
                    t.icon(
                        "refresh",
                        tr("Refresh logs"),
                        Action::Preferences(Section::Activity),
                    )
                    .key("logs-refresh")
                    .size(32., 25.),
                )
                .child(
                    t.button(tr("Clear Logs…"), Log(C::Ask))
                        .key("clear-logs")
                        .disabled(!m.connected || m.requests.busy),
                ),
        )
        .child(search);
    let q = m.settings.query.text.trim().to_lowercase();
    let (count, index) =
        filtered_indices(&m.library.logs, &q, |entry, needle| entry.matches(needle));
    let loading = m.requests.pending.contains_key(&Read::Logs);
    if loading || count == 0 {
        body = body.child(label(
            if loading {
                tr("Loading logs…")
            } else if a.loaded {
                tr("No matching entries.")
            } else {
                tr("Connect to load activity.")
            },
            13.,
            420.,
            t.muted,
        ));
    }
    let keys = index.clone();
    let rows = col()
        .w_full()
        .growth(rune::GrowthSpec::default())
        .virtual_rows(
            count,
            104.,
            move |s: &State, i| {
                std::borrow::Cow::Owned(format!("log-{}", s.model.library.logs[keys(i)].seq))
            },
            move |s: &State, i| entry(&s.model, t, &s.model.library.logs[index(i)]),
        );
    body.child(scroll("log-list").child(rows)).child(hint(
        t,
        tr("Latest 200 entries for the selected category and level."),
    ))
}
