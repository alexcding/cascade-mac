//! A crumb opens the containing directory. Only expanded rows are built
//! and only visible cells draw, even when a project has thousands of files.
use super::*;
use crate::documents::{Crumb as C, FolderCard};

fn crumbs(m: &Model, t: Theme, width: f32) -> (El, f32) {
    let current = m.shown_path();
    let root = m
        .task_project()
        .map(|p| p.workspace.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| m.folder());
    let project = root
        .trim_end_matches('/')
        .rsplit('/')
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or(tr("Files"));
    let mut parts = vec![(project, "")];
    for (i, _) in current.match_indices('/') {
        if let Some(part) = current[..i].rsplit('/').next() {
            parts.push((part, &current[..=i]))
        }
    }
    if let Some(name) = current.rsplit('/').next().filter(|s| !s.is_empty()) {
        parts.push((name, current))
    }
    let mut bar = row()
        .key("file-breadcrumb")
        .label(tr("Path"))
        .w(width)
        .h(if t.classic { 40. } else { 34. })
        .radius(if t.classic { 20. } else { shape::FIELD })
        .center_y()
        .px(if t.classic { 16. } else { 12. })
        .fill(t.control)
        .border(if t.classic { 0. } else { 0.5 }, t.ink.alpha(0.12))
        .clip_rounded(if t.classic { 20. } else { shape::FIELD });
    // The file keeps its width first. On narrow panes keep both endpoints accessible.
    let room = (width - 32.).max(0.);
    while parts.len() > 2 && room < parts.len() as f32 * 44. {
        parts.remove(1);
    }
    if parts.len() > 1 && room < 64. {
        parts.remove(0);
    }
    let room = (room - 20. * parts.len().saturating_sub(1) as f32).max(0.);
    let mut widths: Vec<_> = parts
        .iter()
        .map(|(title, _)| {
            rune::text::measure(title, &[], TextStyle::new(14., 510.), None)
                .0
                .ceil()
                + 8.
        })
        .collect();
    let total = widths.iter().sum::<f32>();
    let last = widths.len() - 1;
    if total > room {
        let folders = total - widths[last];
        widths[last] = widths[last].min((room - last as f32 * 12.).max(room * 0.5));
        let share = (room - widths[last]) / folders.max(1.);
        for width in &mut widths[..last] {
            *width *= share;
        }
    }
    let mut x = 28.;
    let mut left = 8.;
    for (i, ((name, entry), width)) in parts.into_iter().zip(widths).enumerate() {
        if i > 0 {
            bar = bar.child(
                row()
                    .w(20.)
                    .center()
                    .child(glyph("chevron-right", 10., t.muted)),
            );
            x += 20.;
        }
        let selected = m.folder_card().is_some_and(|c| c.entry == entry);
        if selected {
            left = x - 8.;
        }
        let node = row()
            .w(width)
            .min_w(0.)
            .h(32.)
            .center()
            .radius(8.)
            .fill(if selected {
                t.selected
            } else {
                Color::TRANSPARENT
            })
            .hover(t.hover)
            .child(
                label(
                    name,
                    14.,
                    if i == last { 530. } else { 420. },
                    if i == last { t.ink } else { t.muted },
                )
                .min_w(0.)
                .shrink()
                .truncate(),
            );
        bar = bar.child(
            click(node, name, Breadcrumb(C::At(entry.into())))
                .help(name)
                .key(if i == last {
                    "crumb-file".into()
                } else {
                    format!("crumb-{i}")
                }),
        );
        x += width;
    }
    (bar, left)
}

fn contents(m: &Model, t: Theme, card: &FolderCard) -> El {
    let version = (
        m.work.files_version,
        m.icons.tree.revision,
        card.version,
        t.dark,
        m.work.files_failed,
        m.requests.pending.contains_key(&Read::Files),
    );
    rune::memo("folder-card-rows", version, || {
        let rows = m.work.files.folder_rows(&card.folder, &card.open);
        if rows.is_empty() || m.work.files_failed {
            let message = if m.work.files_failed {
                tr("Couldn’t load folder contents")
            } else if m.requests.pending.contains_key(&Read::Files) {
                tr("Loading…")
            } else {
                tr("This folder is empty")
            };
            return row()
                .w_full()
                .h(40.)
                .px(12.)
                .center_y()
                .child(label(message, 13., 430., t.muted));
        }
        let height = rows.len() as f32 * 30. + 8.;
        let rows = Arc::new(rows);
        let keys = rows.clone();
        let visible = rows.clone();
        let attempt = card.version;
        let list = col()
            .growth(rune::GrowthSpec::default())
            .virtual_rows(
                rows.len(),
                30.,
                move |s: &State, i| match &keys[i] {
                    Item::Folder { path, .. } => Cow::Owned(format!("crumb-row-{path}")),
                    Item::File(index, _) => {
                        Cow::Owned(format!("crumb-row-{}", s.model.work.files[*index]))
                    }
                },
                move |s: &State, i| {
                    let m = &s.model;
                    let Some(menu) = m.folder_card().filter(|c| c.version == attempt) else {
                        return el();
                    };
                    let (path, depth, folder) = match &rows[i] {
                        Item::Folder {
                            path, open, depth, ..
                        } => (path, *depth, Some(*open)),
                        Item::File(index, depth) => (&m.work.files[*index], *depth, None),
                    };
                    let bare = path.trim_end_matches('/');
                    let name = bare.rsplit('/').next().unwrap_or(bare);
                    let depth = depth.min(10);
                    let outline = path == &menu.entry;
                    let mark = outline || path == m.shown_path();
                    let mut node = row()
                        .w_full()
                        .h(30.)
                        .center_y()
                        .gap(6.)
                        .pl(8. + depth as f32 * 14.)
                        .pr(6.)
                        .radius(8.)
                        .continuous_corners()
                        .fill(if mark { t.selected } else { Color::TRANSPARENT })
                        .hover(t.hover);
                    if outline {
                        node = node.border(1., t.accent.alpha(0.6))
                    }
                    let action = if let Some(open) = folder {
                        node = node
                            .child(glyph(
                                if open { "down" } else { "chevron-right" },
                                11.,
                                t.muted,
                            ))
                            .child(type_icon(m, path, Some(open), t));
                        C::Toggle(attempt, path.clone())
                    } else {
                        node = node.child(el().w(11.)).child(type_icon(m, path, None, t));
                        C::Pick(attempt, path.clone())
                    };
                    click(
                        node.child(
                            label(name, 13., if mark { 550. } else { 420. }, t.ink)
                                .min_w(0.)
                                .grow(1.)
                                .truncate(),
                        ),
                        path,
                        Breadcrumb(action),
                    )
                    .help(path)
                },
            )
            .virtual_rows_version(version)
            .on_visible_rows(move |s: &mut State, range| s.visible_types(true, &visible, range));
        col()
            .w_full()
            .h(height.min(288.))
            .padding(4.)
            .child(scroll("folder-scroll").child(list))
    })
}

pub(in crate::ui::workspace) fn browser(m: &Model, t: Theme, width: f32) -> El {
    let w = &m.work;
    let file = m.active_panel() == Panel::Editor;
    let dirty = file && w.doc.dirty();
    let tree = m.tree_size().fit(width);
    let read_only = file && w.doc.buffer.is_some() && !w.doc.writable();
    let secondary = dirty && width >= 430.;
    let compact_revert = dirty && !secondary;
    let controls = 40. + if file { 34. } else { 0. } + if compact_revert { 34. } else { 0. };
    let span = (width
        - 32.
        - controls
        - if secondary { 72. } else { 0. }
        - if read_only { 72. } else { 0. })
    .max(48.);
    let (path, left) = crumbs(m, t, span);
    let mut head = row()
        .h(56.)
        .w_full()
        .px(12.)
        .center_y()
        .gap(8.)
        .border_sides([0., 0., 0.6, 0.], t.rule)
        .child(path);
    let busy = m.requests.busy;
    if secondary {
        head = head.child(
            t.button(tr("Revert"), Revert)
                .key("revert-file")
                .w(64.)
                .disabled(busy),
        )
    }
    if read_only {
        head = head.child(label(tr("Read Only"), 12., 410., t.muted).w(64.).truncate())
    }
    let mut actions = row()
        .w(controls)
        .h(if t.classic { 40. } else { 34. })
        .px(4.)
        .gap(2.)
        .center_y()
        .radius(if t.classic { 20. } else { shape::FIELD })
        .fill(t.control)
        .border(if t.classic { 0. } else { 0.5 }, t.ink.alpha(0.12));
    if compact_revert {
        actions = actions.child(
            t.icon("history", tr("Revert to Saved"), Revert)
                .key("revert-file")
                .size(32., 32.)
                .disabled(busy),
        );
    }
    if file {
        let mut save = t
            .icon(
                "save",
                if dirty {
                    tr("Save this file's changes")
                } else {
                    tr("Save this file")
                },
                Save,
            )
            .key("save-file")
            .size(32., 32.)
            .disabled(!w.doc.writable() || busy);
        if dirty {
            save = save.child(
                el().size(6., 6.)
                    .absolute(24., 3.)
                    .radius(3.)
                    .fill(t.accent),
            )
        }
        actions = actions.child(save);
    }
    actions = actions.child(
        t.icon(
            "sidebar-simple-right-wide",
            if tree > 0. {
                tr("Hide File Tree")
            } else {
                tr("Show File Tree")
            },
            Breadcrumb(C::Tree),
        )
        .key("toggle-file-tree")
        .size(32., 32.)
        .fill(if tree > 0. {
            t.selected
        } else {
            Color::TRANSPARENT
        }),
    );
    head = head.child(actions);
    let main = if file {
        super::super::document(m, t, width - tree)
    } else if tree == 0. {
        super::super::files_view(m, t)
    } else {
        col()
            .grow(1.)
            .min_w(0.)
            .h_full()
            .px(10.)
            .gap(8.)
            .center()
            .child(glyph("folder-2", 28., t.muted))
            .child(label(tr("Open file"), 15., 550., t.ink))
            .child(
                label(tr("Select a file from the workspace tree"), 12., 400., t.muted)
                    .wrap()
                    .max_w(220.)
                    .min_w(0.),
            )
    };
    let mut split = row().w_full().min_h(0.).grow(1.).child(
        col()
            .h_full()
            .grow(1.)
            .min_w(0.)
            .clip_rounded(0.)
            .child(main),
    );
    if tree > 0. {
        split = split
            .child(
                col()
                    .w(tree)
                    .h_full()
                    .pt(8.)
                    .clip_rounded(0.)
                    .child(super::super::files_view(m, t)),
            )
            .child(resize_handle(
                t,
                "files-divider",
                width - tree - 3.,
                tree,
                move |w, dx| Breadcrumb(C::Resize((w - dx).min(width - 140.))),
            ));
    }
    let mut body = col().w_full().min_h(0.).grow(1.).child(head).child(split);
    if let Some(card) = m.folder_card() {
        let width_card = 340_f32.min(width - 16.).max(48.);
        let x = left.min(width - width_card - 8.).max(8.);
        let fade = rune::Curve::tween(0.12, rune::Easing::EASE_IN_OUT);
        body = body
            .on_key_preview(|s: &mut State, event, tx| {
                if event.key == rune::Key::Escape {
                    s.act(Breadcrumb(C::Close), tx);
                    true
                } else {
                    false
                }
            })
            .child(
                el().key("dismiss-folder")
                    .pin(Some(0.), Some(0.), Some(0.), Some(0.))
                    .hit()
                    .on_press(|s: &mut State, tx: &mut Tx| s.act(Breadcrumb(C::Close), tx)),
            )
            .child(
                col()
                    .key("folder-menu")
                    .role("group")
                    .label(tr("Folder"))
                    .w(width_card)
                    .absolute(x, 52.)
                    .fill(t.surface)
                    .radius(14.)
                    .continuous_corners()
                    .border(0.7, t.rule)
                    .shadow(6., 16., Color::srgb(0).alpha(0.12))
                    .hit()
                    .transition(rune::Transition::opacity())
                    .transition_motion(fade, fade)
                    .child(contents(m, t, card)),
            );
    }
    body
}
