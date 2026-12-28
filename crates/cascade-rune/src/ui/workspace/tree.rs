//! The editor and folder card share the same immutable worktree listing.
use super::*;
use crate::documents::outline::Item;
use std::{borrow::Cow, sync::Arc};

fn type_icon(m: &Model, path: &str, folder: Option<bool>, t: Theme) -> El {
    if let Some(pixels) = m.icons.tree.get(path) {
        el().size(16., 16.)
            .pixels_fit(pixels, rune::SurfaceFit::Fit)
    } else if let Some(open) = folder {
        glyph(if open { "folder-open" } else { "folder-2" }, 16., t.accent)
    } else {
        symbols::file(m, path, 16., t)
    }
}

pub(super) fn step(s: &mut State, e: &rune::KeyEvent, tx: &mut Tx) -> bool {
    let next = match e.key {
        rune::Key::Down => true,
        rune::Key::Up if tx.focused() != Some("filter") => false,
        _ => return false,
    };
    let m = &s.model;
    if e.mods != rune::Mods::NONE
        || (!m.changed_files() && m.work.files_failed)
        || m.folder_card().is_some()
    {
        return false;
    }
    let Some((rows, _)) = m.file_rows() else {
        return false;
    };
    let mut paths = rows.iter().filter_map(|row| match row {
        Item::File(i, _) => Some(*i),
        _ => None,
    });
    let position = paths.clone().position(|i| m.file_selected(i));
    let path = match (next, position) {
        (true, None) => paths.next(),
        (false, None) => paths.next_back(),
        (true, Some(i)) => paths.nth(i + 1),
        (false, Some(i)) => i.checked_sub(1).and_then(|j| paths.nth(j)),
    };
    if let Some(index) = path {
        let key = m.file_key(index).into_owned();
        s.act(m.choose_file(index), tx);
        tx.focus_when_shown("file-outline", false);
        tx.scroll_into_view_in("files", key);
    }
    true
}

pub(super) fn view(m: &crate::Model, t: Theme) -> El {
    let version = (
        m.work.files_version,
        m.icons.tree.revision,
        m.web().map(|tab| tab.id),
        &m.file_filter().text,
        m.work.files_truncated,
        m.shown_path(),
        m.changed_files(),
        m.work.changes.selected,
        t.dark,
    );
    rune::memo("file-rows", version, || {
        let Some((rows, limited)) = m.file_rows() else {
            return label(tr("Filtering…"), 12., 430., t.muted).key("filter-pending");
        };
        if rows.is_empty() {
            return col()
                .w_full()
                .child(label(tr("No matching files"), 12., 430., t.muted).key("files-no-match"));
        }
        let footer = if limited {
            Some(tr("Showing the first 500 matches").to_owned())
        } else if !m.changed_files() && m.work.files_truncated {
            Some(tr("This worktree has more files than are listed").into())
        } else {
            None
        };
        let rows = Arc::new(rows);
        let keys = rows.clone();
        let visible = rows.clone();
        let list = col()
            .w_full()
            .growth(rune::GrowthSpec::default())
            .virtual_rows(
                rows.len(),
                28.,
                move |s: &State, i| match &keys[i] {
                    Item::File(at, _) => s.model.file_key(*at),
                    Item::Folder { path, .. } => Cow::Owned(path.clone()),
                },
                move |s: &State, i| {
                    let m = &s.model;
                    let path = rows[i].path(m.listing());
                    let at = if let Item::File(index, _) = rows[i] {
                        Some(index)
                    } else {
                        None
                    };
                    let (title, depth, folder) = match &rows[i] {
                        Item::File(_, depth) => {
                            (path.rsplit('/').next().unwrap_or(path), *depth, None)
                        }
                        Item::Folder {
                            start, depth, open, ..
                        } => (&path[*start..path.len() - 1], *depth, Some((*start, *open))),
                    };
                    let mut node = row()
                        .w_full()
                        .h(28.)
                        .pl(6. + depth.min(9) as f32 * 13.)
                        .pr(7.)
                        .radius(shape::FIELD)
                        .continuous_corners()
                        .center_y()
                        .gap(5.)
                        .fill(if at.is_some_and(|index| m.file_selected(index)) {
                            t.selected
                        } else {
                            rune::Color::TRANSPARENT
                        })
                        .hover(t.hover);
                    let action = if let Some((start, open)) = folder {
                        node = node
                            .child(glyph(
                                if open { "down" } else { "chevron-right" },
                                10.,
                                t.muted,
                            ))
                            .child(type_icon(m, path, Some(open), t));
                        ToggleDirectory(start, path.to_owned())
                    } else {
                        node = node.child(el().w(10.)).child(type_icon(m, path, None, t));
                        m.choose_file(at.unwrap())
                    };
                    let mut name = label(title, 13., 420., t.ink).truncate().min_w(0.).grow(1.);
                    if m.changed_files() && at.is_some_and(|index| m.work.changes.deleted(index)) {
                        name = name.strike(0, title.len(), None);
                    }
                    click(node.child(name), path, action).help(path)
                },
            )
            .virtual_rows_version(version)
            .on_visible_rows(move |s: &mut State, range| s.visible_types(false, &visible, range));
        if let Some(text) = footer {
            col().w_full().child(list).child(
                label(&text, 11., 410., t.muted)
                    .key("files-limit")
                    .py(8.)
                    .wrap(),
            )
        } else {
            list
        }
    })
}

mod crumbs;
pub(super) use crumbs::browser;

#[test]
fn filter_return_and_breadcrumb_use_the_current_tab_only() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, _| {
        preview::files_tabs(s);
        s.model.work.files = vec!["Tests/First.swift".into(), "Tests/Second.swift".into()].into();
        s.model.file_filter_mut().text = "First".into();
    });
    rt.frame(0.);
    rt.click("filter");
    rt.key(rune::Key::Enter.into());
    rt.frame(0.1);
    assert_eq!(rt.state.model.work.doc.filename, "Tests/First.swift");
    rt.click("crumb-file");
    rt.frame(0.15);
    assert!(rt.find("folder-menu").is_some());
    rt.click("crumb-row-Tests/Second.swift");
    rt.frame(0.15);
    assert_eq!(rt.state.model.work.doc.filename, "Tests/Second.swift");
    assert_eq!(rt.state.model.files_tab().unwrap().filter.text, "First");
    assert!(rt.state.model.folder_card().is_none());
    rt.click("crumb-0");
    rt.frame(0.15);
    assert!(
        rt.state
            .model
            .folder_card()
            .unwrap()
            .open
            .contains("Tests/")
    );
    rt.click("crumb-row-Tests/");
    rt.frame(0.15);
    assert!(rt.state.model.folder_card().unwrap().open.is_empty());
    assert!(
        rt.state
            .model
            .files_tab()
            .unwrap()
            .expanded
            .contains("Tests/")
    );
    rt.click("crumb-row-Tests/");
    rt.frame(0.15);
    let old = rt.state.model.folder_card().unwrap().version;
    rt.update(|s, tx| s.act(Web(browser::Command::Select(1)), tx));
    rt.update(|s, tx| {
        s.act(
            Breadcrumb(crate::documents::Crumb::Pick(
                old,
                "Tests/First.swift".into(),
            )),
            tx,
        )
    });
    assert!(rt.state.model.folder_card().is_none());
    assert_eq!(rt.state.model.work.doc.filename, "QuietHours.swift");
}

#[test]
fn worktree_files_show_loading_failure_and_empty_search_states() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, tx| {
        preview::workspace(s);
        s.act(Open(Panel::Files), tx);
        s.model.work.files = Default::default();
    });
    rt.frame(0.);
    assert!(rt.find("files-empty").is_some());
    rt.update(|s, _| {
        s.model.requests.begin(Read::Files);
    });
    rt.frame(0.);
    assert!(rt.find("files-loading").is_some());
    rt.update(|s, tx| {
        let id = s.model.requests.pending[&Read::Files];
        s.reply(Target::Read(Read::Files, id), Err("Fixture".into()), tx);
    });
    rt.frame(0.);
    assert!(rt.find("retry-files").is_some());
    rt.update(|s, tx| {
        let id = s.model.requests.begin(Read::Files);
        s.reply(
            Target::Read(Read::Files, id),
            Ok(json!({"files":["one.txt"],"truncated":true})),
            tx,
        );
    });
    rt.frame(0.);
    assert!(rt.find("files-limit").is_some());
    rt.update(|s, _| *s.model.file_filter_mut() = TextEdit::new("absent"));
    rt.frame(0.);
    assert!(rt.find("files-no-match").is_some());
}

#[test]
fn arrow_keys_choose_visible_files_and_clear_returns_to_the_original_tree() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, tx| {
        preview::workspace(s);
        s.act(Open(Panel::Files), tx);
        s.model.work.maximized = true;
        s.model.work.files = vec![
            "test/One.swift".into(),
            "test/Two.swift".into(),
            "Three.swift".into(),
        ]
        .into();
    });
    rt.frame(0.);
    rt.frame(0.1);
    rt.click("filter");
    rt.paste(".swift");
    rt.frame(0.1);
    assert!(rt.find("clear-file-filter").is_some());
    rt.key(rune::Key::Down.into());
    rt.frame(0.1);
    assert_eq!(rt.state.model.shown_path(), "test/One.swift");
    rt.key(rune::Key::Down.into());
    rt.frame(0.1);
    assert_eq!(rt.state.model.shown_path(), "test/Two.swift");
    rt.key(rune::Key::Up.into());
    rt.frame(0.1);
    assert_eq!(rt.state.model.shown_path(), "test/One.swift");
    rt.click("test/");
    rt.frame(0.1);
    assert!(rt.find("test/One.swift").is_none());
    rt.click("clear-file-filter");
    rt.frame(0.1);
    assert_eq!(rt.state.model.file_filter().text, "");
    assert!(rt.find("test/One.swift").is_some());
}
