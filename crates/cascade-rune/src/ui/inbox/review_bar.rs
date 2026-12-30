use super::*;
use crate::review::{
    Pull,
    agent::Task,
    header::{self, Change, Command as Act},
};
use cascade_chat_view::review::{ReviewStanding as Standing, ReviewSummary as Summary};
use rune::machine::Attempt;

const MORE: &str = "pull-request-actions";
const AGENT: &str = "pull-request-agent";
const STACK: &str = "pull-request-stack";
const STATUS: &str = "pull-request-state";
const APPROVE: &str = "pull-request-approve-options";
const MERGE: &str = "pull-request-merge-options";

fn press(node: El, key: &str, name: &str) -> El {
    node.key(key)
        .role("button")
        .label(name)
        .help(name)
        .focusable(true)
        .hit()
        .press_scale(0.97)
}
fn button(t: Theme, key: &str, title: &str, symbol: &str, words: bool) -> El {
    let mut node = row().center().h(30.).gap(5.).radius(15.).hover(t.selected);
    if words {
        node = node.px(10.).fill(t.hover);
    } else {
        node = node.w(30.);
    }
    if !symbol.is_empty() {
        node = node.child(glyph(symbol, 16., t.ink));
    }
    if words {
        node = node.child(label(title, 12.5, 500., t.ink));
    }
    press(node, key, title)
}
fn do_it(node: El, id: Attempt, cmd: Act) -> El {
    node.on_press(move |s: &mut State, tx: &mut Tx| s.review_action(id, cmd.clone(), tx))
}
fn menu_button(node: El, id: Attempt, key: &'static str) -> El {
    node.on_press(move |s: &mut State, tx: &mut Tx| {
        if s.visit == Some(id) {
            menu(s, id, key, tx)
        }
    })
}
fn pin(m: &Model, pull: &Pull) -> Option<(review::Pull, bool)> {
    let item = m.pull_listing()?.items.iter().find(|i| i.same(pull))?;
    let selected = m.pull_selection();
    let mut contexts = item
        .project_contexts
        .iter()
        .enumerate()
        .filter(|(_, c)| selected.is_empty() || selected.contains(c.project_id.as_str()));
    let (index, _) = contexts
        .clone()
        .find(|(_, c)| c.project_id == pull.project)
        .or_else(|| contexts.clone().next())?;
    Some((item.pull(index), contexts.any(|(_, c)| c.is_pinned)))
}
fn menu(s: &mut State, id: Attempt, key: &'static str, tx: &mut Tx) {
    let m = &s.model;
    let Page::Review(pull) = &m.page else { return };
    let projects = m.agent_projects(pull);
    if key == AGENT && projects.len() == 1 {
        return s.review_action(id, Act::Agent(projects[0].info.id.clone(), Task::Open), tx);
    }
    let mut menu = Menu::new();
    if key == AGENT {
        menu = menu.items(projects.iter().map(|p| {
            Item::new(
                format!("agent:{}", p.info.id),
                if p.info.name.is_empty() {
                    &p.info.repo
                } else {
                    &p.info.name
                },
            )
        }));
    }
    if key == MORE {
        if let Some((_, pinned)) = pin(m, pull) {
            menu = menu.item(Item::new(
                "pin",
                if pinned {
                    tr("Unpin pull request")
                } else {
                    tr("Pin pull request")
                },
            ));
        }
        menu = menu
            .item(Item::new("copy", tr("Copy link")))
            .item(Item::new("open", tr("Open on GitHub")));
    }
    if let Some(data) = s.review.summary_data() {
        let free = s.header.pending.is_none() && !s.review.writing();
        if (key == MORE || key == APPROVE) && data.pull.state == "OPEN" && !data.pull.is_draft {
            if key == MORE {
                menu = menu.separator();
            }
            menu = menu
                .item(
                    Item::new("approve", tr("Approve")).enabled(free && Change::Approve.allowed(data)),
                )
                .item(Item::new("files", tr("Review on GitHub")));
        }
        if (key == MORE || key == STACK)
            && let Some(stack) = &data.stack
        {
            let choices = Menu::new().items(stack.entries.iter().map(|e| {
                Item::new(
                    format!("stack:{}", e.number),
                    format!("#{}  {}", e.number, e.title),
                )
                .checked(e.number == pull.number)
            }));
            menu = if key == STACK {
                choices
            } else {
                menu.submenu(
                    trf("Stack · %@ of %@", &[&stack.position, &stack.size]),
                    choices,
                )
            };
        }
        if data.pull.state == "OPEN" {
            if key == STATUS || key == MORE {
                if key == MORE {
                    menu = menu.separator();
                }
                menu = menu
                    .item(
                        Item::new("draft", tr("Draft"))
                            .checked(data.pull.is_draft)
                            .enabled(free && Change::Draft.allowed(data)),
                    )
                    .item(
                        Item::new("ready", tr("Ready for review"))
                            .checked(!data.pull.is_draft)
                            .enabled(free && Change::Ready.allowed(data)),
                    );
            }
            if (key == MERGE || key == MORE) && !data.ways.is_empty() {
                if key == MORE {
                    menu = menu.separator();
                }
                menu = menu.items(data.ways.iter().map(|method| {
                    Item::new(format!("method:{method}"), header::method_title(method))
                        .checked(s.header.method(data) == method)
                        .enabled(free)
                }));
            }
            if key == MORE {
                if !data.pull.is_draft {
                    menu = menu.item(
                        Item::new(
                            "merge",
                            if data.stack.is_some() {
                                tr("Merge stack…")
                            } else {
                                tr("Merge…")
                            },
                        )
                        .enabled(free && Change::Merge.allowed(data)),
                    );
                }
                let agent = projects.iter().any(|p| p.info.id == pull.project);
                menu = menu
                    .separator()
                    .item(Item::new("fix", tr("Fix findings")).enabled(agent));
                if data.stand() == Standing::Conflicts {
                    menu = menu.item(Item::new("resolve", tr("Resolve conflicts")).enabled(agent));
                }
                menu = menu.separator().item(
                    Item::new("close", tr("Close pull request"))
                        .enabled(free && Change::Close.allowed(data)),
                );
            }
        } else if key == MORE && data.pull.state == "CLOSED" {
            menu = menu.separator().item(
                Item::new("reopen", tr("Reopen pull request"))
                    .enabled(free && Change::Reopen.allowed(data)),
            );
        }
    }
    let pull = pull.clone();
    tx.popup_menu(menu, key, move |s: &mut State, picked, tx| {
        let Some(choice) = picked else { return };
        if s.visit != Some(id) || s.model.page != Page::Review(pull.clone()) {
            return;
        }
        let cmd = match choice {
            "pin" => {
                if let Some((row, current)) = pin(&s.model, &pull) {
                    s.act(Action::Inbox(Command::Pin(row, !current)), tx)
                }
                return;
            }
            "copy" => Act::Copy,
            "open" => Act::Open(false),
            "files" => Act::Open(true),
            "approve" => Act::Ask(Change::Approve),
            "draft" => Act::Ask(Change::Draft),
            "ready" => Act::Ask(Change::Ready),
            "merge" => Act::Ask(Change::Merge),
            "close" => Act::Ask(Change::Close),
            "reopen" => Act::Ask(Change::Reopen),
            "fix" => Act::Agent(pull.project, Task::Fix),
            "resolve" => Act::Agent(pull.project, Task::Resolve),
            _ if let Some(method) = choice.strip_prefix("method:") => Act::Choose(method.into()),
            _ if let Some(number) = choice.strip_prefix("stack:").and_then(|n| n.parse().ok()) => {
                Act::Stack(number)
            }
            _ if let Some(project) = choice.strip_prefix("agent:") => {
                Act::Agent(project.into(), Task::Open)
            }
            _ => return,
        };
        s.review_action(id, cmd, tx)
    });
}

fn actions(s: &State, t: Theme, width: f32, id: Attempt, pull: &Pull) -> El {
    let active = s.review.showing_summary();
    let mut bar = row()
        .w_full()
        .h(61.)
        .px(if width < 470. { 12. } else { 24. })
        .gap(5.)
        .center_y()
        .border_sides([0., 0., 1., 0.], t.rule);
    bar = bar
        .child(
            t.segments(
                tr("Review"),
                usize::from(!active),
                &[
                    ("summary", tr("Summary"), Action::ReviewTab(true)),
                    ("review-changes", tr("Changes"), Action::ReviewTab(false)),
                ],
            )
            .max_w(170.),
        )
        .child(flex());
    let busy = s.review.writing()
        || s.header.pending.is_some()
        || s.header.asking
        || s.header.confirming.is_some()
        || s.header.edit.is_some();
    if width >= 650. {
        if let Some((row, pinned)) = pin(&s.model, pull) {
            let title = if pinned {
                tr("Unpin pull request")
            } else {
                tr("Pin pull request")
            };
            bar = bar.child(
                button(
                    t,
                    "pull-request-pin",
                    title,
                    if pinned { "pin-off" } else { "pin" },
                    false,
                )
                .on_press(move |s: &mut State, tx: &mut Tx| {
                    if s.visit == Some(id) {
                        s.act(Action::Inbox(Command::Pin(row.clone(), !pinned)), tx)
                    }
                }),
            );
        }
        bar = bar
            .child(do_it(
                button(t, "pull-request-copy", tr("Copy link"), "link", false),
                id,
                Act::Copy,
            ))
            .child(do_it(
                button(t, "pull-request-open", tr("Open on GitHub"), "github", false),
                id,
                Act::Open(false),
            ));
    }
    if let Some(data) = s.review.summary_data() {
        if let Some(stack) = &data.stack
            && width >= 600.
        {
            let name = format!("{}/{}", stack.position, stack.size);
            bar = bar.child(
                menu_button(button(t, STACK, &name, "git-merge", true), id, STACK).disabled(busy),
            );
        }
        if !s.model.agent_projects(pull).is_empty() {
            bar = bar.child(
                menu_button(
                    button(t, AGENT, tr("Send to Agent"), "pull-agent", width >= 835.),
                    id,
                    AGENT,
                )
                .disabled(busy),
            );
        }
        if data.pull.state == "OPEN" {
            if width >= 494. && !data.pull.is_draft {
                bar = bar.child(
                    do_it(
                        button(t, "pull-request-approve", tr("Approve"), "check", width >= 766.),
                        id,
                        Act::Ask(Change::Approve),
                    )
                    .disabled(busy || !Change::Approve.allowed(data)),
                );
                if width >= 565. {
                    bar = bar.child(
                        menu_button(
                            button(t, APPROVE, tr("Approve options"), "down", false).w(20.),
                            id,
                            APPROVE,
                        )
                        .disabled(busy),
                    );
                }
            }
            if width >= 408. {
                let (title, icon, action) = if data.pull.is_draft {
                    ("Ready", "check", Change::Ready)
                } else if data.stack.is_some() {
                    (tr("Merge stack"), "git-merge", Change::Merge)
                } else {
                    (tr("Merge"), "git-merge", Change::Merge)
                };
                let may = action.allowed(data) && !busy;
                let button_key = if data.pull.is_draft {
                    "pull-request-ready"
                } else {
                    "pull-request-merge"
                };
                bar = bar.child(do_it(
                    button(t, button_key, title, icon, width >= 550.)
                        .disabled(!may)
                        .opacity(if may { 1. } else { 0.46 }),
                    id,
                    Act::Ask(action),
                ));
                if !data.pull.is_draft && data.ways.len() > 1 {
                    bar = bar.child(
                        menu_button(
                            button(t, MERGE, tr("Merge options"), "down", false).w(20.),
                            id,
                            MERGE,
                        )
                        .disabled(busy),
                    );
                }
            }
        }
    }
    bar.child(
        menu_button(
            button(t, MORE, tr("Pull request actions"), "ellipsis", false),
            id,
            MORE,
        )
        .disabled(busy),
    )
}

fn editor(s: &State, t: Theme, id: Attempt, edit: &TextEdit) -> El {
    row()
        .w_full()
        .gap(6.)
        .center_y()
        .child(
            text_input(edit, TextStyle::new(17., 540.))
                .key("pull-title-edit")
                .label(tr("Pull request title"))
                .grow(1.)
                .min_w(0.)
                .h(34.)
                .padding(6.)
                .single_line()
                .color(t.ink)
                .border(t.hairline(), t.rule)
                .focus_border(t.accent)
                .radius(6.)
                .on_edit_opt(|s: &mut State| s.header.edit.as_mut())
                .on_escape(move |s: &mut State, tx: &mut Tx| s.review_action(id, Act::Cancel, tx))
                .on_submit(move |s: &mut State, tx: &mut Tx| s.review_action(id, Act::Save, tx)),
        )
        .child(do_it(
            button(t, "pull-title-cancel", tr("Cancel"), "cross-small", false),
            id,
            Act::Cancel,
        ))
        .child(
            do_it(
                button(t, "pull-title-save", tr("Save title"), "check", false),
                id,
                Act::Save,
            )
            .disabled(!s.header.may_save()),
        )
}
fn summary(s: &State, t: Theme, id: Attempt, pull: &Pull, data: &Summary) -> El {
    let p = &data.pull;
    let color = match data.stand() {
        Standing::Merged => t.codex,
        Standing::Closed => t.danger,
        Standing::Conflicts => t.warn,
        Standing::Draft => t.muted,
        _ => t.good,
    };
    let mut badge = row()
        .h(24.)
        .gap(5.)
        .px(10.)
        .center_y()
        .radius(12.)
        .fill(color.alpha(0.12))
        .child(glyph(
            if p.state == "MERGED" {
                "git-merge"
            } else {
                "pull-request"
            },
            14.,
            color,
        ))
        .child(label(header::standing(data), 12., 520., color));
    if p.state == "OPEN" {
        badge = menu_button(
            press(
                badge.child(glyph("down", 12., color)),
                STATUS,
                tr("Change pull request state"),
            ),
            id,
            STATUS,
        );
    }
    let mut body = col().w_full().px(24.).pt(16.).pb(12.).gap(8.).child(
        row().w_full().center_y().gap(10.).child(badge).child(
            label(
                format!("{}  #{}", pull.repo, pull.number),
                12.,
                430.,
                t.muted,
            )
            .min_w(0.)
            .grow(1.)
            .truncate()
            .selectable(true),
        ),
    );
    if let Some(edit) = &s.header.edit {
        body = body.child(editor(s, t, id, edit));
    } else {
        let mut heading = row().w_full().gap(5.).child(
            label(&p.title, 24., 625., t.ink)
                .min_w(0.)
                .grow(1.)
                .wrap_anywhere()
                .max_lines(2)
                .help_when_truncated(&p.title)
                .selectable(true),
        );
        if Change::Rename.allowed(data) {
            heading = heading.child(
                do_it(
                    button(
                        t,
                        "pull-request-rename",
                        tr("Edit title"),
                        "compose-pencil",
                        false,
                    ),
                    id,
                    Act::Edit,
                )
                .disabled(s.header.pending.is_some()),
            );
        }
        body = body.child(heading);
    }
    let mut detail = vec![];
    if let Some(author) = &p.said.author {
        detail.push(author.login.clone());
    }
    let age = sidebar::age(sidebar::timestamp(&p.said.created_at), sidebar::now());
    if !age.is_empty() {
        detail.push(age);
    }
    if !p.head_ref_name.is_empty() && !p.base_ref_name.is_empty() {
        detail.push(format!("{} → {}", p.head_ref_name, p.base_ref_name));
    }
    body.child(
        label(detail.join(" · "), 12., 425., t.muted)
            .w_full()
            .truncate()
            .selectable(true),
    )
}
pub(super) fn view(s: &State, t: Theme, width: f32) -> El {
    let (Some(id), Page::Review(pull)) = (s.visit, &s.model.page) else {
        return el();
    };
    let mut bar = col()
        .w_full()
        .key("pull-request-header")
        .child(actions(s, t, width, id, pull));
    let Some(data) = s.review.summary_data() else {
        return bar;
    };
    if let Some(change) = s.header.confirming {
        let close = change == Change::Close;
        let (action, question) = if close {
            (tr("Close"), trf("Close pull request #%@?", &[&pull.number]))
        } else {
            let numbers = data
                .stack
                .as_ref()
                .map(|stack| {
                    stack
                        .merges()
                        .iter()
                        .map(|pr| format!("#{}", pr.number))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_else(|| format!("#{}", pull.number));
            let base = data
                .stack
                .as_ref()
                .map(|st| &st.base_branch)
                .unwrap_or(&data.pull.base_ref_name);
            (
                tr("Merge"),
                trf("%@ %@ into %@?", &[&header::method_title(s.header.method(data)), &numbers, &base]),
            )
        };
        bar = bar.child(
            row()
                .key("pull-confirmation")
                .w_full()
                .gap(8.)
                .px(14.)
                .py(10.)
                .fill(t.warn.alpha(0.09))
                .center_y()
                .child(
                    label(question, 13., 500., t.ink)
                        .min_w(0.)
                        .grow(1.)
                        .wrap_anywhere()
                        .max_lines(4),
                )
                .child(do_it(
                    button(t, "pull-confirm-cancel", tr("Cancel"), "", true),
                    id,
                    Act::Cancel,
                ))
                .child(do_it(
                    button(t, "pull-confirm", action, "", true),
                    id,
                    Act::Confirm,
                )),
        );
    } else if s.header.pending.is_some() || s.header.asking {
        bar = bar.child(
            row()
                .w_full()
                .px(24.)
                .py(6.)
                .gap(6.)
                .center_y()
                .child(sidebar_list::working(t, ""))
                .child(label(
                    if s.header.asking {
                        tr("Checking session…")
                    } else {
                        tr("Updating pull request…")
                    },
                    12.,
                    440.,
                    t.muted,
                )),
        );
    } else if let Some((notice, _)) = &s.header.notice {
        bar = bar.child(
            label(notice, 12., 530., t.good)
                .px(24.)
                .py(7.)
                .key("pull-notice"),
        );
    }
    if s.review.showing_summary() || s.header.edit.is_some() {
        bar.child(summary(s, t, id, pull, data))
    } else {
        bar.child(
            row()
                .w_full()
                .px(24.)
                .h(44.)
                .gap(8.)
                .center_y()
                .child(glyph("pull-request", 16., t.muted))
                .child(
                    label(
                        format!("{}  #{}", data.pull.title, pull.number),
                        14.,
                        520.,
                        t.ink,
                    )
                    .min_w(0.)
                    .grow(1.)
                    .truncate(),
                ),
        )
    }
}
