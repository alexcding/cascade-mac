//! Keep the session card entirely in the margin beside the centered conversation.
use super::*;
use rune::{PopupItem, PopupMenu};

pub(in crate::ui) fn title(m: &crate::Model, t: Theme) -> El {
    let Some(task) = m.task() else {
        return label(m.title(), 15., 610., t.ink)
            .truncate()
            .min_w(0.)
            .grow(1.);
    };
    let mut title = row()
        .center_y()
        .gap(6.)
        .px(6.)
        .h(30.)
        .radius(9.)
        .min_w(0.)
        .shrink();
    if let Some(project) = m.task_project() {
        title = title
            .child(
                label(&project.name, 13., 450., t.muted)
                    .max_w(120.)
                    .min_w(0.)
                    .truncate()
                    .shrink(),
            )
            .child(label("/", 14., 450., t.muted));
    }
    let name = task.label();
    title = title
        .child(label(&name, 15., 610., t.ink).truncate().min_w(0.).shrink())
        .child(glyph("down", 12., t.muted));
    let title = t.popup("session-title", &name, title, |m, tx| {
        let Some(task) = m.task() else { return };
        let Some(pin) = sidebar::Pin::row(&m.page) else {
            return;
        };
        let page = m.page.clone();
        let waiting = m.naming(&task.id);
        let mut menu = PopupMenu::new();
        if let Some(project) = m.task_project() {
            if let Some(label) = git_client::editor_label(&project.ide) {
                menu = menu.item(PopupItem::new("editor", label));
            }
            if project.ide == "xcode" {
                menu = menu.item(PopupItem::new("build", tr("Scheme and Run Destination…")));
            }
            if !project.ide.is_empty() {
                menu = menu.separator()
            }
        }
        menu = menu
            .item(sidebar_list::pin_item(m, &pin))
            .item(PopupItem::new("rename", tr("Rename…")))
            .item(
                PopupItem::new("auto", if waiting { tr("Naming…") } else { tr("Auto Rename") })
                    .enabled(!waiting),
            );
        tx.popup_menu(menu, "session-title", move |s: &mut State, pick, tx| {
            if s.model.page != page {
                return;
            }
            match pick {
                Some("editor") => s.act(OpenEditor, tx),
                Some("build") => s.act(Product(product::Control::Open), tx),
                Some("pin") => s.act(TogglePin(pin), tx),
                Some("rename") => s.act(Rename(page), tx),
                Some("auto") => {
                    if let Page::Task(id) = page {
                        s.act(SuggestName(id, true), tx)
                    }
                }
                _ => {}
            }
        })
    });
    let mut bar = row().grow(1.).min_w(0.).gap(6.).center_y().child(title);
    if let Some((failed, words)) = m.warmup() {
        let ink = if failed { t.warn } else { t.muted };
        bar = bar.child(
            row()
                .key("ide-warmup")
                .min_w(0.)
                .max_w(280.)
                .gap(4.)
                .center_y()
                .role("status")
                .child(glyph(if failed { "warning" } else { "refresh" }, 12., ink))
                .child(label(&words, 11.5, 430., ink).truncate().min_w(0.).shrink()),
        );
    }
    bar
}

fn action(
    t: Theme,
    key: &str,
    symbol: &str,
    title: &str,
    detail: Option<String>,
    action: Action,
) -> El {
    let mut line = row()
        .center_y()
        .w_full()
        .h(28.)
        .px(8.)
        .gap(8.)
        .radius(12.)
        .hover(t.hover)
        .child(
            el().size(18., 18.)
                .center()
                .child(glyph(symbol, 14., t.muted)),
        )
        .child(label(title, 13., 430., t.ink).min_w(0.).grow(1.).truncate());
    if let Some(number) = detail {
        line = line.child(label(number, 13., 430., t.muted))
    }
    click(line, title, action)
        .key(format!("session-quick-{key}"))
        .help(title)
}

pub(super) fn card(s: &State, t: Theme, width: f32) -> Option<El> {
    const WIDTH: f32 = 204.;
    const TRAILING: f32 = 18.;
    if (width - 810.) * 0.5 < WIDTH + TRAILING + 8. {
        return None;
    }
    let m = &s.model;
    let task = m.task()?;
    let project = m.task_project()?;
    let mut card = col()
        .key("session-quick-menu")
        .absolute(width - WIDTH - TRAILING, 12.)
        .w(WIDTH)
        .padding(6.)
        .radius(18.)
        .continuous_corners()
        .fill(t.control)
        .border(0.6, t.rule);
    if let Some(name) = git_client::editor_label(&project.ide) {
        card = card.child(
            action(t, "editor", "folder-open", &name, None, OpenEditor).disabled(
                task.worktree.is_empty()
                    || m.requests
                        .pending
                        .contains_key(&Read::EditorTarget(task.id.clone())),
            ),
        );
        if project.ide == "xcode" {
            let local = s.product.root == task.worktree;
            if s.product.active() && local {
                card = card.child(action(
                    t,
                    "stop",
                    "stop",
                    tr("Stop"),
                    None,
                    Product(product::Control::Stop),
                ));
            } else {
                let scheme = [
                    if local { s.product.scheme.as_str() } else { "" },
                    &task.run_scheme,
                    &project.run_scheme,
                    tr("Scheme"),
                ]
                .into_iter()
                .find(|s| !s.is_empty())
                .unwrap();
                card = card.child(
                    action(
                        t,
                        "run",
                        "play",
                        &trf("Run %@", &[&scheme]),
                        None,
                        Product(product::Control::Open),
                    )
                    .disabled(s.product.active() || task.worktree.is_empty()),
                );
            }
        }
        card = card.child(
            col()
                .w_full()
                .px(8.)
                .py(5.)
                .child(el().w_full().h(0.5).fill(t.rule)),
        )
    }
    card = card.child(
        action(
            t,
            "changes",
            "difference-modified",
            tr("Changes"),
            None,
            Open(Panel::Changes),
        )
        .disabled(!m.connected || task.worktree.is_empty()),
    );
    if let Ok(url) = url::Url::parse(&task.url)
        && matches!(url.scheme(), "https" | "http")
        && let Some(n) = url
            .path()
            .rsplit_once("/pull/")
            .and_then(|(_, rest)| rest.split('/').next()?.parse::<u64>().ok())
    {
        card = card.child(action(
            t,
            "pull-request",
            "pull-request",
            tr("Pull Request"),
            Some(format!("#{n}")),
            Web(browser::Command::Link(task.url.clone())),
        ))
    }
    Some(card)
}
