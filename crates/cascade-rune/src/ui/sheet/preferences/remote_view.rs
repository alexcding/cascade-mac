use super::management::confirm;
use super::*;
use settings::{Operation::*, PairTarget};
fn input_field(
    t: Theme,
    key: &str,
    name: &str,
    value: &TextEdit,
    get: fn(&mut settings::Settings) -> &mut TextEdit,
) -> El {
    text_input(value, TextStyle::new(13., 420.))
        .key(key)
        .label(name)
        .placeholder(name, t.muted)
        .single_line()
        .h(29.)
        .min_w(0.)
        .padding(6.)
        .radius(shape::FIELD)
        .continuous_corners()
        .fill(t.surface)
        .border(0.8, t.rule)
        .focus_border(t.accent)
        .color(t.ink)
        .on_edit(move |s: &mut State| get(&mut s.model.settings))
}
fn entry(m: &Model, t: Theme, manual: bool) -> El {
    let s = &m.settings;
    let mut pane = row().w_full().center_y().gap(8.).key("pair-entry");
    if manual {
        pane = pane.child(
            input_field(t, "peer-address", "mac-mini.local:52000", &s.address, |s| {
                &mut s.address
            })
            .label(tr("Address"))
            .grow(1.)
            .on_submit(|_: &mut State, tx| tx.focus_when_shown("peer-code", false)),
        );
    } else {
        pane = pane.child(
            value(t, &s.address.text)
                .grow(1.)
                .min_w(0.)
                .selectable(true),
        );
    }
    pane.child(
        input_field(t, "peer-code", "123456", &s.code, |s| &mut s.code)
            .label(tr("Pairing code"))
            .w(94.)
            .secure()
            .on_submit(|s: &mut State, tx| {
                if s.model.settings.pair_code().is_some() && !s.preview {
                    s.act(Action::Manage(Pair), tx);
                }
            }),
    )
    .child(
        t.push_button(
            tr("Pair"),
            Action::Manage(Pair),
            true,
            m.requests.busy || s.pair_code().is_none() || !m.connected,
        )
        .key("pair-submit"),
    )
}

fn pair_row(m: &Model, t: Theme, name: &str, hint: &str, target: PairTarget, key: &str) -> El {
    let open = m.settings.pair_target.as_ref() == Some(&target);
    let manual = target == PairTarget::Address;
    let toggle = tap(
        t,
        key,
        if open { tr("Cancel") } else { tr("Pair…") },
        move |s, tx| {
            s.act(Action::PairEntry(target.clone()), tx);
            if s.model.settings.pair_target.is_some() {
                tx.focus_when_shown(if manual { "peer-address" } else { "peer-code" }, false);
                tx.scroll_center_in_instant("preferences-Remote", "pair-entry");
            }
        },
    )
    .disabled(m.requests.busy);
    let mut row = col().w_full().gap(10.).child(line(t, name, hint, toggle));
    if open {
        row = row.child(rule(t)).child(entry(m, t, manual));
    }
    row
}

fn host(m: &Model, t: Theme) -> El {
    let settings = &m.settings;
    let state = settings.remote["enabled"].as_bool();
    let enabled = state == Some(true);
    let toggle = t
        .switch_with(
            enabled,
            state.is_none() || m.requests.busy || !m.connected,
            move |_, tx| {
                let title = if enabled {
                    tr("Turn Off Remote Access on This Mac")
                } else {
                    tr("Turn On Remote Access on This Mac")
                };
                let menu = PopupMenu::new()
                    .item(PopupItem::new("cancel", tr("Cancel")))
                    .item(PopupItem::new("confirm", title));
                tx.popup_menu(
                    menu,
                    "settings-remote-enabled",
                    move |s: &mut State, pick, tx| {
                        if pick == Some("confirm")
                            && s.model.in_settings(Section::Remote)
                            && s.model.settings.remote["enabled"] == enabled
                        {
                            s.act(Action::Manage(Host(!enabled)), tx);
                        }
                    },
                );
            },
        )
        .key("settings-remote-enabled")
        .label(tr("Allow other Macs to connect"));
    let mut group=card(t).child(line(t,tr("Allow other Macs to connect"),
        tr("Paired devices can work in sessions, read chats, browse folders and create projects. Shared task tabs may include signed-in web pages."),toggle));
    if enabled {
        group=group.child(rule(t)).child(line(t,tr("Prevent this Mac from sleeping"),
            tr("Keeps it reachable while you are away, on battery too. The display still turns off, and closing the lid still puts it to sleep."),
            t.switch(m.prefs.keep_awake,Action::ToggleKeepAwake,false).key("settings-remote-keep-awake").label(tr("Prevent this Mac from sleeping"))));
        #[cfg(target_os = "macos")]
        {
            group = group.child(rule(t)).child(line(
                t,
                tr("Share browser tabs"),
                tr("Paired devices can view open task pages, including signed-in content."),
                t.switch(m.prefs.share_pages, Action::ToggleSharePages, false)
                    .key("share-pages")
                    .label(tr("Share browser tabs")),
            ));
            if m.prefs.share_pages {
                let allow = settings.page_control;
                let control = t
                    .switch_with(allow, m.requests.busy, move |s, tx| {
                        if allow {
                            s.act(Action::PageControl(false), tx);
                            return;
                        }
                        let visit = s.host.share_generation;
                        let menu = PopupMenu::new()
                            .item(PopupItem::new("cancel", tr("Cancel")))
                            .item(PopupItem::new("allow", tr("Allow Browser Control Until Quit")));
                        tx.popup_menu(menu, "share-page-input", move |s: &mut State, pick, tx| {
                            if pick == Some("allow")
                                && s.host.share_generation == visit
                                && s.model.in_settings(Section::Remote)
                            {
                                s.act(Action::PageControl(true), tx);
                            }
                        });
                    })
                    .key("share-page-input")
                    .label(tr("Allow browser control"));
                group=group.child(rule(t)).child(line(t,tr("Allow browser control"),
                    tr("Paired devices can tap, scroll and zoom in shared tabs. They can take actions as you on signed-in sites. Turns off when you quit or stop sharing."),control));
            }
        }
        group = group.child(rule(t));
        if let Some(p) = &settings.pairing {
            if let Some(qr) = &p.qr {
                group=group.child(line(t,tr("iPhone or iPad"),tr("Point its camera at this code. It is let in at once, so show it to nobody else."),
                    el().key("pairing-qr").padding(5.).fill(Color::WHITE).radius(8.).child(rune::icon(qr.clone(),164.).color(Color::BLACK))))
                    .child(rule(t));
            }
            let remaining = format!("{}:{:02}", p.remaining / 60, p.remaining % 60);
            let mut note = p.addresses.clone();
            if let Some(attempts) = p.attempts {
                if !note.is_empty() {
                    note.push('\n');
                }
                note.push_str(&trf("Attempts left: %@", &[&attempts]));
            }
            group = group.child(line(
                t,
                tr("Another Mac"),
                &note,
                row()
                    .center_y()
                    .gap(12.)
                    .child(
                        label(&p.code, 19., 620., t.ink)
                            .key("pairing-code")
                            .selectable(true),
                    )
                    .child(value(t, &remaining).key("pairing-left"))
                    .child(
                        t.push_button(tr("Done"), Action::Manage(Close), false, m.requests.busy)
                            .key("pairing-done"),
                    ),
            ));
        } else {
            group=group.child(line(t,tr("Pair a device"),tr("Shows a QR code for an iPhone or iPad, and a code to type on another Mac, for five minutes."),
                t.push_button(tr("Show Code"),Action::Manage(Open),false,m.requests.busy).key("settings-remote-open-pairing")));
        }
    } else if state.is_none() && m.connected && !m.requests.pending.contains_key(&Read::Remote) {
        group = group.child(rule(t)).child(line(
            t,
            tr("Remote access unavailable"),
            "",
            t.button(tr("Retry"), Action::Preferences(Section::Remote)),
        ));
    }
    group.child(rule(t)).child(integrations::mobile_link(t))
}

pub(super) fn view(m: &Model, t: Theme, mut body: El) -> El {
    let s = &m.settings;
    body = body.child(section(t, tr("This Mac"))).child(host(m, t));
    let mut clients = card(t);
    for (i, device) in list(&s.clients).iter().enumerate() {
        let name = field(device, "label");
        if i > 0 {
            clients = clients.child(rule(t));
        }
        let when = field(device, "lastSeenAt");
        let last = if when.is_empty() {
            tr("Not connected yet").into()
        } else {
            let when = chrono::DateTime::parse_from_rfc3339(when)
                .map(|d| {
                    d.with_timezone(&chrono::Local)
                        .format("%b %-d, %Y, %H:%M")
                        .to_string()
                })
                .unwrap_or_else(|_| when.into());
            trf("Last seen %@", &[&when])
        };
        clients = clients.child(
            line(
                t,
                name,
                &last,
                confirm(
                    t,
                    &format!("revoke-{i}"),
                    tr("Remove"),
                    trf("Revoke access for %@", &[&name]),
                    Revoke(field(device, "id").into()),
                ),
            )
            .key(format!("client-{i}")),
        );
    }
    if !list(&s.clients).is_empty() {
        body = body
            .child(section(t, tr("Macs that can see this Mac")))
            .child(clients);
    }
    let mut peers = card(t);
    for (i, peer) in list(&s.peers).iter().enumerate() {
        let name = field(peer, "name");
        let id = field(peer, "id");
        let mut controls = row().gap(6.);
        if matches!(field(peer, "reach"), "offline" | "changed") {
            let busy = m
                .requests
                .pending
                .contains_key(&Read::Peer(id.into(), remote::Part::Connect));
            controls = controls.child(
                t.push_button(
                    if busy { tr("Connecting…") } else { tr("Connect") },
                    Action::ConnectPeer(id.into()),
                    false,
                    busy,
                )
                .key(format!("connect-{i}")),
            );
        }
        let error = m
            .macs
            .get(id)
            .and_then(|mac| mac.errors.get(&remote::Part::Connect));
        let note = error
            .map(String::as_str)
            .unwrap_or_else(|| match field(peer, "reach") {
                "revoked" | "changed" => tr("Pair again to reconnect"),
                "online" => tr("Online"),
                "connecting" => tr("Connecting…"),
                "offline" => tr("Offline"),
                other => other,
            });
        peers = peers
            .child(
                line(
                    t,
                    name,
                    note,
                    controls.child(confirm(
                        t,
                        &format!("forget-{i}"),
                        tr("Forget"),
                        trf("Forget %@", &[&name]),
                        Forget(id.into()),
                    )),
                )
                .key(format!("peer-{i}")),
            )
            .child(rule(t));
    }
    for mac in &s.nearby {
        if s.remote["fingerprint"] == mac.id || m.peer(&mac.id).is_some() {
            continue;
        }
        peers = peers
            .child(pair_row(
                m,
                t,
                &mac.name,
                tr("Nearby, not paired"),
                PairTarget::Nearby(mac.id.clone()),
                &format!("nearby-{}", mac.id),
            ))
            .child(rule(t));
    }
    peers = peers.child(pair_row(
        m,
        t,
        tr("Pair by address"),
        tr("For a Mac this one cannot find, enter its name or IP address and the port it shows."),
        PairTarget::Address,
        "pair-address",
    ));
    if s.discovery_error {
        peers=peers.child(hint(t,tr("Nearby Macs are unavailable. Check Local Network access in System Settings or pair by address.")));
    }
    body.child(section(t,tr("Macs this Mac shows"))).child(peers)
        .child(hint(t,tr("Their sessions show in the sidebar, each Mac in a section of its own. Cascade looks for an unresponsive Mac while this page is open.")).px(10.))
}
