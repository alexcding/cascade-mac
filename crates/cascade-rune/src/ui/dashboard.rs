//! Dashboard tabs share the project filter and the backend's snapshots.
use super::*;

pub(super) fn project(m: &Model) -> Option<&Project> {
    let id = if let Page::Board(id) = &m.page {
        id
    } else {
        &m.dashboard_project
    };
    m.library.projects.iter().find(|p| p.info.id == *id)
}
fn choose(m: &Model, tx: &mut Tx) {
    use rune::{PopupItem, PopupMenu};
    let selected = project(m).map(|p| &p.info.id);
    let menu = PopupMenu::new()
        .item(PopupItem::new("all", tr("All Projects")).checked(selected.is_none()))
        .separator()
        .items(m.library.projects.iter().map(|p| {
            PopupItem::new(&p.info.id, &p.info.name).checked(Some(&p.info.id) == selected)
        }));
    tx.popup_menu(menu, "dashboard-project", |s: &mut State, pick, tx| {
        if let Some(id) = pick {
            s.act(
                Action::DashboardProject(if id == "all" {
                    String::new()
                } else {
                    id.to_owned()
                }),
                tx,
            )
        }
    })
}
pub(super) fn tabs(m: &Model, t: Theme, width: f32) -> El {
    let selected = project(m);
    let mut choices = vec![
        (
            "nav-Dashboard-tab",
            tr("Overview"),
            Action::Select(Page::Dashboard),
        ),
        ("nav-Tickets", tr("Tickets"), Action::Select(Page::Tickets)),
    ];
    let board = selected
        .into_iter()
        .chain(&m.library.projects)
        .find(|p| p.info.board_enabled && p.has_jira());
    let key;
    if let Some(p) = board {
        let page = Page::Board(p.info.id.clone());
        key = format!("nav-{page:?}");
        choices.push((&key, tr("Board"), Action::Select(page)))
    }
    let tab = match m.page {
        Page::Tickets => 1,
        Page::Board(_) => 2,
        _ => 0,
    };
    let title = selected.map_or(tr("All Projects"), |p| p.info.name.as_str());
    let filter = t
        .popup(
            "dashboard-project",
            title,
            row()
                .h(30.)
                .px(6.)
                .radius(shape::capsule(30.))
                .center_y()
                .gap(6.)
                .max_w((width - 310. - longer(&choices.iter().map(|c| (c.1, 7)).collect::<Vec<_>>())).max(56.))
                .child(label(title, 13., 450., t.ink).min_w(0.).shrink().truncate())
                .child(glyph("down", 12., t.muted)),
            choose,
        )
        .min_w(0.)
        .shrink()
        .disabled(m.library.projects.is_empty());
    row()
        .w_full()
        .h(44.)
        .pb(8.)
        .center_y()
        .child(t.segments("dashboard-tabs", tab, &choices))
        .child(flex())
        .child(filter)
}

pub(super) fn includes(m: &Model, ticket: &Value) -> bool {
    if let Some(p) = project(m) {
        p.owns_ticket(ticket)
    } else {
        m.library.projects.iter().any(|p| p.owns_ticket(ticket))
    }
}

pub(crate) fn warnings(m: &Model) -> Vec<String> {
    let selected = project(m);
    let mut messages = vec![];
    if m.github_down {
        messages.push(tr("GitHub is not answering. Showing saved pull requests.").into())
    }
    for p in &m.library.projects {
        if selected.is_some_and(|a| a.info.id != p.info.id) {
            continue;
        }
        let name = &p.info.name;
        if let Some(e) = p.sync_error.as_deref().filter(|s| !s.is_empty()) {
            messages.push(format!("{name}: {e}"));
        }
        for error in p
            .prs
            .iter()
            .filter_map(|pr| pr["error"].as_str())
            .filter(|s| !s.is_empty())
        {
            messages.push(format!("{name}: {error}"));
        }
        if p.last_synced.is_none() && p.sync_error.is_none() && !p.info.repo.is_empty() {
            messages.push(trf("%@: waiting for the first sync.", &[&name]));
        }
    }
    messages
}

pub(super) fn totals(m: &Model, t: Theme, width: f32) -> El {
    let selected = project(m);
    let mut mine = 0;
    let mut waiting = 0;
    let mut failing = 0;
    let mut seen = std::collections::HashSet::new();
    for p in &m.library.projects {
        if selected.is_some_and(|a| a.info.id != p.info.id) {
            continue;
        }
        for pr in &p.prs {
            if let Some(url) = pr["url"].as_str()
                && !seen.insert(url)
            {
                continue;
            }
            if pr["category"] == "mine" {
                mine += 1;
                failing += usize::from(pr["ci"]["conclusion"] == "failure")
            }
            waiting += usize::from(pages::assigned(pr));
        }
    }
    let mut cells = vec![
        (tr("Your open pull requests"), mine, Page::Pulls),
        (tr("Waiting on you"), waiting, Page::Pulls),
        (tr("Your failing checks"), failing, Page::Pulls),
    ];
    let mut answered = false;
    let mut assigned = 0;
    for feed in [Feed::Jira, Feed::Assigned] {
        if let Some(result) = m.tickets.results.get(&feed)
            && result["items"].is_array()
        {
            answered = true;
            assigned += list(&result["items"])
                .iter()
                .filter(|x| includes(m, x))
                .count()
        }
    }
    if answered {
        cells.push((tr("Tickets assigned"), assigned, Page::Tickets))
    }
    let columns = if width - 56. >= 900. { cells.len() } else { 2 };
    let quiet = !t.classic;
    let mut grid = col()
        .w_full()
        .key("dashboard-totals")
        .radius(shape::CARD)
        .continuous_corners()
        .clip_rounded(shape::CARD);
    if !quiet {
        grid = grid.fill(t.card_fill()).border(t.hairline(), t.rule);
    }
    for (i, group) in cells.chunks(columns).enumerate() {
        if i > 0 && !quiet {
            grid = grid.child(el().h(1.).w_full().fill(t.rule))
        }
        let mut line = row().w_full().h(if quiet { 72. } else { 83. }).gap(if quiet { 8. } else { 0. });
        for j in 0..columns {
            if j != 0 && !quiet {
                line = line.child(el().w(1.).h_full().fill(t.rule))
            }
            let mut cell = col().w(0.).grow(1.).h_full().px(if quiet { 12. } else { 20. }).pt(if quiet { 10. } else { 15. }).gap(if quiet { 4. } else { 7. });
            if quiet {
                cell = cell.radius(shape::ROW);
            }
            if let Some((title, n, page)) = group.get(j) {
                cell = click(
                    cell.hover(t.hover)
                        .child(label(tr(title), 12.5, 470., t.muted).truncate())
                        .child(label(n.to_string(), 26., 640., t.ink)),
                    tr(title),
                    if *page == Page::Pulls {
                        Action::ShowPulls(if *title == tr("Waiting on you") {
                            pulls::Tab::Assigned
                        } else {
                            pulls::Tab::Created
                        })
                    } else {
                        Action::Select(page.clone())
                    },
                )
            }
            line = line.child(cell)
        }
        grid = grid.child(line)
    }
    grid
}

use crate::sidebar::Status;

fn stage(status: Status, review: bool) -> usize {
    match status {
        Status::Waiting => 0,
        Status::Working => 1,
        Status::Idle | Status::Done if review => 2,
        Status::Idle | Status::Done => 3,
    }
}

/// How much wider these words stand than the English ones the layout was measured with.
pub(super) fn longer(words: &[(&str, usize)]) -> f32 {
    let width = |s: &str| s.chars().map(|c| if c as u32 > 0x2e80 { 2 } else { 1 }).sum::<usize>();
    words.iter().map(|(s, n)| width(s).saturating_sub(*n)).sum::<usize>() as f32 * 7.5
}
fn session_columns(t: Theme, wide: bool, chat: bool, cells: [El; 5]) -> El {
    let mut line = row()
        .w_full()
        .center_y()
        .px(14.)
        .gap(if wide { 14. } else { 8. })
        .border_sides([0., 0., 0.5, 0.], if t.classic { t.rule } else { t.ink.alpha(0.06) });
    for (index, cell) in cells.into_iter().enumerate() {
        if (chat || !wide) && (index == 2 || index == 3) {
            continue;
        }
        let cell = match index {
            0 => cell.w(84.),
            3 => cell.w(150.),
            4 => cell.w(if wide { 92. } else { 66. }),
            _ => cell.w(0.).grow(1.).min_w(0.),
        };
        line = line.child(cell);
    }
    line
}

fn pair(t: Theme, title: &str, detail: &str) -> El {
    let top = if title.is_empty() { "—" } else { title };
    col()
        .gap(1.)
        .child(label(top, 13., 500., t.ink).w_full().truncate())
        .children(
            (!detail.is_empty()).then(|| label(detail, 11., 410., t.muted).w_full().truncate()),
        )
}

pub(super) fn sessions(m: &Model, t: Theme, width: f32) -> El {
    let mut heading = row()
        .w_full()
        .h(28.)
        .gap(2.)
        .center_y()
        .child(label(tr("Sessions"), 14., 560., t.ink))
        .child(flex());
    for (board, title, key) in [
        (false, tr("List"), "sessions-list"),
        (true, tr("Board"), "sessions-board"),
    ] {
        let selected = board == m.session_board;
        heading = heading.child(
            click(
                row()
                    .h(28.)
                    .px(12.)
                    .center()
                    .radius(shape::capsule(28.))
                    .hover(t.hover)
                    .fill(if selected { t.hover } else { t.ink.alpha(0.) })
                    .child(label(
                        title,
                        13.,
                        460.,
                        if selected { t.ink } else { t.muted },
                    )),
                title,
                Action::SessionBoard(board),
            )
            .key(key)
            .a11y_selected(selected),
        )
    }
    let mut body = col().w_full().pt(12.).gap(16.).child(heading);
    let mut stages: [Vec<El>; 4] = Default::default();
    let selected = project(m);
    let wide = width - 56. >= 590.;
    let now = sidebar::now();
    let chats: Vec<_> = m.library.visible_chats().collect();
    for p in &m.library.projects {
        if selected.is_some_and(|x| x.info.id != p.info.id) {
            continue;
        }
        let mut rows = col().w_full();
        if t.classic {
            rows = rows
                .radius(shape::CARD)
                .continuous_corners()
                .border(t.hairline(), t.rule)
                .fill(t.card_fill())
                .clip_rounded(shape::CARD);
        }
        let mut count = 0;
        let mut active = 0;
        let mut first_chat = true;
        let tasks = m
            .library
            .tasks
            .iter()
            .filter(|x| x.project_id == p.info.id)
            .map(|task| {
                (
                    Page::Task(task.id.clone()),
                    task.label(),
                    task.branch.as_str(),
                    task.cli.as_str(),
                    Status::Idle,
                )
            });
        let conversations = chats
            .iter()
            .filter(|c| c["projectId"] == p.info.id)
            .map(|c| {
                (
                    Page::Chat(field(c, "id").into()),
                    chat_title(c),
                    tr("Chat"),
                    field(c, "provider"),
                    sidebar::chat_status(c),
                )
            });
        for (page, name, detail, agent, fallback) in tasks.chain(conversations) {
            let chat = matches!(page, Page::Chat(_));
            let activity = m.library.activity.get(&page);
            let status = activity.map_or(fallback, |a| a.status);
            let review = (!chat && !detail.is_empty())
                .then(|| p.prs.iter().find(|pr| pr["headRefName"] == detail))
                .flatten();
            let lane = stage(status, review.is_some());
            let (title, ink) = match status {
                Status::Waiting => (tr("Needs you"), t.waiting),
                Status::Working => (tr("Working"), t.accent),
                Status::Done => (tr("Finished"), t.done),
                Status::Idle if review.is_some() => (tr("In review"), t.accent),
                Status::Idle => (tr("Idle"), t.muted),
            };
            let key = format!("session-{page:?}");
            let row_view = if m.session_board {
                row()
                    .w_full()
                    .h(46.)
                    .px(10.)
                    .gap(8.)
                    .center_y()
                    .child(glyph(if chat { "bubble-text" } else { "branch" }, 15., ink))
                    .child(pair(t, &name, &p.info.name).grow(1.).min_w(0.))
            } else {
                if !chat && count == 0 {
                    let headings = [tr("Status"), tr("Session"), tr("Doing Now"), tr("Pull Request"), tr("Agent")]
                        .map(|s| if t.classic { tr(s).to_uppercase() } else { tr(s).to_owned() })
                        .map(|s| if t.classic { label(s, 10.5, 600., t.muted) } else { label(s, 12., 450., t.muted) }.truncate());
                    rows = rows.child(
                        session_columns(t, wide, false, headings)
                            .h(37.)
                            .key(format!("session-columns-{}", p.info.id)),
                    );
                }
                if chat && first_chat {
                    rows = rows.child(
                        row()
                            .w_full()
                            .h(32.)
                            .center_y()
                            .px(14.)
                            .child(if t.classic {
                                label(tr("CHATS"), 10.5, 600., t.muted)
                            } else {
                                label(tr("Chats"), 12., 450., t.muted)
                            }),
                    );
                    first_chat = false;
                }
                let badge = if t.classic {
                    row().child(
                        label(title, 11., 530., ink)
                            .px(8.)
                            .py(3.)
                            .radius(10.)
                            .fill(ink.alpha(0.12)),
                    )
                } else {
                    row()
                        .gap(6.)
                        .center_y()
                        .child(el().size(6., 6.).radius(3.).fill(ink))
                        .child(label(title, 12., 450., if status == Status::Idle && review.is_none() { t.muted } else { t.ink }).truncate())
                };
                let message = activity.map_or("", |a| a.preview(!chat));
                let age = activity.map_or_else(String::new, |a| sidebar::age(a.last, now));
                let pull = review
                    .and_then(|pr| {
                        pr["number"]
                            .as_u64()
                            .map(|n| format!("#{n}  {}", field(pr, "title")))
                    })
                    .unwrap_or_default();
                let detail = if !wide && !message.is_empty() {
                    message
                } else {
                    detail
                };
                session_columns(
                    t,
                    wide,
                    chat,
                    [
                        badge,
                        pair(t, &name, detail),
                        pair(t, message, &age),
                        label(
                            if pull.is_empty() { "—" } else { &pull },
                            12.,
                            460.,
                            t.muted,
                        )
                        .truncate(),
                        label(
                            if agent.is_empty() { "—" } else { agent },
                            12.,
                            460.,
                            t.muted,
                        )
                        .truncate(),
                    ],
                )
                .h(46.)
            };
            count += 1;
            active += usize::from(lane < 2);
            let item = click(row_view.hover(t.hover), &name, Action::Select(page)).key(key);
            if m.session_board {
                stages[lane].push(item);
            } else {
                rows = rows.child(item);
            }
        }
        let any = count > 0;
        let mut summary = if active > 0 {
            trf("%@ active · ", &[&active])
        } else {
            String::new()
        };
        if any {
            summary.push_str(&if count == 1 {
                tr("1 session").into()
            } else {
                trf("%@ sessions", &[&count])
            });
        }
        if !m.session_board {
            if !any {
                rows = rows.child(row().w_full().h(63.).center().child(label(
                    tr("No sessions yet"),
                    12.,
                    430.,
                    t.muted,
                )))
            }
            body = body.child(
                col()
                    .key(format!("session-project-{}", p.info.id))
                    .w_full()
                    .gap(8.)
                    .child(
                        row()
                            .w_full()
                            .gap(8.)
                            .center_y()
                            .px(3.)
                            .min_h(17.)
                            .child(symbols::project(&p.info.icon, t.muted))
                            .child(
                                click(
                                    label(&p.info.name, 13., 560., t.ink).min_w(0.).truncate(),
                                    &p.info.name,
                                    Action::EditProject(p.info.id.clone()),
                                )
                                .key(format!("session-edit-{}", p.info.id)),
                            )
                            .child(label(summary, 12., 440., t.muted).truncate()),
                    )
                    .child(rows),
            )
        }
    }
    if m.session_board {
        if stages.iter().all(Vec::is_empty) {
            return body.child(row().w_full().h(63.).center().child(label(
                tr("No sessions yet"),
                12.,
                430.,
                t.muted,
            )));
        }
        let columns = if width - 56. >= 900. { 4 } else { 2 };
        let mut line = row().w_full().gap(16.);
        for (i, items) in stages.into_iter().enumerate() {
            let mut lane = col().w(0.).grow(1.).min_w(0.).gap(6.).child(
                row()
                    .w_full()
                    .center_y()
                    .child(label(
                        [tr("Needs you"), tr("Working"), tr("In review"), tr("Idle")][i],
                        13.,
                        550.,
                        t.ink,
                    ))
                    .child(flex())
                    .child(label(items.len().to_string(), 12., 430., t.muted)),
            );
            if items.is_empty() {
                lane = lane.child(row().h(56.).w_full().center().child(label(
                    tr("No sessions"),
                    12.,
                    430.,
                    t.muted,
                )))
            }
            for item in items {
                lane = lane.child(item.radius(8.).continuous_corners().fill(t.hover))
            }
            line = line.child(lane.key(format!("session-lane-{i}")));
            if (i + 1) % columns == 0 {
                body = body.child(line.key(format!("session-row-{i}")));
                line = row().w_full().gap(16.)
            }
        }
    }
    body
}

#[test]
fn dashboard_warnings_follow_the_scope_and_keep_failed_sync_distinct() {
    let mut m = Model::new();
    m.library.projects = serde_json::from_value(json!([
        {"id":"p", "name":"Project", "repo":"example/repo","prs":[{"error":"checks unavailable"}],"syncError":"sign in"},
        {"id":"q", "name":"Other", "repo":"example/other","lastSynced":null}
    ])).unwrap();
    assert_eq!(
        warnings(&m),
        [
            "Project: sign in",
            "Project: checks unavailable",
            "Other: waiting for the first sync."
        ]
    );
    m.dashboard_project = "q".into();
    assert_eq!(warnings(&m), ["Other: waiting for the first sync."]);
    m.library.projects[1].last_synced = Some("now".into());
    assert!(warnings(&m).is_empty());
}
