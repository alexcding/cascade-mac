use super::*;
use crate::documents::Command as C;
use rune::{Key, KeyEvent};

pub(super) fn key(s: &mut State, event: &KeyEvent, tx: &mut Tx) -> bool {
    let mods = event.mods;
    let cmd = match event.key {
        Key::Escape if s.model.work.finding => C::Close,
        Key::Command('g' | 'G') if mods.cmd && !mods.alt && !mods.ctrl => {
            if mods.shift {
                C::Previous
            } else {
                C::Next
            }
        }
        Key::Command('e' | 'E') if mods.cmd && !mods.alt && !mods.ctrl => C::UseSelection,
        Key::Command('f' | 'F') if mods.cmd && mods.alt && !mods.ctrl => C::ShowReplace,
        _ => return false,
    };
    s.act(Document(cmd), tx);
    true
}
fn input(t: Theme, edit: &TextEdit, replace: bool) -> El {
    let model = edit.model_id();
    let title = if replace { tr("Replace") } else { tr("Find in File") };
    text_input(edit, TextStyle::new(13., 420.))
        .key(if replace { "replace-file" } else { "find-file" })
        .label(title)
        .placeholder(title, t.muted)
        .single_line()
        .h(25.)
        .pt(5.)
        .px(6.)
        .grow(1.)
        .min_w(0.)
        .radius(6.)
        .fill(t.control)
        .color(t.ink)
        .on_edit_opt(move |s: &mut State| {
            let w = &mut s.model.work;
            if !w.finding {
                return None;
            }
            let field = if replace {
                &mut w.finder.replace
            } else {
                &mut w.find
            };
            (field.model_id() == model).then_some(field)
        })
        .on_input_change(move |s: &mut State, tx| {
            if !replace {
                s.act(Document(C::Update), tx)
            }
        })
        .on_submit(move |s: &mut State, tx| {
            s.act(Document(if replace { C::Replace } else { C::Next }), tx)
        })
}
fn button(t: Theme, text: &str, title: &str, cmd: C, on: bool) -> El {
    click(
        row()
            .center()
            .h(24.)
            .px(6.)
            .radius(6.)
            .fill(if on {
                t.selected
            } else {
                rune::Color::TRANSPARENT
            })
            .hover(t.hover)
            .child(label(text, 12., 500., if on { t.accent } else { t.ink })),
        title,
        Document(cmd),
    )
    .help(title)
}
pub(super) fn bar(m: &Model, t: Theme, width: f32) -> El {
    let w = &m.work;
    let f = &w.finder;
    let edit = w.doc.edit();
    let position = edit.and_then(|ed| {
        f.matches(ed, &w.find)
            .map(|result| result.position(ed.range()))
    });
    let replace = f.replacing && w.doc.writable();
    // The tree can leave only 140 points for the editor. Preserve the
    // keyboard and pointer targets and give Find its own row at that size.
    let stacked = width < 370.;
    let narrow = width < 235.;
    let mut bar = col().w_full().gap(4.).px(7.).py(5.);
    let line = || row().w_full().center_y().gap(3.);
    let mut main = line()
        .child(
            t.icon(
                if replace { "down" } else { "chevron-right" },
                tr("Show or hide Replace"),
                Document(C::ToggleReplace),
            )
            .key("toggle-replace")
            .size(20., 24.)
            .disabled(!w.doc.writable()),
        )
        .child(input(t, &w.find, false));
    let close = || {
        t.icon("cross-small", tr("Close Find"), Document(C::Close))
            .key("close-find")
            .size(23., 24.)
    };
    if stacked {
        bar = bar.child(main.child(close()));
        main = line();
    }
    if let Some(position) = position {
        let count = label(position, 11., 440., t.muted)
            .key("find-position")
            .max_w(86.)
            .min_w(0.)
            .truncate();
        if narrow {
            bar = bar.child(row().w_full().center().child(count));
        } else {
            main = main.child(count);
        }
    }
    if stacked && !narrow {
        main = main.child(flex());
    }
    main = main
        .child(button(t, "Aa", tr("Match Case"), C::Case, f.exact).key("find-case"))
        .child(button(t, "ab", tr("Whole Words"), C::Words, f.words).key("find-words"))
        .child(
            t.icon("back", tr("Previous Match"), Document(C::Previous))
                .key("find-previous")
                .size(23., 24.),
        )
        .child(
            t.icon("chevron-right", tr("Next Match"), Document(C::Next))
                .key("find-next")
                .size(23., 24.),
        );
    if !stacked {
        main = main.child(close());
    }
    bar = bar.child(main);
    if replace {
        let mut replace = line().child(input(t, &f.replace, true));
        if narrow {
            bar = bar.child(replace);
            replace = line().center();
        } else if !stacked {
            replace = replace.pl(23.);
        }
        bar = bar.child(
            replace
                .child(
                    button(t, tr("Replace"), tr("Replace and Find"), C::Replace, false).key("replace-next"),
                )
                .child(
                    button(
                        t,
                        if narrow { tr("All") } else { tr("Replace All") },
                        tr("Replace All"),
                        C::ReplaceAll,
                        false,
                    )
                    .key("replace-all"),
                ),
        );
    }
    bar
}

#[test]
fn compact_and_wide_file_tools_stay_inside_the_editor_and_revert_after_replace_all() {
    for (width, pane, tree) in [
        (1000., 320., 180.),
        (1075., 375., 140.),
        (1430., 690., 180.),
    ] {
        let mut rt = app().headless_runtime((width, 560.), rune::Env::new(false, 1.));
        rt.update(|s, tx| {
            preview::find_file(s);
            s.model.work.maximized = false;
            s.model.hide_sidebar = true;
            s.model.pane = pane;
            s.act(Breadcrumb(crate::documents::Crumb::Resize(tree)), tx);
            s.act(Document(C::ShowReplace), tx);
            s.model.work.finder.replace = TextEdit::new("Double");
        });
        rt.frame(0.);
        rt.frame(0.2);
        let left = rt.find("inspector").unwrap().0 - pane / 2.;
        let divider = rt.find("files-divider").unwrap().0;
        for key in [
            "toggle-replace",
            "find-file",
            "find-position",
            "find-case",
            "find-words",
            "find-previous",
            "find-next",
            "close-find",
            "replace-file",
            "replace-next",
            "replace-all",
        ] {
            let (x, y) = rt
                .find(key)
                .unwrap_or_else(|| panic!("missing {key} in {pane}"));
            assert!(
                x >= left && x < divider && (0.0..560.).contains(&y),
                "{key} at {x} {y} outside {left}..{divider} for {pane}"
            );
        }
        rt.click("replace-all");
        rt.frame(0.1);
        assert_eq!(
            rt.state.model.work.doc.text().matches("Double").count(),
            2,
            "{pane}"
        );
        rt.click("revert-file");
        rt.frame(0.1);
        assert_eq!(rt.state.model.work.doc.text().matches("Int").count(), 2);
        assert!(!rt.state.model.work.doc.dirty());
    }
}
