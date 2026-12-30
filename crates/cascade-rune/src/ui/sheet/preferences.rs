mod activity;
mod bindings;
mod colors;
mod desktop_view;
mod file_icons_view;
mod integrations;
mod management;
mod shortcuts;
mod system;
use integrations::tools;
pub(super) mod welcome;
use super::*;
mod remote_view;
use settings::{Draft, Section};
fn appearance(m: &Model, t: Theme) -> El {
    let choice = match m.scheme {
        ColorScheme::Dark => tr("Dark"),
        ColorScheme::Light => tr("Light"),
        _ => tr("System"),
    };
    picker(t, "appearance", choice, |m, tx| {
        let menu = PopupMenu::new().items(
            [
                (tr("System"), ColorScheme::System),
                ("Light", ColorScheme::Light),
                ("Dark", ColorScheme::Dark),
            ]
            .map(|(label, mode)| PopupItem::new(label, tr(label)).checked(m.scheme == mode)),
        );
        tx.popup_menu(menu, "appearance", |s: &mut State, pick, tx| {
            if let Some(pick) = pick {
                s.act(
                    Action::Scheme(match pick {
                        "Dark" => ColorScheme::Dark,
                        "Light" => ColorScheme::Light,
                        _ => ColorScheme::System,
                    }),
                    tx,
                )
            }
        })
    })
}
fn section(t: Theme, title: &str) -> El {
    if !t.classic {
        // A quiet name over each card.
        return label(title, 13., 450., t.muted).px(10.).pt(19.);
    }
    label(title, 13., 675., t.ink).px(10.).pt(19.)
}
fn hint(t: Theme, title: &str) -> El {
    label(title, 11.5, 420., t.muted).w_full().wrap_anywhere()
}
fn card(t: Theme) -> El {
    let card = col()
        .w_full()
        .padding(10.)
        .radius(if t.classic { 12. } else { shape::CARD })
        .continuous_corners()
        .gap(10.)
        .fill(t.control);
    if t.classic {
        return card;
    }
    // Mochis' card: white with a hairline around it.
    card.border(0.5, t.ink.alpha(0.07))
}
fn line(t: Theme, title: &str, note: &str, control: El) -> El {
    let mut text = col()
        .grow(1.)
        .min_w(0.)
        .gap(3.)
        .child(label(title, 13., 430., t.ink).wrap().w_full());
    if !note.is_empty() {
        text = text.child(hint(t, note))
    }
    row()
        .w_full()
        .center_y()
        .gap(10.)
        .child(text)
        .child(control)
}
fn value(t: Theme, s: &str) -> El {
    label(s, 12.5, 460., t.muted).truncate()
}
fn settings_link(t: Theme, key: &str, icon: &str, title: &str, url: String) -> El {
    row().w_full().child(
        row()
            .key(key)
            .h(22.)
            .center_y()
            .gap(6.)
            .role("link")
            .label(title)
            .focusable(true)
            .hit()
            .press_scale(0.98)
            .on_press(move |s: &mut State, tx: &mut Tx| {
                if !s.preview
                    && let Err(error) = tx.open_url(&url)
                {
                    s.model.error = error.to_string();
                }
            })
            .child(glyph(icon, 15., t.accent))
            .child(label(title, 13., 440., t.accent)),
    )
}
fn tap(t: Theme, key: &str, name: &str, action: impl Fn(&mut State, &mut Tx) + 'static) -> El {
    row()
        .key(key)
        .h(24.)
        .px(12.)
        .radius(6.)
        .continuous_corners()
        .center()
        .fill(t.hover)
        .hover(t.selected)
        .role("button")
        .label(name)
        .focusable(true)
        .hit()
        .on_press(action)
        .child(label(name, 13., 425., t.ink))
}
fn picker(t: Theme, key: &'static str, name: &str, open: impl Fn(&Model, &mut Tx) + 'static) -> El {
    t.popup(
        key,
        name,
        row()
            .h(24.)
            .radius(6.)
            .px(4.)
            .gap(16.)
            .center_y()
            .child(label(name, 13., 430., t.ink).truncate().min_w(0.).shrink())
            .child(
                row()
                    .size(20., 20.)
                    .center()
                    .radius(10.)
                    .fill(t.selected)
                    .child(glyph("switch", 13., t.ink)),
            ),
        open,
    )
}
fn field_edit(
    t: Theme,
    d: &Draft,
    key: &str,
    title: &str,
    get: fn(&mut Draft) -> &mut TextEdit,
    show: fn(&Draft) -> &TextEdit,
) -> El {
    let node = text_input(show(d), TextStyle::new(13., 420.))
        .key(key)
        .label(title)
        .w_full()
        .padding(6.)
        .radius(shape::FIELD)
        .continuous_corners()
        .fill(t.surface)
        .border(0.8, t.rule)
        .focus_border(t.accent)
        .color(t.ink)
        .on_edit(move |s: &mut State| get(&mut s.model.settings.draft));
    match key {
        "include" => {
            let lines = show(d).text.lines().count().clamp(4, 12);
            node.font(TextStyle::new(13., 420.).family(rune::Family::Mono))
                .h(14. + lines as f32 * 17.)
        }
        "jira-token" => node.secure().single_line().h(28.),
        _ => node.single_line().h(28.),
    }
}
fn git_picker(m: &Model, t: Theme) -> El {
    let id = &m.prefs.git_client;
    let name = if id.is_empty() {
        tr("None").into()
    } else {
        git_client::name(id)
            .map(|name| tr(name).to_owned())
            .unwrap_or_else(|| trf("Unavailable (%@)", &[&id]))
    };
    let select = picker(t, "settings-git-client", &name, |m, tx| {
        let id = m.prefs.git_client.as_str();
        let selected = if id.is_empty() { "none" } else { id };
        let menu = PopupMenu::new().items(
            git_client::CHOICES
                .iter()
                .map(|&(id, name)| PopupItem::new(id, tr(name)).checked(id == selected)),
        );
        tx.popup_menu(menu, "settings-git-client", |s: &mut State, pick, tx| {
            if let Some(id) = pick {
                s.act(Action::GitClient(id.into()), tx)
            }
        })
    });
    let mut group = card(t).child(line(t, tr("Open in Git client"), "", select));
    if id == "custom" {
        let dirty = m.form.command.text != m.prefs.git_command;
        let edit = input(
            t,
            "settings-git-client-command",
            tr("Command template"),
            |f| &mut f.command,
            &m.form.command,
        )
        .on_submit(|s: &mut State, tx| s.act(Action::SaveGitCommand, tx));
        group=group.child(rule(t)).child(label(tr("Command template"),13.,430.,t.ink))
            .child(hint(t,tr("Use {path} for the checkout. Quotes group arguments. Shell expansion and pipelines are unavailable.")))
            .child(edit).child(row().w_full().gap(8.).child(flex())
                .child(t.push_button(tr("Revert Command"),Action::RevertGitCommand,false,!dirty).key("git-revert"))
                .child(t.push_button(tr("Save Command"),Action::SaveGitCommand,true,!dirty).key("git-save")));
    }
    group
}
fn general(m: &Model, t: Theme, body: El) -> El {
    let agent = picker(
        t,
        "default-agent",
        match m.prefs.agent {
            Agent::Codex => "Codex",
            Agent::Claude => "Claude Code",
            Agent::Shell => tr("Shell"),
        },
        |m, tx| {
            let menu = PopupMenu::new().items(
                [
                    (Agent::Codex, "Codex"),
                    (Agent::Claude, "Claude Code"),
                    (Agent::Shell, "Shell"),
                ]
                .map(|(a, label)| PopupItem::new(label, tr(label)).checked(a == m.prefs.agent)),
            );
            tx.popup_menu(menu, "default-agent", |s: &mut State, pick, tx| {
                if let Some(id) = pick {
                    s.act(
                        Action::DefaultAgent(match id {
                            "Claude Code" => Agent::Claude,
                            "Shell" => Agent::Shell,
                            _ => Agent::Codex,
                        }),
                        tx,
                    )
                }
            })
        },
    );
    let body = body
        .child(section(t, tr("Appearance")))
        .child(card(t).child(line(t, tr("Appearance"), "", appearance(m, t))));
    let body = desktop_view::access(m, t, body)
        .child(section(t, tr("Default agent")))
        .child(card(t).child(line(t, tr("New session agent"), "", agent)));
    desktop_view::notifications(m, t, body)
        .child(section(t, tr("Git client")))
        .child(git_picker(m, t))
}
fn save(m: &Model, t: Theme) -> El {
    let d = &m.settings.draft;
    let busy = m.requests.busy || !m.settings.loaded;
    let mut group = card(t);
    if let Some(msg) = d.error() {
        group = group.child(label(msg, 12., 430., t.danger).wrap())
    }
    group.child(
        row()
            .w_full()
            .center_y()
            .child(
                t.push_button(tr("Revert"), Action::RevertSettings, false, busy || !d.dirty())
                    .key("settings-revert"),
            )
            .child(flex())
            .child(
                t.push_button(
                    tr("Save"),
                    Action::Submit,
                    true,
                    busy || !d.dirty() || d.error().is_some(),
                )
                .key("submit"),
            ),
    )
}
const LOCATIONS: [(&str, &str); 4] = [
    ("cascade", "Cascade’s folder"),
    ("sibling", "Next to the project"),
    ("inside", "Inside the project"),
    ("custom", "Custom folder"),
];
fn worktrees(m: &Model, t: Theme, body: El) -> El {
    let d = &m.settings.draft;
    let choice = LOCATIONS
        .iter()
        .find(|v| v.0 == d.location)
        .unwrap_or(&LOCATIONS[0])
        .1;
    let loc = picker(t, "worktree-location", tr(choice), |m, tx| {
        let menu = PopupMenu::new().items(
            LOCATIONS.map(|(k, n)| PopupItem::new(k, tr(n)).checked(k == m.settings.draft.location)),
        );
        tx.popup_menu(menu, "worktree-location", |s: &mut State, pick, tx| {
            if let Some(id) = pick {
                s.act(Action::Location(id.into()), tx)
            }
        })
    });
    let example = match d.location.as_str() {
        "sibling" => "<project>.worktrees/<branch>",
        "inside" => {
            "<project>/.worktrees/<branch>. Git ignores this folder through .git/info/exclude."
        }
        "custom" => "<folder>/<project folder>-<id>/<branch>",
        _ => &format!("{}/<project folder>-<id>/<branch>", api::WORKTREES),
    };
    let disabled = m.requests.busy || !m.settings.loaded;
    let mut group = card(t).child(line(t, tr("New worktrees"), example, loc.disabled(disabled)));
    if d.location == "custom" {
        group = group
            .child(line(
                t,
                tr("Folder"),
                tr("Each project gets its own folder inside it."),
                tap(t, "choose-root", tr("Choose…"), |_, tx| {
                    tx.open_folder(
                        rune::FileDialogOptions::new(),
                        |s: &mut State, r, tx| match r {
                            Ok(Some(path)) if s.model.form.sheet == Sheet::Settings => {
                                s.act(Action::WorktreeRoot(path.to_string_lossy().into()), tx)
                            }
                            Err(e) => s.model.error = e.to_string(),
                            _ => {}
                        },
                    )
                }),
            ))
            .child(field_edit(
                t,
                d,
                "root",
                tr("Worktree folder"),
                |d| &mut d.root,
                |d| &d.root,
            ))
    }
    group = group.child(rule(t)).child(line(
        t,
        tr("Always fetch before creating worktrees"),
        tr("Fetch the base branch before creating a worktree. Stop waiting after eight seconds and use the local branch if fetching fails."),
        t.switch(d.fetch, Action::Fetch, disabled)
            .key("worktree-fetch")
            .label(tr("Always fetch before creating worktrees")),
    ));
    let body=body.child(section(t,tr("Location"))).child(group).child(section(t,tr("Copy ignored files"))).child(card(t)
        .child(hint(t,tr("Copy ignored files that match these patterns into new worktrees. Use one .gitignore pattern per line. Existing files are never overwritten. A project’s patterns override this default. A repository’s .worktreeinclude overrides both. Configure setup scripts in project settings.")))
        .child(rule(t))
        .child(field_edit(t,d,"include",tr("Copy ignored files"),|d|&mut d.include,|d|&d.include).disabled(disabled)))
        .child(save(m,t));
    management::cleanup(m, t, body)
}
fn font_menu<const TERMINAL: bool>(m: &Model, tx: &mut Tx) {
    let menu = PopupMenu::new().items(
        settings::code_fonts()
            .iter()
            .map(|name| {
                let title = if name == "Default" { tr(name) } else { name };
                PopupItem::new(name, title).checked(m.prefs.face(TERMINAL) == name)
            }),
    );
    tx.popup_menu(menu, "font-face", |s: &mut State, pick, tx| {
        if let Some(name) = pick {
            s.act(Action::FontFace(TERMINAL, name.into()), tx)
        }
    })
}
fn check(t: Theme, on: bool, title: &str, action: Action) -> El {
    let mut mark = row()
        .size(16., 16.)
        .center()
        .radius(5.)
        .fill(if on { t.ink.alpha(0.16) } else { t.hover })
        .border(0.6, t.rule)
        .hover(t.selected)
        .press_scale(0.93)
        .role("checkbox")
        .checked(on)
        .label(title)
        .hit()
        .focusable(true)
        .on_press(move |s: &mut State, tx: &mut Tx| s.act(action.clone(), tx));
    if on {
        mark = mark.child(glyph("check", 14., t.ink));
    }
    mark
}

fn slider_tokens(t: Theme) -> &'static rune_kit::Kit {
    use std::sync::OnceLock;
    static KITS: [OnceLock<rune_kit::Kit>; 2] = [const { OnceLock::new() }; 2];
    KITS[t.dark as usize].get_or_init(|| {
        let mut k = rune_kit::Kit::neutral(t.dark);
        k.c.layer_03 = t.ink.alpha(0.12);
        k.c.bg_accent = t.ink.alpha(0.16);
        k.c.knob = Color::WHITE;
        k
    })
}

fn ticks(t: Theme, width: f32, count: u8, default: f32) -> El {
    let mut marks = el().w(width).h(5.).a11y_hidden();
    let x = |fraction: f32| 9. + (width - 18.) * fraction;
    for n in 0..count {
        let left = x(n as f32 / (count - 1) as f32);
        marks = marks.child(el().size(1., 2.).fill(t.ink.alpha(0.35)).absolute(left, 0.));
    }
    marks.child(glyph("default-tick", 7., t.muted).absolute(x(default) - 3., 0.))
}

fn font(m: &Model, t: Theme, body: El, terminal: bool, slider_width: f32) -> El {
    let size = if terminal {
        m.prefs.terminal_size()
    } else {
        m.code_size
    };
    let (key, title, name, standard) = if terminal {
        ("settings-term-font-size", tr("Terminal font"), "Terminal", 13)
    } else {
        ("settings-diff-font-size", tr("Code font"), tr("Code and diffs"), 12)
    };
    let size_label = trf("%@ size: %@", &[&name, &size]);
    let slider = rune_kit::Slider::new(key, size as f32)
        .range(9.0..=20.0)
        .step(1.)
        .keyboard_step(1.)
        .label(size_label.clone())
        .hide_label()
        .width(slider_width)
        .value_text(trf("%@, default %@", &[&size, &standard]))
        .on_change_tx(move |s: &mut State, v, done, tx| {
            s.act(
                Action::FontSize {
                    terminal,
                    size: v.round() as u8,
                    done,
                },
                tx,
            )
        })
        .build(slider_tokens(t));
    let controls = col()
        .w(slider_width)
        .child(slider)
        .child(ticks(t, slider_width, 12, (standard - 9) as f32 / 11.))
        .help(trf("Default size is %@. Choose View → Actual Size to reset.", &[&standard]));
    let surface = if terminal {
        themes::Surface::Terminal
    } else {
        themes::Surface::Editor
    };
    let preview = colors::preview(m, t, surface, size as f32);
    let mut body = body
        .child(section(t, tr("Preview")))
        .child(preview)
        .child(section(t, title))
        .child(
            card(t)
                .child(line(
                    t,
                    tr("Font"),
                    "",
                    picker(
                        t,
                        "font-face",
                        match m.prefs.face(terminal) {
                            "Default" => tr("Default"),
                            name => name,
                        },
                        if terminal {
                            font_menu::<true>
                        } else {
                            font_menu::<false>
                        },
                    )
                    .max_w(200.),
                ))
                .child(rule(t))
                .child(line(t, &size_label, "", controls)),
        );
    body = colors::themes(m, t, body, surface);
    if terminal {
        let mut render = card(t).child(line(
            t,
            tr("Thicker text"),
            tr("Make terminal text thicker. Turn off for thinner strokes."),
            check(t, m.prefs.thick(), tr("Thicker text"), Action::Thicker)
                .key("settings-terminal-thicken"),
        ));
        if m.prefs.thick() {
            let value = m.prefs.strength();
            let slider = rune_kit::Slider::new("settings-terminal-thicken-strength", value as f32)
                .range(0.0..=255.0)
                .step(1.)
                .keyboard_step(1.)
                .label(tr("Weight adjustment"))
                .hide_label()
                .width(slider_width)
                .value_text(trf("%@, default 10", &[&value]))
                .on_change_tx(|s: &mut State, v, done, tx| {
                    s.act(Action::TerminalStrength(v.round() as u8, done), tx)
                })
                .build(slider_tokens(t));
            render = render.child(rule(t)).child(line(
                t,
                &trf("Weight adjustment: %@", &[&value]),
                tr("Available weights depend on the font. The default font has regular and bold."),
                col()
                    .w(slider_width)
                    .child(slider)
                    .child(ticks(t, slider_width, 0, 10. / 255.))
                    .help(tr("Default weight adjustment is 10.")),
            ));
        }
        body = body.child(section(t, tr("Rendering"))).child(render);
        body = bindings::section_view(m, t, body);
        if cfg!(target_os = "macos") {
            body=body.child(section(t,tr("Session recovery"))).child(card(t).child(line(t,tr("Recover terminals after a crash"),tr("New terminals use the OpenCode service. Quit still ends them. Turn off for lower memory use."),t.switch(!m.prefs.local_pty,Action::ToggleRecovery,false).key("pty-recovery").label(tr("Recover terminals after a crash")))))
        }
    }
    body
}
fn voice_settings(s: &State, t: Theme, body: El) -> El {
    let m = &s.model;
    let active = s.call.is_some() || s.voice.listening();
    let title = menu::VOICE_TITLE;
    let shortcut = m
        .prefs
        .shortcuts
        .get(title)
        .map(String::as_str)
        .unwrap_or(menu::VOICE_KEY)
        .parse()
        .ok();
    let toggle =
        |key: &str, name: &str, caption: &str, on: bool, action: Action, disabled: bool| {
            line(
                t,
                name,
                caption,
                t.switch(on, action, disabled).key(key).label(name),
            )
        };
    let help = if m.prefs.live_voice {
        tr("Stream your microphone to Codex for conversation and app actions until you hang up.")
    } else {
        tr("While on, the microphone listens continuously. Cascade sends each phrase you say to GPT-6.3 Astra with the current app context.")
    };
    let controls = card(t)
        .child(toggle(
            "settings-voice-enabled", tr("Voice control"), help, active,
            Action::Voice(if active {crate::voice::Command::Cancel} else {crate::voice::Command::EnableFromSettings}),
            !active && (!cfg!(target_os="macos") || !m.connected || m.requests.busy || m.settings.desktop.requesting_mic),
        ))
        .child(rule(t))
        .child(toggle(
            "settings-voice-live",
            tr("Live Voice Control"),
            tr("Start a live call when you turn on voice. Choose the display or window to share during the call."),
            m.prefs.live_voice, Action::ToggleLiveVoice, false,
        ));
    #[cfg(target_os="macos")]
    let controls=desktop_view::voice_privacy(m,t,controls.child(rule(t))
        .child(toggle("settings-voice-other-apps",tr("Control other apps"),
            tr("With Accessibility access, say “Desktop, click Save” or “Desktop, type hello” to control the front app during a live call. The mic stays on when switching apps."),
            m.prefs.voice_other_apps,Action::ToggleVoiceOtherApps,false)));
    let controls = controls
        .child(rule(t))
        .child(line(
            t,
            tr("Keyboard shortcut"),
            tr("Open Voice Control or end an active call from anywhere in the app. Click, then press a new combination. Delete clears it."),
            shortcuts::recorder(m, t, title.into(), shortcut, 152.),
        ))
        .child(rule(t))
        .child(toggle(
            "settings-voice-button",
            tr("Show the voice button"),
            tr("Beside Settings at the foot of the sidebar. When hidden, it still appears while voice control is on so you can see when the app listens."),
            !m.prefs.hide_voice_button,
            Action::ToggleVoiceButton,
            false,
        ));
    let model=card(t)
        .child(line(t,tr("Heard by GPT-6.3 Astra, through Codex"),tr("Voice control needs the Codex CLI, signed in with ChatGPT, and a Codex that offers GPT-6.3 Astra. Outside a live call, macOS checks each phrase for speech before Cascade sends it."),el()))
        .child(rule(t))
        .child(toggle("settings-voice-fast",tr("Fast answers"),tr("Use the fast tier for commands and dictation. This uses more of your plan’s allowance."),
            m.prefs.fast_voice,Action::ToggleFastVoice,false));
    let chat=card(t)
        .child(toggle("settings-voice-pictures",tr("Send pictures when asked"),
            tr("Choose a window or display each call. Codex gets one image per explicit screen question."),
            !m.prefs.disable_voice_pictures,Action::ToggleVoicePictures,false))
        .child(rule(t))
        .child(toggle("settings-voice-tasks",tr("Follow up on voice tasks"),
            tr("Send the reminder, note and trigger to Codex on wake. Can show Files or Changes in the same session. Uses your plan’s allowance."),
            m.prefs.voice_followups,Action::ToggleVoiceFollowups,false));
    let pointer = card(t).child(toggle(
        "settings-voice-speaker",
        tr("Speak replies with ChatGPT Voice"),
        tr("Play Codex replies during live calls. Turn off for captions only."),
        !m.prefs.quiet_voice,
        Action::ToggleVoiceSpeaker,
        false,
    ));
    #[cfg(target_os = "macos")]
    let pointer = pointer.child(rule(t)).child(toggle(
        "settings-voice-pointer",
        tr("Move the real pointer"),
        tr("Glide to the control before clicking or focusing. When off, show a separate pointer."),
        m.prefs.voice_pointer,
        Action::ToggleVoicePointer,
        !m.prefs.voice_other_apps,
    ));
    body.child(section(t, tr("Voice control")))
        .child(controls)
        .child(section(t, tr("Model")))
        .child(model)
        .child(section(t, tr("Terminal and chat")))
        .child(chat)
        .child(section(t, tr("Pointer")))
        .child(pointer)
}
pub(super) fn view(s: &State, t: Theme, width: f32, height: f32) -> El {
    let t = t.settings();
    let m = &s.model;
    let active = m.settings.section;
    let mut side = scroll("settings-sidebar").px(10.).gap(2.);
    let mut title = tr("Settings");
    for (section, name, icon, key) in Section::ALL {
        let name = tr(name);
        let selected = section == active;
        if selected {
            title = name
        }
        let mut item = row()
            .h(32.)
            .w_full()
            .px(12.)
            .center_y()
            .gap(9.)
            .radius(shape::FIELD)
            .continuous_corners()
            .hover(t.hover);
        if selected {
            item = item.fill(t.selected)
        }
        side = side.child(
            click(
                item.child(glyph(icon, 16., t.ink))
                    .child(label(name, 13., 450., t.ink)),
                name,
                Action::Preferences(section),
            )
            .key(format!("settings-{key}"))
            .a11y_selected(selected),
        )
    }
    let mut split = row().w_full().h_full();
    let sidebar = m.settings.sidebar_width.unwrap_or(200.);
    let toggle = || {
        t.icon(
            "sidebar-simple-left-wide",
            tr("Toggle Sidebar"),
            Action::SettingsSidebar,
        )
        .key("settings-toggle")
    };
    let mut bar = row()
        .w_full()
        .h(if t.classic { 34. } else { 58. })
        .center_y()
        .px(if t.classic { 12. } else { 22. })
        .gap(8.);
    if m.settings.sidebar_hidden {
        bar = bar.child(toggle())
    } else {
        split = split
            .child(
                col()
                    .w(sidebar)
                    .h_full()
                    .fill(t.sidebar)
                    .child(
                        row()
                            .w_full()
                            .h(44.)
                            .center_y()
                            .px(10.)
                            .child(flex())
                            .child(toggle()),
                    )
                    .child(side),
            )
            .child(el().w(if t.classic { 1. } else { 0.5 }).h_full().fill(t.rule))
    }
    bar = bar
        .child(if t.classic {
            label(title, 14., 640., t.ink)
        } else {
            label(title, 20., 500., t.ink)
        })
        .child(flex())
        .child(
            t.icon("cross-small", tr("Close Settings"), Action::Show(Sheet::Closed))
                .key("cancel"),
        );
    let body = col().w_full().px(20.).pb(20.).gap(8.);
    let detail_width = 820f32.min(width - 32.)
        - if m.settings.sidebar_hidden {
            0.
        } else {
            sidebar + 1.
        };
    let slider_width = ((detail_width - 60.) * 0.55).clamp(145., 310.);
    let body = match active {
        Section::General => general(m, t, body),
        Section::Worktrees => worktrees(m, t, body),
        Section::Terminal => font(m, t, body, true, slider_width),
        Section::Editor => {
            file_icons_view::section_view(m, t, font(m, t, body, false, slider_width))
        }
        Section::Integrations => integrations::view(m, t, body.pt(18.)),
        Section::Shortcuts => shortcuts::view(m, t, body.pt(16.)),
        Section::System => system::view(s, t, body.pt(16.)),
        Section::Remote => remote_view::view(m, t, body),
        Section::Activity => activity::view(m, t),
        Section::Voice => voice_settings(s, t, body),
        Section::Browser => browser_settings(m, t, body),
    };
    let mut detail = col()
        .h_full()
        .min_w(0.)
        .grow(1.)
        .fill(t.surface)
        .child(bar)
        .children(t.classic.then(|| rule(t)));
    if !m.error.is_empty() {
        detail = detail.child(error(t, tr(&m.error)))
    }
    detail = detail.child(if active == Section::Activity {
        body
    } else {
        scroll(&format!("preferences-{active:?}")).child(body)
    });
    split = split.child(detail);
    if !m.settings.sidebar_hidden {
        split = split.child(resize_handle(
            t,
            "settings-divider",
            sidebar - 3.,
            sidebar,
            |w, dx| Action::ResizeSettings(w + dx),
        ));
    }
    panel(
        t,
        Sheet::Settings,
        tr("Settings"),
        820f32.min(width - 32.),
        false,
    )
    .h(720f32.min(height - 36.))
    .child(split)
}

fn browser_settings(m: &Model, t: Theme, body: El) -> El {
    use Action::Web;
    use browser::Command as B;
    let links = line(
        t,
        tr("Use default browser"),
        tr("Open conversation links in your usual browser and use its sign-ins."),
        t.switch(m.prefs.external_links, Web(B::ExternalLinks), false)
            .key("external-links"),
    );
    if !cfg!(target_os = "macos") {
        return body
            .child(section(t, tr("Opening links")))
            .child(card(t).child(links));
    }
    let mut blocker=card(t).child(line(t,tr("uBlock Origin Lite"),
        tr("Enabling the installed Safari extension grants its requested permissions, including access to pages in Cascade."),
        t.switch(m.prefs.block_ads,Web(B::BlockAds(!m.prefs.block_ads)),m.browser.changing_blocker).key("block-ads")));
    if m.browser.changing_blocker {
        blocker = blocker.child(hint(t, tr("Updating the extension…")))
    } else if !m.browser.blocker_error.is_empty() {
        blocker = blocker.child(
            label(&m.browser.blocker_error, 12., 430., t.warn)
                .w_full()
                .wrap(),
        );
        if m.prefs.block_ads {
            blocker = blocker.child(t.button(tr("Retry"), Web(B::BlockAds(true))))
        } else {
            blocker = blocker.child(tap(t, "get-ublock", tr("View in App Store"), |_, tx| {
                let _ = tx.open_url("macappstore://apps.apple.com/app/id6745342698");
            }))
        }
    }

    let open = m.browser.workspaces.values().any(|w| {
        w.list
            .iter()
            .any(|tab| !tab.url.is_empty() || tab.opener.is_some())
    });
    let clear = |key: &'static str, label_text: &'static str, confirm: &'static str, command: B| {
        t.popup(
            key,
            label_text,
            row()
                .center()
                .h(24.)
                .px(12.)
                .radius(6.)
                .fill(t.selected)
                .child(label(label_text, 13., 430., t.ink)),
            move |_, tx| {
                let command = command.clone();
                tx.popup_menu(
                    PopupMenu::new()
                        .item(PopupItem::new("clear", confirm))
                        .item(PopupItem::new("cancel", tr("Cancel"))),
                    key,
                    move |s: &mut State, pick, tx| {
                        if pick == Some("clear") && s.model.in_settings(Section::Browser) {
                            s.act(Web(command.clone()), tx)
                        }
                    },
                )
            },
        )
    };
    let browsing = card(t)
        .child(line(
            t,
            tr("Browsing history"),
            "",
            clear(
                "clear-history",
                tr("Clear History…"),
                tr("Remove All Visited Pages from History and Suggestions"),
                B::ClearHistory,
            )
            .disabled(m.browser.clearing),
        ))
        .child(rule(t))
        .child(line(
            t,
            tr("Cookies and site data"),
            if open {
                tr("Close all web pages before clearing cookies.")
            } else {
                tr("")
            },
            clear(
                "clear-sites",
                if m.browser.clearing {
                    "Clearing…"
                } else {
                    tr("Clear Cookies…")
                },
                tr("Sign Out and Clear All Website Data"),
                B::ClearData,
            )
            .disabled(open || m.browser.clearing),
        ))
        .children(m.browser.cleared_notice.map(|text| hint(t, text)));
    let body = body
        .child(section(t, tr("Browsing data")))
        .child(browsing)
        .child(section(t, tr("History")))
        .child(card(t)
        .child(line(t, tr("Keep history after quitting"), tr("Save up to 100 recent pages per session on this Mac. Turning this off deletes saved history."),
            t.switch(m.prefs.remember_history, Web(B::RememberHistory), false).key("remember-history")))
        )
        .child(section(t, tr("Ad blocking")))
        .child(blocker)
        .child(section(t, tr("Opening links")))
        .child(card(t).child(links));
    body.child(section(t,tr("Tabs"))).child(card(t)
        .child(line(t,tr("Restore tabs after quitting"),tr("Remember open chats and web addresses without queries or fragments. Web pages sleep until resumed."),
           t.switch(m.prefs.restore_tabs,Web(B::RestoreTabs),false).key("restore-tabs")))
        .child(rule(t))
        .child(line(t,tr("Sleep inactive web tabs"),tr("Keep three recent hidden tabs for up to 20 minutes. Skips pages with forms or media. Reloading may lose unsaved changes."),
            t.switch(m.prefs.sleep_tabs,Web(B::SleepTabs),false).key("sleep-tabs")))
        .child(hint(t,tr("Right-click a tab and choose Sleep Tab to free memory. Unsaved page edits may be lost."))))
        .child(section(t,tr("Bookmarks"))).child(card(t).child(
          line(t,tr("Bookmarks"),&trf("%@ saved in Cascade", &[&m.prefs.bookmarks.len()]),
             clear("clear-bookmarks",tr("Clear Bookmarks…"),tr("Delete All Bookmarks"),B::ForgetBookmarks)
             .disabled(m.prefs.bookmarks.is_empty()))))
}
