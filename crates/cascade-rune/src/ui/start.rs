//! NewSessionView is a destination in the main column, with a composer at its foot.
use super::*;
use rune::{PopupItem, PopupMenu};

fn projects(m: &Model, tx: &mut Tx) {
    let f = &m.form;
    let mut menu = PopupMenu::new();
    if f.sheet == Sheet::Chat {
        menu = menu.item(
            PopupItem::new("none", tr("No Project"))
                .symbol("bubble.left")
                .checked(f.project.is_empty()),
        )
    }
    for p in &m.library.projects {
        menu = menu.item(
            PopupItem::new(&p.info.id, &p.info.name)
                .symbol("folder")
                .checked(p.info.id == f.project),
        )
    }
    if f.sheet == Sheet::Chat || !m.library.projects.is_empty() {
        menu = menu.separator()
    }
    tx.popup_menu(
        menu.item(PopupItem::new("new", tr("New Project…")).symbol("plus")),
        "project-chip",
        |s: &mut State, pick, tx| match pick {
            Some("new") => s.act(Action::Show(Sheet::Project), tx),
            Some(id) => s.act(
                Action::ChooseProject(if id == "none" {
                    String::new()
                } else {
                    id.into()
                }),
                tx,
            ),
            _ => {}
        },
    )
}
fn chip(t: Theme, icon: El, title: &str) -> El {
    row()
        .h(28.)
        .px(10.)
        .gap(5.)
        .radius(shape::capsule(28.))
        .center_y()
        .min_w(0.)
        .shrink()
        .child(icon)
        .child(label(title, 13., 460., t.ink).min_w(0.).truncate().shrink())
        .child(glyph("down", 11., t.muted))
}
fn mode(t: Theme, chat: bool) -> El {
    let mut kit = t.kit().clone();
    kit.ty.ui = TextStyle::new(15., 500.);
    kit.metrics.segmented = Some(rune_kit::SegmentedMetrics {
        height: 40.,
        padding_x: 16.,
        radius: shape::capsule(40.),
        inset: 3.,
        gap: 0.,
    });
    rune_kit::SegmentedControl::new(&[tr("Project"), tr("Chat")], Some(usize::from(chat)))
        .key("new-task-mode")
        .label(tr("Start"))
        // The Mac control is 175 points wide whatever the text rounds to.
        .segment_size(84.5, 40.)
        .segment_key(0, "project-mode")
        .segment_key(1, "chat-mode")
        .on_pick(|s: &mut State, i, tx| {
            s.act(
                Action::Show(if i == 1 { Sheet::Chat } else { Sheet::Task }),
                tx,
            )
        })
        .build(&kit)
}
pub(super) fn view(s: &State, f: &Form, t: Theme, width: f32) -> El {
    let m = &s.model;
    let chat = f.sheet == Sheet::Chat;
    let project = m.library.projects.iter().find(|p| p.info.id == f.project);
    let name = project.map(|p| p.info.name.as_str());
    let missing = !chat && project.is_none_or(|p| p.info.workspace.is_empty());
    let mut bar = row()
        .w_full()
        .h(52.)
        .border_sides([0., 0., 0.5, 0.], t.rule)
        .window_drag()
        .center_y()
        .pl(if m.hide_sidebar { 86. } else { 20. })
        .gap(8.);
    if m.hide_sidebar {
        bar = bar.child(t.toolbar_group().child(t.icon(
            "sidebar-simple-left-wide",
            tr("Show Sidebar"),
            Action::Sidebar,
        )))
    }
    bar = bar.child(label(tr("New Task"), 15., 610., t.ink));
    let mut heading = row().w_full().center();
    let size = (width / 18.).clamp(20., 30.);
    let title = |s: &str| {
        text(s.to_owned())
            .font(TextStyle::new(size, 480.).tracking(-1.25))
            .color(t.ink)
            .truncate()
    };
    if chat {
        heading = heading.child(title(tr("What should we ask?")))
    } else if let Some(name) = name {
        heading = heading
            .child(title(tr("What should we build in ")))
            .child(
                t.popup(
                    "title-project",
                    name,
                    row()
                        .min_w(0.)
                        .shrink()
                        .border_sides([0., 0., 1., 0.], t.muted)
                        .child(title(name).min_w(0.).shrink()),
                    projects,
                ),
            )
            .child(title("?"))
    } else {
        heading = heading.child(title(tr("What should we build?")))
    }
    let mut tray = row()
        .w_full()
        .h(44.)
        .px(8.)
        .center_y()
        .gap(4.)
        // As in TrayShape, extend the fill behind the composer's top corners.
        .child(
            el().absolute(0., 0.)
                .w_full()
                .h(44. + shape::COMPOSER)
                .corners([shape::TRAY, shape::TRAY, 0., 0.])
                .continuous_corners()
                .fill(t.ink.alpha(if t.dark { 0.08 } else { 0.05 })),
        );
    let place = name.unwrap_or(if chat { tr("No Project") } else { tr("Choose Project") });
    tray = tray.child(t.popup(
        "project-chip",
        place,
        chip(
            t,
            glyph(
                if chat && name.is_none() {
                    "bubble-text"
                } else {
                    "folder-2"
                },
                16.,
                t.muted,
            ),
            place,
        ),
        projects,
    ));
    if !chat && !f.branches.is_empty() {
        let title = if !f.uses_existing() {
            trf("New from %@", &[&f.base.text])
        } else if f.work_branch.is_empty() {
            tr("Choose branch").into()
        } else {
            trf("Work on %@", &[&f.work_branch])
        };
        tray = tray.child(
            click(
                chip(t, glyph("branch", 16., t.muted), &title).hover(t.hover),
                tr("Choose branch"),
                Action::BranchPicker(true),
            )
            .key("base-chip"),
        )
    }
    let placeholder = if chat {
        tr("Ask anything")
    } else if f.uses_existing() {
        if f.agent == Agent::Shell {
            tr("Name the session (optional)")
        } else {
            tr("Describe what to do on this branch (optional)")
        }
    } else {
        tr("Describe a task or branch, or paste a pull request, issue or Jira link")
    };
    let edit = f.name.model_id();
    let field = text_input(&f.name, TextStyle::new(15., 420.).lh(18.))
        .w_full()
        .h(36.)
        .px(8.)
        .wrap_anywhere()
        .key("start-field")
        .label(placeholder)
        .placeholder(placeholder, t.muted)
        .color(t.ink)
        .autofocus()
        .read_only(missing || m.requests.busy)
        .on_input_paste(composer::Composer::Start.paste(&f.name))
        .on_edit_opt(move |s: &mut State| {
            let draft = &mut s.model.form.name;
            (draft.model_id() == edit).then_some(draft)
        })
        .on_input_change(|s: &mut State, tx| s.edit_task(tx))
        .on_submit(|s: &mut State, tx| s.act(Action::Submit, tx));
    let field = workspace::attachments(m, field, t);
    let mut controls = row()
        .w_full()
        .gap(4.)
        .center_y()
        .child(
            t.popup(
                "start-attach",
                tr("Add attachment"),
                row()
                    .size(32., 32.)
                    .center()
                    .radius(shape::capsule(32.))
                    .fill(t.hover)
                    .child(glyph("plus-medium", 16., t.muted)),
                composer::first::menu,
            )
            .disabled(missing || m.requests.busy || !f.attachable()),
        )
        .child(flex());
    if !missing {
        let title = match f.agent {
            Agent::Codex => "Codex",
            Agent::Claude => "Claude Code",
            Agent::Shell => tr("Shell only"),
        };
        let icon = if f.agent == Agent::Shell {
            glyph("tool-terminal", 16., t.ink)
        } else {
            symbols::agent(f.agent.provider(), t)
        };
        let mut name = title.to_string();
        if let Some(pick) = m.start_selection(f.agent) {
            let row = f.catalog(f.agent).iter().find(|v| v["slug"] == pick.slug);
            let model = row.and_then(|v| v["name"].as_str()).unwrap_or(&pick.slug);
            let short = if f.agent == Agent::Claude {
                "Claude"
            } else {
                title
            };
            name = if chat || model.to_lowercase().contains(&short.to_lowercase()) {
                model.to_owned()
            } else {
                format!("{short} {model}")
            };
            if let Some((_, label)) = row
                .into_iter()
                .flat_map(menu::efforts)
                .find(|(id, _)| *id == pick.effort)
            {
                name.push_str(" · ");
                name.push_str(label);
            }
        }
        controls = controls.child(click(
            chip(t, icon, &name)
                .key("agent-chip")
                .hover(t.hover)
                .disabled(m.requests.busy)
                .help(tr("Choose Agent and Model")),
            &name,
            Action::StartPicker(true),
        ))
    }
    if chat && f.models.is_empty() && !m.requests.pending.contains_key(&Read::Models) {
        controls = controls.child(
            text_input(&f.model, TextStyle::new(13., 430.))
                .key("start-model")
                .label(tr("Model ID"))
                .placeholder(tr("Model ID"), t.muted)
                .single_line()
                .w(112.)
                .h(26.)
                .px(6.)
                .pt(5.)
                .radius(shape::FIELD)
                .continuous_corners()
                .fill(t.hover)
                .color(t.ink)
                .on_edit(|s: &mut State| &mut s.model.form.model),
        )
    }
    let task_hint = m.start_hint();
    let task_error = task_hint.as_ref().is_some_and(|(_, error)| *error);
    let retry = f.lookup.as_ref().is_some_and(|l| l.retry());
    let active = !m.requests.busy
        && (!task_error || retry)
        && !missing
        && f.complete()
        && !m.waiting_for_launch()
        && (!f.uses_existing() || m.branch_owner(&f.work_branch).is_none())
        && !m.requests.pending.contains_key(&Read::Branches);
    controls = controls
        .child(t.microphone(s, voice::Composer::Start))
        .child(
            click(
                row()
                    .key("start-submit")
                    .size(32., 32.)
                    .radius(shape::capsule(32.))
                    .center()
                    .press_scale(0.94)
                    .fill(if active { t.ink } else { t.ink.alpha(0.18) })
                    .child(glyph("arrow-up", 18., t.surface)),
                if chat {
                    tr("Start Chat")
                } else if retry {
                    tr("Retry lookup")
                } else {
                    tr("Create Session")
                },
                Action::Submit,
            )
            .disabled(!active),
        );
    let hint = if !m.error.is_empty() && m.form.parent.is_none() {
        m.error.clone()
    } else if missing {
        tr("Add a project with a folder to start sessions in it.").into()
    } else if f.staging() {
        tr("Preparing image…").into()
    } else if f.agent == Agent::Shell && !f.start_images().is_empty() {
        tr("Choose an agent or remove the attached images to start a shell.").into()
    } else if chat {
        trf("The agent works in %@. It asks before running tools.", &[&name.map(|n| trf("%@’s folder as it is", &[&n]))
                .unwrap_or_else(|| "a folder of the chat's own".into())])
    } else if m.waiting_for_launch() {
        tr("Checking saved model…").into()
    } else {
        task_hint.map(|(hint, _)| hint).unwrap_or_default()
    };
    let mut footer = col().w_full().max_w(810.);
    if let Some(edit) = f.lookup.as_ref().and_then(|l| l.manual()) {
        footer = footer.child(
            row().w_full().px(14.).mb(6.).child(
                text_input(edit, TextStyle::new(13., 420.))
                    .key("pull-request-branch")
                    .label(tr("Branch for that pull request"))
                    .placeholder(tr("Branch for that pull request"), t.muted)
                    .single_line()
                    .w_full()
                    .h(30.)
                    .px(10.)
                    .pt(6.)
                    .radius(shape::FIELD)
                    .continuous_corners()
                    .fill(t.hover)
                    .color(t.ink)
                    .read_only(m.requests.busy)
                    .on_edit_opt(|s: &mut State| s.model.form.lookup.as_mut()?.manual_mut())
                    .on_input_change(|s: &mut State, _| s.model.error.clear())
                    .on_submit(|s: &mut State, tx| s.act(Action::Submit, tx)),
            ),
        );
    }
    let footer = footer
        .child(
            label(
                hint,
                12.,
                430.,
                if m.error.is_empty() && !task_error {
                    t.muted
                } else {
                    t.danger
                },
            )
            .min_h(16.)
            .w_full()
            .wrap_anywhere()
            .max_lines(2)
            .px(14.)
            .mb(6.),
        )
        .child(row().w_full().px(14.).child(tray))
        .child(
            t.composer(s, voice::Composer::Start, field, controls)
                .on_drop_files(composer::first::drop_files),
        );
    let footer = workspace::completion::suggestions(
        m,
        t,
        composer::Composer::Start,
        col().w_full().max_w(810.).center().gap(5.),
        footer,
    );
    col()
        .key("start-task")
        .instant_changes()
        .grow(1.)
        .min_w(0.)
        .h_full()
        .on_escape(|s: &mut State, tx| s.act(Action::Show(Sheet::Closed), tx))
        .child(bar)
        .child(
            col()
                .w_full()
                .grow(1.)
                .px(52.)
                .pt(28.)
                .pb(16.)
                .items_center()
                .child(flex())
                .child(heading.key(if chat { "new-chat" } else { "new-session" }))
                .child(
                    row()
                        .pt(16.)
                        .center()
                        .child(mode(t, chat).animated_changes()),
                )
                .child(flex())
                .child(footer),
        )
}
