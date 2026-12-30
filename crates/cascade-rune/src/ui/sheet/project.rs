use super::*;
use crate::git_client::EDITORS;
use crate::remote::projects::Command as Folder;
fn heading(t: Theme, title: &str) -> El {
    label(title, 13., 600., t.muted)
}
fn hint(t: Theme, value: &str) -> El {
    text(value.to_owned())
        .font(TextStyle::new(13., 400.).lh(18.))
        .wrap()
        .w_full()
        .color(t.ink.alpha(0.37))
        .pt(1.)
}
fn section(t: Theme, name: &str) -> El {
    col()
        .w_full()
        .pt(16.)
        .child(rule(t))
        .child(label(name, 13., 610., t.ink).pt(16.).pb(11.))
}
fn edit(
    t: Theme,
    key: &str,
    name: &str,
    get: fn(&mut Form) -> &mut TextEdit,
    value: &TextEdit,
) -> El {
    input(t, key, name, get, value).on_submit(|s: &mut State, tx| s.act(Action::Submit, tx))
}
fn ide(m: &Model, tx: &mut Tx) {
    let menu = PopupMenu::new().items(
        EDITORS
            .iter()
            .filter(|(id, _)| m.form.peer_project().is_none() || *id != "custom")
            .map(|&(id, title)| {
                PopupItem::new(if id.is_empty() { "none" } else { id }, title)
                    .checked(m.form.ide == id)
            }),
    );
    tx.popup_menu(menu, "project-ide", |s: &mut State, pick, tx| {
        if let Some(id) = pick {
            s.act(
                Action::Editor(if id == "none" {
                    String::new()
                } else {
                    id.into()
                }),
                tx,
            )
        }
    })
}
fn choose_script(m: &Model, tx: &mut Tx) {
    let workspace = m.form.folder();
    if workspace.is_empty() {
        return;
    }
    let project = m.form.project.clone();
    let mut options = rune::FileDialogOptions::new();
    options.directory = Some(workspace.clone().into());
    tx.open_file(options, move |s: &mut State, result, _| {
        let f = &s.model.form;
        if f.sheet != Sheet::Project
            || !f.editing
            || f.project != project
            || f.folder() != workspace
        {
            return;
        }
        match result {
            Ok(Some(path)) => {
                let root = std::path::Path::new(&workspace).canonicalize();
                let file = path.canonicalize();
                let relative = root.ok().zip(file.ok()).and_then(|(root, file)| {
                    file.strip_prefix(root).ok()?.to_str().map(str::to_owned)
                });
                let Some(rel) = relative.filter(|p| !p.is_empty()) else {
                    s.model.error =
                        tr("Choose a script inside this project so each worktree has a copy.").into();
                    return;
                };
                let original = f.worktree_setup.text.clone();
                s.model
                    .requests
                    .pending
                    .retain(|r, _| !matches!(r, Read::Setup(..)));
                s.read(Read::Setup(workspace, rel, original), false)
            }
            Err(e) => s.model.error = e.to_string(),
            _ => {}
        }
    })
}
fn choose(_: &Model, tx: &mut Tx) {
    tx.open_folder(
        rune::FileDialogOptions::new(),
        |s: &mut State, result, tx| match result {
            Ok(Some(path)) if s.model.form.peer.is_none() => {
                s.act(Action::Folder(path.to_string_lossy().into()), tx)
            }
            Err(e) => s.model.error = e.to_string(),
            _ => {}
        },
    )
}
fn folder_source(t: Theme, create: bool) -> El {
    let mut kit = t.kit().clone();
    kit.ty.ui = TextStyle::new(13., 450.);
    if let Some(look) = kit.metrics.segmented_look.as_mut() {
        look.indicator_fill = t.accent;
        look.active_ink = Color::WHITE;
        look.inactive_ink = t.ink;
        look.flat = true;
    }
    kit.metrics.segmented = Some(rune_kit::SegmentedMetrics {
        height: 24.,
        padding_x: 10.,
        radius: shape::capsule(24.),
        inset: 0.,
        gap: 0.,
    });
    rune_kit::SegmentedControl::new(
        &[tr("Existing Folder"), tr("New Folder")],
        Some(usize::from(create)),
    )
    .key("project-folder-source")
    .label(tr("Project Folder"))
    .fit()
    .segment_size(113.5, 24.)
    .segment_key(0, "existing-folder")
    .segment_key(1, "new-folder")
    .on_pick(|s: &mut State, i, tx| s.act(Action::FolderMode(i == 1), tx))
    .build(&kit)
}
pub(in crate::ui) fn view(m: &Model, t: Theme, height: f32) -> El {
    let f = &m.form;
    if let Some(p) = f.peer_project()
        && p.browsing
    {
        return folders(m, t, p, height);
    }
    let icon = if f.icon.is_empty() {
        "folder-2"
    } else {
        &f.icon
    };
    let icon_button = click(
        row()
            .size(46., 26.)
            .radius(shape::capsule(26.))
            .center()
            .fill(t.hover)
            .hover(t.selected)
            .child(glyph(icon, 17., t.ink)),
        tr("Project Icon"),
        Action::IconPicker(true),
    )
    .key("project-icon");
    let title = if f.editing {
        tr("Project Settings")
    } else {
        tr("New Project")
    };
    let remote_title = f
        .peer
        .as_ref()
        .and_then(|d| m.peer(&d.peer))
        .map(|peer| trf("New Project on %@", &[&field(peer, "name")]));
    let title = remote_title.as_deref().unwrap_or(title);
    let mut fields = col()
        .w_full()
        .child(
            label(
                if f.project_page() { tr("Project") } else { title },
                13.,
                700.,
                t.ink,
            )
            .truncate()
            .w_full()
            .pb(16.),
        )
        .child(heading(t, tr("Project Name")))
        .child(
            row()
                .w_full()
                .center_y()
                .gap(8.)
                .pt(5.)
                .pb(14.)
                .child(icon_button)
                .child(col().min_w(0.).grow(1.).child(
                    edit(t, "project-name", tr("Project Name"), |f| &mut f.name, &f.name).autofocus(),
                )),
        )
        .child(heading(t, tr("Project Folder")));
    if !f.editing {
        fields = fields.child(row().pt(5.).pb(8.).child(folder_source(t, f.create_folder)))
    }
    let path = if f.create_folder {
        edit(
            t,
            "project-location",
            tr("Location"),
            |f| &mut f.location,
            &f.location,
        )
    } else {
        input(
            t,
            "project-workspace",
            tr("Project Folder"),
            |f| &mut f.path,
            &f.path,
        )
        .on_input_change(|s: &mut State, _| {
            let f = &mut s.model.form;
            f.needs_git = false;
            f.init_git = false;
            f.repo = TextEdit::default();
            f.detected_path.clear();
            s.model
                .requests
                .pending
                .retain(|r, _| !matches!(r, Read::Detect(..)))
        })
        .on_submit(|s: &mut State, tx| s.act(Action::DetectFolder(false), tx))
    };
    fields = fields.child(
        row()
            .w_full()
            .center_y()
            .gap(8.)
            .child(col().min_w(0.).grow(1.).child(path))
            .child({
                let button = row()
                    .h(24.)
                    .px(11.)
                    .radius(shape::capsule(24.))
                    .center()
                    .fill(t.hover)
                    .child(label(tr("Choose…"), 13., 440., t.ink));
                if let Some(peer) = &f.peer {
                    click(button, tr("Choose…"), Action::PeerFolder(Folder::Browse))
                        .key("choose-folder")
                        .disabled(peer.wait.is_some())
                } else {
                    t.popup("choose-folder", tr("Choose…"), button, choose)
                }
            }),
    );
    let note = if f.create_folder {
        if f.name.text.trim().is_empty() || f.location.text.is_empty() {
            tr("Creates a folder named after the project, as a git repository with a first commit.")
                .into()
        } else {
            trf("Creates %@ as a git repository with a first commit.", &[&f.folder()])
        }
    } else if !f.repo.text.is_empty() {
        trf("GitHub repo: %@", &[&f.repo.text])
    } else {
        tr("Sets the terminal's working directory; the GitHub repo is auto-detected from its git origin.").into()
    };
    if f.editing {
        fields=fields.child(heading(t,tr("GitHub repository")).pt(12.))
            .child(row().w_full().gap(8.).center_y().pt(5.)
                .child(col().min_w(0.).grow(1.).child(edit(t,"project-repo",tr("GitHub repository"),|f|&mut f.repo,&f.repo)))
                .child(t.push_button(tr("Detect"),Action::DetectFolder(false),false,f.path.text.trim().is_empty()).key("detect-repo")))
            .child(t.checkbox(tr("Forward GitHub webhooks"),f.forward_webhooks,Action::ProjectWebhooks,f.repo.text.trim().is_empty()).key("project-forward-webhooks").pt(10.))
            .child(hint(t,tr("Adds a webhook while Cascade runs. Requires admin access and only one person can forward a repository at a time.")).pt(6.));
    } else {
        fields = fields.child(hint(t, &note).pt(6.))
    }
    if !f.create_folder && f.needs_git {
        fields = fields
            .child(
                label(
                    tr("This folder isn’t a git repository. Sessions run in git worktrees."),
                    13.,
                    440.,
                    t.danger,
                )
                .wrap()
                .pt(6.),
            )
            .child(
                t.checkbox(
                    tr("Initialize a git repository and commit the folder’s files"),
                    f.init_git,
                    Action::GitInit,
                    false,
                )
                .key("project-init-git")
                .pt(6.),
            );
    }
    let selected = EDITORS
        .iter()
        .find(|(id, _)| *id == f.ide)
        .map(|(_, name)| *name)
        .unwrap_or(&f.ide);
    fields=fields.child(section(t,tr("Jira"))).child(heading(t,tr("Project Key")))
        .child(row().w_full().pt(5.).child(edit(t,"project-key",tr("Project Key"),|f|&mut f.jira,&f.jira).on_input_change(|s:&mut State,_|{
            let f=&mut s.model.form;
            f.jira.text.make_ascii_uppercase()
        })))
        .child(hint(t,tr("Sets the Jira project for Tickets and Sprint Board. Use a filter clause, such as component = iOS, to narrow results.")).pt(6.))
        ;
    if f.editing {
        fields = fields
            .child(
                t.checkbox(
                    tr("Show board"),
                    f.board_enabled,
                    Action::ProjectBoard,
                    f.jira.text.trim().is_empty(),
                )
                .key("project-board-enabled")
                .pt(10.),
            )
            .child(section(t, tr("GitHub Issues")))
            .child(
                t.checkbox(
                    tr("Show the repository’s issues in Tickets"),
                    f.issues_enabled,
                    Action::ProjectIssues,
                    f.repo.text.trim().is_empty(),
                )
                .key("project-issues-enabled"),
            );
    }
    fields = fields
        .child(section(t, tr("Editor")))
        .child(heading(t, tr("IDE")))
        .child(
            row().pt(5.).child(
                t.popup(
                    "project-ide",
                    tr("IDE"),
                    row()
                        .h(24.)
                        .min_w(138.)
                        .px(8.)
                        .gap(12.)
                        .center_y()
                        .radius(shape::capsule(24.))
                        .fill(t.hover)
                        .child(label(selected, 13., 430., t.ink))
                        .child(flex())
                        .child(glyph("switch", 14., t.ink)),
                    ide,
                ),
            ),
        )
        .child(hint(t, if f.editing {tr("The editor used to open session worktrees.")}else{tr("The editor used to open session worktrees. Set a launch target in Project Settings.")}).pt(6.));
    if f.ide == "custom" && f.peer_project().is_none() {
        fields = fields
            .child(heading(t, tr("Command Template")).pt(14.))
            .child(row().pt(5.).w_full().child(edit(
                t,
                "project-command",
                tr("Command Template"),
                |f| &mut f.command,
                &f.command,
            )))
            .child(hint(t, tr("Use {path} for the checkout location.")).pt(6.))
    }
    if f.editing {
        let multiline =
            |key: &str, title: &str, value: &TextEdit, get: fn(&mut Form) -> &mut TextEdit| {
                text_input(value, TextStyle::new(12., 400.))
                    .key(key)
                    .label(title)
                    .w_full()
                    .h(64.)
                    .padding(6.)
                    .radius(shape::FIELD)
                    .fill(t.control)
                    .border(t.hairline(), t.rule)
                    .focus_border(t.accent)
                    .color(t.ink)
                    .on_edit(move |s: &mut State| get(&mut s.model.form))
            };
        fields = fields
            .child(heading(t, tr("Relative launch target")).pt(12.))
            .child(row().pt(5.).w_full().child(edit(
                t,
                "project-target",
                tr("Relative launch target"),
                |f| &mut f.ide_target,
                &f.ide_target,
            )))
            .child(hint(t, tr("Leave blank to detect the Xcode target.")).pt(6.))
            .child(section(t, tr("New session worktrees")))
            .child(
                row()
                    .w_full()
                    .center_y()
                    .pb(5.)
                    .child(heading(t, tr("Setup script")))
                    .child(flex())
                    .child(
                        t.popup(
                            "choose-script",
                            tr("Choose setup script"),
                            row()
                                .h(24.)
                                .center()
                                .px(11.)
                                .radius(shape::capsule(24.))
                                .fill(t.hover)
                                .hover(t.selected)
                                .child(label(tr("Choose…"), 12., 460., t.ink)),
                            choose_script,
                        )
                        .disabled(f.folder().is_empty()),
                    ),
            )
            .child(multiline(
                "project-worktree-setup",
                tr("Setup script"),
                &f.worktree_setup,
                |f| &mut f.worktree_setup,
            ))
            .child(
                hint(
                    t,
                    tr("Runs in each new worktree in the background. Failures appear in Activity."),
                )
                .pt(6.),
            )
            .child(heading(t, tr("Copy ignored files")).pt(12.).pb(5.))
            .child(multiline(
                "project-worktree-include",
                tr("Copy ignored files"),
                &f.worktree_include,
                |f| &mut f.worktree_include,
            ))
            .child(
                hint(
                    t,
                    tr("Enter one pattern per line. Leave blank for the Worktrees defaults."),
                )
                .pt(6.),
            )
    }
    if f.project_page() {
        let bar = row()
            .w_full()
            .h(52.)
            .px(16.)
            .center_y()
            .gap(8.)
            .window_drag()
            .pl(if m.hide_sidebar { 86. } else { 20. })
            .child(label(title, 14., 620., t.ink).min_w(40.).shrink().truncate())
            .child(footer(
                m,
                t,
                if crate::ui::dashboard::longer(&[(tr("Save Project"), 12), (tr("Revert"), 6)]) > 30. {
                    tr("Save")
                } else {
                    tr("Save Project")
                },
            )
            .grow(1.));
        let mut page = col()
            .key("project-settings-page")
            .grow(1.)
            .min_w(0.)
            .h_full()
            .fill(t.surface)
            .on_escape(cancel)
            .child(bar)
            .child(rule(t));
        if !m.error.is_empty() {
            page = page.child(alert(m, t));
        }
        return page.child(
            col()
                .key("project-fields")
                .w_full()
                .grow(1.)
                .min_h(0.)
                .scroll(ScrollSpec::default())
                .child(fields.padding(24.)),
        );
    }
    let mut card = panel(
        t,
        Sheet::Project,
        title,
        if f.editing { 510. } else { 440. },
        false,
    )
    .padding(24.);
    let room = height - 128. - if m.error.is_empty() { 0. } else { 62. };
    card = card.child(
        col()
            .key("project-fields")
            .w_full()
            .max_h(room)
            .scroll(ScrollSpec::default())
            .child(fields),
    );
    if !m.error.is_empty() {
        card = card.child(alert(m, t))
    }
    let action = if f.peer.as_ref().is_some_and(|d| d.wait.is_some()) {
        tr("Waiting…")
    } else if f.editing {
        tr("Save Project")
    } else {
        tr("Save")
    };
    card.child(footer(m, t, action).pt(20.))
}

const GROUPS: &[(&str, &[&str])] = &[
    (
        "Objects",
        &[
            "book",
            "briefcase",
            "cube",
            "hammer",
            "paintbrush",
            "tray",
            "gear",
            "link",
        ],
    ),
    (
        "Nature",
        &["leaf", "globe", "atom", "bolt", "star", "heart", "map"],
    ),
    (
        "Technology",
        &[
            "laptop",
            "terminal",
            "display",
            "keyboard",
            "printer",
            "headphones",
            "camera",
            "iphone",
            "network",
            "server.rack",
            "cpu",
            "icloud",
        ],
    ),
    (
        "Communication",
        &[
            "message",
            "envelope",
            "phone",
            "bell",
            "paperplane",
            "person",
            "person.2",
            "quote.bubble",
        ],
    ),
];
pub(super) fn icons(f: &Form, t: Theme, width: f32, height: f32) -> El {
    let search = text_input(&f.icon_query, TextStyle::new(13., 420.))
        .key("icon-search")
        .label(tr("Search icons"))
        .autofocus()
        .single_line()
        .placeholder(tr("Search…"), t.muted)
        .on_edit(|s: &mut State| &mut s.model.form.icon_query)
        .min_w(0.)
        .grow(1.)
        .color(t.ink);
    let mut side = col()
        .w(200.)
        .h_full()
        .fill(t.hover)
        .px(10.)
        .pt(14.)
        .gap(2.)
        .child(
            row()
                .w_full()
                .h(28.)
                .px(8.)
                .center_y()
                .gap(6.)
                .radius(shape::capsule(28.))
                .fill(t.hover)
                .mb(8.)
                .child(glyph("magnifying-glass", 14., t.muted))
                .child(search),
        );
    let mut tiles = col().w_full().gap(6.);
    let mut symbols = Vec::new();
    for (i, name) in std::iter::once(tr("All"))
        .chain(GROUPS.iter().map(|g| g.0))
        .enumerate()
    {
        let name = tr(name);
        side = side.child(click(
            row()
                .w_full()
                .h(30.)
                .radius(shape::FIELD)
                .continuous_corners()
                .center_y()
                .px(10.)
                .fill(if i == f.scope {
                    t.selected
                } else {
                    t.hover.alpha(0.)
                })
                .child(label(name, 13., 450., t.ink)),
            name,
            Action::Scope(i),
        ))
    }
    for (i, (_, group)) in GROUPS.iter().enumerate() {
        if f.scope == 0 || f.scope == i + 1 {
            symbols.extend_from_slice(group)
        }
    }
    let query = f.icon_query.text.trim().to_lowercase();
    symbols.retain(|name| name.contains(&query));
    if symbols.is_empty() {
        tiles = tiles.child(label(tr("No results"), 13., 430., t.muted))
    }
    for group in symbols.chunks(9) {
        let mut line = row().gap(8.);
        for &name in group {
            line = line.child(
                click(
                    row()
                        .size(48., 44.)
                        .radius(9.)
                        .center()
                        .hover(t.selected)
                        .child(glyph(name, 24., t.ink)),
                    name,
                    Action::ProjectIcon(name.into()),
                )
                .key(format!("symbol-{name}")),
            )
        }
        tiles = tiles.child(line)
    }
    panel(
        t,
        Sheet::Project,
        tr("Project Icon"),
        760f32.min(width - 24.),
        false,
    )
    .h(460f32.min(height - 88.))
    .child(
        row().grow(1.).w_full().child(side).child(
            col()
                .grow(1.)
                .padding(20.)
                .gap(18.)
                .child(label(tr("Project Icon"), 16., 630., t.ink))
                .child(tiles),
        ),
    )
    .child(rule(t))
    .child(
        row()
            .w_full()
            .padding(14.)
            .child(t.push_button(
                tr("Use Folder"),
                Action::ProjectIcon(String::new()),
                false,
                f.icon.is_empty(),
            ))
            .child(flex())
            .child(
                t.icon("cross-small", tr("Close"), Action::IconPicker(false))
                    .key("icon-close"),
            ),
    )
}

fn folders(m: &Model, t: Theme, project: &remote::projects::ProjectForm, height: f32) -> El {
    let peer = m.form.peer.as_ref().unwrap();
    let name = m
        .peer(&peer.peer)
        .map(|p| field(p, "name"))
        .unwrap_or_default();
    let busy = peer.wait.is_some();
    let directory = project.directory.as_ref();
    let title = trf("Choose a folder on %@", &[&name]);
    let up = t
        .icon(
            "arrow-up",
            tr("Enclosing Folder"),
            Action::PeerFolder(Folder::Up),
        )
        .key("peer-up")
        .disabled(busy || directory.is_none_or(|d| d.parent.is_none()));
    let home = t
        .button(tr("Home"), Action::PeerFolder(Folder::Home))
        .key("peer-home")
        .disabled(busy || directory.is_none());
    let mut body = panel(t, Sheet::Project, &title, 452., false)
        .padding(20.)
        .gap(12.)
        .child(label(&title, 14., 620., t.ink).truncate().w_full())
        .child(
            row()
                .w_full()
                .center_y()
                .gap(6.)
                .child(up)
                .child(home)
                .child(
                    label(
                        if busy {
                            tr("Opening folder…")
                        } else {
                            directory.map_or(tr("Select a folder"), |d| &d.path)
                        },
                        13.,
                        480.,
                        t.ink,
                    )
                    .key("peer-current-directory")
                    .grow(1.)
                    .min_w(0.)
                    .truncate(),
                ),
        );
    let count = directory.map_or(0, |d| d.folders.len());
    let viewport = col()
        .key("peer-directory")
        .w_full()
        .h((height - 238.).clamp(120., 286.))
        .radius(shape::FIELD)
        .clip_rounded(shape::FIELD)
        .border(t.hairline(), t.rule)
        .fill(t.control)
        .scroll(ScrollSpec::default());
    let content = if count == 0 {
        row().w_full().center().pt(40.).child(label(
            if busy {
                tr("Loading…")
            } else if directory.is_some() {
                tr("No subfolders")
            } else {
                tr("Folder unavailable")
            },
            13.,
            440.,
            t.muted,
        ))
    } else {
        col().w_full().virtual_rows(
            count,
            30.,
            |_: &State, i| std::borrow::Cow::Owned(format!("peer-folder-{i}")),
            move |s: &State, i| {
                let Some(project) = s.model.form.peer_project() else {
                    return el();
                };
                let Some(name) = project
                    .directory
                    .as_ref()
                    .and_then(|dir| dir.folders.get(i))
                else {
                    return el();
                };
                let selected = project.selected.as_ref() == Some(name);
                let action = if selected {
                    Folder::Enter(name.clone())
                } else {
                    Folder::Select(name.clone())
                };
                row()
                    .w_full()
                    .h(30.)
                    .px(4.)
                    .gap(3.)
                    .center_y()
                    .disabled(busy)
                    .child(
                        click(
                            row()
                                .grow(1.)
                                .min_w(0.)
                                .center_y()
                                .h(26.)
                                .px(6.)
                                .gap(8.)
                                .radius(shape::FIELD)
                                .fill(if selected { t.selected } else { t.control })
                                .hover(t.hover)
                                .child(glyph("folder-2", 16., t.accent))
                                .child(label(name, 13., 450., t.ink).min_w(0.).truncate()),
                            name,
                            Action::PeerFolder(action),
                        )
                        .key(format!("select-peer-folder-{i}"))
                        .a11y_selected(selected),
                    )
                    .child(
                        t.icon(
                            "chevron-right",
                            tr("Open Folder"),
                            Action::PeerFolder(Folder::Enter(name.clone())),
                        )
                        .key(format!("open-peer-folder-{i}")),
                    )
            },
        )
    };
    body = body.child(viewport.child(content));
    if !m.error.is_empty() {
        body = body.child(alert(m, t))
    }
    body.child(
        row()
            .w_full()
            .gap(8.)
            .center_y()
            .child(flex())
            .child(
                t.button(tr("Cancel"), Action::PeerFolder(Folder::Cancel))
                    .key("cancel-folder"),
            )
            .child(
                t.push_button(
                    tr("Choose"),
                    Action::PeerFolder(Folder::Choose),
                    true,
                    busy || directory.is_none(),
                )
                .key("choose-peer-folder"),
            ),
    )
}
