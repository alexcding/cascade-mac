use super::*;
use crate::model::{Agent, Model};
use Action::*;
mod ansi;
mod changes;
mod chat_tab;
pub(super) mod completion;
mod find;
mod history;
mod prompt;
pub(super) mod quick;
mod shared;
mod tree;

pub fn view(s: &State, cx: &mut Cx<State>, t: Theme, width: f32) -> El {
    let m = &s.model;
    if m.work.terminal {
        return terminal(s, t, None);
    }
    let mut body = col().key("conversation").w_full().grow(1.).min_h(0.);
    let thread = cascade_chat_view::rune_chat::view(s, cx);
    body = body.child(
        col()
            .fill(t.surface)
            .key(format!(
                "transcript-{:?}-{}-{}",
                m.page, t.dark, m.prefs.chat_zoom
            ))
            .w_full()
            .grow(1.)
            .min_h(0.)
            .on_layout_tx(move |s: &mut State, [_, _, w, h], tx| {
                s.chat
                    .configure((w, h), t.dark, t.background, s.model.prefs.chat_body());
                tx.instant()
            })
            .child(thread),
    );
    if let Some(card) = quick::card(s, t, width) {
        body = body.child(card)
    }
    if matches!(m.page, Page::RemoteChat(..)) {
        return body.child(row().w_full().py(14.).center().child(label(
            tr("Chat on paired Mac · Read only"),
            12.,
            440.,
            t.muted,
        )));
    }
    if let Some(p) = &m.agent_prompt {
        return body.child(prompt::card(p, t, m.requests.busy));
    }
    if let Some(menu) = s.choices.shown.as_ref()
        && (m.task().is_some()
            || s.paired_recipient()
                .is_some_and(|(_, status)| !session::asking(status)))
    {
        return body.child(prompt::choices(
            menu,
            &s.choices.edit,
            t,
            s.choices.waiting() || m.requests.busy,
        ));
    }
    if let Some(rec) = s.mobile_recording(false) {
        return body.child(shared::chat(s, t, rec));
    }
    if let Some(c) = m.thread() {
        if let Some(p) = &m.work.approval {
            return body.child(prompt::chat_card(p, t, m.requests.busy, false));
        }
        let input = message_field(
            m,
            t,
            match field(&c["modelSelection"], "provider") {
                "codex" => trf("Ask %@ anything", &[&"Codex"]),
                "claudeAgent" => trf("Ask %@ anything", &[&"Claude"]),
                _ => tr("Ask anything").into(),
            },
        );
        let full = c["runtimeMode"] == "full-access";
        let plan = c["interactionMode"] == "plan";
        let level = if full { tr("Full access") } else { tr("Ask first") };
        let color = if full { t.warn } else { t.ink };
        let mut controls = row()
            .w_full()
            .center_y()
            .gap(4.)
            .child(
                t.icon("plus-medium", tr("Add files or change mode"), Pick(Picker::Add))
                    .key("attach")
                    .size(32., 32.)
                    .radius(shape::capsule(32.))
                    .fill(t.selected),
            )
            .child(
                click(
                    row()
                        .key("permission")
                        .h(28.)
                        .radius(shape::capsule(28.))
                        .px(7.)
                        .center_y()
                        .gap(5.)
                        .hover(t.hover)
                        .child(glyph(if full { "shield" } else { "hand" }, 16., color))
                        .child(
                            label(level, 12.5, 470., color)
                                .truncate()
                                .min_w(0.)
                                .shrink(),
                        )
                        .child(glyph("down", 10., t.muted)),
                    level,
                    Pick(Picker::Permission),
                )
                .min_w(0.)
                .shrink(),
            );
        if plan {
            controls = controls.child(
                t.button(tr("Plan"), Choose(Choice::Plan(false)))
                    .key("exit-plan"),
            )
        }
        controls = controls.child(flex()).child(
            click(
                row()
                    .key("model-picker")
                    .h(30.)
                    .px(7.)
                    .radius(shape::capsule(30.))
                    .gap(6.)
                    .center_y()
                    .hover(t.hover)
                    .child(symbols::agent(field(&c["modelSelection"], "provider"), t))
                    .child(
                        label(
                            if c["modelSelection"]["model"].is_string() {
                                menu::Preset::from_chat(&c["modelSelection"]).display()
                            } else {
                                tr("Choose Model").to_owned()
                            },
                            13.,
                            500.,
                            t.ink,
                        )
                        .truncate()
                        .min_w(0.)
                        .shrink(),
                    )
                    .child(glyph("down", 11., t.muted)),
                tr("Choose Model"),
                Show(Sheet::PickModel),
            )
            .min_w(0.)
            .shrink(),
        );
        let input = attachments(m, input, t);
        let ready = !m.work.draft.text.trim().is_empty() || !m.images().is_empty();
        let stop = m.work.working && !ready;
        let active = (stop || ready) && !m.requests.busy && !s.staging_image(&m.work.draft);
        controls = controls
            .child(t.microphone(s, voice::Composer::Main))
            .child(click(
                row()
                    .key("send")
                    .disabled(!active)
                    .size(32., 32.)
                    .center()
                    .radius(shape::capsule(32.))
                    .press_scale(0.94)
                    .fill(if active { t.ink } else { t.ink.alpha(0.18) })
                    .child(glyph(
                        if stop { "stop" } else { "arrow-up" },
                        18.,
                        t.surface,
                    )),
                if stop { tr("Stop") } else { tr("Send") },
                if stop { Stop } else { Send },
            ));
        let composer = t
            .composer(s, voice::Composer::Main, input, controls)
            .on_drop_files(|s: &mut State, paths, tx| composer::drop_files(s, paths, None, tx));
        body.child(completion::wrap(m, t, composer))
    } else if let Some(task) = m.task().filter(|_| m.task_composer()) {
        let busy = m.busy_agent(&task.id);
        let stop = busy && m.work.draft.text.trim().is_empty() && m.images().is_empty();
        let delivering = s
            .shells
            .get(&m.page)
            .is_some_and(|sh| sh.delivery.is_some());
        let agent = match Agent::for_cli(&task.cli) {
            Some(Agent::Claude) => "Claude",
            _ => "Codex",
        };
        let draft = message_field(
            m,
            t,
            trf("Ask %@ anything, / for commands, @ for files", &[&agent]),
        );
        let controls = row()
            .w_full()
            .center_y()
            .gap(6.)
            .child(
                t.icon("plus-medium", tr("Add files"), Pick(Picker::Add))
                    .key("attach")
                    .size(32., 32.)
                    .radius(shape::capsule(32.))
                    .fill(t.selected),
            )
            .child(
                t.icon("git-fork", tr("Fork Session"), Fork(task.id.clone()))
                    .key("fork-session")
                    .help(tr("Fork Session")),
            )
            .child(flex())
            .child(click(
                row()
                    .key("model-picker")
                    .h(30.)
                    .px(7.)
                    .gap(6.)
                    .min_w(0.)
                    .shrink()
                    .radius(shape::capsule(30.))
                    .center_y()
                    .hover(t.hover)
                    .disabled(s.switching.is_some())
                    .child(symbols::agent(m.model_provider(), t))
                    .child(
                        label(
                            if s.switching.is_some() {
                                tr("Switching…").to_owned()
                            } else {
                                s.shells
                                    .get(&m.page)
                                    .and_then(|sh| sh.selected_model.as_ref())
                                    .map(menu::Preset::display)
                                    .unwrap_or_else(|| tr("Choose Model").to_owned())
                            },
                            13.,
                            500.,
                            t.ink,
                        )
                        .min_w(0.)
                        .shrink()
                        .truncate(),
                    )
                    .child(glyph("down", 11., t.muted)),
                tr("Choose Model"),
                Show(Sheet::PickModel),
            ))
            .child(t.microphone(s, voice::Composer::Main))
            .child(
                t.push_button(
                    if stop {
                        tr("Stop")
                    } else if busy {
                        "Queue"
                    } else {
                        tr("Send")
                    },
                    if stop { Stop } else { Send },
                    true,
                    (!busy && m.work.draft.text.trim().is_empty() && m.images().is_empty())
                        || m.requests.busy
                        || delivering
                        || s.staging_image(&m.work.draft),
                )
                .key("agent-send"),
            );
        let composer = t
            .composer(s, voice::Composer::Main, attachments(m, draft, t), controls)
            .on_drop_files(|s: &mut State, paths, tx| composer::drop_files(s, paths, None, tx));
        body.child(completion::wrap(m, t, composer))
    } else if let Some((peer, status)) = s.paired_recipient()
        && !session::asking(status)
    {
        let busy = status["busy"] == true || m.work.working;
        let stop = busy && m.work.draft.text.trim().is_empty();
        let sending = s.peer_deliveries.contains_key(&m.page);
        let agent = match peer.agent {
            Agent::Claude => "Claude",
            _ => "Codex",
        };
        let draft = message_field(m, t, trf("Ask %@ anything", &[&agent]));
        let controls = row()
            .w_full()
            .center_y()
            .gap(5.)
            .child(symbols::agent(peer.agent.provider(), t))
            .child(label(agent, 13., 500., t.ink))
            .child(flex())
            .child(
                t.push_button(
                    if stop {
                        tr("Stop")
                    } else if sending {
                        tr("Sending…")
                    } else if busy {
                        "Queue"
                    } else {
                        tr("Send")
                    },
                    if stop { Stop } else { Send },
                    true,
                    m.requests.busy || sending || (!busy && m.work.draft.text.trim().is_empty()),
                )
                .key("paired-send"),
            );
        body.child(t.composer(s, voice::Composer::Main, draft, controls))
    } else {
        body.child(
            row()
                .w_full()
                .center()
                .gap(10.)
                .py(15.)
                .child(
                    label(
                        if m.paired_agent()
                            .is_some_and(|(_, status)| session::asking(status))
                        {
                            tr("Answer on the paired Mac")
                        } else {
                            tr("Session transcript")
                        },
                        12.,
                        440.,
                        t.muted,
                    )
                    .min_w(0.)
                    .shrink()
                    .truncate(),
                )
                .child(t.button(tr("Reply in Terminal"), Terminal(true))),
        )
    }
}
fn message_field(m: &Model, t: Theme, placeholder: impl Into<String>) -> El {
    let edit = m.work.draft.model_id();
    let input = text_input(&m.work.draft, TextStyle::new(15., 420.).lh(18.))
        .w_full()
        .min_h(36.)
        .px(8.)
        .wrap_anywhere()
        .key("draft")
        .label(tr("Message"))
        .placeholder(placeholder.into(), t.muted)
        .color(t.ink)
        .on_input_paste(composer::Composer::Main.paste(&m.work.draft))
        .on_edit_opt(move |s: &mut State| {
            let draft = &mut s.model.work.draft;
            (draft.model_id() == edit).then_some(draft)
        })
        .on_submit(|s: &mut State, tx| s.act(Send, tx));
    rune::auto_grow(input, 2, 10).key("draft-viewport")
}
// The viewer has no authority to resize the host. Scale both glyphs and
// line spacing so the cursor and the last column remain visible together.
fn fit_terminal(
    (w, h): (f32, f32),
    (rows, cols): (u16, u16),
    size: f32,
    cell: f32,
) -> (f32, f32, f32) {
    let line = size + 5.;
    if w <= 32. || h <= 24. {
        return (size, line, cell);
    }
    let scale = ((w - 32.) / (cell * f32::from(cols)))
        .min((h - 24.) / (line * f32::from(rows)))
        .min(1.);
    (size * scale, line * scale, cell * scale)
}
#[test]
fn relay_fits_host_geometry_without_enlarging_fonts() {
    for area in [(510., 428.), (750., 628.), (1600., 950.)] {
        for dim in [(32, 96), (48, 158), (20, 72)] {
            let (size, line, cell) = fit_terminal(area, dim, 13., 8.);
            assert!(size <= 13. && line <= 18.);
            assert!(line * f32::from(dim.0) <= area.1 - 23.99);
            assert!(cell * f32::from(dim.1) <= area.0 - 31.99);
        }
    }
}
fn terminal(s: &State, t: Theme, pane: Option<u64>) -> El {
    let remote = s.model.page.peer().is_some();
    let shell = if let Some(id) = pane {
        s.web_views.shells.get(&id)
    } else if remote {
        s.remote_terminal.as_ref()
    } else {
        s.shells.get(&s.model.page)
    };
    let attaching = remote && shell.is_some_and(|sh| !sh.recovered && sh.ended.is_none());
    let Some(shell) = shell.filter(|_| !attaching) else {
        let connecting = attaching
            || s.model
                .requests
                .pending
                .keys()
                .any(|k| matches!(k, Read::Relay(_)));
        return col()
            .w_full()
            .grow(1.)
            .center()
            .gap(14.)
            .child(glyph("tool-terminal", 38., t.muted))
            .child(
                label(
                    if remote {
                        tr("Terminal on paired Mac")
                    } else {
                        s.model.folder()
                    },
                    13.,
                    450.,
                    t.muted,
                )
                .truncate(),
            )
            .child(
                t.primary(
                    if connecting {
                        tr("Connecting…")
                    } else if remote {
                        tr("Connect Terminal")
                    } else {
                        tr("Start Terminal")
                    },
                    pane.map_or(StartShell, |id| Web(browser::Command::RestartShell(id))),
                )
                .disabled(connecting),
            );
    };
    let mount = shell.mount;
    let key = pane.map_or_else(
        || format!("terminal-{mount}"),
        |id| format!("pane-shell-{id}"),
    );
    let size = s.model.prefs.terminal_size() as f32;
    let weight = s.model.prefs.terminal_weight();
    let family = s.model.prefs.code_family(true);
    let screen = shell.parser.screen();
    let (_, cols) = screen.size();
    // Rune reuses this window's text system. Measure a run to reduce
    // rounding error and keep cursor placement in sync with the active face.
    const SAMPLE: &str = "00000000000000000000000000000000";
    let cell = rune::text::measure(
        SAMPLE,
        &[],
        TextStyle::new(size, weight).family(family),
        None,
    )
    .0 / SAMPLE.len() as f32;
    let (size, line_height, _) = if remote {
        fit_terminal(s.model.work.terminal_area, screen.size(), size, cell)
    } else {
        (size, size + 5., cell)
    };
    let palette = s.model.prefs.terminal_colors(t.dark);
    let mut grid = col()
        .fill(palette.background())
        .key(key.clone())
        .w_full()
        .grow(1.)
        .min_h(0.)
        .clip_rounded(0.)
        .px(16.)
        .py(12.)
        .role("terminal")
        .label(tr("Terminal"))
        .focusable(true)
        .autofocus()
        .hit()
        .on_press(move |_: &mut State, tx: &mut Tx| tx.focus(key.clone(), false))
        .child(
            // Rune skips layout callbacks for unchanged keys and bounds.
            // A new PTY needs its own first measurement at the same window size.
            el().key(format!("terminal-size-{mount}-{size}-{cell}"))
                .absolute(0., 0.)
                .w_full()
                .h_full()
                .on_layout(move |s: &mut State, [_, _, w, h]| {
                    if remote
                        && s.remote_terminal
                            .as_ref()
                            .is_some_and(|sh| sh.mount == mount)
                    {
                        s.model.work.terminal_area = (w, h)
                    } else if !remote
                        && s.model.page.peer().is_none()
                        && let Some(shell) = s.terminal_for(pane)
                        && shell.mount == mount
                    {
                        shell.resize(w, h, size, cell)
                    }
                }),
        )
        .on_key(move |s: &mut State, e, _| {
            if pane.is_none() && matches!(e.key, rune::Key::Escape) && s.held_model.take().is_some()
            {
                return true;
            }
            let bound = s.model.prefs.terminal_bindings.bytes(e);
            s.terminal_for(pane)
                .is_some_and(|shell| shell.mount == mount && shell.key(e, bound))
        })
        .on_wheel(move |s: &mut State, e, _| {
            if let Some(shell) = s.terminal_for(pane)
                && shell.mount == mount
            {
                shell.scroll(e.dy)
            }
            true
        })
        .selection_group(true)
        .children((0..screen.size().0).map(|row| {
            ansi::line(palette, screen, row, cols)
                .font(TextStyle::new(size, weight).family(family).lh(line_height))
                .h(line_height)
                .min_h(line_height)
                .w_full()
                .clip_rounded(0.)
                .color(palette.ink())
        }));
    if pane.is_none()
        && let Some((_, picked)) = &s.held_model
    {
        let prefs = &s.model.prefs;
        let mut strip = row()
            .key("model-switcher")
            .h(38.)
            .min_w(0.)
            .shrink()
            .gap(2.)
            .padding(4.)
            .transition(rune::Transition::offset(0., 12.).combined(rune::Transition::opacity()))
            .transition_motion(rune::tok::motion::SNAPPY, rune::tok::motion::SNAPPY)
            .radius(shape::capsule(38.))
            .fill(t.control)
            .label(trf("Switching to %@", &[&picked.display()]));
        for preset in prefs
            .presets
            .iter()
            .filter(|p| p.provider == picked.provider)
        {
            let on = preset == picked;
            let title = preset.title();
            let name = preset.display();
            let mut chip = row()
                .h(30.)
                .px(12.)
                .gap(6.)
                .center_y()
                .min_w(0.)
                .shrink()
                .radius(shape::capsule(30.))
                .fill(if on { t.ink } else { t.ink.alpha(0.) })
                .motion(rune::tok::motion::SNAPPY)
                .child(
                    label(
                        name,
                        13.,
                        if on { 600. } else { 430. },
                        if on { t.surface } else { t.muted },
                    )
                    .min_w(0.)
                    .shrink()
                    .truncate(),
                );
            if let Some(key) = prefs
                .shortcuts
                .get(&title)
                .and_then(|k| k.parse::<rune::Shortcut>().ok())
            {
                chip = chip.child(label(
                    key.menu_display(),
                    12.,
                    440.,
                    if on { t.surface.alpha(0.65) } else { t.muted },
                ))
            }
            strip = strip.child(chip);
        }
        grid = grid.child(
            row()
                .pin(Some(12.), None, Some(12.), Some(24.))
                .center()
                .child(strip),
        );
    }
    if let Some(message) = &shell.ended {
        grid = grid.child(
            row()
                .pin(Some(10.), None, Some(10.), Some(10.))
                .fill(t.control)
                .center_y()
                .padding(10.)
                .child(label(message, 12., 450., t.muted).grow(1.))
                .child(t.button(
                    if remote { tr("Reconnect") } else { tr("Restart") },
                    pane.map_or(StartShell, |id| Web(browser::Command::RestartShell(id))),
                )),
        )
    }
    if pane.is_none() && !remote {
        return shared::terminal(s, t, grid, shell);
    }
    grid
}
pub fn inspector(s: &State, cx: &mut Cx<State>, t: Theme, w: f32, maximized: bool) -> El {
    let m = &s.model;
    let work = &m.work;
    let files = matches!(work.panel, Panel::Files | Panel::Editor);
    let mut pane = col()
        .key("inspector")
        .w(w)
        .h_full()
        .clip_rounded(0.)
        .child(web::strip(m, t, w, maximized, files));
    if let Some(tab) = m.web().filter(|t| t.files.is_none()) {
        if let Some(d) = tab.chat.as_deref() {
            return pane.child(chat_tab::view(s, cx, t, tab.id, d, w));
        }
        if tab.shell {
            return pane.child(terminal(s, t, Some(tab.id)));
        }
        return pane.child(web::page(s, t, tab, w));
    }
    if matches!(m.active_panel(), Panel::Files | Panel::Editor) {
        pane = pane.child(file_tabs(m, t, w))
    } else {
        pane = pane.child(changes::bar(m, t, w));
    }
    pane.child(match m.active_panel() {
        Panel::Changes => changes::diff(s, t, w),
        Panel::History => history::view(s, t, cx.window_height()),
        Panel::Files | Panel::Editor => tree::browser(m, t, w),
    })
}
fn files_view(m: &super::Model, t: Theme) -> El {
    let filter = m.file_filter();
    let model = filter.model_id();
    let mut search = row()
        .h(30.)
        .w_full()
        .px(9.)
        .gap(5.)
        .center_y()
        .radius(shape::capsule(30.))
        .fill(t.hover)
        .child(glyph("magnifying-glass", 16., t.muted))
        .child(
            text_input(filter, TextStyle::new(13., 420.))
                .key("filter")
                .single_line()
                .pt(6.)
                .h(28.)
                .min_w(0.)
                .grow(1.)
                .label(tr("Filter files…"))
                .placeholder(tr("Filter files…"), t.muted)
                .color(t.ink)
                .on_edit_opt(move |s: &mut State| {
                    let edit = s.model.file_filter_mut();
                    (edit.model_id() == model).then_some(edit)
                })
                .on_input_change(|s: &mut State, tx| {
                    s.model.expansion_mut().changed();
                    s.schedule_file_filter(tx);
                })
                .on_submit(State::submit_file),
        );
    if !filter.text.is_empty() {
        search = search.child(
            row()
                .size(18., 18.)
                .center()
                .radius(9.)
                .fill(t.rule)
                .hover(t.hover)
                .key("clear-file-filter")
                .label(tr("Clear Filters"))
                .role("button")
                .focusable(true)
                .child(glyph("cross-small", 12., t.ink))
                .on_press(move |s: &mut State, tx: &mut Tx| {
                    if s.model.file_filter().model_id() == model {
                        *s.model.file_filter_mut() = TextEdit::default();
                        s.model.expansion_mut().changed();
                        s.schedule_file_filter(tx);
                        tx.focus_when_shown("filter", false);
                    }
                }),
        )
    }
    // A chat edit or cursor move must not refilter an entire checkout.
    let files = if m.changed_files() {
        if m.listing().is_empty() {
            let text = if m.requests.pending.contains_key(&Read::Changes) {
                tr("Loading…")
            } else {
                tr("No changed files")
            };
            label(text, 12., 430., t.muted).key("changes-empty")
        } else {
            tree::view(m, t)
        }
    } else if m.requests.pending.contains_key(&Read::Files) && m.work.files.is_empty() {
        label(tr("Loading…"), 12., 430., t.muted).key("files-loading")
    } else if m.work.files_failed {
        col()
            .w_full()
            .center()
            .gap(8.)
            .child(label(tr("Couldn't list this worktree's files."), 12., 430., t.muted).wrap())
            .child(
                t.button(tr("Retry"), Breadcrumb(crate::documents::Crumb::Reload))
                    .key("retry-files"),
            )
    } else if m.work.files.is_empty() {
        label(tr("No files in this worktree"), 12., 430., t.muted).key("files-empty")
    } else {
        tree::view(m, t)
    };
    col()
        .w_full()
        .grow(1.)
        .min_h(0.)
        .px(10.)
        .gap(8.)
        .key("file-outline")
        .focusable(true)
        .on_key_preview(tree::step)
        .child(search)
        .child(scroll("files").child(files))
}
fn file_tabs(m: &super::Model, t: Theme, width: f32) -> El {
    let work = &m.work;
    let mut bar = row().h(40.).w_full().center_y().px(8.).gap(4.);
    if m.files_tab().is_none() {
        bar = bar.child(t.button(tr("Diff"), Open(Panel::Changes)).key("diff-tab"));
    }
    let count = ((width - 135.) / 130.).floor().max(1.) as usize;
    let current = work
        .open_files
        .iter()
        .position(|path| *path == work.doc.filename)
        .unwrap_or(0);
    let start = current.saturating_sub(count - 1);
    for path in work.open_files.iter().skip(start).take(count) {
        let active = m.active_panel() == Panel::Editor && work.doc.filename == *path;
        let title = path.rsplit('/').next().unwrap_or(path);
        let mut pill = row()
            .h(28.)
            .grow(1.)
            .min_w(0.)
            .center_y()
            .gap(4.)
            .px(6.)
            .hover(t.hover)
            .radius(14.)
            .child(symbols::file(m, title, 15., t));
        if active {
            pill = pill.fill(t.selected)
        }
        if work.modified(path) {
            pill = pill.child(el().size(6., 6.).radius(3.).fill(t.accent))
        }
        bar = bar.child(
            click(
                pill.child(label(title, 12., 480., t.ink).min_w(0.).shrink().truncate()),
                path,
                File(path.clone()),
            )
            .key(format!("document-tab-{path}"))
            .help(path),
        )
    }
    if work.open_files.is_empty() {
        bar = bar.child(flex())
    }
    if work.open_files.len() > count {
        bar = bar.child(
            t.popup(
                "documents",
                tr("Open Documents"),
                row()
                    .size(26., 26.)
                    .radius(13.)
                    .center()
                    .child(glyph("down", 14., t.ink)),
                |m, tx| {
                    let menu = rune::PopupMenu::new().items(m.work.open_files.iter().map(|path| {
                        let title = if m.work.modified(path) {
                            trf("%@ (edited)", &[&path])
                        } else {
                            path.clone()
                        };
                        rune::PopupItem::new(path.clone(), title).checked(
                            m.active_panel() == Panel::Editor && m.work.doc.filename == *path,
                        )
                    }));
                    tx.popup_menu(menu, "documents", |s: &mut State, pick, tx| {
                        if let Some(path) = pick
                            && s.model.work.open_files.iter().any(|x| x == path)
                        {
                            s.act(File(path.to_owned()), tx)
                        }
                    })
                },
            ),
        )
    }
    if m.active_panel() == Panel::Editor {
        bar.child(
            t.icon("cross-small", tr("Close File"), CloseDocument)
                .key("close-file"),
        )
    } else {
        bar.child(t.icon("refresh", tr("Refresh"), Refresh))
    }
}
fn document(m: &super::Model, t: Theme, width: f32) -> El {
    let d = &m.work.doc;
    let palette = m.prefs.code_colors(t.dark);
    let mut body = col().w_full().grow(1.).min_h(0.);
    body = body.on_key_preview(find::key);
    if m.work.finding {
        body = body.child(find::bar(m, t, width));
    }
    let Some(buffer) = d.buffer.as_ref() else {
        return body.child(col().grow(1.).w_full().fill(palette.background()));
    };
    let look = palette.look(m.prefs.face(false), m.code_size);
    let key = crate::documents::field_key(&m.page, &d.filename);
    let id = buffer.input().model_id();
    let mut code = buffer
        .field(&look)
        .key(key.clone())
        .cache_key(id)
        .label(d.filename.clone())
        .height(d.height.max(32.))
        .read_only(!d.writable())
        .on_key(move |s: &mut State, e, tx| {
            let w = &mut s.model.work;
            if w.doc.edit().is_none_or(|ed| ed.model_id() != id) {
                return false;
            }
            if e.key == rune::Key::Escape && w.finding {
                s.act(Action::Document(crate::documents::Command::Close), tx);
                return true;
            }
            if e.mods.cmd
                && !e.mods.ctrl
                && !e.mods.alt
                && e.key == rune::Key::Command('/')
                && w.doc.writable()
            {
                w.doc.buffer.as_mut().unwrap().toggle_comment();
                return true;
            }
            false
        })
        .on_edit_opt(move |s: &mut State| {
            s.model.work.doc.edit_mut().filter(|e| e.model_id() == id)
        });
    if m.work.finding
        && let Some(matches) = m.work.finder.matches(buffer.input(), &m.work.find)
    {
        let selected = buffer.input().range();
        code = code.text_highlights(matches.marks.iter().map(|r| {
            let chosen = selected == (r.start, r.end);
            rune::TextHighlight::new(r.clone(), t.warn.alpha(if chosen { 0.6 } else { 0.34 }))
        }));
    }
    body.child(
        col()
            .w_full()
            .min_h(0.)
            .grow(1.)
            .clip_rounded(0.)
            .fill(palette.background())
            .key(format!("code-frame-{id}"))
            .on_layout_tx(move |s: &mut State, [_, _, _, height], tx| {
                let d = &mut s.model.work.doc;
                if d.edit().is_some_and(|e| e.model_id() == id) && (height - d.height).abs() > 0.25
                {
                    d.height = height;
                    tx.instant()
                }
            })
            .child(code.build(&look.kit())),
    )
}

pub(super) fn attachments(m: &Model, input: El, t: Theme) -> El {
    let first = m.form.start();
    let images = if first {
        m.form.start_images()
    } else {
        m.images()
    };
    if images.is_empty() {
        input
    } else {
        let h = 30. * images.len().min(if first { 1 } else { 3 }) as f32;
        let mut files = scroll("attached-images").w_full().min_h(h).max_h(h);
        for (index, image) in images.iter().enumerate() {
            let name = image.path.file_name().unwrap_or_default().to_string_lossy();
            files = files.child(
                row()
                    .h(30.)
                    .w_full()
                    .px(8.)
                    .gap(6.)
                    .center_y()
                    .child(match &image.thumbnail {
                        Some(pixels) => el()
                            .size(24., 24.)
                            .pixels_fit(pixels, rune::SurfaceFit::Fit)
                            .clip_rounded(4.),
                        None => symbols::file(m, &name, 14., t),
                    })
                    .child(
                        label(name.into_owned(), 12., 460., t.ink)
                            .truncate()
                            .min_w(0.)
                            .grow(1.),
                    )
                    .child(
                        t.button(
                            tr("Remove"),
                            if first {
                                RemoveFirstImage(image.path.clone())
                            } else {
                                RemoveImage(image.path.clone())
                            },
                        )
                        .disabled(m.requests.busy)
                        .key(format!("remove-image-{index}")),
                    ),
            )
        }
        col().w_full().gap(5.).child(files).child(input)
    }
}
