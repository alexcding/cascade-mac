//! Window sheets, anchored popovers and the floating search panel each keep
//! their own layout. Only field, chrome and dismissal behavior are shared.
use super::*;
use rune::{ColorScheme, Key, PopupItem, PopupMenu};
mod account;
mod documents;
mod git;
mod models;
use models::models;
pub(super) use models::start_models;
mod peer;
mod preferences;
mod product;
pub(super) mod project;
mod search;
mod tray_panel;
mod voice;

fn cancel(s: &mut State, tx: &mut Tx) {
    s.act(
        if s.model.form.peer_project().is_some_and(|p| p.browsing) {
            Action::PeerFolder(remote::projects::Command::Cancel)
        } else if s.model.form.chooser.open {
            Action::StartPicker(false)
        } else if s.model.form.branch_picker {
            Action::BranchPicker(false)
        } else if s.model.form.picking_icon {
            Action::IconPicker(false)
        } else {
            Action::Show(Sheet::Closed)
        },
        tx,
    )
}

fn input(
    t: Theme,
    key: &str,
    title: &str,
    get: fn(&mut Form) -> &mut TextEdit,
    value: &TextEdit,
) -> El {
    text_input(value, TextStyle::new(13., 400.))
        .key(key)
        .label(title)
        .single_line()
        .w_full()
        .h(if t.classic { 24. } else { 30. })
        .pt(if t.classic { 4. } else { 7. })
        .radius(shape::FIELD)
        .continuous_corners()
        .px(if t.classic { 6. } else { 10. })
        .fill(if t.classic && t.dark { t.hover } else { t.raised })
        .border(if t.classic { 1. } else { 0.5 }, if t.classic { t.rule } else { t.ink.alpha(0.15) })
        .focus_border(t.accent)
        .color(t.ink)
        .on_edit(move |s: &mut State| get(&mut s.model.form))
}

fn panel(t: Theme, sheet: Sheet, title: &str, width: f32, popover: bool) -> El {
    let radius = match sheet {
        Sheet::Search if t.classic => shape::SEARCH,
        Sheet::Search => shape::SHEET,
        _ if popover => shape::POPOVER,
        _ => shape::SHEET,
    };
    col()
        .key(format!("sheet-{sheet:?}"))
        .role("dialog")
        .label(title)
        .w(width)
        .radius(radius)
        .continuous_corners()
        .clip_rounded(radius)
        .border(if t.classic { 0.8 } else { 0.5 }, if t.classic { t.rule } else { t.ink.alpha(0.08) })
        .fill(match (t.classic, t.dark) {
            (true, true) => t.control,
            (true, false) => t.surface,
            // Mochis' dialog: the page's own gray, and a little lighter in the dark.
            (false, _) if t.settings => t.surface,
            (false, dark) => Color::srgb(if dark { 0x202020 } else { 0xfcfcfc }),
        })
        .shadow(8., 36., Color::BLACK.alpha(if t.classic { 0. } else if t.dark { 0.35 } else { 0.14 }))
        .modal_tx(popover, cancel)
        .on_escape(cancel)
}
fn footer(m: &Model, t: Theme, title: &str) -> El {
    let busy = m.requests.busy;
    let mut buttons = row();
    if m.form.sheet == Sheet::Project && m.form.editing {
        buttons = buttons.child(
            t.push_button(
                tr("Revert"),
                Action::EditProject(m.form.project.clone()),
                false,
                busy,
            )
            .key("revert-project"),
        )
    }
    buttons
        .w_full()
        .gap(8.)
        .center_y()
        .children(t.classic.then(flex))
        .child(spread(
    t,
            t.push_button(tr("Cancel"), Action::Show(Sheet::Closed), false, busy)
                .key("cancel"),
        ))
        .child(spread(
    t,
            t.push_button(
                if busy { tr("Saving…") } else { title },
                Action::Submit,
                true,
                busy || !m.form.complete()
                    || m.requests
                        .pending
                        .keys()
                        .any(|r| matches!(r, Read::Detect(..) | Read::Setup(..))),
            )
            .key("submit"),
        ))
}
/// A dialog's title. Mochis centers it, with a close button at the end.
fn head(t: Theme, title: &str, size: f32, weight: f32) -> El {
    if t.classic {
        return label(title, size, weight, t.ink)
            .w_full()
            .wrap_anywhere()
            .max_lines(2);
    }
    let close = t
        .icon("cross-small", tr("Close"), Action::Show(Sheet::Closed))
        .key("close-sheet")
        .pin(None, Some(0.), Some(0.), None);
    row()
        .w_full()
        .min_h(32.)
        .px(36.)
        .center()
        .child(label(title, 17., 450., t.ink).wrap_anywhere().max_lines(2).min_w(0.).shrink())
        .child(close)
}
/// A button at the end of a dialog. Mochis' share the row as wide pills.
fn spread(t: Theme, button: El) -> El {
    if t.classic {
        return button;
    }
    button.grow(1.).min_w(0.).h(32.).radius(shape::capsule(32.))
}
fn rule(t: Theme) -> El {
    el().h(1.).w_full().fill(t.rule)
}
fn alert(m: &Model, t: Theme) -> El {
    if m.error.is_empty() {
        el()
    } else {
        label(tr(&m.error), 13., 440., t.danger)
            .wrap_anywhere()
            .max_lines(3)
            .role("alert")
            .pt(8.)
    }
}
pub fn view(state: &State, t: Theme, width: f32, height: f32, available: f32, pane: f32) -> El {
    let m = &state.model;
    let centered = col().w_full().h_full().absolute(0., 0.).center();
    // Mochis dims the window by 30% under every dialog, light or dark.
    let dim = centered.fill(Color::BLACK.alpha(if !t.classic || t.dark { 0.30 } else { 0.15 }));
    match m.form.sheet {
        Sheet::Welcome => dim.child(preferences::welcome::view(m, t, width, height)),
        Sheet::Product => dim.child(product::view(state, t, height)),
        Sheet::Documents => dim.child(documents::view(m, t, height)),
        Sheet::Clear => dim.child(
            panel(t, Sheet::Clear, tr("Clear Conversation"), 390., false)
                .padding(20.)
                .gap(12.)
                .child(head(t, tr("Clear this conversation?"), 16., 610.))
                .child(
                    label(
                        tr("The agent forgets everything said so far. The worktree is not touched."),
                        13.,
                        440.,
                        t.muted,
                    )
                    .wrap(),
                )
                .child(alert(m, t))
                .child(footer(m, t, tr("Clear"))),
        ),
        Sheet::Voice => dim.child(voice::view(state, t)),
        Sheet::Peer => dim.child(peer::view(m, t, height)),
        Sheet::RemoveProject => dim.child(remove_project(m, t, height)),
        Sheet::RemoveTask => dim.child(removal(m, t, height)),
        Sheet::Account => col()
            .absolute(0., 0.)
            .w_full()
            .h_full()
            .pl(10.)
            .pb(46.)
            .child(flex())
            .child(account::view(m, t)),
        Sheet::Rename | Sheet::DeleteChat => {
            let delete = m.form.sheet == Sheet::DeleteChat;
            let title = if delete {
                tr("Delete Chat?")
            } else if matches!(m.form.target, Some(Page::Task(_) | Page::RemoteTask(..))) {
                tr("Rename Task")
            } else {
                tr("Rename Chat")
            };
            let mut body = panel(t, m.form.sheet, title, 360., false)
                .padding(20.)
                .gap(12.)
                .child(head(t, title, 14., 600.));
            if delete {
                body = body.child(
                    label(
                        trf("Delete “%@” and its conversation? This can’t be undone.", &[&m.form.name.text]),
                        13.,
                        400.,
                        t.muted,
                    )
                    .wrap_anywhere()
                    .max_lines(4),
                );
            } else {
                body = body.child(
                    input(t, "rename-input", tr("Name"), |f| &mut f.name, &m.form.name)
                        .autofocus()
                        .on_submit(|s: &mut State, tx| s.act(Action::Submit, tx)),
                );
                if let Some(Page::Task(id)) = &m.form.target {
                    let waiting = m.naming(id);
                    body = body.child(
                        t.button(
                            if waiting { tr("Generating…") } else { tr("Generate") },
                            Action::SuggestName(id.clone(), false),
                        )
                        .key("rename-generate")
                        .disabled(waiting),
                    );
                }
            }
            if !m.error.is_empty() {
                body = body.child(alert(m, t))
            }
            dim.child(body.child(footer(m, t, if delete { tr("Delete") } else { tr("Rename") })))
        }
        Sheet::Tray => dim.child(tray_panel::view(m, t, height)),
        Sheet::Search if !t.classic => col()
            .w_full()
            .h_full()
            .absolute(0., 0.)
            .fill(Color::BLACK.alpha(0.30))
            .pt((height * 0.14).max(40.))
            .child(row().w_full().center().child(search::view(m, t, width, height))),
        Sheet::Search => search::view(m, t, width, height),
        Sheet::Commit => git::commit(m, t, width, height),
        Sheet::Discard => dim.child(git::discard(m, t)),
        Sheet::Settings => dim.child(preferences::view(state, t, width, height)),
        Sheet::Project if m.form.picking_icon => {
            dim.child(project::icons(&m.form, t, width, height))
        }
        Sheet::Project => dim.child(project::view(m, t, height)),
        Sheet::PickModel => {
            let right = pane;
            let inset = (available - 810.).max(46.) * 0.5;
            row()
                .absolute(0., 0.)
                .w_full()
                .h_full()
                .child(flex())
                .child(
                    col()
                        .h_full()
                        .pr(right + inset + 12.)
                        .pb(64.)
                        .child(flex())
                        .child(models(m, t)),
                )
        }
        _ => el(),
    }
}

fn removal(m: &Model, t: Theme, height: f32) -> El {
    let preview = m.form.removal.as_deref();
    let deletes = preview.is_some_and(|p| p.plan.linked.is_some());
    let title = if preview.is_none() {
        tr("Review task removal")
    } else if deletes {
        tr("Remove this task?")
    } else {
        tr("Forget this task?")
    };
    let mut card = panel(t, Sheet::RemoveTask, title, 430., false)
        .padding(20.)
        .gap(12.)
        .child(head(t, title, 15., 600.));
    let mut info = col()
        .w_full()
        .gap(10.)
        .max_h(height - 205.)
        .scroll(ScrollSpec::default());
    let paragraph = |s: String| label(s, 13., 420., t.ink).w_full().wrap_anywhere();
    if let Some(preview) = preview {
        let plan = &preview.plan;
        info = info.child(
            label(&plan.worktree, 12., 450., t.muted)
                .wrap_anywhere()
                .w_full(),
        );
        if deletes {
            info=info.child(paragraph(tr("The terminal stops and this folder is deleted. Uncommitted changes will be lost. Cascade deletes the local branch only if it created the branch and Git considers it merged.").into()));
            if plan.tasks.len() > 1 {
                info = info.child(paragraph(trf("All %@ tasks using this folder will be removed.", &[&plan.tasks.len()])));
            }
            for name in plan.tasks.values() {
                info = info.child(paragraph(name.clone()))
            }
            if !preview.holders.is_empty() {
                let names = preview
                    .holders
                    .iter()
                    .map(|h| trf("%@ (PID %@)", &[&h.command, &h.pid]))
                    .collect::<Vec<_>>()
                    .join(", ");
                info = info.child(paragraph(trf("Still open in %@.", &[&names])));
            }
        } else {
            info=info.child(paragraph(trf("Cascade stops the terminal and forgets “%@”. This folder is not a linked worktree of the project and will stay on disk.", &[&plan.tasks.get(&plan.id).map(String::as_str).unwrap_or("this task")])));
        }
        let count = plan.pane_chats.len();
        if count > 0 {
            info = info.child(paragraph(if count == 1 {
                tr("The chat in this task’s pane will also be deleted.").into()
            } else {
                trf("The %@ chats in this task’s pane will also be deleted.", &[&count])
            }))
        }
    } else if m.error.is_empty() {
        info = info.child(paragraph(tr("Checking the worktree and open files…").into()))
    }
    card = card.child(info);
    if !m.error.is_empty() {
        card = card.child(alert(m, t))
    }
    let busy = m.requests.busy;
    let confirm = if busy {
        tr("Working…")
    } else if deletes {
        tr("Remove Task")
    } else {
        tr("Forget Task")
    };
    let mut danger = t;
    danger.accent = t.danger;
    card.child(
        row()
            .w_full()
            .gap(8.)
            .center_y()
            .children(t.classic.then(flex))
            .child(spread(
                t,
                t.push_button(tr("Cancel"), Action::Show(Sheet::Closed), false, busy)
                    .key("cancel"),
            ))
            .child(spread(
                t,
                danger
                    .push_button(confirm, Action::Submit, true, busy || preview.is_none())
                    .key("submit"),
            )),
    )
}

pub(super) fn branches(m: &Model, t: Theme, width: f32, height: f32, sidebar: f32) -> El {
    let f = &m.form;
    let q = f.branch_filter.text.trim().to_lowercase();
    let (count, index) =
        filtered_indices(&f.branches, &q, |name, q| name.to_lowercase().contains(q));
    let keys = index.clone();
    let first = (0..count)
        .map(|i| &f.branches[index(i)])
        .find(|b| !f.uses_existing() || m.branch_owner(b).is_none())
        .cloned();
    let list_height = (34. * count as f32).clamp(60., 306.).min(height - 218.);
    let mut rows = scroll("branch-rows").min_h(list_height).max_h(list_height);
    if count == 0 {
        rows = rows.child(row().w_full().center().h(60.).child(label(
            tr("No branch matches"),
            12.,
            420.,
            t.muted,
        )))
    } else {
        rows = rows.child(
            col()
                .w_full()
                .growth(rune::GrowthSpec::default())
                .virtual_rows(
                    count,
                    34.,
                    move |s: &State, i| std::borrow::Cow::Borrowed(&s.model.form.branches[keys(i)]),
                    move |s: &State, i| {
                        let m = &s.model;
                        let f = &m.form;
                        let name = &f.branches[index(i)];
                        let owner = if f.uses_existing() {
                            m.branch_owner(name)
                        } else {
                            None
                        };
                        let chosen = if f.uses_existing() {
                            &f.work_branch
                        } else {
                            &f.base.text
                        };
                        let mut line = row()
                            .w_full()
                            .h(34.)
                            .center_y()
                            .radius(shape::FIELD)
                            .px(7.)
                            .gap(7.)
                            .hover(t.hover)
                            .child(glyph(
                                if name == chosen { "check" } else { "branch" },
                                14.,
                                if name == chosen { t.accent } else { t.muted },
                            ))
                            .child(
                                label(name, 13., 430., t.ink)
                                    .min_w(0.)
                                    .grow(1.)
                                    .truncate()
                                    .help_when_truncated(name),
                            );
                        if let Some(task) = owner {
                            line = line.child(
                                label(task.label(), 11.5, 420., t.muted)
                                    .max_w(140.)
                                    .truncate(),
                            )
                        } else if f.remote_branches.contains(name) {
                            line = line.child(label(tr("origin"), 11.5, 420., t.muted))
                        } else if f.checkouts.contains_key(name) {
                            line = line.child(label(tr("Checked out"), 11.5, 420., t.muted))
                        }
                        click(line, name, Action::ChooseBase(name.clone()))
                            .disabled(owner.is_some())
                            .opacity(if owner.is_some() { 0.55 } else { 1. })
                    },
                )
                .virtual_rows_version((
                    &f.branch_filter.text,
                    &f.branches,
                    &f.base.text,
                    &f.work_branch,
                    f.uses_existing(),
                )),
        );
    }
    let body = panel(t, Sheet::Task, tr("Choose branch"), 380., true)
        .padding(14.)
        .gap(9.)
        .child(
            t.checkbox(tr("New branch"), !f.uses_existing(), Action::BranchMode, false)
                .key("project-composer-branch-mode")
                .disabled(f.lookup.is_some()),
        )
        .child(label(
            if f.uses_existing() {
                tr("Work on the chosen branch in its own worktree.")
            } else {
                tr("Create a new branch from the one you pick.")
            },
            12.,
            410.,
            t.muted,
        ))
        .child(
            row()
                .w_full()
                .center_y()
                .gap(6.)
                .child(
                    col().min_w(0.).grow(1.).child(
                        input(
                            t,
                            "branch-filter",
                            tr("Filter branches"),
                            |f| &mut f.branch_filter,
                            &f.branch_filter,
                        )
                        .placeholder(tr("Filter branches"), t.muted)
                        .autofocus()
                        .on_input_change(|_: &mut State, tx| {
                            tx.scroll_to_instant("branch-rows", 0., 0.)
                        })
                        .on_submit(move |s: &mut State, tx| {
                            if let Some(b) = &first {
                                s.act(Action::ChooseBase(b.clone()), tx)
                            }
                        }),
                    ),
                )
                .child(if m.requests.pending.contains_key(&Read::FetchBranches) {
                    label(tr("Fetching…"), 11.5, 440., t.muted)
                } else {
                    el()
                }),
        )
        .child(rows);
    col()
        .absolute(0., 0.)
        .w_full()
        .h_full()
        .pl(sidebar.min(width - 396.))
        .pb(68.)
        .child(flex())
        .child(row().w_full().center().child(body))
}

fn remove_project(m: &Model, t: Theme, height: f32) -> El {
    let id = &m.form.project;
    let title = trf("Delete “%@”?", &[&m.form.name.text]);
    let mut card = panel(t, Sheet::RemoveProject, &title, 430., false)
        .padding(20.)
        .gap(12.)
        .child(head(t, &title, 15., 600.));
    let tasks = m
        .library
        .tasks
        .iter()
        .filter(|task| &task.project_id == id)
        .collect::<Vec<_>>();
    let waiting = !m.form.checked_project || m.requests.pending.contains_key(&Read::Tasks);
    let busy = m.requests.busy;
    let explain = if waiting {
        tr("Checking sessions…")
    } else if tasks.is_empty() {
        tr("This deletes the project, its chats and its links from Cascade. The project folder stays on disk.")
    } else {
        tr("Review and remove each session before deleting this project. Each review shows what will be deleted.")
    };
    card = card.child(label(explain, 13., 420., t.ink).w_full().wrap());
    let empty = tasks.is_empty();
    if !waiting && !empty {
        let mut rows = scroll("project-sessions")
            .min_h((tasks.len() as f32 * 33.).min(height - 260.))
            .w_full()
            .gap(5.)
            .max_h(height - 260.);
        for task in tasks {
            rows = rows.child(
                row()
                    .w_full()
                    .center_y()
                    .gap(8.)
                    .child(
                        label(task.label(), 13., 460., t.ink)
                            .truncate()
                            .grow(1.)
                            .min_w(0.),
                    )
                    .child(
                        t.button(tr("Review…"), Action::RemoveTask(task.id.clone()))
                            .key(format!("review-{}", task.id)),
                    ),
            );
        }
        card = card.child(rows)
    }
    if !m.error.is_empty() {
        card = card.child(alert(m, t))
    }
    let mut danger = t;
    danger.accent = t.danger;
    let mut buttons = row()
        .w_full()
        .center_y()
        .gap(8.)
        .children(t.classic.then(flex))
        .child(spread(
            t,
            t.push_button(tr("Cancel"), Action::Show(Sheet::Closed), false, busy)
                .key("cancel"),
        ));
    if waiting && !m.error.is_empty() {
        buttons = buttons.child(spread(t, t.button(tr("Retry"), Action::RemoveProject(id.clone()))))
    } else {
        buttons = buttons.child(spread(
            t,
            danger
                .push_button(
                    tr("Delete Project"),
                    Action::Submit,
                    true,
                    waiting || !empty || busy,
                )
                .key("submit"),
        ))
    }
    card.child(buttons)
}
