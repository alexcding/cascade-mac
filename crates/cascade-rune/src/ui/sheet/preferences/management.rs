use super::*;
use settings::Operation::{self, *};

pub(super) fn confirm(t: Theme, key: &str, name: &str, question: String, op: Operation) -> El {
    let anchor = key.to_owned();
    tap(t, key, name, move |_, tx| {
        let op = op.clone();
        let menu = PopupMenu::new()
            .item(PopupItem::new("cancel", tr("Cancel")))
            .item(PopupItem::new("confirm", question.clone()));
        tx.popup_menu(menu, anchor.clone(), move |s: &mut State, pick, tx| {
            if pick == Some("confirm") {
                s.act(Action::Manage(op), tx)
            }
        })
    })
}
fn worktree_total<'a>(sizes: &Value, mut rows: impl Iterator<Item = &'a Value>) -> Option<u64> {
    rows.try_fold(0u64, |n, w| {
        n.checked_add(sizes[field(w, "path")].as_u64()?)
    })
}

fn file_size(bytes: u64) -> String {
    match bytes {
        0..=999 => trf("%@ bytes", &[&bytes]),
        1_000..=999_999 => format!("{:.0} KB", bytes as f64 / 1e3),
        1_000_000..=999_999_999 => format!("{:.1} MB", bytes as f64 / 1e6),
        _ => format!("{:.2} GB", bytes as f64 / 1e9),
    }
}

pub(super) fn cleanup(m: &Model, t: Theme, mut body: El) -> El {
    let sizes = &m.settings.sizes;
    let mut trees: Vec<_> = list(&m.settings.worktrees)
        .iter()
        .enumerate()
        .filter(|(_, w)| m.unused(w))
        .collect();
    let busy = m.requests.pending.contains_key(&Read::Worktrees);
    let mut header = row()
        .w_full()
        .px(10.)
        .pt(19.)
        .center_y()
        .gap(10.)
        .child(label(tr("Worktree cleanup"), 13., 675., t.ink))
        .child(flex());
    if !trees.is_empty()
        && let Some(total) = worktree_total(sizes, trees.iter().map(|(_, w)| *w))
    {
        header = header.child(label(file_size(total), 13., 650., t.ink).key("worktrees-total"))
    }
    body = body.child(
        header.child(
            t.push_button(
                if busy { tr("Checking…") } else { tr("Refresh") },
                Action::Preferences(Section::Worktrees),
                false,
                busy || m.requests.busy,
            )
            .key("worktrees-refresh"),
        ),
    );
    if trees.is_empty() {
        return if busy || !m.settings.worktrees.is_array() {
            body
        } else {
            body.child(card(t).child(value(t, tr("No worktrees.")).key("tree-status")))
        };
    }
    // Use the sidebar order. A path can still be in use when a cached
    // list disagrees with the sessions we have open, so recheck on action.
    let rank: HashMap<_, _> = m
        .library
        .projects
        .iter()
        .enumerate()
        .map(|(i, p)| (p.info.id.as_str(), i))
        .collect();
    trees.sort_by_key(|(_, w)| {
        let project = field(w, "projectId");
        (
            project.is_empty(),
            rank.get(project).copied().unwrap_or(usize::MAX),
            project.to_owned(),
        )
    });
    let mut group = card(t);
    let mut first = true;
    for project in trees.chunk_by(|a, b| a.1["projectId"] == b.1["projectId"]) {
        let name = field(project[0].1, "projectName");
        if !first {
            group = group.child(rule(t));
        }
        first = false;
        let amount = worktree_total(sizes, project.iter().map(|(_, w)| *w))
            .map(file_size)
            .unwrap_or_else(|| "—".into());
        group = group.child(
            row()
                .w_full()
                .center_y()
                .child(
                    label(
                        if name.is_empty() { tr("No project") } else { name },
                        13.,
                        630.,
                        t.ink,
                    )
                    .truncate()
                    .min_w(0.)
                    .grow(1.),
                )
                .child(value(t, &amount)),
        );
        for &(i, w) in project {
            let path = field(w, "path").to_owned();
            let name = field(w, "branch");
            let amount = sizes[&path]
                .as_u64()
                .map(file_size)
                .unwrap_or_else(|| "—".into());
            let remove = confirm(
                t,
                &format!("cleanup-{i}"),
                tr("Delete"),
                trf("Delete %@ and all uncommitted changes", &[&path]),
                Cleanup(w.clone()),
            )
            .disabled(busy || m.requests.busy);
            let show = tap(t, &format!("tree-{i}"), tr("Show Folder"), move |s, tx| {
                if !s.preview
                    && let Err(e) = tx.open_path(&path)
                {
                    s.model.error = e.to_string()
                }
            });
            group = group.child(rule(t)).child(
                row()
                    .w_full()
                    .pl(16.)
                    .gap(10.)
                    .center_y()
                    .key(format!("worktree-{i}"))
                    .child(
                        label(
                            if name.is_empty() {
                                field(w, "path")
                            } else {
                                name
                            },
                            13.,
                            430.,
                            t.ink,
                        )
                        .min_w(0.)
                        .grow(1.)
                        .truncate()
                        .help(field(w, "path"))
                        .selectable(true),
                    )
                    .child(value(t, &amount))
                    .child(show)
                    .child(remove),
            );
        }
    }
    body.child(group)
}

pub(super) fn forwarders(m: &Model, t: Theme, mut body: El) -> El {
    let settings = &m.settings;
    let projects = list(&settings.forwarders["projects"]);
    if projects.is_empty() {
        return body;
    }
    let pending = m.requests.pending.contains_key(&Read::Forwarders);
    body = body.child(line(
        t,
        tr("Project webhooks"),
        tr("Current status for saved settings."),
        t.button(tr("Refresh"), Action::Preferences(Section::Integrations))
            .disabled(pending),
    ));
    let mut group = card(t);
    for (index, project) in projects.iter().enumerate() {
        let repo = field(project, "repo");
        let state = field(project, "state");
        let status = match state {
            "running" => tr("Forwarding"),
            "starting" => tr("Starting"),
            "off" => tr("Off"),
            "disabled" => tr("Disabled for project"),
            "retrying" => tr("Retrying"),
            "hookExists" => tr("Hook already exists"),
            _ => tr("Unknown"),
        };
        if index > 0 {
            group = group.child(rule(t));
        }
        group = group.child(line(t, field(project, "name"), repo, value(t, status)));
        if state == "hookExists" {
            group = group.child(line(
                t,
                tr("Another forwarder may be using this hook."),
                tr("Fix removes the existing GitHub hook and can stop a teammate’s forwarder."),
                confirm(
                    t,
                    &format!("fix-hook-{index}"),
                    tr("Fix…"),
                    trf("Remove the existing hook for %@ and retry", &[&repo]),
                    FixForwarder(repo.into()),
                )
                .disabled(pending || m.requests.busy || !settings.draft.webhooks),
            ));
        } else if let Some(message) = project["error"].as_str().filter(|s| !s.is_empty()) {
            group = group.child(hint(t, message));
        }
    }
    body.child(group)
}
