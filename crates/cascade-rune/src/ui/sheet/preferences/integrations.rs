use super::*;

fn credentials(m: &Model, t: Theme, body: El) -> El {
    let d = &m.settings.draft;
    body.child(section(t, tr("Polling")))
        .child(
            card(t)
                .child(line(
                    t,
                    tr("GitHub poll interval"),
                    tr("Seconds between PR refreshes. Minimum 15."),
                    field_edit(
                        t,
                        d,
                        "interval",
                        tr("GitHub poll interval"),
                        |d| &mut d.poll,
                        |d| &d.poll,
                    )
                    .w(72.),
                ))
                .child(rule(t))
                .child(line(
                    t,
                    tr("Jira poll interval"),
                    tr("Seconds between ticket refreshes. Minimum 30."),
                    field_edit(
                        t,
                        d,
                        "jira-interval",
                        tr("Jira poll interval"),
                        |d| &mut d.jira_poll,
                        |d| &d.jira_poll,
                    )
                    .w(72.),
                )),
        )
        .child(section(t, tr("Jira")))
        .child(
            card(t)
                .child(line(
                    t,
                    tr("Jira site URL"),
                    tr("Leave blank to use the site acli is signed in to."),
                    field_edit(
                        t,
                        d,
                        "jira-site",
                        tr("Jira site URL"),
                        |d| &mut d.site,
                        |d| &d.site,
                    )
                    .w(202.),
                ))
                .child(rule(t))
                .child(line(
                    t,
                    tr("API token"),
                    tr("Stored with your other settings."),
                    row()
                        .gap(6.)
                        .center_y()
                        .child(
                            field_edit(
                                t,
                                d,
                                "jira-token",
                                tr("API token"),
                                |d| &mut d.token,
                                |d| &d.token,
                            )
                            .w(145.),
                        )
                        .child(
                            t.button(
                                if d.token.is_revealed() {
                                    tr("Hide")
                                } else {
                                    tr("Show")
                                },
                                Action::RevealJiraToken,
                            )
                            .key("settings-jira-reveal")
                            .help(tr("Show or hide the Jira API token")),
                        ),
                )),
        )
        .child(save(m, t))
}

fn unchecked(m: &Model, read: Read) -> &'static str {
    if m.requests.pending.contains_key(&read) {
        tr("Checking…")
    } else {
        tr("Not checked")
    }
}

fn status_row(t: Theme, title: &str, status: &str, key: String, controls: El) -> El {
    let color = match status {
        "Installed" | "Signed in" => t.good,
        "Not signed in" | "Update available" => t.warn,
        _ => t.muted,
    };
    row()
        .w_full()
        .center_y()
        .gap(8.)
        .child(
            label(title, 13., 430., t.ink)
                .grow(1.)
                .min_w(85.)
                .wrap_anywhere(),
        )
        .child(
            row()
                .key(key)
                .px(7.)
                .py(3.)
                .radius(10.)
                .fill(color.alpha(0.12))
                .child(label(tr(status), 11., 500., color).wrap().shrink())
                .shrink()
                .max_w(128.)
                .min_w(0.),
        )
        .child(row().min_w(186.).center_y().child(flex()).child(controls))
}

fn tool_row(m: &Model, t: Theme, id: &str) -> El {
    let tool = settings::tool(id).expect("registered CLI");
    let item = &m.settings.tools[id];
    let present = item["present"].as_bool();
    let status = match present {
        None => unchecked(m, Read::Tools),
        Some(false) if matches!(id, "claudeAcp" | "codexAcp" | "ghWebhook") => tr("Not installed"),
        Some(false) => tr("Not found"),
        Some(true) if matches!(id, "gh" | "acli") => match item["authed"].as_bool() {
            Some(true) => tr("Signed in"),
            Some(false) => tr("Not signed in"),
            None => tr("Installed, sign-in status unavailable"),
        },
        Some(true) => "Installed",
    };
    let mut controls = col().gap(6.);
    if present == Some(false) {
        controls = controls.child(tap(t, &format!("install-{id}"), tr("Install"), move |s, tx| {
            if let Err(error) = tx.open_url(tool.guide) {
                s.model.error = error.to_string()
            }
        }));
    }
    // Login commands are useful before a probe has finished. Show
    // install commands only for a confirmed missing program.
    if let Some((label, command)) = tool.command(present != Some(false)) {
        controls = controls.child(
            tap(t, &format!("copy-command-{id}"), label, move |_, tx| {
                tx.copy(command.to_owned())
            })
            .help(command),
        )
    }
    status_row(t, tool.title, status, format!("cli-status-{id}"), controls)
}

pub(super) fn tools(m: &Model, t: Theme, body: El) -> El {
    let mut group = card(t).child(hint(t, tr("Use your installed tools and existing sign-ins.")));
    for id in ["claude", "codex", "gh", "acli"] {
        group = group.child(rule(t)).child(tool_row(m, t, id));
    }
    body.child(group)
}

fn hook_row(m: &Model, t: Theme, id: &str) -> El {
    let status_line = id == "claude-statusline";
    let (title, key, status_key) = if status_line {
        (
            "Claude",
            "statusline-toggle".into(),
            "statusline-status".into(),
        )
    } else {
        (
            settings::tool(id).expect("registered agent").title,
            format!("hook-toggle-{id}"),
            format!("hook-status-{id}"),
        )
    };
    let (status, verb, enable) = match field(&m.settings.hooks, id) {
        "installed" => ("Installed", tr("Remove"), false),
        "outdated" => (tr("Update available"), tr("Update"), true),
        "absent" => (tr("Not installed"), tr("Install"), true),
        _ => {
            return status_row(
                t,
                title,
                unchecked(m, Read::Hooks),
                status_key,
                tap(t, &key, tr("Install"), |_, _| {})
                    .disabled(true)
                    .opacity(0.5),
            );
        }
    };
    let button = management::confirm(
        t,
        &key,
        verb,
        trf("%@ for %@", &[&verb, &title]),
        settings::Operation::Hook(id.into(), enable),
    )
    .disabled(m.requests.busy || m.requests.pending.contains_key(&Read::Hooks));
    status_row(t, title, status, status_key, button)
}

pub(super) fn workflow(m: &Model, t: Theme, body: El) -> El {
    body.child(section(t, tr("Workflow hooks"))).child(
        card(t)
            .child(hint(
                t,
                tr("Hooks report when an agent starts and finishes a turn. \
                Installing or removing hooks preserves your other configuration."),
            ))
            .child(rule(t))
            .child(hook_row(m, t, "claude"))
            .child(rule(t))
            .child(hook_row(m, t, "codex")),
    )
}

fn codex_permissions(m: &Model, t: Theme) -> El {
    const KEY: &str = "settings-codex-yolo";
    const TITLE: &str = "Never ask for permission (--yolo)";
    let toggle = t
        .switch_with(m.prefs.codex_yolo, m.requests.busy, |s, tx| {
            if s.model.prefs.codex_yolo {
                s.act(Action::CodexYolo(false), tx);
                return;
            }
            let menu = PopupMenu::new()
                .item(PopupItem::new("cancel", tr("Cancel")))
                .item(PopupItem::new(
                    "enable",
                    tr("Disable prompts and sandbox for local Codex terminals"),
                ));
            tx.popup_menu(menu, KEY, |s: &mut State, pick, tx| {
                if pick == Some("enable") {
                    s.act(Action::CodexYolo(true), tx);
                }
            });
        })
        .key(KEY)
        .label(tr(TITLE));
    card(t).child(line(t,tr(TITLE),tr("New and resumed local Codex terminals will run commands without asking and without a sandbox. \
                Chats, automations and remote launches keep their configured permissions."),toggle))
}

pub(super) fn mobile_link(t: Theme) -> El {
    let title = tr("Get Cascade for iOS on TestFlight");
    settings_link(
        t,
        "mobile-app-testflight",
        "iphone",
        title,
        crate::ui::sheet::account::MOBILE_URL.into(),
    )
}

pub(super) fn view(m: &Model, t: Theme, body: El) -> El {
    use settings::Integration::*;
    let checking = m.requests.pending.contains_key(&Read::Tools);
    let body = body
        .child(
            card(t)
                .child(line(
                    t,
                    tr("Setup assistant"),
                    tr("Walks through installing the tools and agent hooks again."),
                    t.button(tr("Run Setup Assistant…"), Action::Show(Sheet::Welcome))
                        .key("cli-show-welcome"),
                ))
                .child(rule(t))
                .child(mobile_link(t)),
        )
        .child(
            row()
                .w_full()
                .center_y()
                .pt(19.)
                .px(10.)
                .child(label(tr("CLI integration"), 13., 675., t.ink))
                .child(flex())
                .child(
                    t.push_button(
                        if checking { tr("Checking…") } else { tr("Refresh") },
                        Action::Preferences(Section::Integrations),
                        false,
                        checking || m.requests.busy,
                    )
                    .key("cli-refresh"),
                ),
        );
    let d = &m.settings.draft;
    let option = |id: &str, title: &str, explanation: &str, on: bool, action, missing: &str| {
        let toggle = line(
            t,
            title,
            explanation,
            t.switch(
                on,
                Action::Integration(action),
                !m.settings.loaded || m.requests.busy,
            )
            .key(format!("settings-{id}"))
            .label(title),
        );
        let program = tool_row(m, t, id);
        let mut group = if id == "ghWebhook" {
            card(t).child(program).child(rule(t)).child(toggle)
        } else {
            card(t).child(toggle).child(rule(t)).child(program)
        };
        if on && m.settings.tools[id]["present"] == false {
            group = group.child(label(missing, 12., 430., t.warn).wrap().w_full())
        }
        group
    };
    let body = tools(m, t, body)
        .child(section(t, tr("GitHub webhooks")))
        .child(option(
            "ghWebhook",
            tr("Forward GitHub webhooks"),
            tr("Pull request events reach Cascade as they happen. Pull requests refresh and automations run at once. When disabled or unavailable, pull requests refresh when you look at them."),
            d.webhooks,
            Webhooks,
            tr("The gh webhook extension is missing. Pull requests will refresh when you view them."),
        ));
    let body = workflow(m, t, management::forwarders(m, t, body))
        .child(section(t, tr("Context status line")))
        .child(
            card(t)
                .child(hint(
                    t,
                    tr("Show context usage for Claude Code sessions started outside Cascade. \
                Sessions started here already report it. Your existing status line is preserved."),
                ))
                .child(rule(t))
                .child(hook_row(m, t, "claude-statusline")),
        )
        .child(section(t, tr("Codex permissions")))
        .child(codex_permissions(m, t))
        .child(section(t, tr("Claude chats")))
        .child(option(
            "claudeAcp",
            tr("Use ACP for Claude chats"),
            tr("Experimental. Uses claude-agent-acp when the next chat agent starts. \
                Terminal sessions are unaffected."),
            d.claude_acp,
            ClaudeAcp,
            tr("Install claude-agent-acp before starting a Claude chat."),
        ))
        .child(section(t, tr("Codex chats")))
        .child(option(
            "codexAcp",
            tr("Use ACP for Codex chats"),
            tr("Uses codex-acp when the next chat agent starts. \
                Chats that always ask for approval still use Codex directly."),
            d.codex_acp,
            CodexAcp,
            tr("Install codex-acp before starting a Codex chat."),
        ));
    credentials(m, t, body)
}
