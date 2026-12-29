//! One reader for each conversation, however many screens show it (`docs/CHAT-SYNC.md`). A transcript is only
//! ever added to, so a reader keeps how far it has read and goes on from there: a line the agent adds is parsed once.
//!
//! It keeps the turns in the file's end while somebody reads them. What was said before that (`Earlier`) is read once a screen
//! shows that far back, and stays for the conversations read last: it is small, and long to read again.

use std::{
    fs,
    os::unix::fs::{FileExt, MetadataExt},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, MutexGuard,
    },
    time::{Duration, Instant},
};

use serde_json::Value;

use super::{Builder, Earlier, Pick, PIECE, STEP, WINDOW};
use crate::agents::{lines_in, Agent};

/// How many conversations are kept: so many whose older part was read, which is long to do again, and as many others.
const KEPT: usize = 8;
/// A conversation nobody read for this long lets its turns go, and is read from its end when somebody does.
const REST: Duration = Duration::from_secs(30);

/// How far a file was read, at a line's end, and how to tell that it is still that file.
#[derive(Clone, Default)]
pub(super) struct Mark {
    pub at: u64,
    file: u64,
    /// What stands right before `at`: a file written anew in its place has something else there.
    last: Vec<u8>,
}

impl Mark {
    /// Whether what was read is still there.
    fn holds(&self, path: &Path) -> bool {
        self.at == 0 || fs::metadata(path).is_ok_and(|meta| self.at <= meta.len()) && {
            let now = Self::new(path, self.at);
            (now.file, now.last) == (self.file, self.last.clone())
        }
    }

    pub fn new(path: &Path, at: u64) -> Self {
        let mut last = vec![0; at.min(64) as usize];
        let from = at - last.len() as u64;
        let read = fs::File::open(path).and_then(|file| file.read_exact_at(&mut last, from));
        if read.is_err() {
            last.clear();
        }
        Self { at, file: Self::file(path), last }
    }

    fn file(path: &Path) -> u64 {
        fs::metadata(path).map_or(0, |meta| meta.ino())
    }
}

/// The turns as they are now, from `start` in the file on, or all of them (`whole`).
#[derive(Default)]
struct Live {
    builder: Option<Builder>,
    start: u64,
    whole: bool,
    read: Mark,
}

impl Live {
    /// Reads what was added. Answers a last line with no end yet.
    fn follow(&mut self, path: &Path, agent: Agent) -> Option<Option<String>> {
        let builder = self.builder.as_mut()?;
        let mut open = None;
        let at = lines_in(path, self.read.at, u64::MAX, |line, whole| match whole {
            true => builder.line(agent, line),
            false => open = Some(line.to_owned()),
        })?;
        if at != self.read.at || self.read.file == 0 {
            self.read = Mark::new(path, at);
        }
        Some(open)
    }

    /// Starts again at the file's end, from `start` on.
    fn open(&mut self, path: &Path, agent: Agent, worktree: &str, detailed: bool, start: u64, size: u64) {
        let mut builder = Builder { detailed, ..Builder::new(worktree) };
        if size < WINDOW {
            builder.lines(agent, &agent.inherited_transcript(path, WINDOW - size));
        }
        *self = Self { builder: Some(builder), start, whole: false, read: Mark { at: start, ..Mark::default() } };
    }
}

struct Conversation {
    earlier: Mutex<Earlier>,
    /// For a thread, and for the plain turns the Mac's chat goes by.
    detailed: Mutex<Live>,
    plain: Mutex<Live>,
}

type Key = (PathBuf, Agent, String);
static CONVERSATIONS: Mutex<Vec<(Key, Instant, Arc<Conversation>)>> = Mutex::new(Vec::new());

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The one reader of `path`. The list is locked for the lookup alone: no conversation waits on another's long read.
fn conversation(path: &Path, agent: Agent, worktree: &str) -> Arc<Conversation> {
    let key = (path.to_path_buf(), agent, worktree.to_owned());
    let mut kept = lock(&CONVERSATIONS);
    let found = kept.iter().position(|(known, _, _)| *known == key).map(|at| kept.remove(at).2);
    let found = found.unwrap_or_else(|| {
        Arc::new(Conversation { earlier: Mutex::new(Earlier::new(worktree)), detailed: Mutex::default(), plain: Mutex::default() })
    });
    kept.insert(0, (key, Instant::now(), found.clone()));
    let mut left = [KEPT; 2];
    kept.retain(|(_, _, conversation)| {
        // One being read is in use, and has it soon.
        let none = conversation.earlier.try_lock().is_ok_and(|earlier| earlier.read.at == 0);
        let left = &mut left[usize::from(none)];
        let room = *left > 0;
        *left = left.saturating_sub(1);
        room
    });
    drop(kept);
    watch();
    found
}

/// Lets go of the turns of conversations nobody reads. Whether any has turns left.
fn rest(now: Instant) -> bool {
    let mut left = false;
    for (_, used, conversation) in lock(&CONVERSATIONS).iter() {
        for live in [&conversation.detailed, &conversation.plain] {
            // One being read is in use.
            let Ok(mut live) = live.try_lock() else { left = true; continue };
            if now.saturating_duration_since(*used) >= REST {
                *live = Live::default();
            }
            // One asked for just now may have none yet.
            left |= live.builder.is_some() || now.saturating_duration_since(*used) < REST;
        }
    }
    left
}

/// Looks after `rest` for as long as there is anything to let go of.
fn watch() {
    static WATCHED: AtomicBool = AtomicBool::new(false);
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    if WATCHED.swap(true, Ordering::SeqCst) {
        return;
    }
    // Were it ended with its runtime, the next one has none to look after it.
    struct Ended;
    impl Drop for Ended {
        fn drop(&mut self) {
            WATCHED.store(false, Ordering::SeqCst);
        }
    }
    let ended = Ended;
    runtime.spawn(async move {
        let _ended = ended;
        loop {
            tokio::time::sleep(REST / 3).await;
            if !rest(Instant::now()) {
                return;
            }
        }
    });
}

/// What a reader is told: the turns it asked for, and how the agent is.
pub(super) struct Told {
    pub turns: Vec<Value>,
    pub part: Option<crate::agents::Part>,
    /// The turns are the conversation's end, and not all of it.
    pub partial: bool,
    pub at_prompt: Value,
    pub asking: bool,
}

/// What is asked of a conversation.
pub(super) struct Ask<'a> {
    pub detailed: bool,
    /// The reader has nothing of it yet: it is told the end rather than kept waiting.
    pub first: bool,
    /// The part it shows. One that says where it starts (`from`) may be all in the end.
    pub pick: Option<Pick<'a>>,
    pub from: bool,
}

pub(super) fn read(path: &Path, agent: Agent, worktree: &str, ask: &Ask) -> Option<Told> {
    let conversation = conversation(path, agent, worktree);
    let mutex = if ask.detailed { &conversation.detailed } else { &conversation.plain };
    let mut live = lock(mutex);
    let size = fs::metadata(path).ok()?.len();
    // What tools printed is kept from here on. It moves a step at a time, and the end is then read again.
    let start = size.saturating_sub(WINDOW) / STEP * STEP;
    if !live.read.holds(path) {
        *live = Live::default();
    }
    let standing = live.builder.is_some() && live.start == start;
    if standing && live.whole {
        let open = live.follow(path, agent)?;
        return told(&live, open, agent, false, ask);
    }
    // Not waited for while another read goes through what is before.
    let far = || !conversation.earlier.try_lock().is_ok_and(|earlier| start <= earlier.read.at + PIECE);
    // The end alone is read only for one it may do for: the others read it with what is before it.
    if !ask.detailed || size > WINDOW && (ask.from || ask.first && far()) {
        if !standing {
            live.open(path, agent, worktree, ask.detailed, start, size);
        }
        let open = live.follow(path, agent)?;
        let enough = !ask.detailed || ask.from && {
            let turns = &live.builder.as_ref()?.turns;
            ask.pick.is_some_and(|pick| pick(turns, false).is_some_and(|part| part.full))
        };
        if enough || ask.first && far() {
            return told(&live, open, agent, ask.detailed, ask);
        }
    }
    // Readers of the end go on while what is before it is read.
    drop(live);
    let (builder, read) = {
        let mut earlier = lock(&conversation.earlier);
        if !earlier.read.holds(path) {
            *earlier = Earlier::new(worktree);
        }
        earlier.advance(path, agent, start)?;
        (earlier.builder.clone(), earlier.read.clone())
    };
    let mut live = lock(mutex);
    *live = Live { builder: Some(builder), start, whole: true, read };
    let open = live.follow(path, agent)?;
    told(&live, open, agent, false, ask)
}

fn told(live: &Live, open: Option<String>, agent: Agent, partial: bool, ask: &Ask) -> Option<Told> {
    let mut builder = live.builder.as_ref()?;
    // A last line that is whole but for its newline is told now, and read once that is there.
    let with_open;
    if let Some(line) = open.filter(|line| serde_json::from_str::<serde::de::IgnoredAny>(line).is_ok()) {
        with_open = { let mut all = builder.clone(); all.line(agent, &line); all };
        builder = &with_open;
    }
    let turns = &builder.turns;
    let part = ask.pick.and_then(|pick| pick(turns, !partial));
    let start = match &part {
        Some(part) => part.start,
        None if ask.detailed => 0,
        None => turns.len().saturating_sub(super::MAX_TURNS),
    };
    Some(Told { turns: turns[start..].to_vec(), part, partial, at_prompt: builder.at_prompt.clone(), asking: builder.question.is_some() })
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use serde_json::json;

    use super::*;

    fn asked(n: usize) -> String {
        json!({"type": "user", "uuid": format!("u{n}"), "message": {"content": format!("ask {n} é 你好")}}).to_string() + "\n"
    }

    fn turn(n: usize) -> String {
        [
            json!({"type": "assistant", "uuid": format!("a{n}"), "message": {"model": "m", "content": [{"type": "tool_use", "id": format!("t{n}"), "name": "Bash", "input": {"command": "ls"}}]}}),
            json!({"type": "user", "uuid": format!("r{n}"), "message": {"content": [{"type": "tool_result", "tool_use_id": format!("t{n}"), "content": "printed"}]}}),
            json!({"type": "assistant", "uuid": format!("b{n}"), "message": {"model": "m", "content": [{"type": "text", "text": format!("answer {n}")}]}}),
        ]
        .iter()
        .fold(asked(n), |all, line| all + &line.to_string() + "\n")
    }

    fn all(path: &Path) -> Vec<Value> {
        let ask = Ask { detailed: true, first: false, pick: None, from: false };
        read(path, Agent::Claude, "/w", &ask).unwrap().turns
    }

    /// What a reader that never saw the file makes of it.
    fn fresh(path: &Path) -> Vec<Value> {
        let copy = tempfile::NamedTempFile::new().unwrap();
        fs::copy(path, copy.path()).unwrap();
        all(copy.path())
    }

    #[test]
    fn what_is_written_in_pieces_is_told_as_if_read_whole() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("t.jsonl");
        let mut file = fs::File::create(&path).unwrap();
        let text: String = (0..6).map(turn).collect();
        // Seven bytes cut inside lines, and inside the characters in them.
        for piece in text.as_bytes().chunks(7) {
            file.write_all(piece).unwrap();
            assert_eq!(all(&path), fresh(&path));
        }
        assert_eq!(all(&path).len(), 12);
    }

    #[test]
    fn a_last_line_with_no_end_yet_is_told_once() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("t.jsonl");
        fs::write(&path, turn(0) + asked(1).trim_end()).unwrap();
        assert_eq!((all(&path).len(), all(&path).len()), (3, 3));
        fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(b"\n").unwrap();
        assert_eq!(all(&path).len(), 3);
    }

    #[test]
    fn a_file_written_anew_is_read_anew() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("t.jsonl");
        let check = |count: usize| {
            assert_eq!(all(&path), fresh(&path));
            assert_eq!(all(&path).len(), count);
        };
        fs::write(&path, turn(0) + &turn(1)).unwrap();
        check(4);
        fs::write(&path, turn(2)).unwrap();
        check(2);
        // Longer than what was read, in the same file and in another put in its place.
        fs::write(&path, turn(3) + &turn(4) + &turn(5)).unwrap();
        check(6);
        let other = home.path().join("other");
        fs::write(&other, turn(6) + &turn(7) + &turn(8) + &turn(9)).unwrap();
        fs::rename(&other, &path).unwrap();
        check(8);
    }

    #[test]
    fn each_screen_has_its_own_place() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("t.jsonl");
        fs::write(&path, (0..9).map(turn).collect::<String>()).unwrap();
        let shown = |from: &str| {
            let pick = |turns: &[Value], _: bool| {
                let start = turns.iter().position(|turn| turn["id"] == from)?;
                Some(crate::agents::Part { start, from: from.into(), earlier: start > 0, full: true })
            };
            read(&path, Agent::Claude, "/w", &Ask { detailed: true, first: false, pick: Some(&pick), from: true }).unwrap().turns.len()
        };
        assert_eq!((shown("u8"), shown("u1"), shown("u8")), (2, 16, 2));
        fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(turn(9).as_bytes()).unwrap();
        assert_eq!((shown("u1"), shown("u8")), (18, 4));
    }

    #[test]
    fn what_nobody_reads_is_let_go_and_read_again_when_asked_for() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("t.jsonl");
        fs::write(&path, turn(0)).unwrap();
        let before = all(&path);
        let kept = conversation(&path, Agent::Claude, "/w");
        rest(Instant::now());
        assert!(lock(&kept.detailed).builder.is_some(), "just read");
        rest(Instant::now() + REST * 2);
        assert!(lock(&kept.detailed).builder.is_none());
        assert_eq!(all(&path), before);
    }

    /// Set `CASCADE_TRANSCRIPTS` to files, with `:` between them, to look at real ones.
    #[test]
    #[ignore = "reads transcripts named by the person who runs it"]
    fn real_transcripts_name_each_block_once_wherever_a_read_starts() {
        for path in std::env::var("CASCADE_TRANSCRIPTS").unwrap_or_default().split(':').map(Path::new) {
            let agent = if path.to_string_lossy().contains("/.codex/") { Agent::Codex } else { Agent::Claude };
            let size = fs::metadata(path).unwrap().len();
            let read = |start: u64| {
                let mut builder = Builder { detailed: true, ..Builder::new("/w") };
                lines_in(path, start, size, |line, whole| if whole { builder.line(agent, line) }).unwrap();
                let blocks = builder.turns.iter().filter(|turn| turn["role"] == "assistant").flat_map(|turn| turn["blocks"].as_array().unwrap().clone());
                blocks.map(|block| (block["key"].as_str().unwrap().to_owned(), block["text"].clone())).collect::<Vec<_>>()
            };
            let far = read(size.saturating_sub(24 << 20));
            let near = read(size.saturating_sub(3_333_333));
            assert!(far.ends_with(&near), "{path:?}");
            let names: std::collections::HashSet<_> = far.iter().map(|(key, _)| key).collect();
            println!("{} MB {agent:?}: {} blocks, {} named twice; {} of them from nearer", size >> 20, far.len(), far.len() - names.len(), near.len());
        }
    }
}
