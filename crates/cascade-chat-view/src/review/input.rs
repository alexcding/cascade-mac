use super::*;
use rune::{Key, KeyEvent, Mods, Runtime};
pub struct Field {
    pub key: String,
    pub edit: TextEdit,
    hint: &'static str,
    lines: usize,
}
impl Field {
    pub fn new(key: &str, hint: &'static str, lines: usize) -> Self {
        let mut edit = TextEdit::new("");
        edit.set_single_line(lines == 1);
        Self { key: key.into(), edit, hint, lines }
    }
    pub fn set(&mut self, s: impl Into<String>) {
        self.edit.replace_text(s);
        self.edit.set_caret(self.edit.text.len())
    }
    pub fn selected_range(&self) -> std::ops::Range<usize> {
        let (a, b) = self.edit.range();
        a..b
    }
    pub fn set_selected_range(&mut self, r: std::ops::Range<usize>) {
        self.edit.set_selection(r.start, r.end)
    }
}
pub fn field(f: &Field, fg: Color) -> Card {
    let key = f.key.clone();
    let el = rune::text_input(&f.edit, TextStyle::new(14., 400.).lh(20.))
        .color(fg)
        .label(match key.as_str() {
            "headline" => "Commit message",
            "title" => "Title",
            _ => f.hint,
        })
        .key(key.clone())
        .min_w(0.)
        .grow(1.)
        .shrink()
        .px(6.)
        .placeholder(f.hint, Color::srgb(0x808894));
    Card::raw(el).input(key, f.lines)
}

pub(super) fn bind_field<S: ReviewHost>(el: El, key: String, lines: usize) -> El {
    let active = key.clone();
    let change = key.clone();
    let el = el.on_edit(move |s: &mut S| s.review_mut().edit(&key))
        .on_focus_change(move |s: &mut S, on, _| {
            let s = s.review_mut();
            if on {
                s.active = Some(active.clone())
            } else if s.active.as_ref() == Some(&active) {
                s.active = None
            }
        })
        .on_input_change(move |s: &mut S, tx| {
            let s = s.review_mut();
            if change == "search" {
                s.filter.text = s.search.edit.text.clone();
                s.lay(true)
            }
            if change == "seek" {
                s.ask_options(&s.seek.edit.text.clone())
            }
            s.changed(tx);
        });
    if lines > 1 {
        rune::auto_grow(el.w_full().wrap(), if lines == 20 { 4 } else { 3 }, lines)
    } else {
        el.h(24.)
    }
}
impl Review {
    fn edit(&mut self, key: &str) -> &mut TextEdit {
        match key {
            "title" => &mut self.title.edit,
            "note" => &mut self.note.edit,
            "seek" => &mut self.seek.edit,
            "headline" => &mut self.headline.edit,
            "message" => &mut self.message.edit,
            "search" => &mut self.search.edit,
            _ => self.editors.iter_mut().find(|e| e.text.key == key).map(|e| &mut e.text.edit).unwrap_or(&mut self.fallback),
        }
    }
    fn shortcut(&mut self, key: &str) -> bool {
        if key == "cmd-r" {
            self.refresh();
            return true;
        }
        if let Some(active) = self.active.clone() {
            if let Some(editor) = self.editors.iter().find(|e| e.text.key == active) {
                if key == "cmd-enter" {
                    if editor.place == Place::Review {
                        self.submit()
                    } else {
                        self.send(editor.id, self.pending.is_some())
                    }
                    return true;
                }
                if key == "escape" && editor.place != Place::Review && editor.place != Place::Say && editor.text.edit.text.is_empty() {
                    self.drop_editor(editor.id);
                    return true;
                }
            }
            if key != "escape" {
                return false;
            }
        }
        if key == "escape" {
            self.focus = Some(String::new());
            self.shut_menu();
            return true;
        }
        if self.tab == Tab::Talk {
            return false;
        }
        match key {
            "cmd-enter" => {
                self.review_editor();
                self.open_menu(Menu::Submit)
            }
            "i" => self.prefer(|p| p.minimized = !p.minimized),
            "t" => {
                if !self.prefs.tree {
                    self.prefer(|p| p.tree = true)
                }
                self.focus = Some("search".into())
            }
            "j" => self.step_file(1),
            "k" => self.step_file(-1),
            "n" => self.step_commit(1),
            "p" => self.step_commit(-1),
            "c" => self.open_menu(Menu::Commits),
            _ => return false,
        }
        true
    }
    pub fn keyboard(rt: &mut Runtime<Self>, key: &str) {
        if let Some(text) = key.strip_prefix("paste:") {
            rt.paste(text);
            return;
        }
        if let Some(text) = key.strip_prefix("marked:") {
            rt.ime(rune::Ime::Preedit(text.into(), Some((text.len(), text.len())), vec![]));
            return;
        }
        if let Some(text) = key.strip_prefix("commit:") {
            rt.ime(rune::Ime::Commit(text.into()));
            return;
        }
        let mut used = false;
        rt.update(|s, tx| {
            used = s.shortcut(key);
            if used {
                s.changed(tx)
            }
        });
        if used {
            return;
        }
        if matches!(key, "cmd-c" | "cmd-x") {
            if let Some(text) = Self::selection(rt) {
                (rt.state.tell)(json!({"type":"copy","text":text}))
            }
            if key == "cmd-c" {
                return;
            }
        }
        let mut name = key;
        let mut mods = Mods::default();
        while let Some((part, rest)) = name.split_once('-') {
            match part {
                "cmd" => mods.cmd = true,
                "ctrl" => mods.ctrl = true,
                "alt" => mods.alt = true,
                "shift" => mods.shift = true,
                _ => break,
            }
            name = rest;
        }
        let key = match name {
            "enter" => Key::Enter,
            "escape" => Key::Escape,
            "tab" => Key::Tab,
            "backspace" => Key::Backspace,
            "delete" => Key::Delete,
            "left" => Key::Left,
            "right" => Key::Right,
            "up" => Key::Up,
            "down" => Key::Down,
            "home" => Key::Home,
            "end" => Key::End,
            "pageup" => Key::PageUp,
            "pagedown" => Key::PageDown,
            _ if mods.cmd => Key::Command(name.chars().next().unwrap_or(' ')),
            _ => Key::Text(name.into()),
        };
        rt.key(KeyEvent { key, mods });
    }
    pub fn selection(rt: &Runtime<Self>) -> Option<String> {
        if let Some(key) = &rt.state.active {
            let s = &rt.state;
            let f = [&s.search, &s.seek, &s.title, &s.note, &s.headline, &s.message]
                .into_iter()
                .chain(s.editors.iter().map(|e| &e.text))
                .find(|f| &f.key == key)?;
            return (!f.edit.selected().is_empty()).then(|| f.edit.selected().to_owned());
        }
        rt.selected_text().filter(|v| !v.is_empty())
    }
    pub fn files(rt: &mut Runtime<Self>, x: f32, y: f32, paths: Vec<std::path::PathBuf>) -> bool {
        let id = rt
            .state
            .editors
            .iter()
            .find(|e| {
                if x < 0. {
                    return rt.state.active.as_ref() == Some(&e.text.key);
                }
                // The finish-review popover is a single drop destination.
                let target = if e.place == Place::Review && rt.state.menu == Some(Menu::Submit) {
                    "review-drop".to_owned()
                } else {
                    format!("box-{}", e.id)
                };
                rt.presented(&target).is_some_and(|([l, t, w, h], _)| x >= l && x < l + w && y >= t && y < t + h)
            })
            .map(|e| e.id);
        if let Some(id) = id {
            rt.update(|p, tx| {
                p.attach(id, paths);
                p.changed(tx)
            });
            true
        } else {
            false
        }
    }
}
