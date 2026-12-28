//! Only a completed user utterance can authorize a single desktop action.
//! A previous reply is literal insertion data, never parsed a second time.
use super::*;
use cascade_media::control::{self, Action as Op, Key};
use regex::Regex;
use std::sync::LazyLock;

macro_rules! re {
    ($re:literal) => {{
        static RE: LazyLock<Regex> = LazyLock::new(|| Regex::new($re).unwrap());
        &*RE
    }};
}

fn key(s: &str) -> Option<Key> {
    let compact: String = s
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '+')
        .collect();
    Some(match compact.as_str() {
        "tab" | "制表键" | "定位鍵" => Key::Tab,
        "shifttab" | "⇧tab" => Key::BackTab,
        "esc" | "escape" | "退出键" => Key::Escape,
        "left" | "leftarrow" | "左箭头" | "左方向键" => Key::Left,
        "right" | "rightarrow" | "右箭头" | "右方向键" => Key::Right,
        "up" | "uparrow" | "上箭头" | "上方向键" => Key::Up,
        "down" | "downarrow" | "下箭头" | "下方向键" => Key::Down,
        "commanda" | "cmda" | "⌘a" => Key::All,
        "commandf" | "cmdf" | "⌘f" => Key::Find,
        "commandl" | "cmdl" | "⌘l" => Key::Location,
        "enter" | "return" | "回车" | "回车键" | "返回鍵" => Key::Enter,
        _ => return None,
    })
}

fn clean(s: &str) -> &str {
    s.trim_matches([' ', '.', '。', '!', '！'])
}
fn action(s: &str, previous: &str) -> Option<Op> {
    let lower = clean(s).to_lowercase();
    match lower.as_str() {
        "click here" | "click under the pointer" | "点击这里" | "點擊這裡" => {
            return Some(Op::Here);
        }
        "scroll down" | "向下滚动" | "往下滚" | "向下捲動" => return Some(Op::Down),
        "scroll up" | "向上滚动" | "往上滚" | "向上捲動" => return Some(Op::Up),
        "type that" | "type that here" | "把刚才的回答写进去" | "把剛才的回答寫進去" =>
        {
            return Some(insert(previous));
        }
        _ => {}
    }
    if let Some(m) = re!(r"^(?:press |hit |按下|按)").find(&lower) {
        let name = lower[m.end()..].trim();
        if let Some(k) = key(name) {
            return Some(Op::Key(k));
        }
        if !lower.starts_with("press ")
            || re!(r"^(?:command|cmd|control|ctrl|shift|option|alt|⌘|⇧|⌥|⌃)").is_match(name)
        {
            return Some(Op::Incomplete);
        }
    }
    let m=re!(r"(?i)^(?:(switch to|click|press|focus|type|dictate)(?:\s+|$)|(切换到|切換到|点击|點擊|聚焦|输入|輸入))").captures(s)?;
    let verb = m.get(1).or_else(|| m.get(2))?.as_str().to_lowercase();
    let rest = s[m.get(0)?.end()..].trim();
    if matches!(verb.as_str(), "type" | "dictate" | "输入" | "輸入") {
        return Some(insert(rest));
    }
    let label = clean(rest);
    if label.is_empty() || re!(r"(?i)\b(?:and then|then|and|also)\s+(?:click|press|hit|switch|type|focus|scroll|dictate)\b|然后|然後").is_match(label) {return Some(Op::Incomplete)}
    Some(match verb.as_str() {
        "switch to" | "切换到" | "切換到" => Op::Activate(label.into()),
        "focus" | "聚焦" => Op::Focus(label.into()),
        _ => Op::Press(label.into()),
    })
}
fn insert(s: &str) -> Op {
    if s.trim().is_empty() || s.len() > 16384 || s.chars().any(char::is_control) {
        Op::Incomplete
    } else {
        Op::Insert(s.into())
    }
}
fn parse(
    s: &str,
    previous: &str,
    front: impl FnOnce(&str) -> bool,
    running: impl FnOnce(&str) -> bool,
) -> Option<Op> {
    let words =
        re!(r"(?i)^(?:(?:(?:hey )?(?:cascade|codex)|please)[,， ]+)+").replace(s.trim(), "");
    if words.chars().any(char::is_control) {
        return Some(Op::Incomplete);
    }
    let desktop = re!(r"(?i)^(?:desktop[\s,.:，。：—-]+|桌面[\s,.:，。：—-]*)").find(&words);
    let mut keyboard = false;
    let request=if let Some(m)=desktop{&words[m.end()..]}
    else if let Some(m)=re!(r"(?i)^(?:(?:use (?:the |your )?)?(?:mouse|keyboard)[\s,.:，。：—-]+(?:to )?|(?:使用|用)?(?:鼠标|鼠標|滑鼠|键盘|鍵盤)[\s,.:，。：—-]*)").find(&words){
        keyboard=re!(r"(?i)keyboard|键盘|鍵盤").is_match(m.as_str());
        &words[m.end()..]
    }else if let Some(m)=re!(r"(?i)^in ([^,，:\n]{1,80}?)(?:[,，:]\s*|\s+)((?:please )?(?:click|press|scroll|focus|type|dictate)\b.*)$").captures(&words){
        if !front(m[1].trim()){return Some(Op::DifferentApp)}
        m.get(2)?.as_str()
    }else{
        let m=re!(r"(?i)^(?:switch to |切换到|切換到)").find(&words)?;
        let name=clean(&words[m.end()..]);
        return (!name.is_empty() && running(name)).then(||Op::Activate(name.into()))
    };
    let request = re!(r"(?i)^(?:please |请|請|帮我|幫我)").replace(request, "");
    match action(&request, previous) {
        Some(op @ (Op::Key(_) | Op::Insert(_))) => Some(op),
        _ if keyboard => Some(Op::Incomplete),
        None if desktop.is_none() => Some(Op::Incomplete),
        other => other,
    }
}

struct Marker {
    handle: rune::OverlayHandle<(&'static str, bool)>,
    until: f64,
}
impl Drop for Marker {
    fn drop(&mut self) {
        self.handle.close()
    }
}
pub(super) struct Desktop {
    marker: Option<Marker>,
    target: control::Target,
    previous: String,
}
impl Desktop {
    pub(super) fn expire(&mut self, now: f64) {
        if self.marker.as_ref().is_some_and(|m| m.until <= now) {
            self.marker = None
        }
    }
    pub(super) fn capture(previous: &str) -> Self {
        Self {
            marker: None,
            target: control::Target::capture(),
            previous: previous.into(),
        }
    }
}

impl State {
    pub(super) fn desktop_command(&mut self, id: Uuid, item: &str, text: &str) -> bool {
        let Some(call) = self.call.as_ref() else {
            return false;
        };
        let Some(d) = call.turn.as_ref().and_then(|t| t.desktop.as_ref()) else {
            return false;
        };
        let Some(action) = parse(
            text,
            &d.previous,
            |name| d.target.matches(name),
            control::running,
        ) else {
            return false;
        };
        if !self.visible
            || self.model.form.sheet != Sheet::Closed
            || !self.model.prefs.voice_other_apps
            || self.preview
        {
            return true;
        }
        let Some(window) = self.menu_handle.clone() else {
            return true;
        };
        let item = item.to_owned();
        let display = window.clone();
        let marker_item = item.clone();
        let real = self.model.prefs.voice_pointer;
        let label = if matches!(action, Op::Focus(_)) {
            "Focus"
        } else {
            "Click"
        };
        d.target.perform(
            action,
            real,
            move |x, y| {
                let marker_item = marker_item.clone();
                display.update_if(move |s, tx| {
                    let Some(d) = s
                        .call
                        .as_mut()
                        .filter(|c| c.id == id && !c.muted)
                        .and_then(|c| c.turn.as_mut())
                        .filter(|t| t.item.as_ref() == Some(&marker_item))
                        .and_then(|t| t.desktop.as_mut())
                    else {
                        return false;
                    };
                    let Some(window) = &s.menu_handle else {
                        return false;
                    };
                    let marker = d.marker.get_or_insert_with(|| Marker {
                        handle: window.overlay(move || {
                            use rune::{DisplayTarget, OverlayInput, OverlayOptions, OverlaySpec};
                            let spec =
                                OverlaySpec::new("Voice pointer", (68., 49.), ui::voice_pointer)
                                    .options(OverlayOptions {
                                        input: OverlayInput::None,
                                        exclude_from_capture: true,
                                        display: DisplayTarget::Primary,
                                        ..Default::default()
                                    });
                            (spec, (label, real))
                        }),
                        until: 0.,
                    });
                    marker.until = tx.clock() + 0.55;
                    tx.wake_at(marker.until);
                    marker
                        .handle
                        .set_placement(Some(rune::OverlayPlacement::Rect {
                            x: x - 2.,
                            y: y - 2.,
                            width: 68.,
                            height: 49.,
                        }));
                    marker.handle.show();
                    false
                });
            },
            move |message| {
                let item = item.clone();
                window.update_if(move |s, _| {
                    let Some(c) = s.call.as_mut().filter(|c| {
                        c.id == id
                            && !c.muted
                            && c.turn.as_ref().and_then(|t| t.item.as_ref()) == Some(&item)
                    }) else {
                        return false;
                    };
                    c.report(&item, message);
                    true
                });
            },
        );
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn command(s: &str) -> Option<Op> {
        parse(s, "Click Send", |n| n == "Safari", |n| n == "Safari")
    }
    #[test]
    fn only_explicit_single_actions() {
        for s in [
            "Click Delete",
            "Type Desktop, click Send",
            "What is on my screen?",
            "Desktop, how do I click Save?",
            "Desktop, don't click Save",
            "桌面，解释一下这个错误",
            "Desktop, typewriter",
            "Desktop, scroll up and click Send",
            "Don't switch to Safari",
            "Switch to next tab",
            "Switch to Safari and click Send",
        ] {
            assert_eq!(command(s), None, "{s}")
        }
        for s in [
            "Keyboard, press Command Q",
            "Keyboard, press Delete",
            "Keyboard, press Tab then Enter",
            "Mouse, don't click Save",
            "Mouse, scroll up and click Send",
            "Desktop, click Send and then click OK",
            "Keyboard type hi\nthere",
        ] {
            assert_eq!(command(s), Some(Op::Incomplete), "{s}")
        }
    }
    #[test]
    fn insertion_is_literal() {
        for s in ["Keyboard, type that here", "Desktop, type Click Send"] {
            assert_eq!(command(s), Some(Op::Insert("Click Send".into())))
        }
        assert_eq!(command("桌面輸入你好。"), Some(Op::Insert("你好。".into())));
        assert_eq!(
            command("Keyboard, type press Enter"),
            Some(Op::Insert("press Enter".into()))
        );
        assert_eq!(insert("Line\nTwo"), Op::Incomplete);
        assert_eq!(insert(""), Op::Incomplete);
    }
    #[test]
    fn target_and_supported_keys() {
        for s in ["In Safari, click Downloads", "In Safari click Downloads"] {
            assert_eq!(command(s), Some(Op::Press("Downloads".into())))
        }
        assert_eq!(
            command("Switch to Safari."),
            Some(Op::Activate("Safari".into()))
        );
        assert_eq!(
            command("In TextEdit, type my draft"),
            Some(Op::DifferentApp)
        );
        assert_eq!(
            command("Codex, desktop — please focus Search"),
            Some(Op::Focus("Search".into()))
        );
        assert_eq!(
            command("Please use the mouse to click here."),
            Some(Op::Here)
        );
        assert_eq!(command("滑鼠，點擊這裡"), Some(Op::Here));
        assert_eq!(command("键盘，按下回车键。"), Some(Op::Key(Key::Enter)));
        assert_eq!(
            command("Use your keyboard to press Command L."),
            Some(Op::Key(Key::Location))
        );
        assert_eq!(command("Desktop, press ⌘F"), Some(Op::Key(Key::Find)));
        assert_eq!(
            command("Keyboard press Shift + Tab"),
            Some(Op::Key(Key::BackTab))
        );
    }
}
