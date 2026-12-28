//! Codex exposes its picker only in the PTY. One arrow in flight at a time.
//! Return is sent only after observing the intended row on the same screen.
use super::*;
use std::sync::Arc;

#[derive(Clone, Debug, PartialEq)]
pub struct Menu {
    page: Page,
    run: String,
    pid: u32,
    pub title: String,
    pub items: Vec<String>,
    pub marked: usize,
    pub more: bool,
    pub input: Option<String>,
    pub written: String,
    pub prompt: bool,
}
enum Pending {
    Move(usize),
    Echo(String),
    Done,
}
#[derive(Default)]
pub struct Picker {
    pub shown: Option<Arc<Menu>>,
    pub edit: TextEdit,
    pending: Option<(Pending, f64)>,
}
impl Picker {
    pub fn waiting(&self) -> bool {
        self.pending.is_some()
    }
}
fn block(rows: &[String]) -> Option<&[String]> {
    let end = rows.iter().rposition(|s| !s.trim().is_empty())? + 1;
    if rows.len() - end > 2 {
        return None;
    }
    let start = rows[..end]
        .iter()
        .rposition(|s| s.trim().is_empty())
        .map_or(0, |i| i + 1);
    Some(&rows[start..end])
}
impl Menu {
    pub(super) fn read(
        page: Page,
        pid: u32,
        run: String,
        rows: &[String],
        switching: bool,
    ) -> Option<Self> {
        let foot = rows.iter().rposition(|s| !s.trim().is_empty())?;
        let keys = rows[foot].trim();
        if !["esc back", "esc close", "esc cancel"]
            .iter()
            .any(|e| keys.ends_with(e))
        {
            return None;
        }
        let mut menu = Menu {
            page,
            pid,
            run,
            title: "Continue in Terminal".into(),
            items: vec![],
            marked: 0,
            more: false,
            input: None,
            written: String::new(),
            prompt: false,
        };
        if keys == "enter submit · esc back" {
            let Some(i) = rows[..foot].iter().rposition(|line| line.starts_with("› ")) else {
                return Some(menu);
            };
            // Wrapped input has no unambiguous mapping to the CLI's cursor.
            if rows[i + 1..foot].iter().any(|s| !s.trim().is_empty()) {
                return Some(menu);
            }
            let Some(title) = block(&rows[..i]) else {
                return Some(menu);
            };
            menu.title = title
                .iter()
                .map(|l| l.trim())
                .collect::<Vec<_>>()
                .join(" · ");
            menu.prompt = true;
            menu.read_input(rows[i].trim_start_matches('›').trim());
            return Some(menu);
        }
        if keys != "enter select · esc back"
            && !(switching && keys == "enter default · s session · esc back")
        {
            return Some(menu);
        }
        let Some(list) = block(&rows[..foot]) else {
            return Some(menu);
        };
        let over = rows[..foot].iter().rposition(|s| !s.trim().is_empty())? + 1 - list.len();
        let arrow = list.iter().position(|s| s.trim() == "↑");
        let Some(heading) = block(&rows[..over + arrow.unwrap_or(0)]) else {
            return Some(menu);
        };
        let before = &rows[..over + arrow.unwrap_or(0)];
        let mut items: Vec<String> = vec![];
        let mut marked = None;
        let mut numbered = false;
        for line in &list[arrow.map_or(0, |i| i + 1)..] {
            if line.trim() == "↓" {
                menu.more = true;
                continue;
            }
            let mark = line.starts_with('›');
            let label = line.trim_start_matches('›').trim();
            let number = label
                .split_once(". ")
                .and_then(|(n, _)| n.parse::<u32>().ok());
            if numbered && !mark && number.is_none() {
                let item = items.last_mut()?;
                item.push(' ');
                item.push_str(label);
                continue;
            }
            numbered |= number.is_some();
            if mark && marked.replace(items.len()).is_some() {
                return Some(menu);
            }
            if label.is_empty() || (!mark && !line.starts_with("  ")) {
                return Some(menu);
            }
            items.push(label.to_owned())
        }
        let mut title = heading;
        if !numbered
            && heading.len() == 1
            && let Some(end) = before.iter().rposition(|s| !s.trim().is_empty())
            && let Some(above) = block(&before[..end])
            && above[0].trim().starts_with("Select ")
        {
            title = above;
            menu.read_input(heading[0].trim());
        }
        if marked.is_some() || menu.input.is_some() {
            menu.title = title
                .iter()
                .map(|l| l.trim())
                .collect::<Vec<_>>()
                .join(" · ");
            if let Some(marked) = marked {
                menu.items = items;
                menu.marked = marked;
            }
            menu.more |= arrow.is_some();
        }
        Some(menu)
    }
    fn read_input(&mut self, value: &str) {
        if value.starts_with("Type ") {
            self.input = Some(value.into())
        } else {
            self.input = Some(
                if self.prompt {
                    "Instructions"
                } else {
                    "Search"
                }
                .into(),
            );
            self.written = value.into();
        }
    }
    fn same_screen(&self, other: &Self) -> bool {
        self.pid == other.pid
            && self.page == other.page
            && self.run == other.run
            && self.title == other.title
            && self.prompt == other.prompt
            && self.input.is_some() == other.input.is_some()
    }
    fn same(&self, other: &Self) -> bool {
        self.same_screen(other)
            && self.written == other.written
            && self.items == other.items
            && self.more == other.more
    }
}
impl State {
    fn current_choices(&self) -> Option<Menu> {
        let m = &self.model;
        if self.switching.is_some()
            || m.work.terminal
            || m.form.sheet != Sheet::Closed
            || m.agent_prompt.is_some()
        {
            return None;
        }
        let (shell, pid) = match &m.page {
            Page::RemoteTask(..) => {
                let (peer, status) = self.paired_recipient()?;
                if peer.agent != Agent::Codex
                    || asking(status)
                    || self.peer_deliveries.contains_key(&m.page)
                {
                    return None;
                }
                (self.remote_terminal.as_ref()?, peer.group)
            }
            Page::Task(_) if m.task()?.cli == Agent::Codex.cli() => {
                let shell = self.shells.get(&m.page)?;
                (shell, shell.pid?)
            }
            _ => return None,
        };
        if shell.disconnected || shell.ended.is_some() {
            return None;
        }
        let screen = shell.parser.screen();
        if screen.scrollback() != 0 {
            return None;
        }
        let rows = screen.rows(0, screen.size().1).collect::<Vec<_>>();
        Menu::read(m.page.clone(), pid, shell.run.clone(), &rows, false)
    }
    pub fn refresh_choices(&mut self, now: f64, changed: bool, tx: &mut Tx) -> bool {
        let expired = self
            .choices
            .pending
            .as_ref()
            .is_some_and(|(_, until)| now >= *until);
        if expired {
            if matches!(self.choices.pending, Some((Pending::Echo(_), _))) {
                self.model.error =
                    "The CLI did not confirm the text. Check Terminal before submitting.".into();
            }
            self.choices.pending = None;
        }
        if !changed && !expired {
            return false;
        }
        let current = self.current_choices();
        let last = self.choices.shown.as_deref();
        if last == current.as_ref() {
            return expired;
        }
        let pending = self.choices.pending.take();
        if let Some(new) = &current
            && !last.is_some_and(|old| old.same_screen(new))
        {
            self.choices.edit = TextEdit::new(&new.written);
        }
        let mut submit = false;
        let next = pending.and_then(|(action, until)| {
            let (old, new) = (last?, current.as_ref()?);
            let target = match action {
                Pending::Move(target) => target,
                Pending::Done => return None,
                Pending::Echo(expected) => {
                    if old.same_screen(new) {
                        if new.written == expected {
                            submit = new.prompt;
                        } else {
                            self.choices.pending = Some((Pending::Echo(expected), until));
                        }
                    }
                    return None;
                }
            };
            let expected = if target > old.marked {
                old.marked + 1
            } else {
                old.marked.checked_sub(1)?
            };
            (old.same(new) && expected == new.marked).then_some(target)
        });
        self.choices.shown = current.map(Arc::new);
        if submit && let Some(menu) = self.choices.shown.clone() {
            self.edit_choice(menu, tx)
        }
        if let Some(target) = next
            && let Some(menu) = self.choices.shown.clone()
        {
            self.pick_choice(menu, Some(target), tx)
        }
        true
    }
    pub fn pick_choice(&mut self, menu: Arc<Menu>, target: Option<usize>, tx: &mut Tx) {
        if self.model.requests.busy
            || self.choices.waiting()
            || (menu.items.is_empty() && (target.is_some() || menu.input.is_none()))
            || (target.is_some()
                && menu.input.is_some()
                && self.choices.edit.text.trim() != menu.written)
            || self.current_choices().as_ref() != Some(&menu)
            || self.choices.shown.as_ref() != Some(&menu)
        {
            return;
        }
        let key: &[u8] = match target {
            None => b"\x1b",
            Some(i) if i >= menu.items.len() => return,
            Some(i) if i == menu.marked => b"\r",
            Some(i) if i > menu.marked => b"\x1b[B",
            Some(_) => b"\x1b[A",
        };
        let pending = target
            .filter(|i| *i != menu.marked)
            .map_or(Pending::Done, Pending::Move);
        self.send_choice(&menu, key.to_vec(), pending, tx)
    }
    pub fn edit_choice(&mut self, menu: Arc<Menu>, tx: &mut Tx) {
        if self.model.requests.busy
            || self.choices.waiting()
            || menu.input.is_none()
            || self.choices.shown.as_ref() != Some(&menu)
            || self.current_choices().as_ref() != Some(&menu)
        {
            return;
        }
        let line = self.choices.edit.text.trim();
        if (line.is_empty() && menu.prompt)
            || line.chars().any(char::is_control)
            || line.starts_with("Type ")
        {
            self.model.error = "Enter one line of text, or use Terminal for this input.".into();
            return;
        }
        if menu.written == line {
            if menu.prompt {
                self.send_choice(&menu, vec![b'\r'], Pending::Done, tx)
            }
            return;
        }
        // Do not overwrite text whose cursor position or deletion width is unknown.
        if !menu.written.is_ascii() && !line.starts_with(&menu.written) {
            self.model.error = "Edit this text in Terminal to preserve its characters.".into();
            return;
        }
        let prefix = menu
            .written
            .chars()
            .zip(line.chars())
            .take_while(|(a, b)| a == b)
            .count();
        let mut keys = vec![0x7f; menu.written.chars().count() - prefix];
        keys.extend(line.chars().skip(prefix).collect::<String>().bytes());
        self.send_choice(&menu, keys, Pending::Echo(line.to_owned()), tx)
    }
    fn send_choice(&mut self, menu: &Menu, keys: Vec<u8>, pending: Pending, tx: &mut Tx) {
        if self.model.page != menu.page
            || !self
                .current_terminal()
                .is_some_and(|sh| sh.agent_keys(Agent::Codex, keys))
        {
            return;
        }
        // Also debounce a second click while the CLI closes or replaces the picker.
        let deadline = tx.clock() + 1.0;
        self.choices.pending = Some((pending, deadline));
        tx.wake_at(deadline)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const PRESET: &str = "Select a review preset\r\n\r\n› 1. Review a branch\r\n  2. Review a commit\r\n\r\n  enter select · esc back";
    fn setup() -> (State, mpsc::Receiver<Input>) {
        let mut s = State::new();
        preview::task_reply(&mut s);
        let (tx, rx) = mpsc::channel();
        let mut shell = Terminal::fixture(PRESET.as_bytes());
        shell.input = tx;
        shell.pid = Some(22);
        s.shells.insert(s.model.page.clone(), shell);
        s.refresh_choices(0., true, &mut Tx::default());
        (s, rx)
    }
    fn redraw(s: &mut State, text: &str) {
        s.shells
            .get_mut(&s.model.page)
            .unwrap()
            .parser
            .process(format!("\x1b[2J\x1b[H{text}").as_bytes());
        s.refresh_choices(0.1, true, &mut Tx::default());
    }
    #[test]
    fn submit_requires_an_exact_echo_on_the_same_prompt() {
        for same in [true, false] {
            let (mut s, rx) = setup();
            let prompt = "  Custom review instructions\r\n\r\n› Type instructions and press Enter\r\n\r\n  enter submit · esc back";
            redraw(&mut s, prompt);
            let mut tx = Tx::default();
            let menu = s.choices.shown.clone().unwrap();
            assert!(menu.prompt);
            s.choices.edit = TextEdit::new("skip\rnext");
            s.edit_choice(menu.clone(), &mut tx);
            assert!(rx.try_recv().is_err());
            s.choices.edit = TextEdit::new("check for leaks");
            s.edit_choice(menu, &mut tx);
            assert!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==b"check for leaks"));
            let screen = prompt.replace("Type instructions and press Enter", "check for leaks");
            redraw(&mut s, &screen.replace("for leaks", "for"));
            assert!(rx.try_recv().is_err());
            redraw(
                &mut s,
                &if same {
                    screen
                } else {
                    screen.replace("Custom", "Other")
                },
            );
            assert_eq!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==b"\r"), same);
        }
    }
    #[test]
    fn searching_does_not_pick_the_first_result() {
        let (mut s, rx) = setup();
        let list = "  Select a base branch\r\n  Current branch: work\r\n\r\n  Type to search branches\r\n\r\n› main\r\n  work\r\n\r\n  enter select · esc back";
        redraw(&mut s, list);
        let menu = s.choices.shown.clone().unwrap();
        assert_eq!(menu.input.as_deref(), Some("Type to search branches"));
        s.choices.edit = TextEdit::new("work");
        let mut tx = Tx::default();
        s.pick_choice(menu.clone(), Some(0), &mut tx);
        assert!(rx.try_recv().is_err());
        s.edit_choice(menu, &mut tx);
        assert!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==b"work"));
        redraw(
            &mut s,
            &list
                .replace("Type to search branches", "work")
                .replace("› main\r\n  work", "› work"),
        );
        assert!(!s.choices.waiting());
        assert!(rx.try_recv().is_err());
        let menu = s.choices.shown.clone().unwrap();
        assert_eq!(menu.items, ["work"]);
        s.pick_choice(menu, Some(0), &mut tx);
        assert!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==b"\r"));
    }
    #[test]
    fn return_waits_for_the_correct_marker_and_same_choices() {
        for same in [true, false] {
            let (mut s, rx) = setup();
            let mut tx = Tx::default();
            let menu = s.choices.shown.clone().unwrap();
            assert_eq!(menu.items.len(), 2);
            s.pick_choice(menu, Some(1), &mut tx);
            assert!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==b"\x1b[B"));
            assert!(rx.try_recv().is_err());
            let mut text = PRESET.replace("› 1.", "  1.").replace("  2.", "› 2.");
            if !same {
                text = text.replace("a commit", "a different commit")
            }
            s.shells
                .get_mut(&s.model.page)
                .unwrap()
                .parser
                .process(format!("\x1b[2J\x1b[H{text}").as_bytes());
            s.refresh_choices(0.1, true, &mut tx);
            assert_eq!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==b"\r"), same);
        }
    }
    #[test]
    fn a_stale_or_unsupported_picker_never_receives_return() {
        let (mut s, rx) = setup();
        let menu = s.choices.shown.clone().unwrap();
        s.shells
            .get_mut(&s.model.page)
            .unwrap()
            .parser
            .process(b"\r\n  enter default \xc2\xb7 s session \xc2\xb7 esc back");
        s.pick_choice(menu, Some(0), &mut Tx::default());
        assert!(rx.try_recv().is_err());
        assert!(s.current_choices().unwrap().items.is_empty());
    }
}
