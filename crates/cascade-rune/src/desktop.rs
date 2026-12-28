//! Desktop settings and OS requests. Login state always comes from the system.
use super::*;
use notify::Permission;
use rune::{LoginItemStatus as Login, machine::Effects};
use rune_notify as notify;
mod notices;
use notices::Notice;
pub(crate) use notices::activity_message;

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct Preferences {
    pub activity: bool,
    pub sound: String,
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            activity: true,
            sound: "system".into(),
        }
    }
}
#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
pub enum Microphone {
    #[cfg_attr(target_os = "macos", default)]
    Checking,
    #[cfg_attr(not(target_os = "macos"), default)]
    Unavailable,
    Ask,
    Allowed,
    Denied,
    Restricted,
}
#[derive(Default)]
pub struct Status {
    pub login: Option<Login>,
    pub changing_login: bool,
    pub microphone: Microphone,
    #[cfg(target_os = "macos")]
    pub missing_accessibility: bool,
    #[cfg(target_os = "macos")]
    pub missing_screen: bool,
    pub requesting_mic: bool,
    pub permission: Option<Permission>,
    pub requesting: bool,
    pub sounds: Value,
    pub playing: bool,
    pub error: String,
    generation: u64,
    tracker: notices::Tracker,
}
#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Refresh,
    SetLogin(bool),
    LoginSettings,
    AskMicrophone,
    Enable,
    NotificationSettings,
    Activity,
    Sound(String),
    Preview,
}
use Command::*;

impl Status {
    pub fn registered(&self) -> bool {
        matches!(self.login, Some(Login::Enabled | Login::RequiresApproval))
    }
    pub fn sound_title(&self, id: &str) -> String {
        match id {
            "system" => tr("Glass (default)").into(),
            "off" => tr("None").into(),
            _ => list(&self.sounds)
                .iter()
                .find(|item| item["path"] == id)
                .map(|item| field(item, "name").to_owned())
                .unwrap_or_else(|| {
                    std::path::Path::new(id)
                        .file_stem()
                        .unwrap_or_default()
                        .to_string_lossy()
                        .into_owned()
                }),
        }
    }
}
impl Model {
    pub fn desktop_command(&mut self, cmd: Command, effects: &mut Effects<Effect>) {
        let state = &mut self.settings.desktop;
        let prefs = &mut self.prefs.desktop;
        match &cmd {
            Activity => prefs.activity = !prefs.activity,
            Sound(id)
                if matches!(id.as_str(), "system" | "off")
                    || list(&state.sounds).iter().any(|v| v["path"] == *id) =>
            {
                prefs.sound = id.clone()
            }
            Sound(_) => return,
            SetLogin(on)
                if state.changing_login
                    || state.registered() == *on
                    || (*on && state.login != Some(Login::Disabled)) =>
            {
                return;
            }
            Enable if state.requesting || state.permission != Some(Permission::NotDetermined) => {
                return;
            }
            AskMicrophone if state.requesting_mic || state.microphone != self::Microphone::Ask => {
                return;
            }
            Preview if state.playing || prefs.sound == "off" => return,
            _ => {
                effects.push(Effect::Desktop(cmd));
                return;
            }
        }
        effects.push(Effect::SavePreferences)
    }
}

pub fn install(handle: rune::AppHandle<State>) {
    #[cfg(not(target_os = "macos"))]
    let _ = notify::register(&notify::Identity::new(
        "com.alexcding.cascade.rune",
        "Cascade Rune",
    ));
    #[cfg(target_os = "macos")]
    {
        let handle = handle.clone();
        cascade_media::outside::links(move |url| {
            handle.open();
            handle.update(move |s, tx| {
                if !s.preview {
                    s.open_link(&url, tx)
                }
            });
        });
    }
    notify::on_click(move |click| {
        handle.open();
        handle.update(move |s, tx| {
            if !s.preview && s.model.form.sheet == Sheet::Closed {
                let action = notices::destination(&click, &s.model);
                s.act(action, tx);
            }
        });
    });
}

impl State {
    #[cfg(target_os = "macos")]
    pub fn refresh_voice_permissions(&mut self) {
        if self.preview || self.menu_handle.is_none() || !self.model.in_settings(Section::Voice) {
            return;
        }
        let status = &mut self.model.settings.desktop;
        if !status.requesting_mic {
            status.microphone = microphone_status();
        }
        status.missing_accessibility =
            self.model.prefs.voice_other_apps && !cascade_media::control::trusted(false);
        status.missing_screen = !self.model.prefs.disable_voice_pictures
            && self
                .call
                .as_ref()
                .is_none_or(|call| call.sharing() == voice::Sharing::Off)
            && !cascade_media::display::preflight();
    }
    pub fn desktop(&mut self, cmd: Command) {
        let Some(handle) = self.menu_handle.clone().filter(|_| !self.preview) else {
            return;
        };
        let status = &mut self.model.settings.desktop;
        if !matches!(cmd, Refresh) {
            status.error.clear()
        }
        match cmd {
            Refresh | SetLogin(_) => {
                let set = if let SetLogin(on) = cmd {
                    Some(on)
                } else {
                    None
                };
                if set.is_none() {
                    if !status.requesting {
                        status.generation = status.generation.wrapping_add(1);
                        let generation = status.generation;
                        let h = handle.clone();
                        notify::permission(move |access| {
                            h.update(move |s, _| {
                                let d = &mut s.model.settings.desktop;
                                if !d.requesting && d.generation == generation {
                                    d.permission = Some(access)
                                }
                            })
                        });
                    }
                    #[cfg(target_os = "macos")]
                    if !status.requesting_mic {
                        status.microphone = microphone_status()
                    }
                }
                if status.changing_login {
                    return;
                }
                status.changing_login = true;
                std::thread::spawn(move || {
                    let result = match set {
                        Some(on) => rune::set_login_item(on),
                        None => Ok(rune::login_item_status()),
                    };
                    let current = result
                        .as_ref()
                        .copied()
                        .unwrap_or_else(|_| rune::login_item_status());
                    handle.update(move |s, _| {
                        let d = &mut s.model.settings.desktop;
                        d.changing_login = false;
                        d.login = Some(current);
                        if let Err(e) = result {
                            d.error = e.to_string()
                        }
                    })
                });
            }
            LoginSettings => {
                if let Err(e) = rune::login_item::open_settings() {
                    status.error = e.to_string()
                }
            }
            NotificationSettings => {
                if let Err(e) = notify::open_settings() {
                    status.error = e.to_string()
                }
            }
            Enable => {
                status.requesting = true;
                status.generation = status.generation.wrapping_add(1);
                notify::request_permission_with_options(
                    notify::PermissionOptions::new().sound(true),
                    move |access| {
                        handle.update(move |s, _| {
                            let d = &mut s.model.settings.desktop;
                            d.requesting = false;
                            d.permission = Some(access)
                        })
                    },
                )
            }
            #[cfg(target_os = "macos")]
            AskMicrophone => {
                status.requesting_mic = true;
                cascade_media::request_microphone(move |_| {
                    handle.update(|s, _| {
                        let d = &mut s.model.settings.desktop;
                        d.requesting_mic = false;
                        d.microphone = microphone_status();
                    })
                });
            }
            #[cfg(target_os = "macos")]
            Preview => self.play_review_sound(),
            _ => {}
        }
    }

    #[cfg(target_os = "macos")]
    fn play_review_sound(&mut self) {
        let Some(handle) = self.menu_handle.clone().filter(|_| !self.preview) else {
            return;
        };
        let sound = &self.model.prefs.desktop.sound;
        if self.model.settings.desktop.playing || sound == "off" {
            return;
        }
        let path = if sound == "system" {
            "/System/Library/Sounds/Glass.aiff".into()
        } else {
            sound.clone()
        };
        self.model.settings.desktop.playing = true;
        std::thread::spawn(move || {
            use std::process::{Command, Stdio};
            let ok = std::path::Path::new(&path).is_absolute()
                && std::path::Path::new(&path).is_file()
                && Command::new("/usr/bin/afplay")
                    .arg(path)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .is_ok_and(|code| code.success());
            handle.update(move |s, _| {
                let d = &mut s.model.settings.desktop;
                d.playing = false;
                if !ok {
                    d.error = "Could not play the selected review sound.".into()
                }
            })
        });
    }

    pub fn deliver(&self, notices: Vec<Notice>, review: bool) {
        if notices.is_empty() || self.preview {
            return;
        }
        let Some(handle) = self.menu_handle.clone() else {
            return;
        };
        // post() itself can prompt. Only the explicit Enable action may ask.
        notify::permission(move |access| {
            if !access.is_allowed() || (cfg!(target_os = "macos") && access != Permission::Allowed)
            {
                return;
            }
            handle.update(move |s, _| {
                if !review && (!s.model.prefs.desktop.activity || (s.focused && s.visible)) {
                    return;
                }
                let audible =
                    review && access == Permission::Allowed && s.model.prefs.desktop.sound != "off";
                let mut delivered = false;
                for notice in notices {
                    if notify::post(
                        &notice
                            .notification()
                            .sound(audible && !cfg!(target_os = "macos") && !delivered),
                    ) {
                        delivered = true;
                    } else {
                        s.model.settings.desktop.error = "Could not deliver a notification.".into()
                    }
                }
                #[cfg(target_os = "macos")]
                if delivered
                    && audible
                    && let Some(h) = s.menu_handle.clone()
                {
                    cascade_media::review_audio_allowed(move |allowed| {
                        if allowed {
                            h.update(|s, _| s.play_review_sound())
                        }
                    });
                }
            });
        })
    }
}
#[cfg(target_os = "macos")]
fn microphone_status() -> Microphone {
    match cascade_media::microphone_access() {
        1 => Microphone::Allowed,
        0 => Microphone::Ask,
        -1 => Microphone::Denied,
        -3 => Microphone::Restricted,
        _ => Microphone::Unavailable,
    }
}
