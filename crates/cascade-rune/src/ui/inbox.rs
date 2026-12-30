//! Pull Requests keeps its list beside the shared Rune review on wide windows.
//! At the native breakpoint the toolbar back button restores the same list.
use super::*;
mod review_bar;
use crate::pulls::{Command, Row, Scope, Sort, Tab};
use rune::{PopupItem as Item, PopupMenu as Menu};

const MIN_LIST: f32 = 304.;
const MIN_DETAIL: f32 = 420.;
const SORT: &str = "pull-requests-sort";
const FILTER: &str = "pull-requests-filter";
const MORE: &str = "pull-requests-more";

fn menu(key: &'static str, m: &Model, tx: &mut Tx) {
    let opt = &m.prefs.pulls;
    let clear = Item::new("clear", tr("Clear Filters")).enabled(m.pulls_filtered());
    let popup = match key {
        SORT => Menu::new()
            .item(Item::new("newest", tr("Newest")).checked(opt.sort == Sort::Newest))
            .item(Item::new("updated", tr("Recently updated")).checked(opt.sort == Sort::Updated)),
        FILTER => {
            let projects = Menu::new().items(m.pull_projects().map(|p| {
                let p = &p.info;
                Item::new(
                    format!("project:{}", p.id),
                    if p.name.is_empty() { &p.repo } else { &p.name },
                )
                .checked(opt.projects.contains(&p.id))
            }));
            let labels =
                Menu::new().items(m.pull_labels().into_iter().map(|(key, (name, count))| {
                    Item::new(format!("label:{key}"), format!("{name}    {count}"))
                        .checked(opt.labels.contains(&key))
                }));
            Menu::new()
                .items([Scope::Open, Scope::Closed, Scope::Merged].map(|scope| {
                    Item::new(scope.id(), scope.title()).checked(opt.scope == scope)
                }))
                .separator()
                .submenu(tr("Projects"), projects)
                .submenu(tr("Labels"), labels)
                .separator()
                .item(clear)
        }
        _ => {
            let busy = m.refreshing_pulls();
            Menu::new()
                .item(
                    Item::new("refresh", if busy { tr("Refreshing…") } else { tr("Refresh") })
                        .enabled(!busy && m.connected),
                )
                .item(clear)
        }
    };
    tx.popup_menu(popup, key, |s: &mut State, pick, tx| {
        let Some(pick) = pick else { return };
        if !s.model.page.pulls() {
            return;
        }
        let command = match pick {
            "refresh" => return s.act(Action::Refresh, tx),
            "newest" => Command::Sort(Sort::Newest),
            "updated" => Command::Sort(Sort::Updated),
            "Open" => Command::Scope(Scope::Open),
            "Closed" => Command::Scope(Scope::Closed),
            "Merged" => Command::Scope(Scope::Merged),
            "clear" => Command::Clear,
            _ if let Some(id) = pick.strip_prefix("project:") => Command::Project(id.into()),
            _ if let Some(name) = pick.strip_prefix("label:") => Command::Label(name.into()),
            _ => return,
        };
        s.act(Action::Inbox(command), tx)
    });
}
fn controls(m: &Model, t: Theme, width: f32, counts: [usize; 3]) -> El {
    let options = &m.prefs.pulls;
    let titles = [tr("All"), tr("Created"), tr("Assigned")];
    let counts: Vec<String> = titles
        .iter()
        .zip(counts)
        .map(|(name, n)| {
            if m.pull_listing().is_none() {
                name.to_string()
            } else {
                format!("{name}  {n}")
            }
        })
        .collect();
    let mut toolbar = col().w_full().pl(28.).pr(16.).pt(12.).gap(17.).child(
        row().w_full().child(
            t.segments(
                "pull-requests-tabs",
                options.tab as usize,
                &[
                    (
                        "pull-all",
                        &counts[0],
                        Action::Inbox(Command::Tab(Tab::All)),
                    ),
                    (
                        "pull-created",
                        &counts[1],
                        Action::Inbox(Command::Tab(Tab::Created)),
                    ),
                    (
                        "pull-assigned",
                        &counts[2],
                        Action::Inbox(Command::Tab(Tab::Assigned)),
                    ),
                ],
            )
            .max_w(width - 44.),
        ),
    );
    let mut search = row()
        .grow(1.)
        .min_w(0.)
        .h(29.)
        .pl(8.)
        .pr(4.)
        .gap(5.)
        .center_y()
        .radius(15.)
        .border(t.hairline(), t.rule)
        .fill(t.surface)
        .child(glyph("magnifying-glass", 14., t.muted))
        .child(
            text_input(&m.inbox.query, TextStyle::new(13., 410.))
                .key("pull-search")
                .label(tr("Search pull requests"))
                .placeholder(tr("Search or paste a PR link"), t.muted)
                .single_line()
                .grow(1.)
                .min_w(0.)
                .color(t.ink)
                .on_edit(|s: &mut State| &mut s.model.inbox.query)
                .on_input_change(|s: &mut State, tx| s.act(Action::Inbox(Command::Query), tx)),
        );
    if !m.inbox.query.text.is_empty() {
        search = search.child(
            row()
                .size(19., 19.)
                .center()
                .radius(9.5)
                .hover(t.hover)
                .role("button")
                .label(tr("Clear search"))
                .key("pull-search-clear")
                .hit()
                .focusable(true)
                .on_press(|s: &mut State, tx: &mut Tx| {
                    s.model.inbox.query = TextEdit::default();
                    s.act(Action::Inbox(Command::Query), tx);
                    tx.focus_when_shown("pull-search", false)
                })
                .child(glyph("cross-small", 12., t.muted)),
        );
    }
    let mut line = row().w_full().center_y().child(search).child(el().w(6.));
    for (key, title, icon) in [
        (SORT, tr("Sort"), "pull-sort"),
        (FILTER, tr("Filter"), "pull-filter"),
        (MORE, tr("More"), "ellipsis"),
    ] {
        let ink = if key == FILTER && options.narrowed() {
            t.accent
        } else {
            t.muted
        };
        line = line.child(
            t.popup(
                key,
                title,
                row()
                    .size(28., 28.)
                    .center()
                    .radius(7.)
                    .help(title)
                    .child(glyph(icon, 16., ink)),
                move |m, tx| menu(key, m, tx),
            ),
        );
    }
    toolbar = toolbar.child(line);
    if options.narrowed() {
        let mut chips = row()
            .w_full()
            .h(28.)
            .center_y()
            .gap(5.)
            .scroll_x()
            .key("pull-chips");
        let mut index = 0;
        let mut add = |title: &str, cmd: Command| {
            let clear = matches!(cmd, Command::Clear);
            let mut node = row()
                .h(24.)
                .max_w(width - 50.)
                .px(9.)
                .gap(4.)
                .center_y()
                .radius(12.)
                .fill(t.hover)
                .hover(t.selected)
                .child(label(title, 11.5, 460., t.ink).min_w(0.).truncate());
            if !clear {
                node = node.child(glyph("cross-small", 10., t.muted));
            }
            let button = click(
                node,
                if clear { tr("Clear Filters") } else { title },
                Action::Inbox(cmd),
            )
            .key(format!("pull-chip-{index}"));
            index += 1;
            button
        };
        if options.scope != Scope::Open {
            chips = chips.child(add(options.scope.title(), Command::Scope(Scope::Open)));
        }
        for p in m
            .pull_projects()
            .filter(|p| options.projects.contains(&p.info.id))
        {
            let p = &p.info;
            chips = chips.child(add(
                if p.name.is_empty() { &p.repo } else { &p.name },
                Command::Project(p.id.clone()),
            ));
        }
        if !options.labels.is_empty() {
            for (key, (name, _)) in m.pull_labels() {
                if options.labels.contains(&key) {
                    chips = chips.child(add(&name, Command::Label(key)));
                }
            }
        }
        chips = chips.child(add(tr("Clear"), Command::Clear));
        toolbar = toolbar.child(chips);
    }
    toolbar
}

fn item_row(
    m: &Model,
    t: Theme,
    item: &pulls::Item,
    context: usize,
    pinned: bool,
    several: bool,
) -> El {
    let pull = item.pull(context);
    let key = format!("{}-{}", pull.project, pull.number);
    let selected = matches!(&m.page,Page::Review(open) if item.same(open));
    let (symbol, color, standing) = match item.state {
        Scope::Merged => ("git-merge", t.codex, tr("Merged")),
        Scope::Closed => ("pull-request", t.danger, tr("Closed")),
        Scope::Open if item.is_draft => ("pull-request", t.muted, tr("Draft")),
        Scope::Open if item.mergeability.as_deref() == Some("conflicting") => {
            ("pull-request", t.warn, tr("Has conflicts"))
        }
        Scope::Open => ("pull-request", t.good, tr("Open")),
    };
    let mut detail = Vec::new();
    let mut metadata = row().w_full().center_y().gap(5.);
    if several {
        detail.push(item.place(&m.pull_selection()));
    }
    if let Some(login) = item.author().filter(|s| !s.is_empty()) {
        detail.push(login.into());
        metadata = metadata.child(
            el().size(14., 14.)
                .center()
                .radius(7.)
                .fill(t.selected)
                .child(label(
                    login.chars().next().unwrap().to_uppercase().to_string(),
                    9.,
                    520.,
                    t.muted,
                )),
        );
    }
    let age = sidebar::age(
        sidebar::timestamp(item.date(m.prefs.pulls.sort)),
        sidebar::now(),
    );
    if !age.is_empty() {
        detail.push(age);
    }
    detail.push(format!("#{}", item.number));
    metadata = metadata.child(
        label(detail.join(" · "), 11., 410., t.muted)
            .min_w(0.)
            .grow(1.)
            .truncate(),
    );
    let text = col()
        .min_w(0.)
        .grow(1.)
        .gap(4.)
        .child(
            label(&item.title, 13., 520., t.ink)
                .w_full()
                .wrap_anywhere()
                .max_lines(2)
                .help_when_truncated(&item.title),
        )
        .child(metadata);
    let line = row()
        .grow(1.)
        .min_w(0.)
        .gap(8.)
        .py(9.)
        .pl(10.)
        .child(glyph(symbol, 16., color).help(standing).label(standing))
        .child(text);
    let busy = m.inbox.pinning.contains(&(pull.repo.clone(), pull.number));
    let hint = if pinned {
        tr("Unpin pull request")
    } else {
        tr("Pin pull request")
    };
    let pin = click(
        row()
            .size(22., 22.)
            .center()
            .radius(6.)
            .hover(t.selected)
            .group_opacity(if pinned || busy { 1. } else { 0. }, 1.)
            .help(hint)
            .child(glyph("pin", 14., if pinned { t.accent } else { t.muted })),
        hint,
        Action::Inbox(Command::Pin(pull.clone(), !pinned)),
    )
    .key(format!("pull-pin-{key}"))
    .disabled(busy || !m.connected);
    row()
        .w_full()
        .radius(8.)
        .continuous_corners()
        .hover_group()
        .fill(if selected {
            t.selected
        } else {
            t.ink.alpha(0.)
        })
        .hover(t.hover)
        .gap(4.)
        .pr(7.)
        .child(
            click(line, &item.title, Action::Select(Page::Review(pull)))
                .key(format!("pull-row-{key}"))
                .a11y_selected(selected),
        )
        .child(col().pt(6.).child(pin))
}

fn empty(m: &Model, t: Theme) -> El {
    let mut action = None;
    let mut copy = None;
    let mut guide = false;
    let (title, note) = if m.pull_projects().next().is_none() {
        (
            tr("No pull requests found"),
            tr("Add a project with a GitHub repository to see its pull requests."),
        )
    } else if let Some(message) = m.pull_trouble().filter(|_| m.pull_listing().is_none()) {
        action = Some((tr("Try Again"), Action::Inbox(Command::Retry)));
        match message {
            "gh-not-installed" => {
                copy = Some("brew install gh");
                guide = true;
                (
                    tr("GitHub CLI is required"),
                    tr("Pull requests are read through the gh CLI. Install it, then try again."),
                )
            }
            "gh-not-authenticated" => {
                copy = Some("gh auth login");
                (
                    tr("Sign in to GitHub CLI"),
                    tr("Authenticate the GitHub CLI in a terminal, then retry."),
                )
            }
            "rate-limited" => (
                tr("GitHub rate limit reached"),
                tr("GitHub answers again once its limit resets."),
            ),
            _ => (tr("Pull requests could not be loaded"), message),
        }
    } else if m.pull_listing().is_none() && (m.connected || m.pulls_waiting()) {
        return row()
            .key("pull-loading")
            .w_full()
            .center()
            .pt(40.)
            .child(sidebar_list::working(t, ""));
    } else if !m.connected && m.pull_listing().is_none() {
        (
            tr("Pull requests could not be loaded"),
            tr("Connect to load pull requests."),
        )
    } else if m.pulls_filtered() {
        action = Some((tr("Clear Filters"), Action::Inbox(Command::Clear)));
        (
            tr("No pull requests found"),
            tr("Try another filter, or clear them."),
        )
    } else {
        (
            tr("No pull requests found"),
            tr("Nothing here in the repositories of your projects."),
        )
    };
    let mut body = col()
        .grow(1.)
        .w_full()
        .min_h(0.)
        .px(24.)
        .center()
        .gap(7.)
        .key("pull-empty")
        .child(glyph("pull-request", 24., t.muted))
        .child(label(title, 13., 530., t.ink).wrap())
        .child(label(note, 12., 420., t.muted).wrap_anywhere().max_lines(4));
    if let Some(command) = copy {
        body = body.child(
            row()
                .role("button")
                .label(tr("Copy command"))
                .key("pull-command")
                .hit()
                .focusable(true)
                .h(27.)
                .center_y()
                .gap(4.)
                .px(9.)
                .radius(14.)
                .fill(t.hover)
                .hover(t.selected)
                .on_press(move |_: &mut State, tx: &mut Tx| tx.copy(command))
                .child(glyph("copy", 14., t.ink))
                .child(label(command, 12., 460., t.ink)),
        );
    }
    let mut buttons = row().center_y().gap(6.);
    if guide {
        buttons = buttons.child(
            row()
                .role("button")
                .label(tr("Install Guide"))
                .key("pull-install")
                .hit()
                .focusable(true)
                .h(28.)
                .center_y()
                .px(12.)
                .radius(14.)
                .fill(t.hover)
                .hover(t.selected)
                .on_press(|s: &mut State, tx: &mut Tx| {
                    if !s.preview
                        && let Err(error) = tx.open_url("https://cli.github.com/")
                    {
                        s.model.error = error.to_string()
                    }
                })
                .child(label(tr("Install Guide"), 12., 480., t.ink)),
        );
    }
    if let Some((title, action)) = action {
        buttons = buttons.child(t.button(title, action).key("pull-retry"));
    }
    body.child(buttons)
}

fn list_view(m: &Model, t: Theme, width: f32) -> El {
    let visible = m.visible_pulls();
    let mut pane = col()
        .w(width)
        .h_full()
        .min_h(0.)
        .key("pull-list")
        .gap(10.)
        .clip_rounded(0.)
        .child(controls(m, t, width, visible.counts));
    if !visible.warning.is_empty() {
        pane = pane.child(
            row().w_full().pl(28.).pr(16.).child(
                row()
                    .w_full()
                    .gap(6.)
                    .center_y()
                    .padding(9.)
                    .radius(8.)
                    .fill(t.warn.alpha(0.12))
                    .child(
                        label(visible.warning, 12., 425., t.ink)
                            .grow(1.)
                            .min_w(0.)
                            .wrap()
                            .max_lines(4),
                    )
                    .child(
                        t.button(tr("Retry"), Action::Inbox(Command::Retry))
                            .key("pull-warning-retry"),
                    ),
            ),
        );
    }
    if visible.rows.is_empty() {
        return pane.child(empty(m, t));
    }
    let several = m.pull_projects().count() > 1 && m.pull_selection().len() != 1;
    let rows = std::rc::Rc::new(visible.rows);
    let keys = rows.clone();
    let list = col()
        .w_full()
        .growth(rune::GrowthSpec::default())
        .virtual_rows(
            rows.len(),
            57.,
            move |s: &State, i| {
                let name = match keys[i] {
                    Row::Heading(title) => format!("head-{title}"),
                    Row::Item { index, .. } => s
                        .model
                        .pull_listing()
                        .and_then(|l| l.items.get(index))
                        .map(|item| format!("{}-{}", item.repository, item.number))
                        .unwrap_or_default(),
                };
                std::borrow::Cow::Owned(name)
            },
            move |s: &State, i| match rows[i] {
                Row::Heading(title) => row()
                    .px(10.)
                    .h(32.)
                    .w_full()
                    .center_y()
                    .child(label(title, 12., 590., t.muted)),
                Row::Item {
                    index,
                    context,
                    pinned,
                } => {
                    let Some(item) = s.model.pull_listing().and_then(|l| l.items.get(index)) else {
                        return el();
                    };
                    if context >= item.project_contexts.len() {
                        return el();
                    }
                    item_row(&s.model, t, item, context, pinned, several)
                }
            },
        );
    pane.child(scroll("pull-items").pl(18.).pr(6.).pb(16.).child(list))
}

fn detail(s: &State, t: Theme, width: f32) -> El {
    let pane = col().min_w(0.).grow(1.).h_full().clip_rounded(0.);
    if s.model.page == Page::Pulls {
        return pane
            .key("pull-placeholder")
            .center()
            .gap(7.)
            .child(glyph("pull-request", 24., t.muted))
            .child(label(tr("Select a pull request"), 13., 550., t.ink))
            .child(label(
                tr("Choose one from the list to review it."),
                12.,
                420.,
                t.muted,
            ));
    }
    pane.child(review_bar::view(s, t, width)).child(
        col()
            .grow(1.)
            .min_h(0.)
            .w_full()
            .clip_rounded(0.)
            .key("open-review")
            .on_layout_tx(|s: &mut State, [_, _, w, h], tx| {
                s.review.resize((w, h));
                s.review.changed(tx)
            })
            .child(
                s.review
                    .panel::<State>()
                    .disabled(s.header.pending.is_some()),
            ),
    )
}

pub(super) fn view(s: &State, t: Theme, width: f32) -> El {
    let m = &s.model;
    let mut view = row().w_full().grow(1.).min_h(0.).key("pull-split");
    if width < MIN_LIST + MIN_DETAIL {
        return view.child(if m.page == Page::Pulls {
            list_view(m, t, width)
        } else {
            detail(s, t, width)
        });
    }
    let left = m
        .inbox
        .width
        .unwrap_or((width * 0.32).min(416.))
        .clamp(MIN_LIST, width - MIN_DETAIL)
        .round();
    view = view
        .child(list_view(m, t, left))
        .child(el().w(1.))
        .child(detail(s, t, width - left - 1.));
    view.child(resize_handle(
        t,
        "pull-divider",
        left - 3.,
        left,
        move |w, dx| {
            Action::Inbox(Command::Resize(
                (w + dx).clamp(MIN_LIST, width - MIN_DETAIL),
            ))
        },
    ))
}
