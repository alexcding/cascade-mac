use super::*;
use crate::sidebar::{Heading, Pin, Sort, Status};
use rune::{PopupItem as Item, PopupMenu as Menu};

fn options(m: &Model, tx: &mut Tx) {
    let o = &m.prefs.sidebar;
    let group = Menu::new()
        .item(Item::new("group-projects", tr("Projects")).checked(!o.flat_projects))
        .item(Item::new("group-chats", tr("Chats")).checked(!o.flat_chats));
    let mut sort = Menu::new()
        .item(Item::new("session-heading", tr("Sessions")).enabled(false))
        .item(Item::new("sort-manual", tr("Manual Order")).checked(o.sort == Sort::Manual))
        .item(Item::new("sort-active", tr("Active First")).checked(o.sort == Sort::Active))
        .item(Item::new("sort-created", tr("Date Created")).checked(o.sort == Sort::Created));
    if !o.flat_projects {
        sort = sort
            .separator()
            .item(Item::new("project-heading", tr("Projects")).enabled(false))
            .item(Item::new("projects-manual", tr("Manual Order")).checked(!o.by_activity))
            .item(Item::new("projects-last", tr("Last Activity")).checked(o.by_activity))
    }
    let projects = Menu::new()
        .item(Item::new("all-projects", tr("All Projects")).checked(o.only.is_empty()))
        .separator()
        .items(m.library.projects.iter().map(|p| {
            Item::new(format!("project:{}", p.info.id), &p.info.name)
                .checked(o.only.contains(&p.info.id))
        }))
        .item(Item::new("project:chats", tr("Chats")).checked(o.only.contains("chats")));
    let agents = Menu::new()
        .item(Item::new("all-agents", tr("All Agents")).checked(o.agent.is_none()))
        .separator()
        .item(Item::new("codex", tr("Codex")).checked(o.agent == Some(Agent::Codex)))
        .item(Item::new("claude", tr("Claude Code")).checked(o.agent == Some(Agent::Claude)));
    let filter = Menu::new()
        .submenu(tr("Project"), projects)
        .submenu(tr("Agent"), agents)
        .item(Item::new("time-heading", tr("Last Activity")).enabled(false))
        .items(
            [
                (0, tr("Any Time")),
                (1, tr("Past Day")),
                (3, tr("Past 3 Days")),
                (7, tr("Past 7 Days")),
                (30, tr("Past 30 Days")),
            ]
            .into_iter()
            .map(|(d, label)| {
                Item::new(format!("days:{d}"), label).checked(o.days.unwrap_or_default() == d)
            }),
        )
        .separator()
        .item(Item::new("clear", tr("Clear Filters")).enabled(o.filtering()));
    let mut menu = Menu::new()
        .submenu(tr("Group By"), group)
        .submenu(tr("Sort By"), sort)
        .separator()
        .submenu(tr("Filter"), filter);
    if !o.flat_projects {
        menu = menu.item(Item::new("empty", tr("Hide Empty Projects")).checked(o.hide_empty))
    }
    menu = menu
        .separator()
        .item(Item::new("single", tr("Single Line")).checked(!o.two_lines))
        .item(Item::new("double", tr("Two Lines")).checked(o.two_lines));
    tx.popup_menu(menu, "sidebar-options", |s: &mut State, pick, tx| {
        if let Some(key) = pick {
            s.act(Action::SidebarOption(key.into()), tx)
        }
    })
}

fn reveal(path: &str, s: &mut State, tx: &mut Tx) {
    if let Err(e) = tx.reveal_path(path) {
        s.model.error = trf("Could not reveal the folder. %@", &[&format!("{:?}", e)])
    }
}
const REVEAL: &str = if cfg!(target_os = "macos") {
    "Reveal in Finder"
} else {
    "Show in Folder"
};
pub(super) fn pin_item(m: &Model, pin: &Pin) -> Item {
    Item::new(
        "pin",
        if m.prefs.sidebar.pinned.contains(pin) {
            tr("Unpin")
        } else {
            tr("Pin")
        },
    )
}
fn pin_only(node: El, pin: Pin) -> El {
    node.on_secondary_press(move |s: &mut State, p, tx| {
        let pin = pin.clone();
        tx.popup_menu(
            Menu::new().item(pin_item(&s.model, &pin)),
            p,
            move |s: &mut State, pick, tx| {
                if pick == Some("pin") {
                    s.act(Action::TogglePin(pin), tx)
                }
            },
        )
    })
}
fn project_menu(node: El, id: String) -> El {
    node.on_secondary_press(move |s: &mut State, p, tx| {
        let id = id.clone();
        let Some(project) = s.model.library.projects.iter().find(|p| p.info.id == id) else {
            return;
        };
        let pin = Pin::project(None, &id);
        let path = project.info.workspace.clone();
        let mut menu = Menu::new()
            .item(Item::new("edit", tr("Project Settings")))
            .item(Item::new("task", tr("New Task")));
        if std::path::Path::new(&path).is_absolute() {
            menu = menu.separator().item(Item::new("reveal", tr(REVEAL)))
        }
        menu = menu
            .separator()
            .item(pin_item(&s.model, &pin))
            .item(Item::new("delete", tr("Delete Project…")));
        tx.popup_menu(menu, p, move |s: &mut State, pick, tx| match pick {
            Some("pin") => s.act(Action::TogglePin(pin), tx),
            Some("delete") => s.act(Action::RemoveProject(id), tx),
            Some("edit") => s.act(Action::EditProject(id), tx),
            Some("task") => s.act(Action::NewTaskFor(id), tx),
            Some("reveal") => reveal(&path, s, tx),
            _ => {}
        })
    })
}
fn row_menu(node: El, page: Page) -> El {
    node.on_secondary_press(move |s: &mut State, p, tx| {
        let page = page.clone();
        let mut menu = Menu::new();
        let mut path = String::new();
        let mut alternative = None;
        if let Page::Task(id) = &page {
            let Some(task) = s.model.library.tasks.iter().find(|t| &t.id == id) else {
                return;
            };
            alternative = Agent::alternative(&task.cli);
            path = task.worktree.clone();
            if std::path::Path::new(&path).is_absolute() {
                if let Some(label) = git_client::label(&s.model.prefs.git_client) {
                    menu = menu.item(Item::new("git-client", label));
                }
                menu = menu.item(Item::new("reveal", tr(REVEAL))).separator();
                if !s.model.busy_agent(id)
                    && s.shells.get(&page).is_none_or(|sh| sh.ended.is_some())
                {
                    menu = menu.item(Item::new("attach", tr("Reattach")))
                }
            }
        }
        if let Page::RemoteTask(peer, id) = &page {
            let state = &s.model.macs[peer].status[id.as_str()];
            menu = if state["busy"] == true {
                menu.item(Item::new("stop-remote", tr("Stop Turn…")))
            } else if state["live"] == true {
                menu.item(Item::new("connect-remote", tr("Show Terminal")))
            } else {
                menu.item(Item::new("start-remote", tr("Start Agent…")))
            };
            if state["busy"] != true
                && state["waiting"] != true
                && let Some(to) = s
                    .model
                    .remote_task(peer, id)
                    .and_then(|task| Agent::alternative(&task.cli))
            {
                let key = if to == Agent::Claude {
                    "to-claude"
                } else {
                    "to-codex"
                };
                menu = menu.item(Item::new(
                    key,
                    format!("{}…", remote::Op::Handoff(to).title()),
                ));
            }
            menu = menu.item(Item::new("fork-remote", tr("Fork…"))).separator();
        }
        let Some(pin) = Pin::row(&page) else { return };
        menu = menu
            .item(pin_item(&s.model, &pin))
            .item(Item::new("rename", tr("Rename…")));
        if matches!(page, Page::RemoteTask(..)) {
            menu = menu.item(Item::new("remove-remote", tr("Remove…")))
        }
        if matches!(page, Page::Task(_)) {
            menu = menu.item(Item::new("remove", tr("Remove…")));
        }
        if let Some(to) = alternative {
            let title = if to == Agent::Claude {
                tr("Continue in Claude")
            } else {
                "Continue in Codex"
            };
            menu = menu
                .separator()
                .item(Item::new("fork", tr("Fork")))
                .item(Item::new("continue", title))
        }
        if matches!(page, Page::Chat(_)) {
            menu = menu.item(Item::new("delete", tr("Delete…")))
        }
        tx.popup_menu(menu, p, move |s: &mut State, pick, tx| match pick {
            Some("reveal") => reveal(&path, s, tx),
            Some("pin") => s.act(Action::TogglePin(pin), tx),
            Some("git-client") => {
                if let Page::Task(id) = page {
                    s.act(Action::OpenGitClient(id), tx)
                }
            }
            Some("fork") => {
                if let Page::Task(id) = page {
                    s.act(Action::Fork(id), tx)
                }
            }
            Some("remove") => {
                if let Page::Task(id) = page {
                    s.act(Action::RemoveTask(id), tx)
                }
            }
            Some("continue") => {
                if let (Page::Task(id), Some(to)) = (page, alternative) {
                    s.act(Action::Continue(id, to), tx)
                }
            }
            Some("connect-remote") => {
                s.act(Action::Select(page.clone()), tx);
                if s.model.page == page {
                    s.act(Action::Terminal(true), tx)
                }
            }
            Some(
                cmd @ ("start-remote" | "stop-remote" | "fork-remote" | "remove-remote"
                | "to-codex" | "to-claude"),
            ) => {
                if let Page::RemoteTask(peer, id) = page {
                    use remote::Op;
                    let op = match cmd {
                        "start-remote" => Op::Start,
                        "stop-remote" => Op::Interrupt,
                        "fork-remote" => Op::Fork,
                        "to-codex" => Op::Handoff(Agent::Codex),
                        "to-claude" => Op::Handoff(Agent::Claude),
                        _ => Op::Preview,
                    };
                    s.act(Action::Peer(peer, id, op), tx)
                }
            }
            Some("rename") => s.act(Action::Rename(page), tx),
            Some("delete") => {
                if let Page::Chat(id) = page {
                    s.act(Action::DeleteChat(id), tx)
                }
            }
            Some("attach") => {
                s.act(Action::Select(page.clone()), tx);
                if s.model.page == page && s.model.error.is_empty() && !s.model.requests.busy {
                    s.act(Action::Terminal(true), tx);
                    s.act(Action::StartShell, tx);
                }
            }
            _ => {}
        })
    })
}
fn accessory(t: Theme, symbol: &str, color: Color) -> El {
    row()
        .help(match symbol {
            "sliders" => tr("Sort and Filter"),
            "folder-2" => tr("New Project"),
            "gear" => tr("Project Settings"),
            _ => tr("New Task"),
        })
        .size(23., 23.)
        .center()
        .radius(6.)
        .hover(t.hover)
        .group_opacity(0., 1.)
        .child(glyph(symbol, 15., color))
}
fn header(t: Theme, m: &Model, id: &str, name: &str, icon: Option<El>, expandable: bool) -> El {
    let heading = icon.is_none();
    let ink = if heading { t.ink.alpha(0.46) } else { t.muted };
    let mut line = row()
        .key(format!("group-{id}"))
        .w_full()
        .h(28.)
        .px(7.)
        .center_y()
        .radius(shape::FIELD)
        .continuous_corners()
        .hover_group();
    if m.form.project_page() && m.form.project == id {
        line = line.fill(t.selected)
    } else if !heading {
        line = line.hover(t.hover)
    }
    let mut title = row().min_w(0.).grow(1.).h_full().pl(4.).center_y().gap(6.);
    if let Some(icon) = icon {
        title = title.child(icon)
    }
    title = title.child(
        label(
            name,
            if heading { 12. } else { 13. },
            if heading { 560. } else { 500. },
            ink,
        )
        .min_w(0.)
        .truncate(),
    );
    if expandable {
        let folded = m.prefs.sidebar.folded.contains(id);
        title = title.child(
            glyph("chevron-right", 12., ink)
                .rotate(if folded {
                    0.
                } else {
                    std::f32::consts::FRAC_PI_2
                })
                .rotate_motion(slide())
                .group_opacity(0., 1.),
        );
    }
    line = line.child(title);
    match id {
        "tasks" => {
            let tint = if m.prefs.sidebar.filtering() {
                t.accent
            } else {
                ink
            };
            line = line
                .child(t.popup(
                    "sidebar-options",
                    tr("Sort and Filter"),
                    accessory(t, "sliders", tint),
                    options,
                ))
                .child(
                    click(
                        accessory(t, "folder-2", ink),
                        tr("New Project"),
                        Action::Show(Sheet::Project),
                    )
                    .key("sidebar-new-project"),
                );
        }
        "chats" => {
            line = line.child(
                click(
                    accessory(t, "plus-medium", ink),
                    tr("New Chat"),
                    Action::Show(Sheet::Chat),
                )
                .key("sidebar-new-chat")
                .help(tr("New Chat")),
            )
        }
        id if id.starts_with("peer:") => {
            if let Some((peer, project)) = id[5..].split_once(":project:") {
                line = pin_only(line, Pin::project(Some(peer), project)).child(
                    click(
                        accessory(t, "plus-medium", ink),
                        tr("New Task on Paired Mac"),
                        Action::Peer(peer.into(), project.into(), remote::Op::Create),
                    )
                    .key(format!("new-{id}")),
                )
            } else if m.online(&id[5..]) {
                line = line.child(
                    click(
                        accessory(t, "folder-2", ink),
                        tr("New Project on Paired Mac"),
                        Action::Peer(id[5..].into(), String::new(), remote::Op::Project),
                    )
                    .key(format!("new-{id}")),
                )
            }
        }
        "orphans" | "pinned" => {}
        _ => {
            line = line
                .child(
                    click(
                        accessory(t, "gear", ink),
                        tr("Project Settings"),
                        Action::EditProject(id.into()),
                    )
                    .key(format!("edit-{id}")),
                )
                .child(
                    click(
                        accessory(t, "plus-medium", ink),
                        tr("New Task"),
                        Action::NewTaskFor(id.into()),
                    )
                    .key(format!("new-{id}")),
                );
            line = project_menu(line, id.into())
        }
    }
    if expandable {
        click(line, name, Action::Fold(id.into()))
    } else {
        line
    }
}
fn slide() -> rune::Curve {
    rune::Curve::tween(0.25, rune::Easing::EASE_IN_OUT)
}

// A single cached vector leaf lets Rune turn the arc without a polling
// timer or a per-frame rebuild. The track and status slot stay stationary.
pub(super) fn working(t: Theme, cli: &str) -> El {
    use std::sync::OnceLock;
    static ARC: OnceLock<rune::OwnedIcon> = OnceLock::new();
    let shape = ARC.get_or_init(|| rune::OwnedIcon::svg("session-working",
        r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 12 12"><path d="M6 .75A5.25 5.25 0 0 1 11.25 6" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" fill="none"/></svg>"#));
    let color = if cli == Agent::Codex.cli() {
        t.codex
    } else if cli == Agent::Claude.cli() {
        t.claude
    } else {
        t.muted
    };
    el().size(14., 14.).center().child(
        el().size(12., 12.)
            .radius(6.)
            .border(1.5, color.alpha(0.25))
            .child(
                rune::icon(shape.clone(), 12.)
                    .key("working-arc")
                    .color(color)
                    .looping(rune::LoopSpec::rotation(1.6)),
            ),
    )
}
fn entry(
    t: Theme,
    m: &Model,
    r: &sidebar::Entry,
    now: i64,
    indent: bool,
    hint: Option<&String>,
) -> El {
    let selected =
        m.page == r.page && !m.form.project_page() && !m.form.start() && m.form.parent.is_none();
    let two = m.prefs.sidebar.two_lines;
    let mut line = row()
        .key(format!("nav-{:?}", r.page))
        .transition(rune::Transition::offset(0., -12.).combined(rune::Transition::opacity()))
        .transition_motion(slide(), slide())
        .w_full()
        .center_y()
        .h(if two { 46. } else { 28. })
        .pl(if indent { 33. } else { 12. })
        .pr(12.)
        .gap(6.)
        .radius(shape::FIELD)
        .continuous_corners()
        .fill(if selected {
            t.selected
        } else {
            t.ink.alpha(0.)
        });
    if !selected {
        line = line.hover(t.hover)
    }
    if r.forked {
        line = line.child(glyph("git-fork", 12., t.muted))
    }
    let mut title = row().w_full().gap(6.).center_y().child(
        label(&r.title, 13.5, 410., t.ink)
            .help_when_truncated(&r.title)
            .min_w(0.)
            .truncate(),
    );
    if !r.subtitle.is_empty() {
        title = title.child(label(r.subtitle, 11.5, 420., t.muted).truncate())
    }
    let mut text = col().grow(1.).min_w(0.).gap(2.).child(title);
    let waiting = r.status == Status::Waiting;
    if two {
        let preview = match r.status {
            _ if !r.said.is_empty() => r.said,
            Status::Waiting => tr("Waiting for your answer"),
            Status::Working => tr("Thinking"),
            _ => tr("No messages yet"),
        };
        text = text.child(
            label(preview, 11.5, 410., if waiting { t.warn } else { t.muted })
                .w_full()
                .truncate(),
        )
    }
    line = line.child(text);
    let mut trail = col().gap(4.);
    if let Some(hint) = hint {
        trail = trail.child(label(hint, 11.5, 420., t.muted).key("shortcut-hint"));
    } else {
        let dot = match r.status {
            Status::Waiting => Some(t.waiting),
            Status::Working => {
                trail = trail.child(working(t, r.cli));
                None
            }
            Status::Done => Some(t.done),
            Status::Idle => None,
        };
        if let Some(color) = dot {
            trail = trail.child(el().size(7., 7.).radius(4.).fill(color))
        }
    }
    if (two || hint.is_none() && r.status == Status::Idle) && r.last != 0 {
        trail = trail.child(label(r.age(now), 11., 410., t.muted))
    }
    line = line.child(trail);
    let node = click(line, &r.title, Action::Select(r.page.clone())).a11y_selected(selected);
    if matches!(r.page, Page::RemoteChat(..)) {
        pin_only(node, Pin::row(&r.page).unwrap())
    } else {
        row_menu(node, r.page.clone())
    }
}
fn pinned(node: El, pin: &Pin, title: &str) -> El {
    let target = pin.clone();
    let to = target.clone();
    node.drag_payload(pin.clone())
        .drag_preview_label(title)
        .accepts_payload(move |_: &State, p| {
            p.downcast_ref::<Pin>()
                .is_some_and(|from| from != &target && from.peer == target.peer)
        })
        .on_payload_drop_as(move |s: &mut State, from: &Pin, _, tx| {
            s.act(Action::MovePin(from.clone(), to.clone()), tx)
        })
}
fn sortable(node: El, m: &Model, project: &str, session: Option<&str>, name: &str) -> El {
    use sidebar::Position;
    let at = Position {
        project: project.into(),
        session: session.map(str::to_owned),
    };
    let mut node = node;
    if if session.is_some() {
        m.prefs.sidebar.sort == Sort::Manual
    } else {
        !m.prefs.sidebar.by_activity
    } {
        node = node.drag_payload(at.clone()).drag_preview_label(name);
    }
    let target = at.clone();
    node.accepts_payload(move |s: &State, payload| {
        payload
            .downcast_ref::<Position>()
            .is_some_and(|from| s.model.prefs.sidebar.accepts(from, &target))
    })
    .on_payload_drop_as(move |s: &mut State, from: &Position, _, tx| {
        s.act(Action::Reorder(from.clone(), at.clone()), tx)
    })
}

pub(super) fn append(mut items: El, t: Theme, m: &Model) -> El {
    let now = sidebar::now();
    let hints = menu::session_hints(m);
    let groups = sidebar::listing(m, now);
    let split = groups.partition_point(|g| g.pin.is_some());
    for (key, title, section) in [
        ("pinned", tr("Pinned"), &groups[..split]),
        ("tasks", tr("Tasks"), &groups[split..]),
    ] {
        if key == "pinned" && section.is_empty() {
            continue;
        }
        items = items
            .child(el().h(8.))
            .child(header(t, m, key, title, None, true));
        if key == "pinned" && m.prefs.sidebar.folded.contains(key) {
            continue;
        }
        for group in section {
            let (id, name, icon) = match group.heading {
                Heading::Project(p) => (
                    p.info.id.as_str(),
                    p.info.name.as_str(),
                    Some(symbols::project(&p.info.icon, t.muted)),
                ),
                Heading::Chats => ("chats", tr("Chats"), Some(glyph("bubble-text", 16., t.muted))),
                Heading::Loose => ("", "", None),
                Heading::Orphans => ("orphans", tr("Sessions"), None),
            };
            let indent = icon.is_some();
            if !id.is_empty() {
                let mut heading = header(t, m, id, name, icon, !group.rows.is_empty());
                if let Some(pin) = &group.pin {
                    heading = pinned(heading, pin, name)
                } else if matches!(group.heading, Heading::Project(_)) {
                    heading = sortable(heading, m, id, None, name)
                }
                items = items.child(heading);
                if m.prefs.sidebar.folded.contains(id) {
                    continue;
                }
            }
            for r in &group.rows {
                let hint = if let Page::Task(id) = &r.page {
                    hints.get(id)
                } else {
                    None
                };
                let mut node = entry(t, m, r, now, indent, hint);
                if !indent && let Some(pin) = &group.pin {
                    node = pinned(node, pin, &r.title)
                } else if indent && let Page::Task(task) = &r.page {
                    node = sortable(node, m, id, Some(task), &r.title)
                }
                items = items.child(node)
            }
        }
    }
    for peer in list(&m.settings.peers)
        .iter()
        .filter(|p| p["reach"] == "online")
    {
        let id = field(peer, "id");
        let Some(mac) = m.macs.get(id) else { continue };
        let group_key = format!("peer:{id}");
        items = items.child(el().h(8.)).child(header(
            t,
            m,
            &group_key,
            field(peer, "name"),
            Some(glyph("display", 16., t.muted)),
            true,
        ));
        if m.prefs.sidebar.folded.contains(&group_key) {
            continue;
        }
        let groups = sidebar::peer_rows(m, id, &mac.library, now);
        if !mac.errors.is_empty() || groups.is_empty() {
            let message = if !mac.errors.is_empty() {
                tr("Could not load all sessions")
            } else if m
                .requests
                .pending
                .keys()
                .any(|r| matches!(r,Read::Peer(p,_) if p==id))
            {
                tr("Loading…")
            } else {
                tr("No sessions")
            };
            items = items.child(
                click(
                    row()
                        .w_full()
                        .h(26.)
                        .px(12.)
                        .center_y()
                        .gap(5.)
                        .child(label(message, 12., 410., t.muted).grow(1.).truncate())
                        .child(glyph("arrow-rotate-counter-clockwise", 12., t.muted)),
                    tr("Reload Mac"),
                    Action::ReloadPeer(id.into()),
                )
                .key(format!("retry-{id}")),
            )
        }
        for group in groups {
            let (key, title, icon) = match group.heading {
                Heading::Project(p) => (
                    format!("project:{}", p.info.id),
                    p.info.name.as_str(),
                    Some(symbols::project(&p.info.icon, t.muted)),
                ),
                Heading::Chats => (
                    "chats".into(),
                    tr("Chats"),
                    Some(glyph("bubble-text", 16., t.muted)),
                ),
                Heading::Orphans => ("sessions".into(), tr("Sessions"), None),
                Heading::Loose => (String::new(), "", None),
            };
            if !key.is_empty() {
                let key = format!("{group_key}:{key}");
                let mut heading = header(t, m, &key, title, icon, !group.rows.is_empty());
                if let Some(pin) = &group.pin {
                    heading = pinned(heading, pin, title)
                }
                items = items.child(heading);
                if m.prefs.sidebar.folded.contains(&key) {
                    continue;
                }
            }
            for row in group.rows {
                let mut node = entry(t, m, &row, now, true, None);
                if key.is_empty()
                    && let Some(pin) = &group.pin
                {
                    node = pinned(node, pin, &row.title)
                }
                items = items.child(node)
            }
        }
    }
    items
}
