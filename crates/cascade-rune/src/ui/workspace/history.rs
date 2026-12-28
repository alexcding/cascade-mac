//! Commits over the chosen one's diff, as the Mac's History has them.
use super::*;
use crate::documents::history::Command as C;
use std::sync::Arc;

pub(super) fn view(s: &State, t: Theme, window: f32) -> El {
    let h = &s.model.work.history;
    let pending = |r| s.model.requests.pending.contains_key(&r);
    let loading = pending(Read::History);
    let mut search = row()
        .h(32.)
        .grow(1.)
        .min_w(0.)
        .px(10.)
        .gap(6.)
        .center_y()
        .radius(shape::capsule(32.))
        .fill(t.hover)
        .border(0.5, t.rule)
        .child(glyph("magnifying-glass", 16., t.muted))
        .child(
            text_input(&h.search, TextStyle::new(13., 420.))
                .key("history-search")
                .single_line()
                .min_w(0.)
                .grow(1.)
                .label(tr("Search loaded commits"))
                .placeholder(tr("Search loaded commits"), t.muted)
                .color(t.ink)
                .on_edit(|s: &mut State| &mut s.model.work.history.search)
                .on_input_change(|s: &mut State, tx| s.act(History(C::Searched), tx)),
        );
    if loading && !h.commits.is_empty() {
        search = search.child(label(tr("Loading…"), 11., 430., t.muted));
    }
    let mut page = col()
        .key("history")
        .w_full()
        .grow(1.)
        .min_h(0.)
        .focusable(true)
        .on_key_preview(step)
        .child(
            row()
                .w_full()
                .px(10.)
                .py(8.)
                .gap(8.)
                .center_y()
                .child(search)
                .child(
                    t.icon("refresh", tr("Refresh History"), History(C::Refresh))
                        .key("refresh-history")
                        .disabled(loading),
                ),
        );
    if !h.error.is_empty() {
        page = page.child(
            label(&h.error, 12., 430., t.danger)
                .key("history-error")
                .wrap()
                .w_full()
                .px(12.)
                .pb(6.)
                .role("alert"),
        );
    }
    let rows = Arc::new(h.rows());
    let older = |key: &'static str| {
        let more = pending(Read::OlderHistory);
        t.push_button(
            if more { tr("Loading Older Commits…") } else { tr("Load Older Commits") },
            History(C::Older),
            false,
            more || loading,
        )
        .key(key)
    };
    if rows.is_empty() {
        let mut empty = col().w_full().grow(1.).center().gap(12.).px(24.).key("history-empty");
        if loading {
            return page.child(empty.child(label(tr("Loading…"), 13., 430., t.muted)));
        }
        let icon = if h.search.text.is_empty() { "git-branch" } else { "magnifying-glass" };
        empty = empty
            .child(glyph(icon, 28., t.muted))
            .child(label(h.empty(), 13., 600., t.muted).wrap());
        if h.more {
            empty = empty.child(older("load-older"));
        }
        return page.child(empty);
    }
    let count = rows.len();
    let total = count + 1 + usize::from(h.more);
    let version = (
        count,
        h.more,
        h.commits.len(),
        h.selected.clone(),
        h.heading(),
        h.search.text.clone(),
        loading,
        pending(Read::OlderHistory),
        t.dark,
    );
    let keys = rows.clone();
    let list = col()
        .w_full()
        .px(8.)
        .growth(rune::GrowthSpec::default())
        .virtual_rows(
            total,
            42.,
            move |s: &State, i| match i.checked_sub(1).map(|i| keys.get(i)) {
                None => "history-heading".into(),
                Some(None) => "history-older".into(),
                Some(Some(&at)) => {
                    format!("commit-{}", s.model.work.history.commits[at].sha).into()
                }
            },
            move |s: &State, i| {
                let h = &s.model.work.history;
                match i.checked_sub(1).map(|i| rows.get(i)) {
                    None => row()
                        .w_full()
                        .h(26.)
                        .px(4.)
                        .center_y()
                        .child(label(h.heading(), 11., 600., t.muted).truncate()),
                    Some(None) => {
                        let more = s.model.requests.pending.contains_key(&Read::OlderHistory);
                        let first = s.model.requests.pending.contains_key(&Read::History);
                        row().w_full().h(44.).center().child(
                            t.push_button(
                                if more { tr("Loading Older Commits…") } else { tr("Load Older Commits") },
                                History(C::Older),
                                false,
                                more || first,
                            )
                            .key("load-older"),
                        )
                    }
                    Some(Some(&at)) => commit(t, &h.commits[at], h.selected == h.commits[at].sha),
                }
            },
        )
        .virtual_rows_version(version);
    // What the title bar, the review bar and the search field leave.
    let tall = (window - 150.).max(293.);
    let split = h.split.unwrap_or(0.3);
    let top = (tall * split).clamp(130., tall - 160.);
    page.child(
        col()
            .w_full()
            .h(top)
            .child(scroll("commits").child(list)),
    )
    .child(handle(t, split, tall))
    .child(detail(s, t))
}

fn commit(t: Theme, c: &crate::documents::history::Commit, on: bool) -> El {
    click(
        row()
            .w_full()
            .h(42.)
            .px(6.)
            .gap(10.)
            .center_y()
            .radius(shape::FIELD)
            .continuous_corners()
            .fill(if on { t.selected } else { rune::Color::TRANSPARENT })
            .hover(t.hover)
            .child(
                row()
                    .size(24., 24.)
                    .radius(12.)
                    .center()
                    .fill(t.hover)
                    .child(label(c.initials(), 10., 600., t.muted)),
            )
            .child(
                col()
                    .grow(1.)
                    .min_w(0.)
                    .gap(2.)
                    .child(label(&c.subject, 13., 510., t.ink).truncate())
                    .child(label(c.about(), 10., 420., t.muted).truncate()),
            ),
        &format!("{}, {}", c.subject, c.about()),
        History(C::Select(c.sha.clone())),
    )
}

fn handle(t: Theme, fraction: f32, tall: f32) -> El {
    row()
        .key("history-divider")
        .w_full()
        .h(7.)
        .center_y()
        .cursor(rune::Cursor::ResizeNs)
        .hit()
        .child(el().w_full().h(1.).fill(t.rule))
        .on_drag(move |s: &mut State, d, tx| {
            if d.phase == rune::Phase::Down {
                d.data = fraction
            }
            let split = (d.data + d.dy / tall).clamp(0.15, 0.7);
            s.act(History(C::Split(split)), tx)
        })
}

fn detail(s: &State, t: Theme) -> El {
    let h = &s.model.work.history;
    let area = col()
        .key("commit-detail")
        .w_full()
        .grow(1.)
        .min_h(160.)
        .clip_rounded(0.);
    let note = |text: &str| label(text, 13., 430., t.muted).wrap();
    if !h.detail_error.is_empty() {
        return area
            .center()
            .gap(8.)
            .px(16.)
            .child(label(&h.detail_error, 13., 430., t.danger).wrap().role("alert"))
            .child(t.button(tr("Retry Commit"), History(C::Retry)).key("retry-commit"));
    }
    let loading = s.model.requests.pending.contains_key(&Read::Commit);
    let Some(d) = &h.detail else {
        return area
            .center()
            .child(note(if loading { tr("Loading commit…") } else { tr("Select a commit") }));
    };
    let mut top = row().w_full().h(22.).gap(6.).center_y();
    if d.long() {
        let title = if h.message { tr("Hide Commit Message") } else { tr("Show Commit Message") };
        top = top.child(
            t.icon(
                if h.message { "down" } else { "chevron-right" },
                title,
                History(C::Message),
            )
            .size(18., 18.)
            .key("toggle-commit-message"),
        );
    }
    top = top.child(
        label(d.subject(), 13., 600., t.ink)
            .selectable(true)
            .truncate()
            .min_w(0.)
            .grow(1.),
    );
    if loading {
        top = top.child(label(tr("Loading…"), 11., 430., t.muted));
    }
    let sha = d.sha.clone();
    top = top.child(
        row()
            .size(22., 22.)
            .center()
            .radius(6.)
            .hover(t.hover)
            .child(glyph("copy", 14., t.muted))
            .key("copy-commit-sha")
            .role("button")
            .label(tr("Copy Commit SHA"))
            .help(tr("Copy Commit SHA"))
            .focusable(true)
            .hit()
            .on_press(move |_: &mut State, tx: &mut Tx| tx.copy(sha.clone())),
    );
    let mut head = col()
        .w_full()
        .px(12.)
        .py(6.)
        .gap(2.)
        .border_sides([0., 0., 0.6, 0.], t.rule)
        .child(top)
        .child(label(d.about(), 10., 420., t.muted).selectable(true).truncate());
    if h.message && d.long() {
        head = head.child(
            col()
                .key("commit-message-body")
                .w_full()
                .max_h(120.)
                .pt(4.)
                .scroll(rune::ScrollSpec::default())
                .child(
                    label(d.message.trim_end(), 12., 420., t.ink)
                        .selectable(true)
                        .wrap(),
                ),
        );
    }
    area.child(head).child(
        col()
            .w_full()
            .grow(1.)
            .min_h(0.)
            .child(s.diff.panel::<State>()),
    )
}

/// Arrows move through the commits, from the search field too.
fn step(s: &mut State, e: &rune::KeyEvent, tx: &mut Tx) -> bool {
    let down = match e.key {
        rune::Key::Down => true,
        rune::Key::Up => false,
        _ => return false,
    };
    if e.mods != rune::Mods::NONE {
        return false;
    }
    let h = &s.model.work.history;
    let rows = h.rows();
    let at = rows.iter().position(|&i| h.commits[i].sha == h.selected);
    let next = match at {
        None => 0,
        Some(i) if down => i + 1,
        Some(0) => return true,
        Some(i) => i - 1,
    };
    if let Some(&i) = rows.get(next) {
        let sha = h.commits[i].sha.clone();
        let key = format!("commit-{sha}");
        s.act(History(C::Select(sha)), tx);
        tx.scroll_into_view_in("commits", key);
    }
    true
}
