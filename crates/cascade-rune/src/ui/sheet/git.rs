use super::*;

pub(super) fn commit(m: &Model, t: Theme, width: f32, height: f32) -> El {
    let f = &m.form;
    let branch = field(&f.preview, "branch");
    let n = f.preview["untracked"].as_u64().unwrap_or_default();
    let ahead = f.preview["ahead"].as_u64().unwrap_or_default();
    let behind = f.preview["behind"].as_u64().unwrap_or_default();
    let summary = if f.preview.is_null() {
        tr("Loading working changes…").into()
    } else {
        format!(
            "{} · {n} untracked file{}",
            if f.preview["tracked"] == true {
                tr("Tracked changes")
            } else {
                tr("No tracked changes")
            },
            if n == 1 { "" } else { "s" }
        )
    };
    let mut header = row()
        .w_full()
        .center_y()
        .gap(7.)
        .child(glyph("branch", 16., t.muted))
        .child(
            col()
                .grow(1.)
                .min_w(0.)
                .gap(3.)
                .child(
                    label(
                        if branch.is_empty() {
                            tr("Commit and Push")
                        } else {
                            branch
                        },
                        13.,
                        610.,
                        t.ink,
                    )
                    .truncate(),
                )
                .child(label(summary, 11., 430., t.muted).truncate()),
        );
    for (icon, n) in [("arrow-up", ahead), ("arrow-down", behind)] {
        if n > 0 {
            header = header.child(glyph(icon, 12., t.muted)).child(label(
                n.to_string(),
                11.,
                500.,
                t.muted,
            ))
        }
    }
    let busy = m.requests.busy;
    let mut card = panel(t, Sheet::Commit, tr("Commit and Push"), 400., true)
        .absolute(width - 412., 90f32.min(height - 370.))
        .padding(16.)
        .gap(12.)
        .child(
            header.child(
                t.icon("refresh", tr("Refresh"), Action::RefreshCommit)
                    .disabled(busy),
            ),
        )
        .on_key_preview(|s: &mut State, k, tx| {
            if k.mods.cmd && k.key == Key::Enter {
                s.act(Action::Submit, tx);
                true
            } else {
                false
            }
        });
    // Longer languages need a line for each button.
    let long = crate::ui::dashboard::longer(&[
        (tr("Push"), 4),
        (tr("Commit and Push"), 15),
        (tr("Commit"), 6),
    ]) > 45.;
    let mut buttons = if long {
        col().w_full().gap(8.)
    } else {
        row().w_full().gap(8.).center_y().child(flex())
    };
    if f.committed.is_empty() {
        card=card.child(text_input(&f.name,TextStyle::new(13.,400.)).key("commit-message").label(tr("Commit message")).autofocus()
            .placeholder(tr("Commit message (blank uses “Update working changes”)"),t.muted)
            .on_edit(|s:&mut State|&mut s.model.form.name).w_full().h(84.).padding(10.).radius(shape::CARD).continuous_corners().fill(t.hover).border(1.,t.rule).color(t.ink))
            .child(t.checkbox(tr("Include untracked files"),f.include_untracked,Action::IncludeUntracked,n==0||busy))
            .child(label(tr("Commits all tracked changes on disk. Save editor buffers first to include them."),11.,410.,t.muted).wrap().w_full());
        if ahead > 0 {
            buttons = buttons.child(t.push_button(tr("Push"), Action::Push, false, busy))
        }
        buttons = buttons
            .child(t.push_button(
                tr("Commit and Push"),
                Action::CommitAndPush,
                false,
                busy || !f.complete(),
            ))
            .child(
                t.push_button(tr("Commit"), Action::Submit, false, busy || !f.complete())
                    .key("submit"),
            )
    } else {
        card =
            card.child(label(trf("Committed %@", &[&f.committed]), 13., 510., t.good).truncate());
        buttons = buttons
            .child(t.push_button(tr("New Commit"), Action::Show(Sheet::Commit), false, busy))
            .child(t.push_button(tr("Push"), Action::Push, false, busy))
    }
    if !m.error.is_empty() {
        card = card.child(alert(m, t))
    }
    card.child(buttons)
}

pub(super) fn discard(m: &Model, t: Theme) -> El {
    let f = &m.form;
    let busy = m.requests.busy;
    let patch_height = if m.error.is_empty() { 240. } else { 202. };
    let mut card=panel(t,Sheet::Discard,tr("Discard this change block?"),620.,false).padding(24.).gap(14.)
        .child(label(tr("Discard this change block?"),13.,650.,t.ink))
        .child(label(field(&f.preview,"path"),13.,440.,t.muted).truncate())
        .child(label(tr("This rewrites the selected block on disk and cannot be undone. Other change blocks remain."),13.,420.,t.ink).w_full().wrap())
        .child(scroll("block").min_h(patch_height).max_h(patch_height).fill(t.hover).radius(shape::FIELD).continuous_corners()
            .child(text(field(&f.preview,"patch").to_owned()).font(TextStyle::new(11.,400.).mono()).color(t.ink).padding(10.)));
    if !m.error.is_empty() {
        card = card.child(alert(m, t).max_lines(1))
    }
    card.child(
        row()
            .w_full()
            .center_y()
            .child(
                t.push_button(tr("Cancel"), Action::Show(Sheet::Closed), false, busy)
                    .key("cancel"),
            )
            .child(flex())
            .child(
                t.push_button(tr("Discard Block"), Action::Submit, true, busy)
                    .fill(t.danger)
                    .key("submit"),
            ),
    )
}
