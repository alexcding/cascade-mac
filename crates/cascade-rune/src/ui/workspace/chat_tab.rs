use super::*;
use crate::pane::{Command as C, Draft};
use rune::{FileDialogOptions, PopupItem, PopupMenu};

fn options(s: &mut State, tx: &mut Tx) {
    let Some(tab) = s.model.web() else { return };
    let Some(d) = tab.chat.as_deref() else { return };
    let id = tab.id;
    let mut menu = PopupMenu::new();
    if !d.bound {
        menu = menu
            .item(PopupItem::new("codex", tr("Codex")).checked(d.agent == crate::Agent::Codex))
            .item(PopupItem::new("claude", tr("Claude Code")).checked(d.agent == crate::Agent::Claude))
            .separator();
    }
    let selected = s
        .model
        .pane_shell()
        .map_or(&*d.model, |shell| field(&shell["modelSelection"], "model"));
    let names = s.pane.models.clone();
    for (i, name) in names.iter().enumerate() {
        menu = menu.item(PopupItem::new(i.to_string(), name).checked(name == selected))
    }
    if names.is_empty() {
        menu = menu.item(PopupItem::new("retry", tr("Reload Models")))
    }
    tx.popup_menu(menu, "pane-agent", move |s: &mut State, pick, tx| {
        let cmd = match pick {
            Some("codex") => C::Provider(crate::Agent::Codex),
            Some("claude") => C::Provider(crate::Agent::Claude),
            Some("retry") => C::Retry,
            Some(i) => {
                if let Some(name) = i.parse::<usize>().ok().and_then(|i| names.get(i)) {
                    C::Model(name.clone())
                } else {
                    return;
                }
            }
            None => return,
        };
        s.act(Pane(id, cmd), tx)
    });
}
fn attach(m: &crate::Model, tx: &mut Tx) {
    let Some(tab) = m.web() else { return };
    let id = tab.id;
    let Some(d) = tab.chat.as_deref() else { return };
    let thread = d.id.clone();
    let mut menu = PopupMenu::new()
        .item(PopupItem::new("image", tr("Attach Images…")))
        .item(PopupItem::new("paste", tr("Paste Image")))
        .item(PopupItem::new("mention", tr("Mention Files or Folders…")));
    if let Some(shell) = m.pane_shell() {
        menu = menu
            .separator()
            .item(PopupItem::new("plan", tr("Plan mode")).checked(shell["interactionMode"] == "plan"))
            .item(PopupItem::new("ask", tr("Ask first")).checked(shell["runtimeMode"] != "full-access"))
            .item(
                PopupItem::new("full", tr("Full access without approval"))
                    .checked(shell["runtimeMode"] == "full-access"),
            );
    }
    tx.popup_menu(menu, "pane-attach", move |s: &mut State, pick, tx| {
        if !s.model.pane_chat().is_some_and(|d| d.id == thread) {
            return;
        }
        match pick {
            Some("paste") => composer::paste_image(s, Page::Chat(thread), Some(id), tx),
            Some("image" | "mention") => {
                let images = pick == Some("image");
                let opts = if images {
                    FileDialogOptions::new()
                        .filter("Images", &["png", "jpg", "jpeg", "gif", "webp"])
                } else {
                    FileDialogOptions::new().allow_directories(true)
                };
                tx.open_files(opts, move |s: &mut State, paths, tx| {
                    if !s.model.pane_chat().is_some_and(|d| d.id == thread) {
                        return;
                    }
                    match paths {
                        Ok(Some(paths)) => s.act(
                            Pane(
                                id,
                                if images {
                                    C::Attach(paths)
                                } else {
                                    C::Mention(composer::mentions(paths))
                                },
                            ),
                            tx,
                        ),
                        Err(e) => s.model.error = e.to_string(),
                        _ => {}
                    }
                    tx.focus_when_shown("pane-draft", false)
                })
            }
            Some("plan") => s.act(
                Pane(
                    id,
                    C::Plan(
                        !s.model
                            .pane_shell()
                            .is_some_and(|c| c["interactionMode"] == "plan"),
                    ),
                ),
                tx,
            ),
            Some("full" | "ask") => s.act(Pane(id, C::Access(pick == Some("full"))), tx),
            _ => {}
        }
    });
}
pub(super) fn view(s: &State, cx: &mut Cx<State>, t: Theme, id: u64, d: &Draft, width: f32) -> El {
    let m = &s.model;
    let p = &s.pane;
    let busy = m.requests.busy;
    let shell = m.pane_shell();
    let mut body = col()
        .key("workspace-chat-panel")
        .w_full()
        .grow(1.)
        .min_h(0.);
    let images = m
        .images
        .get(&Page::Chat(d.id.clone()))
        .map_or(&[][..], Vec::as_slice);
    let typed = !d.text.text.trim().is_empty() || !images.is_empty();
    if d.bound {
        if shell.is_none() || !p.loaded {
            let title = if m.requests.pending.contains_key(&Read::PaneDetail)
                || m.requests.pending.contains_key(&Read::Chats)
            {
                tr("Loading chat…")
            } else if shell.is_none() {
                tr("Chat not found")
            } else {
                tr("Could not load chat")
            };
            return body
                .center()
                .gap(10.)
                .child(glyph("chat-bubbles", 32., t.muted))
                .child(label(title, 15., 540., t.ink))
                .child(t.button(tr("Retry"), Pane(id, C::Retry)));
        }
        body = body.child(
            col()
                .key(format!(
                    "pane-thread-{}-{}-{}",
                    d.id, t.dark, m.prefs.chat_zoom
                ))
                .w_full()
                .grow(1.)
                .min_h(0.)
                .on_layout_tx(move |s: &mut State, [_, _, w, h], tx| {
                    s.pane
                        .view
                        .configure((w, h), t.dark, t.background, s.model.prefs.chat_body());
                    tx.instant()
                })
                .child(cascade_chat_view::rune_chat::scoped_view::<State, true>(
                    s, cx,
                )),
        );
        if let Some(q) = &p.approval {
            return body.child(prompt::chat_card(q, t, busy, true));
        }
    } else {
        body = body.child(
            col().w_full().min_h(70.).grow(1.).center().child(
                label(
                    tr("What should we chat about?"),
                    if width < 360. { 20. } else { 23. },
                    430.,
                    t.ink,
                )
                .wrap(),
            ),
        );
        let available = m.available_chats();
        if !available.is_empty() {
            let h = 35. * available.len().min(5) as f32;
            let mut existing = scroll("pane-existing")
                .w_full()
                .min_h(35.)
                .max_h(h)
                .h(h)
                .shrink();
            for chat in available {
                let key = field(chat, "id");
                let mut line = row()
                    .key(format!("pane-chat-existing-{key}"))
                    .w_full()
                    .h(35.)
                    .px(10.)
                    .gap(8.)
                    .center_y()
                    .radius(8.)
                    .hover(t.hover)
                    .child(symbols::agent(
                        field(&chat["modelSelection"], "provider"),
                        t,
                    ))
                    .child(
                        label(chat_title(chat), 13., 460., t.ink)
                            .min_w(0.)
                            .grow(1.)
                            .truncate(),
                    );
                if chat["hasPendingApprovals"] == true {
                    line = line.child(label(tr("Needs input"), 11., 450., t.warn))
                } else if chat["latestTurn"]["state"] == "running" {
                    line = line.child(label(tr("Working"), 11., 450., t.muted))
                }
                existing = existing.child(
                    click(line, &chat_title(chat), Pane(id, C::Open(key.into())))
                        .disabled(busy || typed),
                );
            }
            body = body
                .child(label(tr("Chats in This Worktree"), 12., 590., t.muted).pl(26.))
                .child(col().w_full().px(16.).min_h(35.).max_h(h).child(existing))
        }
    }
    let mut foot = col().w_full().px(16.).py(16.).gap(6.).items_center();
    if !images.is_empty() {
        let mut files = scroll("pane-images")
            .w_full()
            .h(30. * images.len().min(2) as f32);
        for image in images {
            let name = image.path.file_name().unwrap_or_default().to_string_lossy();
            let mut line = row().w_full().h(30.).gap(6.).center_y();
            if let Some(pixels) = &image.thumbnail {
                line = line.child(
                    el().size(24., 24.)
                        .pixels_fit(pixels, rune::SurfaceFit::Fit)
                        .clip_rounded(4.),
                )
            } else {
                line = line.child(symbols::file(m, &name, 14., t))
            }
            files = files.child(
                line.child(
                    label(name.into_owned(), 12., 450., t.ink)
                        .grow(1.)
                        .min_w(0.)
                        .truncate(),
                )
                .child(
                    t.button(tr("Remove"), Pane(id, C::Remove(image.path.clone())))
                        .disabled(busy),
                ),
            );
        }
        foot = foot.child(files)
    }
    let name = if d.agent == crate::Agent::Claude {
        "Claude"
    } else {
        "Codex"
    };
    let edit = d.text.model_id();
    let draft = text_input(&d.text, TextStyle::new(15., 420.).lh(18.))
        .w_full()
        .min_h(36.)
        .px(8.)
        .wrap_anywhere()
        .key("pane-draft")
        .label(tr("Chat message"))
        .placeholder(trf("Ask %@ anything", &[&name]), t.muted)
        .color(t.ink)
        .on_input_paste(composer::Composer::Pane(id).paste(&d.text))
        .on_edit_opt(move |s: &mut State| {
            let draft = &mut s.model.pane_chat_mut()?.text;
            (draft.model_id() == edit).then_some(draft)
        })
        .on_submit(move |s: &mut State, tx| s.act(Pane(id, C::Send), tx));
    let draft = rune::auto_grow(draft, 2, 10).key("pane-draft-viewport");
    let model = shell.map_or(&*d.model, |c| field(&c["modelSelection"], "model"));
    let model = if model.is_empty() {
        if m.requests.pending.contains_key(&Read::PaneModels) {
            tr("Loading…")
        } else {
            tr("Choose Model")
        }
    } else {
        model
    };
    let stop = p.working && !typed;
    let enabled = !busy
        && !s.staging_image(&d.text)
        && if d.bound {
            typed || stop
        } else {
            !d.model.is_empty()
        };
    let controls = row()
        .w_full()
        .center_y()
        .gap(6.)
        .child(
            t.popup(
                "pane-attach",
                tr("Attach files or change mode"),
                row()
                    .size(32., 32.)
                    .radius(16.)
                    .center()
                    .child(glyph("plus-medium", 17., t.ink)),
                attach,
            ),
        )
        .child(
            row()
                .key("pane-agent")
                .min_w(0.)
                .shrink()
                .h(30.)
                .radius(15.)
                .px(6.)
                .gap(6.)
                .center_y()
                .hover(t.hover)
                .role("button")
                .label(tr("Choose agent and model"))
                .focusable(true)
                .hit()
                .on_press(options)
                .child(symbols::agent(d.agent.provider(), t))
                .child(label(model, 12., 490., t.ink).min_w(0.).shrink().truncate())
                .child(glyph("down", 10., t.muted)),
        )
        .child(flex())
        .child(t.microphone(s, voice::Composer::Pane(id)))
        .child(click(
            row()
                .key("pane-submit")
                .size(32., 32.)
                .center()
                .radius(16.)
                .press_scale(0.94)
                .disabled(!enabled)
                .fill(if enabled { t.ink } else { t.ink.alpha(0.18) })
                .child(glyph(
                    if stop { "stop" } else { "arrow-up" },
                    18.,
                    t.surface,
                )),
            if stop {
                tr("Stop")
            } else if d.bound {
                tr("Send")
            } else {
                tr("Start Chat")
            },
            Pane(id, if stop { C::Stop } else { C::Send }),
        ));
    if shell.is_some_and(|c| c["runtimeMode"] == "full-access") {
        foot = foot.child(label(tr("Full access without approval"), 12., 550., t.warn))
    }
    if shell.is_some_and(|c| c["interactionMode"] == "plan") {
        foot = foot.child(label(tr("Plan mode"), 12., 550., t.muted))
    }
    body.child(super::completion::suggestions(
        m,
        t,
        composer::Composer::Pane(id),
        foot,
        t.composer(s, voice::Composer::Pane(id), draft, controls)
            .key("pane-composer")
            .on_drop_files(move |s: &mut State, paths, tx| {
                composer::drop_files(s, paths, Some(id), tx)
            }),
    ))
}
