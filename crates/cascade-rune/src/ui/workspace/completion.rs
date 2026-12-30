//! The completion menu lives with its draft. Only ask for a list while the
//! corresponding token is on screen. A page change invalidates both reads.
use super::*;
use crate::model::Model;
use rune::Key;

use crate::composer::{
    Composer,
    suggestions::{Query, token},
};

pub(super) fn wrap(m: &Model, t: Theme, composer: El) -> El {
    let body = col().w_full().px(23.).py(16.).center().gap(5.);
    suggestions(m, t, Composer::Main, body, composer)
}

pub(in crate::ui) fn suggestions(
    m: &Model,
    t: Theme,
    place: Composer,
    body: El,
    composer: El,
) -> El {
    let Some((start, word)) = place.draft_in(m).and_then(token) else {
        return body.child(composer);
    };
    let Some(query) = Query::current(m, place) else {
        return body.child(composer);
    };
    let Some(selected) = m.suggestions.selected(&query, start, word) else {
        return body.child(composer);
    };
    let files = query.files();
    let rows = if query.terminal && !files {
        m.work
            .commands
            .as_ref()
            .filter(|(a, _)| *a == query.agent)
            .map(|(_, r)| r.as_slice())
    } else {
        m.suggestions.rows(&query)
    };
    let Some(rows) = rows else {
        let title = if files {
            tr("Loading files…")
        } else {
            tr("Loading commands…")
        };
        return body
            .child(
                label(title, 12., 450., t.muted)
                    .key(format!("completion-load-{}", query.mount()))
                    .on_layout_tx(move |s: &mut State, _, _| s.fetch_suggestions(query.clone())),
            )
            .child(composer);
    };
    let needle = word[1..].to_lowercase();
    let mut items = vec![];
    if files {
        for row in rows.iter().take(60) {
            let path = field(row, "path");
            if path.is_empty() || path.chars().any(char::is_control) {
                continue;
            }
            let name = path.rsplit('/').next().unwrap_or(path);
            let detail = field(row, "parentPath");
            items.push((
                composer::mentions(vec![path.into()]),
                name.to_owned(),
                detail.to_owned(),
                row["kind"] == "directory",
            ));
        }
    } else {
        let mut other = vec![];
        for cmd in rows {
            let name = field(cmd, "name").trim_start_matches('/');
            let lower = name.to_lowercase();
            if name.is_empty()
                || name.chars().any(|c| c.is_control() || c.is_whitespace())
                || !lower.contains(&needle)
            {
                continue;
            }
            let detail = [field(cmd, "hint"), field(cmd, "description")]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" ");
            let value = format!("/{name}");
            let item = (value.clone(), value, detail, false);
            if lower.starts_with(&needle) {
                items.push(item);
            } else if other.len() < 40 {
                other.push(item);
            }
            if items.len() >= 40 {
                break;
            }
        }
        items.extend(other.into_iter().take(40 - items.len()));
    }
    if items.is_empty() {
        return body.child(composer);
    }
    let count = items.len();
    let selected = selected.min(count - 1);
    let value = items[selected].0.clone();
    let expected = word.to_owned();
    let prefix = match place {
        Composer::Main => "",
        Composer::Start => "start-",
        Composer::Pane(_) => "pane-",
    };
    let visible = if place == Composer::Start { 3 } else { 4 };
    let mut menu = scroll(&format!("{prefix}completions"))
        .w_full()
        .max_w(810.)
        .min_h(30. * count.min(visible) as f32)
        .max_h(visible as f32 * 30.)
        .radius(12.)
        .fill(t.control)
        .border(t.hairline(), t.rule);
    for (index, (pick, name, detail, folder)) in items.into_iter().enumerate() {
        let word = word.to_owned();
        let icon = if folder {
            glyph("folder-2", 14., t.muted)
        } else if files {
            symbols::file(m, &name, 14., t)
        } else {
            glyph("terminal", 14., t.muted)
        };
        let mount = query.mount();
        menu = menu.child(
            row()
                .key(format!("{prefix}completion-{index}"))
                .w_full()
                .h(30.)
                .px(9.)
                .gap(7.)
                .center_y()
                .radius(8.)
                .fill(if selected == index {
                    t.selected
                } else {
                    t.control
                })
                .hover(t.hover)
                .child(icon)
                .child(label(name, 13., 500., t.ink).min_w(0.).shrink().truncate())
                .child(
                    label(detail, 12., 410., t.muted)
                        .min_w(0.)
                        .shrink()
                        .truncate(),
                )
                .role("button")
                .hit()
                .on_press(move |s: &mut State, tx: &mut Tx| {
                    if Query::current(&s.model, place).is_some_and(|q| q.mount() == mount) {
                        place.insert(s, start, &word, &pick, tx)
                    }
                }),
        );
    }
    body.child(menu)
        .child(composer)
        .on_key_preview(move |s: &mut State, e, tx| {
            if e.mods != rune::Mods::NONE
                || tx.focused().is_some_and(|key| key != place.key())
                || place.draft_in(&s.model).and_then(token) != Some((start, expected.as_str()))
                || Query::current(&s.model, place).as_ref() != Some(&query)
            {
                return false;
            }
            let next = match e.key {
                Key::Up => Some((selected + count - 1) % count),
                Key::Down => Some((selected + 1) % count),
                Key::Enter | Key::Tab => {
                    place.insert(s, start, &expected, &value, tx);
                    return true;
                }
                Key::Escape => None,
                _ => return false,
            };
            s.model.suggestions.select(&query, start, &expected, next);
            if let Some(i) = next {
                tx.scroll_into_view(format!("{prefix}completion-{i}"));
            }
            true
        })
}

#[test]
fn task_completion_and_attachments_at_both_sizes() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
        rt.update(|s, tx| {
            preview::task_commands(s);
            tx.focus_when_shown("draft", false);
        });
        rt.frame(0.);
        rt.frame(0.05);
        for key in ["fork-session", "attach", "completion-0", "model-picker"] {
            assert!(rt.find(key).is_some(), "{key} at {size:?}");
        }
        rt.key(Key::Down.into());
        rt.frame(0.01);
        rt.key(Key::Tab.into());
        rt.frame(0.01);
        assert_eq!(rt.state.model.work.draft.text, "/compact ");
        assert!(rt.find("completion-0").is_none());
        rt.update(|s, _| preview::task_files(s));
        rt.frame(0.01);
        rt.click("completion-0");
        rt.frame(0.01);
        assert_eq!(
            rt.state.model.work.draft.text,
            r#"Check @"src/Route Map.swift" "#
        );
        rt.click("remove-image-0");
        assert!(rt.state.model.images().is_empty());
    }
}

#[test]
fn commands_are_requested_lazily_and_stay_with_their_worktree() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    let (client, requests) = api::test_client();
    rt.update(|s, _| {
        preview::task_commands(s);
        s.model.work.commands = None;
        s.model.work.draft = TextEdit::new("a/b user@example.org");
        s.api = Some(client);
    });
    rt.frame(0.);
    assert!(
        !requests
            .try_iter()
            .any(|r| matches!(r.target, Target::Read(Read::Commands(_), _)))
    );
    rt.update(|s, _| s.model.work.draft = TextEdit::new("/re"));
    for _ in 0..3 {
        rt.frame(0.02);
    }
    let mut commands = requests
        .try_iter()
        .filter(|r| matches!(r.target, Target::Read(Read::Commands(_), _)));
    let request = commands.next().unwrap();
    assert!(commands.next().is_none());
    assert!(request.path.contains("cli=codex") && request.path.contains("saved-routes"));
    rt.update(|s, tx| {
        s.act(Action::Select(Page::Dashboard), tx);
        s.reply(
            request.target,
            Ok(json!({"commands":[{"name":"review"}]})),
            tx,
        );
    });
    assert!(rt.state.model.work.commands.is_none());
}
