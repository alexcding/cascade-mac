use super::*;
use crate::desktop::{Command::*, Microphone};
use Action::Desktop;
use rune::LoginItemStatus as Login;
use rune_notify::Permission;

fn privacy_button(t: Theme, key: &str, title: &str, pane: &'static str) -> El {
    tap(t, key, title, move |s, tx| {
        if s.preview {
            return;
        }
        if let Err(e) = tx.open_url(&format!(
            "x-apple.systempreferences:com.apple.preference.security?Privacy_{pane}"
        )) {
            s.model.error = e.to_string()
        }
    })
}

#[cfg(target_os = "macos")]
pub(super) fn voice_privacy(m: &Model, t: Theme, controls: El) -> El {
    let d = &m.settings.desktop;
    let mut links = col().w_full().gap(6.);
    let mut visible = false;
    for (missing, key, title, pane) in [
        (
            d.microphone == Microphone::Denied,
            "voice-privacy-microphone",
            tr("Microphone"),
            "Microphone",
        ),
        (
            m.prefs.voice_other_apps && d.missing_accessibility,
            "voice-privacy-accessibility",
            tr("Accessibility"),
            "Accessibility",
        ),
        (
            !m.prefs.disable_voice_pictures && d.missing_screen,
            "voice-privacy-screen",
            tr("Screen Recording (optional)"),
            "ScreenCapture",
        ),
    ] {
        if missing {
            visible = true;
            let icon = match pane {
                "Microphone" => "microphone",
                "Accessibility" => "person",
                _ => "display",
            };
            links = links.child(settings_link(
                t,
                key,
                icon,
                title,
                format!("x-apple.systempreferences:com.apple.preference.security?Privacy_{pane}"),
            ));
        }
    }
    if visible {
        controls.child(rule(t)).child(
            col()
                .w_full()
                .px(12.)
                .py(8.)
                .gap(6.)
                .child(label(tr("Open Privacy Settings"), 12., 480., t.muted))
                .child(links),
        )
    } else {
        controls
    }
}
pub(super) fn access(m: &Model, t: Theme, mut body: El) -> El {
    let status = &m.settings.desktop;
    if !matches!(status.login, Some(Login::NotFound | Login::Unsupported)) {
        let on = status.registered();
        let message = match status.login {
            None => tr("Checking login-item status…"),
            _ if status.changing_login => tr("Updating login item…"),
            Some(Login::Enabled) => tr("Cascade opens when you log in."),
            Some(Login::RequiresApproval) => tr("Allow Cascade in Login Items to finish setup."),
            _ => tr("Cascade does not open automatically."),
        };
        let mut startup = card(t)
            .child(line(
                t,
                tr("Launch at login"),
                "",
                t.switch(
                    on,
                    Desktop(SetLogin(!on)),
                    status.changing_login || status.login.is_none(),
                )
                .key("settings-launch-at-login")
                .label(tr("Launch at login")),
            ))
            .child(rule(t))
            .child(
                label(message, 13., 425., t.muted)
                    .wrap()
                    .w_full()
                    .key("settings-login-item-status"),
            );
        if status.login == Some(Login::RequiresApproval) {
            startup = startup.child(
                t.button(tr("Open Login Items Settings"), Desktop(LoginSettings))
                    .key("settings-login-approval"),
            )
        }
        body = body.child(section(t, tr("Startup"))).child(startup);
    }
    let control = match status.microphone {
        Microphone::Unavailable => return body,
        Microphone::Checking => el(),
        Microphone::Allowed => label(tr("Allowed"), 11., 500., t.good)
            .px(8.)
            .py(3.)
            .radius(10.)
            .fill(t.good.alpha(0.12))
            .key("settings-microphone-pill"),
        Microphone::Restricted => value(t, tr("Restricted")).key("settings-microphone-pill"),
        Microphone::Ask => t
            .button(tr("Allow Microphone"), Desktop(AskMicrophone))
            .disabled(status.requesting_mic)
            .key("settings-microphone-request"),
        Microphone::Denied => privacy_button(
            t,
            "settings-microphone-open",
            tr("Open Privacy Settings"),
            "Microphone",
        ),
    };
    let mut mic = card(t).child(line(
        t,
        tr("Microphone access"),
        tr("Voice input in terminal sessions and agents runs under Cascade's permission."),
        control,
    ));
    let note = match status.microphone {
        Microphone::Checking => tr("Checking microphone access…"),
        Microphone::Ask => {
            tr("Not requested. Cascade asks the first time a session needs the microphone.")
        }
        Microphone::Denied => tr("Denied. Allow Cascade under Privacy & Security › Microphone."),
        Microphone::Restricted => tr("Restricted by a system policy. Cascade cannot request access."),
        Microphone::Allowed | Microphone::Unavailable => "",
    };
    if !note.is_empty() {
        mic = mic
            .child(rule(t))
            .child(hint(t, note).key("settings-microphone-status"));
    }
    body.child(section(t, tr("Microphone"))).child(mic)
}

#[cfg(target_os = "macos")]
fn sound(m: &Model, t: Theme) -> El {
    let status = &m.settings.desktop;
    let id = &m.prefs.desktop.sound;
    let picker = picker(
        t,
        "settings-review-sound",
        &status.sound_title(id),
        |m, tx| {
            let selection = &m.prefs.desktop.sound;
            let mut menu = PopupMenu::new();
            for key in ["system", "off"].into_iter().chain(
                list(&m.settings.desktop.sounds)
                    .iter()
                    .map(|v| field(v, "path")),
            ) {
                menu = menu.item(
                    PopupItem::new(key, m.settings.desktop.sound_title(key))
                        .checked(selection == key),
                );
            }
            tx.popup_menu(menu, "settings-review-sound", |s: &mut State, pick, tx| {
                if let Some(key) = pick {
                    s.act(Desktop(Sound(key.into())), tx)
                }
            })
        },
    )
    .max_w(210.);
    line(
        t,
        tr("Review sound"),
        "",
        row().center_y().gap(6.).child(picker).child(
            t.icon("play", tr("Preview Sound"), Desktop(Preview))
                .key("settings-preview-sound")
                .disabled(id == "off" || status.playing),
        ),
    )
}
pub(super) fn notifications(m: &Model, t: Theme, body: El) -> El {
    let status = &m.settings.desktop;
    let mut group = card(t);
    #[cfg(target_os = "macos")]
    {
        group = group.child(sound(m, t)).child(rule(t))
    }
    group = group.child(line(
        t,
        tr("Activity notifications"),
        "",
        t.switch(m.prefs.desktop.activity, Desktop(Activity), false)
            .key("settings-activity-notify")
            .label(tr("Activity notifications")),
    ));
    if !status.permission.is_some_and(Permission::is_allowed) {
        let (note, button) = match status.permission {
            Some(Permission::NotDetermined) => (
                tr("Not requested"),
                t.button(tr("Enable Notifications"), Desktop(Enable))
                    .key("settings-enable-notifications")
                    .disabled(status.requesting),
            ),
            Some(Permission::Denied) => (
                tr("Allow Cascade in system notification settings."),
                t.button(tr("Open Settings"), Desktop(NotificationSettings))
                    .key("settings-notification-settings"),
            ),
            None => (tr("Notification status unavailable"), el()),
            _ => (tr("Notifications are unavailable for this build."), el()),
        };
        group = group
            .child(rule(t))
            .child(line(t, tr("Permission"), note, button))
    }
    if !status.error.is_empty() {
        group = group.child(label(&status.error, 12., 430., t.danger).w_full().wrap())
    }
    body.child(section(t, tr("Notifications"))).child(group)
}
