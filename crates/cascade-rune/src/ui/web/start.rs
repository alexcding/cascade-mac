//! A blank tool picker and a web start page share the existing tab slot.
//! Neither mounts a native view or requests icons from remote sites.
use super::*;
use crate::browser::Tool;

struct Choice {
    tool: Tool,
    id: &'static str,
    icon: &'static str,
    title: &'static str,
    detail: &'static str,
}

const CHOICES: &[Choice] = &[
    Choice {
        tool: Tool::Diff,
        id: "diff",
        icon: "difference-modified",
        title: "Diff",
        detail: "Review your changes",
    },
    Choice {
        tool: Tool::Files,
        id: "files",
        icon: "folder-2",
        title: "Files",
        detail: "Browse the worktree",
    },
    Choice {
        tool: Tool::Page,
        id: "page",
        icon: "globe",
        title: "Web Page",
        detail: "Open an address",
    },
    Choice {
        tool: Tool::Terminal,
        id: "terminal",
        icon: "tool-terminal",
        title: "Terminal",
        detail: "A shell in this worktree",
    },
    Choice {
        tool: Tool::Chat,
        id: "chat",
        icon: "chat-bubbles",
        title: "Chat",
        detail: "Ask an agent here",
    },
    Choice {
        tool: Tool::Simulator,
        id: "simulator",
        icon: "iphone",
        title: "Simulator",
        detail: "Run and watch the app",
    },
];

pub(super) fn menu(m: &Model, tx: &mut Tx) {
    let page = m.page.clone();
    let active = m.web().map(|t| t.id);
    let items = CHOICES
        .iter()
        .filter(|item| item.tool.available(m))
        .map(|item| PopupItem::new(item.id, tr(item.title)));
    tx.popup_menu(
        PopupMenu::new().items(items),
        "new-tab",
        move |s: &mut State, pick, tx| {
            if s.model.page == page
                && s.model.web().map(|t| t.id) == active
                && let Some(item) = CHOICES.iter().find(|item| Some(item.id) == pick)
            {
                s.act(Web(B::Tool(item.tool)), tx)
            }
        },
    )
}

pub(super) fn chooser(m: &Model, t: Theme, width: f32) -> El {
    let choices: Vec<_> = CHOICES
        .iter()
        .filter(|item| item.tool.available(m))
        .collect();
    let side = ((width - 42.) * 0.5).clamp(0., 176.);
    let mut grid = col().key("tab-choices").w(side * 2. + 10.).gap(10.);
    for pair in choices.chunks(2) {
        let mut line = row().w_full().gap(10.);
        for c in pair {
            let card = col()
                .key(format!("start-tool-{}", c.id))
                .w(side)
                .h(108.)
                .padding(14.)
                .radius(12.)
                .continuous_corners()
                .border(1., t.rule)
                .hover(t.hover)
                .press_scale(0.98)
                .child(glyph(c.icon, 21., t.muted))
                .child(flex())
                .child(label(tr(c.title), 13., 520., t.ink).w_full().truncate())
                .child(
                    label(tr(c.detail), 11., 410., t.muted)
                        .pt(2.)
                        .w_full()
                        .wrap()
                        .max_lines(2),
                );
            line = line.child(click(card, tr(c.title), Web(B::Tool(c.tool))).help(tr(c.detail)));
        }
        grid = grid.child(line)
    }
    scroll("web-tools")
        .py(16.)
        .child(flex())
        .child(row().w_full().center().child(grid))
        .child(flex())
}

fn tile(t: Theme, key: String, name: &str, url: &str, side: f32, favorite: bool) -> El {
    let host = url::Url::parse(url)
        .ok()
        .and_then(|parsed| parsed.host_str().map(str::to_owned));
    let title = if name.trim().is_empty() {
        host.as_deref().unwrap_or(url)
    } else {
        name
    };
    let icon = match host.as_deref() {
        Some("github.com") => glyph("github", 24., t.ink),
        Some("claude.ai") => symbols::agent("claudeAgent", t),
        _ => glyph("globe", 21., t.muted),
    };
    let node = col()
        .key(key)
        .w(side)
        .h(92.)
        .px(8.)
        .center()
        .gap(12.)
        .radius(shape::CARD)
        .continuous_corners()
        .hover(t.hover)
        .child(
            row()
                .size(36., 36.)
                .radius(9.)
                .continuous_corners()
                .center()
                .fill(t.control)
                .child(icon),
        )
        .child(
            label(title, 12., 450., t.ink)
                .max_w((side - 16.).max(0.))
                .truncate(),
        );
    let button = click(node, title, Web(B::Visit(url.into()))).help(url);
    if !favorite {
        return button;
    }
    let url = url.to_owned();
    button.on_secondary_press(move |_: &mut State, p, tx| {
        let link = url.clone();
        tx.popup_menu(
            PopupMenu::new().item(PopupItem::new("remove", tr("Remove Bookmark"))),
            p,
            move |s: &mut State, pick, tx| {
                if pick == Some("remove") {
                    s.act(Web(B::RemoveBookmark(link.clone())), tx)
                }
            },
        )
    })
}

pub(super) fn web(m: &Model, t: Theme, tab: &Tab, width: f32) -> El {
    let available = (width - 48.).clamp(0., 680.);
    let columns = (((available + 8.) / 128.).floor() as usize).max(1);
    let side = (available + 8.) / columns as f32 - 8.;
    let folded = columns * 2;
    let all = tab.show_all_favorites;
    let marks = &m.prefs.bookmarks;
    let favorites: Vec<_> = marks
        .iter()
        .take(if all { marks.len() } else { folded })
        .map(|url| {
            (
                url.as_str(),
                m.prefs.bookmark_titles.get(url).map_or("", String::as_str),
            )
        })
        .collect();
    let recent: Vec<_> = m
        .tabs()
        .into_iter()
        .flat_map(|tabs| &tabs.visits)
        .filter(|(url, _)| !marks.contains(url))
        .take(folded)
        .map(|(url, title)| (url.as_str(), title.as_str()))
        .collect();
    let mut body = col().w(available).gap(28.);
    if favorites.is_empty() && recent.is_empty() {
        body = body.child(
            col()
                .w_full()
                .pt(24.)
                .center()
                .gap(5.)
                .child(label(tr("No favorites or history yet"), 13., 600., t.muted))
                .child(
                    label(
                        tr("Pages you bookmark or visit in this session appear here."),
                        12.,
                        410.,
                        t.muted,
                    )
                    .w_full()
                    .wrap(),
                ),
        );
    }
    let links = [
        ("https://github.com/", "GitHub"),
        ("https://claude.ai/", "Claude"),
        ("https://claude.ai/artifacts", "Claude Artifacts"),
    ];
    let shortcuts: Vec<_> = links
        .into_iter()
        .filter(|(url, _)| !marks.iter().any(|u| u == url) && !recent.iter().any(|(u, _)| u == url))
        .collect();
    for (key, title, items) in [
        ("favorite", tr("Favorites"), favorites),
        ("history", tr("History"), recent),
        ("quick", tr("Quick Links"), shortcuts),
    ] {
        if items.is_empty() {
            continue;
        }
        let mut header = row()
            .w_full()
            .center_y()
            .child(label(title, 13., 560., t.ink));
        if key == "favorite" && marks.len() > folded {
            let title = if all { tr("Show Less") } else { tr("Show More") };
            header = header.child(flex()).child(
                click(
                    label(title, 12., 450., t.accent),
                    title,
                    Web(B::ToggleFavorites),
                )
                .key("toggle-all-bookmarks"),
            );
        }
        let mut grid = col().w_full().gap(8.).child(header.pb(4.));
        for (i, group) in items.chunks(columns).enumerate() {
            let mut line = row().w_full().gap(8.);
            for (j, (url, name)) in group.iter().enumerate() {
                line = line.child(tile(
                    t,
                    format!("web-{key}-{}", i * columns + j),
                    name,
                    url,
                    side,
                    key == "favorite",
                ));
            }
            grid = grid.child(line);
        }
        body = body.child(grid);
    }
    scroll("web-start")
        .py(24.)
        .child(row().w_full().center().child(body))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn choosing_a_tool_consumes_only_the_blank_tab() {
        for (width, height, scale) in [(760., 480., 1.), (1000., 680., 2.)] {
            for choice in CHOICES {
                let mut rt =
                    app().headless_runtime((width, height), rune::Env::new(scale == 1., scale));
                rt.update(|s, _| preview::web_chooser(s));
                rt.frame(0.);
                rt.frame(0.2);
                let id = rt.state.model.web().unwrap().id;
                let key = format!("start-tool-{}", choice.id);
                assert!(rt.find(&key).is_some(), "{key} at {width}");
                rt.click(&key);
                rt.frame(0.2);
                let m = &rt.state.model;
                let tabs = m.tabs().unwrap();
                match choice.tool {
                    Tool::Page | Tool::Chat | Tool::Terminal => {
                        assert_eq!(tabs.list.len(), 1);
                        let tab = m.web().unwrap();
                        assert_eq!(tab.id, id);
                        assert!(!tab.chooser());
                        assert_eq!(tab.shell, choice.tool == Tool::Terminal);
                        assert_eq!(tab.chat.is_some(), choice.tool == Tool::Chat);
                        if choice.tool == Tool::Page {
                            assert!(rt.find("web-address").is_some());
                        }
                    }
                    Tool::Diff | Tool::Files => {
                        assert_eq!(tabs.list.is_empty(), choice.tool == Tool::Diff);
                        assert_eq!(
                            m.active_panel(),
                            if choice.tool == Tool::Files {
                                Panel::Files
                            } else {
                                Panel::Changes
                            }
                        );
                    }
                    Tool::Simulator => {
                        assert!(tabs.list.is_empty());
                        assert!(rt.state.viewer.is_some());
                    }
                }
                assert!(rt.native_views().is_empty());
            }
        }
    }

    #[test]
    fn favorites_fold_remove_and_open_at_both_sizes() {
        for (width, height, folded) in [(760., 480., 6), (1000., 680., 4)] {
            let mut rt = app().headless_runtime((width, height), rune::Env::new(false, 1.));
            rt.update(|s, _| preview::web_favorites(s));
            rt.frame(0.);
            rt.frame(0.2);
            let id = rt.state.model.web().unwrap().id;
            let next = format!("web-favorite-{folded}");
            assert!(rt.find(&next).is_none());
            assert!(rt.find("web-history-1").is_some());
            assert!(rt.find("web-history-2").is_none());
            rt.click("toggle-all-bookmarks");
            rt.frame(0.2);
            assert!(rt.state.model.web().unwrap().show_all_favorites);
            assert!(rt.find(&next).is_some());
            let (x, y) = rt.find("web-favorite-0").unwrap();
            rt.secondary_down(x, y);
            rt.secondary_up(x, y);
            rt.frame(0.);
            rt.resolve_popup(Some("remove")).unwrap();
            rt.frame(0.2);
            assert_eq!(rt.state.model.prefs.bookmarks.len(), 11);
            assert_eq!(rt.state.model.prefs.bookmark_titles.len(), 11);
            rt.click("web-favorite-0");
            rt.frame(0.2);
            let tab = rt.state.model.web().unwrap();
            assert_eq!(id, tab.id);
            assert_eq!(tab.url, "https://example.org/project/2");
            assert!(rt.native_views().is_empty());
        }
    }

    #[test]
    fn menu_ignores_a_stale_selection_and_keeps_the_existing_page() {
        let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
        rt.update(|s, _| preview::web_tabs(s));
        rt.frame(0.);
        rt.click("new-tab");
        rt.frame(0.);
        rt.update(|s, tx| s.act(Web(B::Select(1)), tx));
        rt.resolve_popup(Some("terminal")).unwrap();
        rt.frame(0.2);
        assert_eq!(rt.state.model.web().unwrap().url, "https://github.com/");
        assert!(rt.state.web_views.shells.is_empty());
        rt.click("new-tab");
        rt.frame(0.);
        rt.resolve_popup(Some("page")).unwrap();
        rt.frame(0.2);
        let tabs = rt.state.model.tabs().unwrap();
        assert_eq!(tabs.list.len(), 4);
        assert_eq!(tabs.list[0].url, "https://github.com/");
        assert!(rt.state.model.web().unwrap().url.is_empty());
    }
}
