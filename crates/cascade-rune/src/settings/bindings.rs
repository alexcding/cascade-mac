//! Terminal text actions are byte strings. Parse them only when preferences
//! change. An empty list is an explicit choice to remove even the defaults.
use super::*;
use rune::{Key, KeyEvent};

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(from = "Vec<String>", into = "Vec<String>")]
pub struct Bindings(Vec<Binding>);
#[derive(Clone, Debug, PartialEq)]
struct Binding {
    source: String,
    name: String,
    shift: bool,
    ctrl: bool,
    alt: bool,
    command: bool,
    bytes: Vec<u8>,
}

impl Default for Bindings {
    fn default() -> Self {
        vec![
            r"shift+enter=text:\x1b\r".to_owned(),
            r"shift+backspace=text:\x15".to_owned(),
        ]
        .into()
    }
}
impl From<Vec<String>> for Bindings {
    fn from(lines: Vec<String>) -> Self {
        Self(
            lines
                .iter()
                .filter_map(|line| Binding::parse(line).ok())
                .collect(),
        )
    }
}
impl From<Bindings> for Vec<String> {
    fn from(b: Bindings) -> Self {
        b.0.into_iter().map(|r| r.source).collect()
    }
}
impl Binding {
    fn parse(source: &str) -> Result<Self, &'static str> {
        let source = source.trim();
        let (trigger, action) = source
            .split_once('=')
            .ok_or("Missing “=” between the key and its action.")?;
        if trigger.is_empty() {
            return Err("Missing the key to press.");
        }
        if trigger.contains(char::is_whitespace) {
            return Err("The key must not contain spaces.");
        }
        let mut parts = trigger.split('+');
        let name = parts.next_back().unwrap().to_lowercase();
        if name.is_empty() {
            return Err("Empty part in the key combination.");
        }
        let mut binding = Self {
            source: source.to_owned(),
            name,
            shift: false,
            ctrl: false,
            alt: false,
            command: false,
            bytes: vec![],
        };
        for part in parts {
            match part.to_ascii_lowercase().as_str() {
                "shift" => binding.shift = true,
                "ctrl" | "control" => binding.ctrl = true,
                "opt" | "option" | "alt" => binding.alt = true,
                "cmd" | "command" | "super" => binding.command = true,
                "" => return Err("Empty part in the key combination."),
                _ => return Err("Unknown modifier. Use shift, ctrl, alt, super or cmd."),
            }
        }
        const INVALID: &str = "Use text: followed by text or valid byte escapes.";
        let mut input = action.strip_prefix("text:").ok_or(INVALID)?.bytes();
        while let Some(b) = input.next() {
            binding.bytes.push(if b != b'\\' {
                b
            } else {
                match input.next() {
                    Some(b'r') => b'\r',
                    Some(b'n') => b'\n',
                    Some(b't') => b'\t',
                    Some(b'\\') => b'\\',
                    Some(b'x') => {
                        let mut nibble = || {
                            input
                                .next()
                                .and_then(|b| (b as char).to_digit(16))
                                .ok_or(INVALID)
                        };
                        (nibble()? * 16 + nibble()?) as u8
                    }
                    _ => return Err(INVALID),
                }
            })
        }
        if binding.bytes.is_empty() {
            return Err(INVALID);
        }
        Ok(binding)
    }
    fn matches(&self, e: &KeyEvent) -> bool {
        let m = e.mods;
        let command = m.logo || (m.cmd && (cfg!(target_os = "macos") || !m.ctrl));
        if (self.shift, self.ctrl, self.alt, self.command) != (m.shift, m.ctrl, m.alt, command) {
            return false;
        }
        let key = match &e.key {
            Key::Enter => "enter",
            Key::Tab => "tab",
            Key::Escape => "escape",
            Key::Backspace => "backspace",
            Key::Left => "left",
            Key::Right => "right",
            Key::Up => "up",
            Key::Down => "down",
            Key::Delete => "delete",
            Key::Home => "home",
            Key::End => "end",
            Key::PageUp => "pageup",
            Key::PageDown => "pagedown",
            Key::Text(t) => return t.eq_ignore_ascii_case(&self.name),
            Key::Command(c) => return self.name.chars().eq(c.to_lowercase()),
            Key::Function(n) => return self.name == format!("f{n}"),
            _ => return false,
        };
        self.name == key
    }
}
impl Bindings {
    pub fn bytes(&self, e: &KeyEvent) -> Option<Vec<u8>> {
        self.0
            .iter()
            .rev()
            .find(|b| b.matches(e))
            .map(|b| b.bytes.clone())
    }
}

#[derive(Default)]
pub struct Rows {
    pub entries: Vec<(u64, TextEdit)>,
    pub error: Option<&'static str>,
    serial: u64,
}
#[derive(Clone, Copy, Debug)]
pub enum Edit {
    Add,
    Remove(u64),
    Commit,
    Reset,
}
impl Rows {
    fn push(&mut self, text: String) {
        self.serial += 1;
        self.entries.push((self.serial, editor(text)));
    }
    pub fn load(&mut self, saved: &Bindings) {
        self.entries.clear();
        self.error = None;
        for line in &saved.0 {
            self.push(line.source.clone())
        }
    }
    pub fn edit(&mut self, change: Edit, saved: &mut Bindings) -> bool {
        match change {
            Edit::Add => {
                self.push(String::new());
                return false;
            }
            Edit::Remove(id) => self.entries.retain(|row| row.0 != id),
            Edit::Reset => {
                *saved = Bindings::default();
                self.load(saved);
                return true;
            }
            Edit::Commit => {}
        }
        self.entries.retain(|(_, e)| !e.text.trim().is_empty());
        let mut valid = vec![];
        let mut broken = vec![];
        for (_, line) in &self.entries {
            match Binding::parse(&line.text) {
                Ok(b) => valid.push(b),
                Err(message) => broken.push((line.text.clone(), message)),
            }
        }
        if !broken.is_empty() {
            self.load(saved);
            self.error = Some(broken[0].1);
            for (line, _) in broken {
                self.push(line)
            }
            return false;
        }
        self.error = None;
        *saved = Bindings(valid);
        true
    }
}
