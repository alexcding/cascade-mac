use super::*;
use crate::documents::changes::Command as C;

pub(super) fn bar(m: &Model, t: Theme, w: f32) -> El {
    let changes = m.active_panel() == Panel::Changes;
    let tree = !m.work.changes.tree.hidden;
    let mut commit = row()
        .px(8.)
        .h(28.)
        .center()
        .gap(5.)
        .radius(14.)
        .hover(t.hover)
        .child(glyph("commit", 16., t.ink));
    let extra = crate::ui::dashboard::longer(&[
        (tr("Commit…"), 7),
        (tr("Changes"), 7),
        (tr("History"), 7),
    ]);
    if w >= 345. + extra {
        commit = commit.child(label(tr("Commit…"), 12.5, 540., t.ink));
    }
    let tools = t
        .toolbar_group()
        .child(
            click(commit, tr("Commit…"), Show(Sheet::Commit))
                .key("commit")
                .disabled(m.requests.busy),
        )
        .child(el().size(1., 16.).fill(t.rule))
        .child(
            t.icon(
                if tree { "folder-open" } else { "folder-2" },
                if tree { tr("Hide Files") } else { tr("Show Files") },
                Changes(C::Tree),
            )
            .size(32., 28.)
            .key("toggle-file-tree")
            .disabled(!changes),
        );
    row()
        .key("workspace-review-bar")
        .w_full()
        .h(44.)
        .px(12.)
        .center_y()
        .border_sides([0., 0., 0.6, 0.], t.rule)
        .child(t.segments(
            tr("Review section"),
            usize::from(!changes),
            &[
                ("changes-tab", tr("Changes"), Open(Panel::Changes)),
                ("history-tab", tr("History"), Open(Panel::History)),
            ],
        ))
        .child(flex())
        .child(tools)
}

pub(super) fn diff(s: &State, t: Theme, w: f32) -> El {
    let width = s.model.work.changes.width(w);
    let mut body = row().w_full().grow(1.).min_h(0.).child(
        col()
            .grow(1.)
            .min_w(0.)
            .h_full()
            .clip_rounded(0.)
            .child(s.diff.panel::<State>()),
    );
    if width > 0. {
        body = body
            .child(
                col()
                    .w(width)
                    .h_full()
                    .pt(8.)
                    .clip_rounded(0.)
                    .key("changed-files")
                    .child(files_view(&s.model, t)),
            )
            .child(resize_handle(
                t,
                "changes-divider",
                w - width - 3.,
                width,
                move |start, dx| Changes(C::Resize((start - dx).min(w - 200.))),
            ));
    }
    body
}
