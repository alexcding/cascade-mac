use super::*;
use crate::session::context::Links;
use crate::tickets::{
    self,
    Command::*,
    Row, STAGES,
    table::{self, COLUMNS, Table},
};
use Action::Ticket;
use rune::{PopupItem as Item, PopupMenu as Menu};

fn chip(t: Theme, name: &str) -> El {
    row()
        .h(29.)
        .gap(6.)
        .center_y()
        .radius(14.)
        .px(10.)
        .fill(t.hover)
        .child(label(name, 12., 480., t.ink).truncate())
        .child(glyph("down", 12., t.muted))
}
fn search(t: Theme, m: &Model) -> El {
    row()
        .grow(1.)
        .min_w(0.)
        .h(30.)
        .px(9.)
        .gap(6.)
        .radius(15.)
        .fill(t.hover)
        .center_y()
        .child(glyph("magnifying-glass", 14., t.muted))
        .child(
            text_input(&m.tickets.query, TextStyle::new(13., 420.))
                .key("ticket-search")
                .label(tr("Search tickets"))
                .on_key_preview(|s: &mut State, event, tx| {
                    if event.key == rune::Key::Escape {
                        s.act(Ticket(Search(false)), tx);
                        true
                    } else {
                        false
                    }
                })
                .single_line()
                .min_w(0.)
                .grow(1.)
                .placeholder(tr("Search tickets"), t.muted)
                .color(t.ink)
                .on_edit(|s: &mut State| &mut s.model.tickets.query),
        )
}
fn actions(node: El, v: &Value, id: &Row, board: bool) -> El {
    let id = id.clone();
    let name = field(v, "summary");
    let mut node = click(node, name, Ticket(Open(id.clone())))
        .key(format!("ticket-{}-{}", id.project, id.key));
    if board {
        node = node.drag_payload(id.clone()).drag_preview_label(name)
    }
    node.on_secondary_press(move |s: &mut State, p, tx| {
        let m = &s.model;
        let Some(v) = id.lookup(m) else { return };
        let url = id.url(m, v);
        let session = id.linked(m, v).is_some();
        let pull = id.pull(m);
        let mut menu = Menu::new().item(Item::new(
            "open",
            if session {
                tr("Open Session")
            } else {
                tr("New Session…")
            },
        ));
        if pull.is_some() {
            menu = menu.item(Item::new("pr", tr("Open Pull Request")))
        }
        if url.is_some() {
            menu = menu
                .item(Item::new("browser", tr("Open in Browser")))
                .item(Item::new("copy", tr("Copy Link")))
        }
        menu = menu.item(Item::new("key", tr("Copy Ticket Key")));
        if board && let Some(snapshot) = s.model.tickets.results.get(&Feed::Board) {
            let moves = Menu::new().items(
                tickets::statuses(snapshot)
                    .into_iter()
                    .map(|(_, n)| Item::new(format!("move-{n}"), n)),
            );
            let assign = Menu::new().item(Item::new("assign-", tr("Unassigned"))).items(
                tickets::people(snapshot)
                    .into_iter()
                    .map(|(i, n)| Item::new(format!("assign-{i}"), n)),
            );
            menu = menu
                .separator()
                .submenu(tr("Move To"), moves)
                .submenu(tr("Assign To"), assign)
        }
        let id = id.clone();
        tx.popup_menu(menu, p, move |s: &mut State, pick, tx| match pick {
            Some("open") => s.act(Ticket(Open(id)), tx),
            Some("key") => tx.copy(id.key),
            Some("copy") => {
                if let Some(u) = url {
                    tx.copy(u)
                }
            }
            Some("browser") => {
                if let Some(u) = url {
                    let _ = tx.open_url(&u);
                }
            }
            Some("pr") => {
                if let Some(p) = pull {
                    s.act(Action::Select(Page::Review(p)), tx)
                }
            }
            Some(k) if k.starts_with("move-") => s.act(Ticket(Move(id, k[5..].into())), tx),
            Some(k) if k.starts_with("assign-") => s.act(Ticket(Assign(id, k[7..].into())), tx),
            _ => {}
        })
    })
}
fn loading(m: &Model, board: bool) -> bool {
    m.requests.pending.keys().any(|k| {
        matches!(k, Read::Ticket(feed)
        if *feed == Feed::Site || board == (*feed == Feed::Board))
    })
}

fn refresh(m: &Model, t: Theme, board: bool) -> El {
    let busy = loading(m, board);
    let (key, title) = if board {
        ("refresh-board", tr("Refresh Board"))
    } else {
        ("refresh-tickets", tr("Refresh Tickets"))
    };
    click(
        row()
            .size(28., 28.)
            .center()
            .radius(7.)
            .border(t.hairline(), t.rule)
            .hover(t.hover)
            .press_scale(0.94)
            .child(glyph("refresh", 16., t.ink)),
        title,
        Action::Refresh,
    )
    .key(key)
    .help(if busy { tr("Refreshing…") } else { title })
    .disabled(busy)
    .opacity(if busy { 0.5 } else { 1. })
}

fn tag(t: Theme, key: &str, name: &str, count: usize, active: bool, action: Action) -> El {
    let title = format!("{name} {count}");
    click(
        row()
            .h(28.)
            .gap(5.)
            .center_y()
            .radius(14.)
            .px(10.)
            .fill(if active { t.hover } else { t.ink.alpha(0.) })
            .hover(t.selected)
            .press_scale(0.97)
            .child(label(
                name,
                12.5,
                if active { 560. } else { 440. },
                if active { t.ink } else { t.muted },
            ))
            .child(label(count.to_string(), 11.5, 460., t.muted)),
        &title,
        action,
    )
    .key(key)
    .a11y_selected(active)
}

fn stages(m: &Model, t: Theme, data: &Table) -> El {
    let mut bar = row().gap(4.).center_y().key("ticket-filters");
    for (i, &(key, name)) in STAGES.iter().enumerate() {
        let name = tr(name);
        let active = m.tickets.filter == key;
        if i < 3 || active {
            bar = bar.child(tag(
                t,
                &format!("ticket-filter-{}", if key.is_empty() { "all" } else { key }),
                name,
                data.counts[i],
                active,
                Ticket(Filter(key.into())),
            ))
        }
    }
    bar
}

fn columns(m: &Model) -> Menu {
    let visible = m.prefs.tickets.visible();
    Menu::new()
        .items(COLUMNS.iter().map(|c| {
            Item::new(c.key, c.label)
                .enabled(c.key != "summary")
                .checked(visible.iter().any(|v| v.key == c.key))
        }))
        .separator()
        .item(Item::new("reset", tr("Reset Columns")))
}
fn choose_column(s: &mut State, choice: Option<&str>, tx: &mut Tx) {
    if let Some(key) = choice
        && s.model.page == Page::Tickets
    {
        s.act(Ticket(Column(key.into())), tx)
    }
}
fn header_menu(s: &mut State, choice: Option<&str>, tx: &mut Tx) {
    if s.model.page != Page::Tickets {
        return;
    }
    match choice {
        Some("search") => s.act(Ticket(Search(!s.model.tickets.searching)), tx),
        Some(id) if id.starts_with("filter-") => s.act(Ticket(Filter(id[7..].into())), tx),
        _ => choose_column(s, choice, tx),
    }
}
fn controls(m: &Model, t: Theme, width: f32, data: &Table) -> El {
    let mut page = col().w_full().gap(6.);
    let mut bar = row()
        .w_full()
        .center_y()
        .gap(4.)
        .key("ticket-author")
        .child(tag(
            t,
            "ticket-mine",
            tr("Mine"),
            data.authors[0],
            !m.tickets.others,
            Ticket(Author(false)),
        ))
        .child(tag(
            t,
            "ticket-others",
            tr("Others"),
            data.authors[1],
            m.tickets.others,
            Ticket(Author(true)),
        ));
    let extra = !STAGES[..3].iter().any(|(k, _)| *k == m.tickets.filter);
    let wide = width >= if extra { 692. } else { 565. };
    if wide {
        bar = bar
            .child(row().px(8.).child(el().w(1.).h(15.).fill(t.rule)))
            .child(stages(m, t, data));
    }
    bar = bar.child(flex());
    if data.authors.iter().sum::<usize>() > 0 || m.tickets.searching || extra {
        bar = bar.child(
            t.popup(
                "ticket-options",
                tr("Ticket filters, columns and search"),
                row()
                    .size(28., 28.)
                    .center()
                    .radius(7.)
                    .child(glyph("sliders", 16., t.muted)),
                |m, tx| {
                    let menu = Menu::new()
                        .item(Item::new("search", tr("Search Tickets")).checked(m.tickets.searching))
                        .submenu("Columns", columns(m))
                        .submenu(
                            tr("Filter by Status"),
                            Menu::new().items(STAGES.iter().map(|(k, n)| {
                                Item::new(format!("filter-{k}"), tr(n)).checked(m.tickets.filter == *k)
                            })),
                        );
                    tx.popup_menu(menu, "ticket-options", header_menu)
                },
            )
            .help(tr("Ticket filters, columns and search")),
        );
    }
    page = page.child(bar.child(refresh(m, t, false)));
    if !wide {
        page = page.child(stages(m, t, data));
    }
    if m.tickets.searching {
        page = page.child(
            row().w_full().center_y().gap(6.).child(search(t, m)).child(
                t.icon("cross-small", tr("Close Search"), Ticket(Search(false)))
                    .key("ticket-search-close"),
            ),
        );
    }
    page
}

#[derive(Clone)]
struct MovingColumn(&'static str);
fn heading(m: &Model, t: Theme, c: table::Column, width: f32) -> El {
    let opt = &m.prefs.tickets;
    let k = c.key;
    let mut title = row()
        .h_full()
        .w_full()
        .px(8.)
        .center_y()
        .gap(4.)
        .hover(t.hover)
        .child(label(tr(c.label), 11.5, 540., t.muted).truncate().min_w(0.));
    if opt.sort == k {
        title = title.child(glyph(
            if opt.descending {
                "arrow-down"
            } else {
                "arrow-up"
            },
            11.,
            t.muted,
        ));
    }
    let sort = click(title, tr(c.label), Ticket(Sort(k.into())))
        .key(format!("ticket-heading-{k}"))
        .help(trf("Sort by %@. Drag to reorder or right-click to choose columns.", &[&tr(c.label)]))
        .drag_payload(MovingColumn(k))
        .drag_preview_label(tr(c.label))
        .accepts_payload(move |_: &State, p| {
            p.downcast_ref::<MovingColumn>()
                .is_some_and(|from| from.0 != k)
        })
        .on_payload_drop_as(move |s: &mut State, from: &MovingColumn, _, tx| {
            s.act(Ticket(MoveColumn(from.0.into(), k.into())), tx)
        })
        .on_secondary_press(|s: &mut State, at, tx| {
            tx.popup_menu(columns(&s.model), at, choose_column)
        });
    row().h_full().w(width).child(sort).child(
        row()
            .key(format!("ticket-resize-{k}"))
            .w(7.)
            .h_full()
            .absolute(width - 7., 0.)
            .center()
            .cursor(rune::Cursor::ResizeEw)
            .hit()
            .hover(t.hover)
            .child(el().w(1.).h(14.).fill(if t.classic { t.rule } else { t.ink.alpha(0.) }))
            .on_drag(move |s: &mut State, d, tx| {
                if d.phase == rune::Phase::Down {
                    d.data = width;
                }
                if d.phase != rune::Phase::Down {
                    let w = if d.escaped || d.cancelled {
                        d.data
                    } else {
                        d.data + d.dx
                    };
                    s.act(Ticket(ResizeColumn(k.into(), w.round() as u16)), tx)
                }
            }),
    )
}

fn cell(t: Theme, m: &Model, entry: &table::Entry, v: &Value, k: &str, w: f32) -> El {
    let mut area = row()
        .w(w)
        .h_full()
        .center_y()
        .px(8.)
        .gap(5.)
        .clip_rounded(0.);
    let text = entry.text(m, v, k);
    if k == "summary" {
        return area
            .child(
                label(&entry.id.key, 13.5, 420., t.accent)
                    .max_w(106.)
                    .truncate(),
            )
            .child(
                label(&text, 13.5, 435., t.ink)
                    .grow(1.)
                    .min_w(0.)
                    .truncate()
                    .help(&text),
            );
    }
    if k == "status" && !text.is_empty() {
        let color = match field(v, "stage") {
            "blocked" => t.danger,
            "inProgress" => t.accent,
            "pendingRelease" => t.good,
            _ => t.muted,
        };
        return area.child(
            row()
                .min_w(0.)
                .h(19.)
                .px(6.)
                .radius(5.)
                .center_y()
                .fill(color.alpha(0.12))
                .child(
                    label(&text, 11., 580., color)
                        .min_w(0.)
                        .truncate()
                        .help(&text),
                ),
        );
    }
    if k == "pr"
        && let Some(p) = &entry.pull
    {
        return area.child(
            click(
                label(&text, 11.5, 460., t.accent).truncate(),
                tr("Open Pull Request"),
                Action::Select(Page::Review(p.clone())),
            )
            .key(format!("ticket-pr-{}-{}", entry.id.project, entry.id.key)),
        );
    }
    if k == "session" && entry.session.is_some() {
        area = area.child(glyph("tool-terminal", 13., t.accent));
    }
    let urgent = k == "priority" && v["level"] == "urgent";
    if k == "priority" && !text.is_empty() {
        let (mark, color) = match field(v, "level") {
            "urgent" => ("board-priority-3", t.danger),
            "high" => ("board-priority-3", t.warn),
            "low" => ("board-priority-1", t.muted),
            _ => ("board-priority-2", t.muted),
        };
        area = area.child(glyph(mark, 13., color));
    }
    let title = if text.is_empty() { "—" } else { &text };
    area.child(
        label(
            title,
            12.,
            if urgent { 580. } else { 420. },
            if urgent { t.danger } else { t.muted },
        )
        .min_w(0.)
        .grow(1.)
        .truncate()
        .help(&text),
    )
}

pub(super) fn tickets(m: &Model, t: Theme, width: f32) -> El {
    let data = Table::read(m);
    let mut page = col()
        .w_full()
        .grow(1.)
        .min_h(0.)
        .gap(12.)
        .pt(6.)
        .child(controls(m, t, width, &data));
    for f in [Feed::Jira, Feed::Assigned, Feed::Others] {
        if let Some(v) = m.tickets.results.get(&f) {
            page = warnings(page, v, t)
        }
    }
    if data.rows.is_empty() {
        let words = if dashboard::project(m).is_some_and(|p| !p.tracks_tickets()) {
            tr("This project doesn’t track tickets. Add a Jira key or turn on GitHub issues in its Settings.")
        } else if loading(m, false) {
            tr("Loading tickets…")
        } else if !m.connected && m.tickets.results.is_empty() {
            tr("Not connected, so there are no tickets to show.")
        } else {
            tr("No tickets match.")
        };
        return page.child(note(t, words));
    }
    let columns = m.prefs.tickets.layout(width - 2.);
    let total = columns.iter().map(|(_, w)| w).sum::<f32>();
    let mut header = row()
        .w_full()
        .h(27.)
        .center_y()
        .fill(t.ink.alpha(if t.classic { 0.03 } else { 0. }))
        .border_sides([0., 0., 0.6, 0.], if t.classic { t.rule } else { t.ink.alpha(0.06) });
    for &(c, w) in &columns {
        header = header.child(heading(m, t, c, w));
    }
    let entries = std::rc::Rc::new(data.rows);
    let keys = entries.clone();
    let rows = col()
        .w_full()
        .growth(rune::GrowthSpec::default())
        .virtual_rows(
            entries.len(),
            34.,
            move |_: &State, i| {
                let id = &keys[i].id;
                std::borrow::Cow::Owned(format!("ticket-{}-{}", id.project, id.key))
            },
            move |s: &State, i| {
                let m = &s.model;
                let entry = &entries[i];
                let Some(item) = entry.item(m) else {
                    return el();
                };
                let mut r = row()
                    .h(34.)
                    .w_full()
                    .center_y()
                    .hover(t.hover)
                    .border_sides([0., 0., 0.6, 0.], t.rule);
                for &(c, w) in &columns {
                    r = r.child(cell(t, m, entry, item, c.key, w))
                }
                actions(r, item, &entry.id, false)
            },
        );
    page.child(
        row()
            .w_full()
            .grow(1.)
            .min_h(0.)
            .key("ticket-table")
            .scroll_x()
            .child(
                col()
                    .w(total)
                    .min_w(total)
                    .h_full()
                    .min_h(0.)
                    .child(header)
                    .child(scroll("ticket-table-body").child(rows)),
            ),
    )
}
pub(super) fn board(m: &Model, t: Theme, dragging: bool) -> El {
    let Some(data) = m.tickets.results.get(&Feed::Board) else {
        return row()
            .w_full()
            .center_y()
            .child(note(
                t,
                if m.error.is_empty() {
                    tr("Loading…")
                } else {
                    tr("Board unavailable")
                },
            ))
            .child(flex())
            .child(refresh(m, t, true));
    };
    let Page::Board(project) = &m.page else {
        return el();
    };
    let assigned = m
        .prefs
        .tickets
        .assignee
        .get(project)
        .map(String::as_str)
        .unwrap_or("");
    let people = tickets::people(data);
    let name = match assigned {
        "" => tr("All assignees"),
        "none" => tr("Unassigned"),
        id => people.get(id).map_or(tr("Unknown assignee"), String::as_str),
    };
    let assignee = t.popup(
        "board-assignee",
        tr("Filter by assignee"),
        chip(t, name).max_w(152.),
        |m, tx| {
            let (Page::Board(project), Some(data)) = (&m.page, m.tickets.results.get(&Feed::Board))
            else {
                return;
            };
            let project = project.clone();
            let selected = m
                .prefs
                .tickets
                .assignee
                .get(&project)
                .map(String::as_str)
                .unwrap_or_default();
            let mut menu =
                Menu::new().item(Item::new("all", tr("All assignees")).checked(selected.is_empty()));
            if selected == "none"
                || list(&data["items"])
                    .iter()
                    .any(|v| field(v, "assigneeId").is_empty())
            {
                menu = menu.item(Item::new("none", tr("Unassigned")).checked(selected == "none"));
            }
            let mut names: Vec<_> = tickets::people(data).into_iter().collect();
            names.sort_by_cached_key(|(_, name)| name.to_lowercase());
            menu =
                menu.items(names.into_iter().map(|(id, name)| {
                    Item::new(format!("user-{id}"), name).checked(id == selected)
                }));
            tx.popup_menu(menu, "board-assignee", move |s: &mut State, pick, tx| {
                if let Some(id) = pick
                    && matches!(&s.model.page,Page::Board(p) if p==&project)
                {
                    let id = match id {
                        "all" => "",
                        "none" => "none",
                        other => other.strip_prefix("user-").unwrap_or_default(),
                    };
                    s.act(Ticket(Assignee(id.into())), tx)
                }
            })
        },
    );
    let mut page = warnings(col().w_full().grow(1.).min_h(0.).gap(12.), data, t);
    let name = tickets::board::sprint_title(&data["sprint"]);
    if !name.is_empty() {
        page = page.child(section(t, &name))
    }
    let query=row().w(240.).min_w(0.).shrink().h(30.).px(10.).gap(6.).center_y().radius(8.).border(1.,t.rule)
        .help(tr("Add a JQL clause to this sprint. Press Return to apply, or clear it to show all tickets."))
        .child(glyph("sliders",13.,t.muted))
        .child(text_input(&m.tickets.board.query,TextStyle::new(12.5,420.))
            .key("board-query").label(tr("Sprint JQL filter")).placeholder(tr("Filter, e.g. component = iOS"),t.muted)
            .color(t.ink).grow(1.).min_w(0.).single_line()
            .on_edit(|s:&mut State|&mut s.model.tickets.board.query)
            .on_submit(|s:&mut State,tx|s.act(Ticket(ApplyBoardQuery),tx)));
    page = page.child(
        row()
            .w_full()
            .gap(8.)
            .center_y()
            .child(query)
            .child(assignee)
            .child(flex())
            .child(refresh(m, t, true)),
    );
    let groups = m.tickets.board.groups(data, assigned);
    if groups
        .iter()
        .all(|g| g.lanes.iter().all(|l| l.items.is_empty()))
    {
        let value = field(data, "query");
        let message = if !list(&data["items"]).is_empty() {
            tr("No tickets match this filter.").to_owned()
        } else if !value.is_empty() {
            trf("No tickets match “%@” in the active sprint.", &[&value])
        } else {
            tr("No active sprint, or no tickets in it.").to_owned()
        };
        return if field(data, "error").is_empty() {
            page.child(note(t, &message))
        } else {
            page
        };
    }
    let links = Links::new(m);
    let mut line = row()
        .key(format!("sprint-{project}"))
        .w_full()
        .grow(1.)
        .min_h(0.)
        .gap(12.)
        .scroll_x();
    for (i, group) in groups.into_iter().enumerate() {
        let total = group.lanes.iter().map(|l| l.items.len()).sum::<usize>();
        let mut column = col()
            .w(280.)
            .min_w(280.)
            .h_full()
            .gap(8.)
            .radius(10.)
            .fill(t.ink.alpha(0.04))
            .padding(10.)
            .child(
                row()
                    .w_full()
                    .gap(5.)
                    .center_y()
                    .pb(6.)
                    .border_sides([0., 0., 1., 0.], t.rule)
                    .child(
                        label(group.name, 13., 600., t.ink)
                            .min_w(0.)
                            .grow(1.)
                            .truncate(),
                    )
                    .child(label(total.to_string(), 12., 480., t.muted)),
            );
        let mut cards = scroll(&format!("sprint-{project}-{i}")).gap(8.).pb(30.);
        let mut targets = scroll(&format!("drop-{project}-{i}"))
            .absolute(0., 0.)
            .h_full()
            .gap(8.);
        for (j, slot) in group.lanes.into_iter().enumerate() {
            if dragging && !slot.name.is_empty() {
                let status = slot.name.to_owned();
                let zone = col()
                    .key(format!("board-lane-{i}-{j}"))
                    .w_full()
                    .min_h(54.)
                    .grow(1.)
                    .center()
                    .radius(8.)
                    .border(t.hairline(), t.rule)
                    .hover(t.accent.alpha(0.13))
                    .child(label(&status, 12., 520., t.muted).truncate())
                    .accepts_payload(|_: &State, p| p.downcast_ref::<Row>().is_some())
                    .on_payload_drop_as(move |s: &mut State, from: &Row, _, tx| {
                        s.act(Ticket(Move(from.clone(), status.clone())), tx)
                    });
                targets = targets.child(zone);
            }
            for v in slot.items {
                let id = Row {
                    project: project.clone(),
                    key: field(v, "key").into(),
                    repo: String::new(),
                };
                cards = cards.child(board_card(t, m, v, &id, &links))
            }
        }
        let area = col().w_full().grow(1.).min_h(0.);
        column = column.child(if dragging {
            area.child(cards.opacity(0.)).child(targets)
        } else {
            area.child(cards)
        });
        line = line.child(column);
    }
    page.child(line)
}

fn board_button(node: El, id: &Row, assign: bool, title: &str, t: Theme) -> El {
    let id = id.clone();
    let key = format!("board-{}-{}-{assign}", id.project, id.key);
    node.key(key.clone())
        .size(20., 20.)
        .center()
        .role("button")
        .focusable(true)
        .hit()
        .hover(t.hover)
        .help(title)
        .label(title)
        .on_press(move |s: &mut State, tx: &mut Tx| {
            let Some(data) = s.model.tickets.results.get(&Feed::Board) else {
                return;
            };
            let Some(ticket) = list(&data["items"]).iter().find(|v| v["key"] == id.key) else {
                return;
            };
            let menu = if assign {
                let current = field(ticket, "assigneeId");
                let mut people = tickets::people(data).into_iter().collect::<Vec<_>>();
                people.sort_by_cached_key(|(_, name)| name.to_lowercase());
                Menu::new()
                    .item(Item::new("user-", tr("Unassigned")).checked(current.is_empty()))
                    .separator()
                    .items(people.into_iter().map(|(uid, name)| {
                        Item::new(format!("user-{uid}"), name).checked(uid == current)
                    }))
            } else {
                let status = s.model.tickets.board.status(ticket).0;
                Menu::new().items(
                    tickets::statuses(data)
                        .into_iter()
                        .filter(|(_, name)| name != status)
                        .map(|(_, name)| Item::new(format!("move-{name}"), name)),
                )
            };
            let id = id.clone();
            tx.popup_menu(menu, key.clone(), move |s: &mut State, pick, tx| {
                if !matches!(&s.model.page,Page::Board(p) if p==&id.project) {
                    return;
                }
                if let Some(person) = pick.and_then(|k| k.strip_prefix("user-")) {
                    s.act(Ticket(Assign(id, person.into())), tx);
                } else if let Some(status) = pick.and_then(|k| k.strip_prefix("move-")) {
                    s.act(Ticket(Move(id, status.into())), tx);
                }
            })
        })
}
fn board_card(t: Theme, m: &Model, v: &Value, id: &Row, links: &Links) -> El {
    let mut info = row().w_full().gap(4.).center_y();
    let kind = field(v, "type");
    let mark = match kind.to_ascii_lowercase().as_str() {
        "story" => Some(("board-story", t.good)),
        "bug" => Some(("board-bug", t.danger)),
        "task" | "sub-task" | "subtask" => Some(("board-task", t.accent)),
        "epic" => Some(("bolt", t.accent)),
        _ => None,
    };
    if let Some((symbol, color)) = mark {
        info = info.child(glyph(symbol, 14., color).help(kind));
    } else if !kind.is_empty() {
        info = info.child(label(kind, 11., 420., t.muted).max_w(60.).truncate());
    }
    info = info.child(label(&id.key, 11., 500., t.muted).truncate());
    let priority = field(v, "priority").to_lowercase();
    let has = |words: &[&str]| words.iter().any(|word| priority.contains(word));
    if has(&["high", "blocker", "critical", "urgent", "major"]) {
        info = info.child(glyph("board-priority-3", 13., t.danger).help(&priority));
    } else if has(&["medium", "normal"]) {
        info = info.child(glyph("board-priority-2", 13., t.warn).help(&priority));
    } else if has(&["low", "minor", "trivial"]) {
        info = info.child(glyph("board-priority-1", 13., t.muted).help(&priority));
    }
    if links
        .session_index(&id.project, &id.url(m, v).unwrap_or_default(), "", &id.key)
        .is_some()
    {
        info = info.child(glyph("tool-terminal", 13., t.accent));
    }
    let name = field(v, "assignee").trim();
    let mut avatar = row().radius(10.);
    let title = if name.is_empty() {
        avatar = avatar
            .border(1., t.muted.alpha(0.7))
            .child(glyph("plus-medium", 11., t.muted));
        tr("Assign").into()
    } else {
        let mut parts = name.split_whitespace();
        let mut first = parts.next().unwrap().chars();
        let a = first.next().unwrap();
        let b = parts
            .next_back()
            .and_then(|w| w.chars().next())
            .or_else(|| first.next());
        let initials = std::iter::once(a)
            .chain(b)
            .collect::<String>()
            .to_uppercase();
        avatar = avatar
            .fill(t.hover)
            .child(label(initials, 9., 650., t.muted));
        trf("Assigned to %@", &[&name])
    };
    info = info
        .child(flex())
        .child(board_button(avatar, id, true, &title, t));
    let moves = board_button(
        row().radius(5.).child(glyph("board-move", 13., t.muted)),
        id,
        false,
        tr("Move to status"),
        t,
    )
    .absolute(234., 6.)
    .group_opacity(0., 1.);
    let card = col()
        .w_full()
        .radius(8.)
        .border(t.hairline(), t.rule)
        .fill(t.surface)
        .px(12.)
        .py(11.)
        .gap(10.)
        .hover_group()
        .child(
            label(field(v, "summary"), 13., 500., t.ink)
                .w_full()
                .pr(18.)
                .wrap_anywhere()
                .h(48.)
                .clip_rounded(0.),
        )
        .child(info)
        .child(moves);
    actions(card, v, id, true)
}

#[test]
fn ticket_table_mounts_visible_rows_and_keeps_header_actions_after_resize() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s,_| {
        preview::ticket_list(s);
        let items=(1..=500).map(|i|json!({"key":format!("ATL-{i}"),"summary":format!("Test item {i:03}"),"status":"Ready","stage":"toDo","level":"medium"})).collect::<Vec<_>>();
        s.model.tickets.reduce(Feed::Jira,json!({"items":items}));
    });
    rt.frame(0.1);
    let n = rt
        .elements()
        .iter()
        .filter(|e| {
            e.path
                .rsplit('/')
                .next()
                .unwrap_or("")
                .starts_with("ticket-Atlas-ATL-")
        })
        .count();
    assert!((1..50).contains(&n), "{n} mounted");
    assert!(rt.find("ticket-Atlas-ATL-499").is_none());
    rt.click("ticket-options");
    rt.frame(0.);
    rt.resolve_popup(Some("search")).unwrap();
    rt.frame(0.);
    rt.paste("item 499");
    rt.frame(0.3);
    assert_eq!(rt.state.model.tickets.query.text, "item 499");
    assert!(rt.find("ticket-Atlas-ATL-499").is_some());
    rt.key(rune::Key::Escape.into());
    rt.frame(0.2);
    assert!(rt.find("ticket-search").is_none());
    assert!(rt.state.model.tickets.query.text.is_empty());
    // Clearing a search retains the last match as the scroll anchor.
    assert!(rt.find("ticket-Atlas-ATL-499").is_some());
    assert!(rt.find("ticket-Atlas-ATL-500").is_some());
    rt.set_viewport((1150., 740.), 2.);
    rt.frame(0.2);
    let (x, y) = rt.find("ticket-resize-status").unwrap();
    rt.pointer_move(x, y);
    rt.pointer_down(x, y);
    rt.pointer_move(x + 31., y);
    rt.frame(0.1);
    rt.pointer_up(x + 31., y);
    rt.frame(0.1);
    assert_eq!(
        rt.state.model.prefs.tickets.widths.get("status"),
        Some(&181)
    );
    let (x, y) = rt.find("ticket-heading-type").unwrap();
    let (u, v) = rt.find("ticket-heading-status").unwrap();
    rt.pointer_move(x, y);
    rt.pointer_down(x, y);
    rt.pointer_move(x - 14., y);
    rt.frame(0.1);
    rt.pointer_move(u, v);
    rt.frame(0.1);
    rt.pointer_up(u, v);
    rt.frame(0.1);
    assert_eq!(rt.state.model.prefs.tickets.visible()[1].key, "type");
    rt.click("ticket-heading-summary");
    rt.frame(0.1);
    assert_eq!(rt.state.model.prefs.tickets.sort, "summary");
}
