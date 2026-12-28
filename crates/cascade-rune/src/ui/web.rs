use super::*;
mod start;
use Action::Web;
use browser::{Command as B, Tab};
use rune::{PopupItem, PopupMenu};

#[derive(Clone, Copy)]
struct DragTab(u64);

fn close_group(s: &mut State, keep: u64, ids: &[u64], tx: &mut Tx) {
    if !s
        .model
        .tabs()
        .is_some_and(|tabs| tabs.list.iter().any(|t| t.id == keep))
    {
        return;
    }
    for &id in ids {
        if id == keep
            || !s
                .model
                .tabs()
                .is_some_and(|tabs| tabs.list.iter().any(|t| t.id == id))
        {
            continue;
        }
        s.act(Web(B::Select(id)), tx);
        if s.model.web().is_some_and(|tab| tab.id == id) {
            let shell = s.model.web().unwrap().shell;
            s.act(Web(if shell { B::EndShell(id) } else { B::Close }), tx);
        }
    }
    s.act(Web(B::Select(keep)), tx);
}

fn choose_tab(m: &Model, tx: &mut Tx) {
    let Some(tabs) = m.tabs() else { return };
    let menu = PopupMenu::new().items(tabs.list.iter().map(|t| {
        PopupItem::new(
            t.id.to_string(),
            if t.title.is_empty() {
                t.label()
            } else {
                t.title.clone()
            },
        )
        .checked(Some(t.id) == tabs.selected)
    }));
    tx.popup_menu(menu, "tab-list", |s: &mut State, pick, tx| {
        if let Some(id) = pick.and_then(|p| p.parse().ok()) {
            s.act(Web(B::Select(id)), tx)
        }
    });
}
pub(super) fn strip(m: &Model, t: Theme, width: f32, maximized: bool, files: bool) -> El {
    let inset = if maximized && m.hide_sidebar { 86. } else { 8. };
    let mut row_tabs = row()
        .w_full()
        .h(50.)
        .center_y()
        .pl(inset)
        .pr(8.)
        .gap(6.)
        .window_drag();
    let selected = if files { tr("Files") } else { tr("Diff") };
    let list = m.tabs().map_or(&[][..], |tabs| tabs.list.as_slice());
    let mut track = t.toolbar_group().grow(1.).min_w(0.);
    let room = width - inset - 126.;
    let mut base = row()
        .center()
        .h(30.)
        .radius(15.)
        .gap(4.)
        .hover(t.hover)
        .child(glyph(
            if files {
                "folder-2"
            } else {
                "difference-modified"
            },
            16.,
            t.muted,
        ));
    base = if list.is_empty() || room > 300. && list.len() < 3 {
        base.grow(1.)
            .min_w(0.)
            .child(label(selected, 13., 550., t.ink))
    } else {
        base.w(32.)
    };
    if m.web().is_none() {
        base = base.fill(t.hover)
    }
    if !m.folder().is_empty() {
        track = track.child(click(base, selected, Web(B::Select(0))).key(if files {
            "files-title"
        } else {
            "diff-tab"
        }));
    }
    let count = (1. + ((room - 156.) / 36.).floor()).max(1.) as usize;
    let compact = room < 120. * (list.len() + 1) as f32;
    let start = list
        .iter()
        .position(|page| Some(page.id) == m.web().map(|x| x.id))
        .unwrap_or(0)
        .saturating_sub(count - 1);
    for tab in list.iter().skip(start).take(count) {
        let active = m.web().is_some_and(|x| x.id == tab.id);
        let title = tab
            .chat
            .as_ref()
            .filter(|d| d.bound)
            .and_then(|d| m.library.chats.iter().find(|c| c["id"] == d.id))
            .map(chat_title)
            .unwrap_or_else(|| tab.label());
        let id = tab.id;
        let can_sleep = tab.can_sleep(list);
        let asleep = tab.asleep;
        let speaker = !asleep && (tab.playing_audio || tab.muted);
        let mute_title = if tab.muted {
            tr("Unmute this tab")
        } else {
            tr("Mute this tab")
        };
        let position = list.iter().position(|t| t.id == id).unwrap();
        let total = list.len();
        let mut pill = row()
            .key(format!("pill-{id}"))
            .h(30.)
            .min_w(0.)
            .radius(15.)
            .center_y()
            .px(3.)
            .hover(t.hover);
        let icon_only = compact && !active && m.web().is_some();
        if icon_only {
            pill = pill.w(36.)
        } else {
            pill = pill.grow(1.)
        }
        if active {
            pill = pill.fill(t.hover).child(
                t.icon("cross-small", tr("Close Tab"), Web(B::Close))
                    .key("web-close")
                    .size(24., 24.),
            );
        }
        let mut content = row().h(28.).grow(1.).min_w(0.).gap(4.).center();
        if tab.asleep || icon_only || !compact {
            content = content.child(glyph(
                if tab.files.is_some() {
                    "folder-2"
                } else if tab.chat.is_some() {
                    "chat-bubbles"
                } else if tab.shell {
                    "tool-terminal"
                } else if speaker && icon_only {
                    if tab.muted { "volume-x" } else { "volume-2" }
                } else if tab.asleep {
                    "leaf"
                } else {
                    "globe"
                },
                14.,
                t.muted,
            ))
        }
        if !icon_only {
            content = content.child(
                label(&title, 12., 500., t.ink)
                    .truncate()
                    .min_w(0.)
                    .shrink(),
            )
        }
        let content = click(content, &title, Web(B::Select(tab.id)))
            .key(format!("tab-{}", tab.id))
            .drag_payload(DragTab(id))
            .drag_preview_label(&title)
            .accepts_payload(move |s: &State, p| {
                p.downcast_ref::<DragTab>().is_some_and(|from| {
                    from.0 != id
                        && s.model
                            .tabs()
                            .is_some_and(|tabs| tabs.list.iter().any(|t| t.id == from.0))
                })
            })
            .on_payload_drop_as(move |s: &mut State, from: &DragTab, _, tx| {
                s.act(Web(B::MoveTab(from.0, id)), tx)
            })
            .on_secondary_press(move |_: &mut State, p, tx| {
                let mut menu = PopupMenu::new();
                if can_sleep {
                    menu = menu.item(PopupItem::new("sleep", tr("Sleep Tab")))
                }
                if asleep {
                    menu = menu.item(PopupItem::new("resume", tr("Resume")))
                }
                if speaker {
                    menu = menu.item(PopupItem::new("mute", mute_title));
                }
                menu = menu.item(PopupItem::new("close", tr("Close Tab")));
                if total > 1 {
                    menu = menu
                        .item(PopupItem::new("others", tr("Close Other Tabs")))
                        .item(
                            PopupItem::new("left", tr("Close Tabs to the Left")).enabled(position > 0),
                        )
                        .item(
                            PopupItem::new("right", tr("Close Tabs to the Right"))
                                .enabled(position + 1 < total),
                        );
                }
                tx.popup_menu(menu, p, move |s: &mut State, pick, tx| {
                    if !s
                        .model
                        .tabs()
                        .is_some_and(|tabs| tabs.list.iter().any(|tab| tab.id == id))
                    {
                        return;
                    }
                    let command = match pick {
                        Some("mute") => return s.act(Web(B::Mute(id)), tx),
                        Some(side @ ("others" | "left" | "right")) => {
                            let tabs = s.model.tabs().unwrap();
                            let Some(at) = tabs.list.iter().position(|t| t.id == id) else {
                                return;
                            };
                            let mut ids = vec![];
                            let mut shells = 0;
                            for (i, t) in tabs.list.iter().enumerate() {
                                if i == at
                                    || (side == "left" && i > at)
                                    || (side == "right" && i < at)
                                {
                                    continue;
                                }
                                ids.push(t.id);
                                if t.shell {
                                    shells += 1;
                                }
                            }
                            if shells == 0 {
                                return close_group(s, id, &ids, tx);
                            }
                            tx.popup_menu(
                                PopupMenu::new()
                                    .item(PopupItem::new("cancel", tr("Cancel")))
                                    .item(PopupItem::new(
                                        "end",
                                        if shells == 1 {
                                            tr("Stop Shell and Close Tabs").to_owned()
                                        } else {
                                            trf("Stop %@ Shells and Close Tabs", &[&shells])
                                        },
                                    )),
                                format!("tab-{id}"),
                                move |s: &mut State, pick, tx| {
                                    if pick == Some("end") {
                                        close_group(s, id, &ids, tx)
                                    }
                                },
                            );
                            return;
                        }
                        Some("sleep") => B::Sleep,
                        Some("resume") => B::Resume,
                        Some("close") => B::Close,
                        _ => return,
                    };
                    s.act(Web(B::Select(id)), tx);
                    s.act(Web(command), tx)
                })
            })
            .help(if tab.title.is_empty() {
                &title
            } else {
                &tab.title
            });
        pill = pill.child(content);
        if speaker && !icon_only && !active {
            pill = pill.child(
                t.icon(
                    if tab.muted { "volume-x" } else { "volume-2" },
                    mute_title,
                    Web(B::Mute(id)),
                )
                .size(22., 22.)
                .key(format!("mute-tab-{id}"))
                .help(mute_title),
            );
        }
        if active && can_sleep && room >= 210. {
            pill = pill.child(
                click(
                    row()
                        .size(22., 22.)
                        .center()
                        .hover(t.hover)
                        .radius(11.)
                        .child(glyph("leaf", 14., t.muted)),
                    tr("Sleep Tab"),
                    Web(B::Sleep),
                )
                .key("web-sleep")
                .help(tr("Sleep Tab. Unsaved page edits may be lost.")),
            )
        }
        track = track.child(pill);
    }
    if list.len() > count {
        track = track.child(
            t.popup(
                "tab-list",
                tr("All Tabs"),
                row()
                    .size(26., 26.)
                    .center()
                    .radius(13.)
                    .child(glyph("down", 14., t.ink)),
                choose_tab,
            ),
        );
    }
    row_tabs = row_tabs.child(track).child(
        t.toolbar_group()
            .child(
                t.popup(
                    "new-tab",
                    tr("New Tab"),
                    row().size(32., 32.).radius(16.).center().child(glyph(
                        "plus-medium",
                        16.,
                        t.ink,
                    )),
                    start::menu,
                )
                .help(tr("New Tab")),
            )
            .child(t.icon(
                if maximized { "restore" } else { "arrows-hide" },
                tr("Maximize Panel"),
                Action::Maximize,
            ))
            .child(
                t.icon(
                    "sidebar-simple-right-wide",
                    tr("Hide Inspector"),
                    Action::Inspector,
                )
                .key("hide-pane"),
            ),
    );
    row_tabs
}
pub(super) fn page(s: &State, t: Theme, tab: &Tab, width: f32) -> El {
    if tab.chooser() {
        return start::chooser(&s.model, t, width);
    }
    let field = text_input(&tab.address, TextStyle::new(13., 430.))
        .single_line()
        .key("web-address")
        .label(tr("Web address"))
        .placeholder(tr("Search or enter address"), t.muted)
        .color(t.ink)
        .grow(1.)
        .min_w(0.)
        .h(30.)
        .pt(6.)
        .on_edit(|s: &mut State| &mut s.model.web_mut().unwrap().address)
        .on_submit(|s: &mut State, tx| s.act(Web(B::Submit), tx));
    let reload = if tab.loading { B::Stop } else { B::Reload };
    let saved = s.model.prefs.bookmarks.contains(&tab.url);
    let button = |icon: &str, title: &str, cmd| {
        click(
            row()
                .size(28., 28.)
                .radius(14.)
                .hover(t.hover)
                .center()
                .child(glyph(icon, 16., t.ink)),
            title,
            Web(cmd),
        )
        .help(title)
    };
    let bar = row()
        .w_full()
        .h(42.)
        .px(8.)
        .center_y()
        .gap(3.)
        .child(
            t.toolbar_group()
                .h(32.)
                .child(
                    button("back", tr("Back"), B::Back)
                        .disabled(!tab.back || tab.asleep)
                        .opacity(if tab.back && !tab.asleep { 1. } else { 0.35 }),
                )
                .child(el().size(0.7, 14.).fill(t.rule))
                .child(
                    button("chevron-right", tr("Forward"), B::Forward)
                        .disabled(!tab.forward || tab.asleep)
                        .opacity(if tab.forward && !tab.asleep { 1. } else { 0.35 }),
                ),
        )
        .child(
            row()
                .center_y()
                .grow(1.)
                .min_w(0.)
                .h(32.)
                .pl(10.)
                .pr(2.)
                .radius(16.)
                .border(0.7, t.rule)
                .child(field)
                .children((!tab.asleep && (tab.playing_audio || tab.muted)).then(|| {
                    let (icon, title) = if tab.muted {
                        ("volume-x", tr("Unmute this tab"))
                    } else {
                        ("volume-2", tr("Mute this tab"))
                    };
                    button(icon, title, B::Mute(tab.id)).key("mute-tab")
                }))
                .child(
                    button(
                        if tab.loading {
                            "cross-small"
                        } else {
                            "refresh"
                        },
                        if tab.loading {
                            tr("Stop Loading")
                        } else {
                            tr("Reload Page")
                        },
                        reload,
                    )
                    .key("web-reload")
                    .disabled(tab.url.is_empty()),
                ),
        )
        .child(
            t.toolbar_group()
                .h(32.)
                .child(
                    button(
                        "star",
                        if saved {
                            tr("Remove Bookmark")
                        } else {
                            tr("Bookmark Page")
                        },
                        B::Bookmark,
                    )
                    .key("web-bookmark")
                    .disabled(tab.url.is_empty())
                    .fill(if saved { t.selected } else { t.hover }),
                )
                .child(el().size(0.7, 14.).fill(t.rule))
                .child(
                    button("link", tr("Open in Default Browser"), B::External)
                        .disabled(tab.url.is_empty()),
                ),
        );
    let mut pane = col()
        .w_full()
        .grow(1.)
        .min_h(0.)
        .key(format!("browser-{}", tab.id))
        .child(bar);
    #[cfg(target_os = "macos")]
    if s.viewed_remotely(tab.id) {
        let id = tab.id;
        pane = pane.child(
            row()
                .key("remote-view")
                .w_full()
                .h(36.)
                .px(10.)
                .gap(7.)
                .center_y()
                .child(glyph("display", 14., t.muted))
                .child(
                    label(tr("Open on a paired device"), 12., 450., t.muted)
                        .grow(1.)
                        .min_w(0.)
                        .truncate(),
                )
                .child(
                    t.button(tr("End Remote View"), Action::DismissError)
                        .key("end-remote-view")
                        .on_press(move |s: &mut State, tx: &mut Tx| {
                            s.end_remote_view(id);
                            tx.instant()
                        }),
                ),
        );
    }
    let suggested = s.model.suggestions(tab);
    if !suggested.is_empty() {
        let mut options = scroll("address-results")
            .max_h(144.)
            .min_h((suggested.len().min(4) * 34) as f32);
        let selected = tab.highlight.filter(|i| *i < suggested.len());
        for (i, (icon, name, url)) in suggested.iter().enumerate() {
            options = options.child(
                click(
                    row()
                        .w_full()
                        .h(34.)
                        .center_y()
                        .px(12.)
                        .gap(7.)
                        .radius(8.)
                        .fill(if selected == Some(i) {
                            t.selected
                        } else {
                            t.surface
                        })
                        .hover(t.hover)
                        .child(glyph(icon, 14., t.muted))
                        .child(label(name, 13., 480., t.ink).min_w(0.).shrink().truncate())
                        .child(
                            label(
                                url::Url::parse(url)
                                    .ok()
                                    .and_then(|u| u.host_str().map(str::to_owned))
                                    .unwrap_or_default(),
                                12.,
                                430.,
                                t.muted,
                            )
                            .min_w(0.)
                            .shrink()
                            .truncate(),
                        ),
                    name,
                    Web(B::Visit(url.clone())),
                )
                .key(format!("address-option-{i}")),
            );
        }
        let count = suggested.len();
        let id = tab.id;
        pane = pane
            .child(options)
            .on_key_preview(move |s: &mut State, e, tx| {
                let Some(tab) = s.model.web_mut().filter(|t| t.id == id) else {
                    return false;
                };
                if e.mods != rune::Mods::NONE {
                    return false;
                }
                match e.key {
                    rune::Key::Up => {
                        tab.highlight =
                            Some(selected.map_or(count - 1, |i| (i + count - 1) % count))
                    }
                    rune::Key::Down => {
                        tab.highlight = Some(selected.map_or(0, |i| (i + 1) % count))
                    }
                    rune::Key::Escape => {
                        tab.highlight = None;
                        tab.address = TextEdit::new(&tab.url);
                        return true;
                    }
                    rune::Key::Enter if selected.is_some() => {
                        let url = suggested[selected.unwrap()].2.clone();
                        s.act(Web(B::Visit(url)), tx);
                        return true;
                    }
                    _ => {
                        tab.highlight = None;
                        return false;
                    }
                }
                tx.scroll_into_view(format!("address-option-{}", tab.highlight.unwrap()));
                true
            });
    }
    if let Some(q) = &tab.find {
        pane = pane.child(
            row()
                .w_full()
                .center_y()
                .px(10.)
                .h(36.)
                .gap(3.)
                .child(
                    text_input(q, TextStyle::new(13., 440.))
                        .single_line()
                        .key("web-find")
                        .label(tr("Find in Page"))
                        .placeholder(tr("Find in Page"), t.muted)
                        .color(t.ink)
                        .grow(1.)
                        .min_w(0.)
                        .h(28.)
                        .pt(5.)
                        .on_edit(|s: &mut State| s.model.web_mut().unwrap().find.as_mut().unwrap())
                        .on_submit(|s: &mut State, tx| s.act(Web(B::Match(false)), tx)),
                )
                .child(button("arrow-up", tr("Previous Match"), B::Match(true)))
                .child(button("arrow-down", tr("Next Match"), B::Match(false)))
                .child(button("cross-small", tr("Close Find"), B::Find)),
        );
    }
    if !tab.downloads.is_empty() {
        let mut list = col()
            .key("downloads")
            .w_full()
            .max_h(88.)
            .scroll(rune::ScrollSpec::default());
        for download in tab.downloads.iter().rev() {
            let name = download
                .path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy();
            let mut row = row()
                .key(format!("download-{}", download.id))
                .w_full()
                .h(40.)
                .gap(6.)
                .center_y()
                .px(10.)
                .child(glyph("arrow-down", 15., t.muted))
                .child(
                    label(name.as_ref(), 12., 480., t.ink)
                        .truncate()
                        .min_w(0.)
                        .grow(1.)
                        .help(name.as_ref()),
                );
            if let Some(percent) = download.percent {
                row = row.child(label(
                    if percent == 0 {
                        "Saving…".to_owned()
                    } else {
                        format!("{percent}%")
                    },
                    12.,
                    450.,
                    t.muted,
                ));
            } else if let Some(error) = &download.error {
                row = row.child(label(tr("Failed"), 12., 500., t.danger).help(error));
            } else {
                row = row.child(
                    t.button(tr("Show in Finder"), Web(B::RevealDownload(download.id)))
                        .key("reveal-download"),
                );
            }
            row = row.child(
                button(
                    "cross-small",
                    if download.percent.is_some() {
                        tr("Cancel Download")
                    } else {
                        tr("Dismiss Download")
                    },
                    B::DismissDownload(download.id),
                )
                .key("dismiss-download"),
            );
            list = list.child(row)
        }
        pane = pane.child(list)
    }
    if !tab.error.is_empty() {
        pane = pane.child(
            label(&tab.error, 12., 450., t.danger)
                .wrap_anywhere()
                .w_full()
                .px(12.)
                .py(6.),
        )
    }
    if tab.asleep {
        return pane.child(
            col()
                .grow(1.)
                .w_full()
                .center()
                .gap(12.)
                .child(glyph("leaf", 30., t.muted))
                .child(label(tr("Tab sleeping"), 15., 600., t.ink))
                .child(t.button(tr("Resume"), Web(B::Resume)).key("web-resume")),
        );
    }
    #[cfg(target_os = "macos")]
    if let Some(request) = s.web_views.dialog.as_ref().filter(|d| d.tab == tab.id) {
        return pane.child(web_dialog(request, t));
    }
    if let Some(slot) = s.web_views.slot(tab.id) {
        return pane.child(
            el().key(format!("web-view-{}", tab.id))
                .grow(1.)
                .min_h(0.)
                .w_full()
                .native_view(slot),
        );
    }
    pane.child(start::web(&s.model, t, tab, width))
}

#[cfg(target_os = "macos")]
fn web_dialog(d: &browser::dialogs::Pending, t: Theme) -> El {
    use cascade_webkit::dialog::Kind;
    let id = d.id;
    let answer = move |title: &str, accept: bool| {
        row()
            .key(if accept { "web-ok" } else { "web-cancel" })
            .role("button")
            .label(title)
            .h(28.)
            .px(14.)
            .radius(14.)
            .center()
            .focusable(true)
            .hit()
            .fill(if accept { t.accent } else { t.hover })
            .hover(t.selected)
            .child(label(
                title,
                13.,
                500.,
                if accept { Color::WHITE } else { t.ink },
            ))
            .on_press(move |s: &mut State, tx: &mut Tx| s.answer_web_dialog(id, accept, tx))
    };
    let mut card = col()
        .key("web-dialog")
        .padding(16.)
        .gap(12.)
        .w_full()
        .max_w(390.)
        .fill(t.control)
        .border(0.8, t.rule)
        .radius(shape::CARD)
        .continuous_corners()
        .role("dialog")
        .label(&d.request.origin)
        .child(label(&d.request.origin, 13., 620., t.ink).truncate())
        .child(
            label(&d.request.message, 13., 440., t.ink)
                .wrap_anywhere()
                .max_lines(6),
        )
        .on_escape(move |s: &mut State, tx: &mut Tx| s.answer_web_dialog(id, false, tx));
    if matches!(d.request.kind, Kind::Prompt(_)) {
        card = card.child(
            text_input(&d.input, TextStyle::new(13., 440.))
                .key("web-prompt")
                .label(&d.request.message)
                .h(30.)
                .w_full()
                .px(8.)
                .pt(6.)
                .single_line()
                .color(t.ink)
                .fill(t.surface)
                .border(1., t.rule)
                .radius(7.)
                .on_edit(|s: &mut State| &mut s.web_views.dialog.as_mut().unwrap().input)
                .on_submit(move |s: &mut State, tx: &mut Tx| s.answer_web_dialog(id, true, tx)),
        );
    }
    let mut buttons = row().w_full().gap(8.).center_y().child(flex());
    if !matches!(d.request.kind, Kind::Alert) {
        buttons = buttons.child(answer(tr("Cancel"), false))
    }
    let title = if matches!(d.request.kind, Kind::Files { .. }) {
        tr("Choose…")
    } else {
        tr("OK")
    };
    col()
        .w_full()
        .grow(1.)
        .min_h(0.)
        .center()
        .padding(12.)
        .child(card.child(buttons.child(answer(title, true))))
}

#[test]
fn move_and_group_close_retain_the_target_and_drop_stale_commands() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    for _ in 0..4 {
        s.act(Web(B::New), &mut tx);
    }
    let ids = |s: &State| {
        s.model
            .tabs()
            .unwrap()
            .list
            .iter()
            .map(|t| t.id)
            .collect::<Vec<_>>()
    };
    let original = ids(&s);
    let [a, b, c, d] = original[..] else { panic!() };
    s.act(Web(B::MoveTab(b, d)), &mut tx);
    assert_eq!(ids(&s), vec![a, c, d, b]);
    assert_eq!(s.model.web().unwrap().id, d);
    close_group(&mut s, c, &[d, b], &mut tx);
    assert_eq!(ids(&s), vec![a, c]);
    close_group(&mut s, b, &[c], &mut tx);
    assert_eq!(ids(&s), vec![a, c]);
    assert_eq!(s.model.web().unwrap().id, c);
}
#[test]
fn browser_suggestions_accept_keys_and_escape_abandons_the_edit() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, tx| {
        preview::web_search(s);
        tx.focus_when_shown("web-address", false);
    });
    rt.frame(0.);
    rt.frame(0.01);
    assert!(rt.find("address-option-2").is_some());
    rt.key(rune::Key::Down.into());
    rt.frame(0.01);
    assert_eq!(rt.state.model.web().unwrap().highlight, Some(0));
    rt.key(rune::Key::Escape.into());
    rt.frame(0.01);
    assert!(rt.find("address-option-2").is_none());
    assert!(rt.state.model.web().unwrap().url.is_empty());
}
