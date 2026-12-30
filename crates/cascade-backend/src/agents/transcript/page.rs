//! A page of a conversation's history (`docs/CHAT-SYNC.md`): 50 items or 1 MB of its file, whichever comes first. It is read
//! when someone scrolls to it and not kept. Where it is cut goes by the file alone, so every client is given the same pages.

use std::{
    fs,
    io::{BufRead, BufReader, Cursor, Read, Seek, SeekFrom},
    os::unix::fs::MetadataExt,
    path::Path,
};

use serde_json::{json, Value};

use super::{Builder, HANDOFF_WINDOW};
use crate::agents::Agent;

const ITEMS: usize = 50;
const SIZE: u64 = 1024 * 1024;
/// How far past its end a page looks for what its calls answered: one can go on while the agent does other things.
const RESULTS: u64 = 8 * SIZE;

pub(crate) struct Page {
    pub turns: Vec<Value>,
    /// The person's message its first turn answers, when that is on an earlier page.
    pub ask: Option<String>,
    /// Where it starts, which the page before it is asked for by: `{file}:{place}`, and `:{ask}` when it starts within a turn,
    /// so that a turn of many pages is looked through for its message once.
    pub cursor: String,
    pub earlier: bool,
}

/// The file, or what a fork was given, which stands before the file's first byte.
enum Text<'a> {
    File(&'a Path),
    Given(String),
}

impl Text<'_> {
    fn from(&self, start: u64) -> Option<Box<dyn BufRead + '_>> {
        Some(match self {
            Self::File(path) => {
                let mut file = fs::File::open(path).ok()?;
                file.seek(SeekFrom::Start(start)).ok()?;
                Box::new(BufReader::with_capacity(64 * 1024, file))
            }
            Self::Given(text) => Box::new(Cursor::new(&text.as_bytes()[(start as usize).min(text.len())..])),
        })
    }

    /// Gives `each` the whole lines from `start` until `end`, with where each starts, for as long as it answers true.
    fn lines(&self, start: u64, end: u64, mut each: impl FnMut(u64, &str) -> bool) -> Option<()> {
        let (mut text, mut at, mut line) = (self.from(start)?.take(end.saturating_sub(start)), start, Vec::new());
        loop {
            line.clear();
            let bytes = text.read_until(b'\n', &mut line).ok()?;
            if line.last() != Some(&b'\n') || !each(at, String::from_utf8_lossy(&line).trim_end()) {
                return Some(());
            }
            at += bytes as u64;
        }
    }

    /// Whether a line starts at `at`.
    fn starts(&self, at: u64) -> bool {
        let mut byte = [0];
        at == 0 || self.from(at - 1).is_some_and(|mut text| text.read_exact(&mut byte).is_ok()) && byte == *b"\n"
    }

    /// Where the first line at `at` or after it starts, up to `end`.
    fn next(&self, at: u64, end: u64) -> Option<u64> {
        if at == 0 {
            return Some(0);
        }
        let mut skipped = Vec::new();
        self.from(at - 1)?.take(end - at + 1).read_until(b'\n', &mut skipped).ok()?;
        Some(at - 1 + skipped.len() as u64)
    }

    /// Where the page that ends at `end` is looked for: `SIZE` before it, or at the start of a last line longer than that.
    fn reach(&self, end: u64) -> Option<u64> {
        let mut back = SIZE;
        loop {
            let start = self.next(end.saturating_sub(back), end)?;
            if start < end || back >= end {
                return Some(start);
            }
            back *= 2;
        }
    }
}

/// The blocks and messages in what `builder` has read.
fn items(builder: &Builder) -> usize {
    builder.turns.iter().filter_map(|turn| turn["blocks"].as_array()).map(Vec::len).sum()
}

/// The page that ends where `before` says, or at the conversation's end. Nothing for a cursor that is not of this file.
/// A stretch with nothing to show, a CLI's own notes, is gone past.
pub(crate) fn read(path: &Path, agent: Agent, worktree: &str, before: Option<&str>) -> Option<Page> {
    let mut page = stretch(path, agent, worktree, before)?;
    while page.turns.is_empty() && page.earlier {
        page = stretch(path, agent, worktree, Some(&page.cursor))?;
    }
    Some(page)
}

fn stretch(path: &Path, agent: Agent, worktree: &str, before: Option<&str>) -> Option<Page> {
    let meta = fs::metadata(path).ok()?;
    let (cursor, known) = match before {
        Some(before) => {
            let mut parts = before.splitn(3, ':');
            let (file, at) = (parts.next()?, parts.next()?);
            ((file == meta.ino().to_string()).then(|| at.parse::<i64>().ok())??, parts.next().map(str::to_owned))
        }
        None => (meta.len() as i64, None),
    };
    // From a line's start, as far back as gives this page a whole one; and whether there is more before that.
    let given = |end: u64| {
        let mut window = end.saturating_add(SIZE).min(HANDOFF_WINDOW);
        loop {
            let mut text = agent.inherited_transcript(path, window);
            let cut = text.len() as u64 >= window;
            if cut {
                text.drain(..text.find('\n').map_or(text.len(), |line| line + 1));
            }
            if !cut || text.len() as u64 > end || window == HANDOFF_WINDOW {
                return (text, cut && window < HANDOFF_WINDOW);
            }
            window = (window * 2).min(HANDOFF_WINDOW);
        }
    };
    // What a fork was given has places below zero, counted from its end.
    let (text, end, from, mut earlier) = if cursor > 0 {
        (Text::File(path), cursor as u64, 0, false)
    } else {
        let (text, cut) = given(cursor.unsigned_abs());
        let length = text.len() as u64;
        (Text::Given(text), length.checked_sub(cursor.unsigned_abs())?, length as i64, cut)
    };
    if end > meta.len() && cursor > 0 || before.is_some() && !text.starts(end) {
        return None;
    }
    let new = || Builder { detailed: true, ..Builder::new(worktree) };
    let reach = text.reach(end)?;
    let (mut all, mut lines) = (new(), Vec::new());
    text.lines(reach, end, |at, line| {
        lines.push((at, items(&all)));
        all.line(agent, line);
        true
    })?;
    let count = items(&all);
    // The first line with no more than a page after its start; one line that gives more is a page by itself.
    let start = lines.iter().find(|(_, before)| count - before <= ITEMS).or(lines.last()).map_or(reach, |(at, _)| *at);
    let mut page = if start == reach { all } else {
        let mut page = new();
        text.lines(start, end, |_, line| { page.line(agent, line); true })?;
        page
    };
    results(&mut page, &text, agent, end);
    let said = page.turns.iter().position(|turn| turn["role"] == "user");
    let ask = match said {
        Some(0) => None,
        // All of it is of the turn the page after it begins in.
        None if known.is_some() => known,
        _ => page.turns.first().and_then(|_| ask(&text, agent, worktree, start)),
    };
    let within = ask.as_ref().map(|ask| format!(":{ask}")).unwrap_or_default();
    earlier |= start > 0 || cursor > 0 && !agent.inherited_transcript(path, 1).is_empty();
    Some(Page { turns: page.turns, ask, cursor: format!("{}:{}{within}", meta.ino(), start as i64 - from), earlier })
}

/// One call, with all the file has of it, wherever it is: looked for from the end, by its id alone, which stays when the pages do not.
/// Other things that name it may come with it.
pub(crate) fn step(path: &Path, agent: Agent, worktree: &str, call: &str) -> Option<Page> {
    let size = fs::metadata(path).ok()?.len();
    let turns = holding(&Text::File(path), size, agent, worktree, call).or_else(|| {
        let given = agent.inherited_transcript(path, HANDOFF_WINDOW);
        let size = given.len() as u64;
        holding(&Text::Given(given), size, agent, worktree, call)
    })?;
    Some(Page { turns, ask: None, cursor: String::new(), earlier: false })
}

fn holding(text: &Text, mut end: u64, agent: Agent, worktree: &str, call: &str) -> Option<Vec<Value>> {
    let mut lines: Vec<String> = Vec::new();
    while end > 0 && !call.is_empty() {
        let start = text.reach(end)?;
        let mut found = Vec::new();
        text.lines(start, end, |_, line| {
            if line.contains(call) {
                found.push(line.to_owned());
            }
            true
        })?;
        if !found.is_empty() {
            found.append(&mut lines);
            lines = found;
            let mut builder = Builder { detailed: true, ..Builder::new(worktree) };
            lines.iter().for_each(|line| builder.line(agent, line));
            let mut blocks = builder.turns.iter().filter_map(|turn| turn["blocks"].as_array()).flatten();
            if blocks.any(|block| block["type"] == "tool" && block["id"] == call) {
                return Some(builder.turns);
            }
        }
        end = start;
    }
    None
}

/// Reads on for what the calls on the page answered, and takes nothing else of it.
fn results(page: &mut Builder, text: &Text, agent: Agent, end: u64) {
    let turns = page.turns.len();
    let mut left = open(&page.turns);
    let had = page.turns.last().map(|turn| (turn["ended"].clone(), turn["blocks"].as_array().map_or(0, Vec::len)));
    if !left.is_empty() {
        // By where a line starts: a picture's alone can be longer than a page.
        text.lines(end, u64::MAX, |at, line| {
            if left.iter().any(|call| line.contains(call)) {
                page.line(agent, line);
                left = open(&page.turns[..turns]);
            }
            !left.is_empty() && at < end + RESULTS
        });
    }
    page.turns.truncate(turns);
    if let (Some(turn), Some((ended, blocks))) = (page.turns.last_mut(), had) {
        turn["ended"] = ended;
        if let Some(all) = turn["blocks"].as_array_mut() {
            all.truncate(blocks);
        }
    }
}

/// The calls that have no result.
fn open(turns: &[Value]) -> Vec<String> {
    let blocks = turns.iter().filter_map(|turn| turn["blocks"].as_array()).flatten();
    blocks.filter(|block| block["type"] == "tool" && block.get("output").is_none()).filter_map(|block| block["id"].as_str()).map(str::to_owned).collect()
}

/// The person's last message before `end`, by a look backwards: a turn can be longer than many pages.
fn ask(text: &Text, agent: Agent, worktree: &str, mut end: u64) -> Option<String> {
    while end > 0 {
        let start = text.reach(end)?;
        let mut said = Builder { said_only: true, ..Builder::new(worktree) };
        let mut last = None;
        text.lines(start, end, |_, line| {
            // Most lines are tools', and are not worth reading as JSON for this.
            if line.contains("\"user\"") || line.contains("queued_command") {
                said.line(agent, line);
                if let Some(turn) = said.turns.iter().rfind(|turn| turn["role"] == "user") {
                    last = turn["id"].as_str().map(str::to_owned);
                }
                said.turns.clear();
                said.calls.clear();
            }
            true
        })?;
        if last.is_some() {
            return last;
        }
        end = start;
    }
    None
}

/// `page` as an answer: what `agents::transcript` tells of a part, with the turn its first items are of.
pub(crate) fn told(page: Option<Page>) -> Value {
    match page {
        Some(page) => json!({ "turns": page.turns, "ask": page.ask, "before": page.cursor, "earlier": page.earlier }),
        None => json!({ "gone": true }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every page from the end to the start, oldest first.
    fn pages(path: &Path, agent: Agent) -> Vec<Page> {
        let mut pages = vec![read(path, agent, "/w", None).unwrap()];
        while pages[0].earlier {
            let before = pages[0].cursor.clone();
            pages.insert(0, read(path, agent, "/w", Some(&before)).unwrap());
        }
        pages
    }

    /// What each turn has, by the message it answers: the same however it is cut into pages.
    fn blocks(turns: &[Value], mut ask: Option<String>) -> Vec<(Option<String>, Value)> {
        let mut found = Vec::new();
        for turn in turns {
            if turn["role"] == "user" {
                ask = turn["id"].as_str().map(str::to_owned);
            }
            found.extend(turn["blocks"].as_array().unwrap().iter().map(|block| (ask.clone(), block.clone())));
        }
        found
    }

    fn check(path: &Path, agent: Agent) -> Vec<Page> {
        let mut whole = Builder { detailed: true, ..Builder::new("/w") };
        whole.file(agent, path, 0).unwrap();
        let pages = pages(path, agent);
        let joined: Vec<_> = pages.iter().flat_map(|page| blocks(&page.turns, page.ask.clone())).collect();
        let whole = blocks(&whole.turns, None);
        assert_eq!(joined.len(), whole.len());
        for (joined, whole) in joined.iter().zip(&whole) {
            assert_eq!(joined, whole);
        }
        pages
    }

    fn long(turns: usize, calls: usize, printed: usize) -> String {
        let mut text = String::new();
        for n in 0..turns {
            text += &format!("{}\n", json!({"type": "user", "uuid": format!("u{n}"), "message": {"content": format!("ask {n}")}}));
            for call in 0..calls {
                let id = format!("{n}-{call}");
                text += &format!("{}\n", json!({"type": "assistant", "uuid": format!("a{id}"), "message": {"model": "m", "content": [
                    {"type": "text", "text": format!("now {id}")}, {"type": "tool_use", "id": format!("t{id}"), "name": "Bash", "input": {"command": "ls"}}]}}));
                text += &format!("{}\n", json!({"type": "user", "uuid": format!("r{id}"), "message": {"content": [
                    {"type": "tool_result", "tool_use_id": format!("t{id}"), "content": "x".repeat(printed)}]}}));
            }
        }
        text
    }

    #[test]
    fn pages_joined_are_the_conversation() {
        let file = tempfile::NamedTempFile::new().unwrap();
        // Short turns, one far longer than a page, and pages that end by their size.
        for (turns, calls, printed) in [(1, 1, 1), (90, 1, 10), (2, 200, 10), (3, 20, 200_000)] {
            fs::write(file.path(), long(turns, calls, printed)).unwrap();
            for page in check(file.path(), Agent::Claude) {
                assert!(blocks(&page.turns, None).len() <= ITEMS);
            }
        }
    }

    #[test]
    fn one_line_longer_than_a_page_is_one() {
        let file = tempfile::NamedTempFile::new().unwrap();
        fs::write(file.path(), long(2, 2, 3 << 20)).unwrap();
        check(file.path(), Agent::Claude);
    }

    #[test]
    fn a_call_finds_its_result_on_the_next_page() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let text = long(1, 1, 2 << 20);
        fs::write(file.path(), &text).unwrap();
        // Up to the result, whose line is longer than a page.
        let result = text.trim_end().rfind('\n').unwrap() + 1;
        let before = format!("{}:{result}", fs::metadata(file.path()).unwrap().ino());
        let page = read(file.path(), Agent::Claude, "/w", Some(&before)).unwrap();
        assert!(page.turns[1]["blocks"][1]["output"].is_string());
    }

    fn call(turns: &[Value], id: &str) -> Option<Value> {
        turns.iter().filter_map(|turn| turn["blocks"].as_array()).flatten().find(|block| block["type"] == "tool" && block["id"] == id).cloned()
    }

    #[test]
    fn a_call_is_found_by_its_id_wherever_it_is() {
        let file = tempfile::NamedTempFile::new().unwrap();
        // Names that begin alike, and one said again by what came later.
        let later = json!({"type": "user", "uuid": "late", "message": {"content": "what was t0-1 and t0-7?"}});
        fs::write(file.path(), format!("{}{later}\n", long(3, 120, 20_000))).unwrap();
        let mut whole = Builder { detailed: true, ..Builder::new("/w") };
        whole.file(Agent::Claude, file.path(), 0).unwrap();
        for id in ["t0-0", "t0-1", "t0-11", "t0-7", "t2-119"] {
            let found = step(file.path(), Agent::Claude, "/w", id).unwrap();
            let found = call(&found.turns, id);
            assert!(found.as_ref().is_some_and(|found| found["output"].is_string()));
            assert_eq!(found, call(&whole.turns, id));
        }
        for id in ["", "t", "t9-9", "late"] {
            assert!(step(file.path(), Agent::Claude, "/w", id).is_none(), "{id}");
        }
    }

    #[test]
    fn a_fork_is_paged_through_what_it_was_given() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join(".codex/sessions/2026/12/20");
        fs::create_dir_all(&day).unwrap();
        let line = |payload: Value| json!({"type": "response_item", "payload": payload}).to_string() + "\n";
        let said = |n: usize| line(json!({"type": "message", "id": format!("m{n}"), "role": "user", "content": [{"type": "input_text", "text": format!("ask {n}")}]}));
        let mut parent = json!({"type": "session_meta", "payload": {"id": "one", "cwd": "/w"}}).to_string() + "\n";
        for n in 0..40 {
            parent += &said(n);
            parent += &line(json!({"type": "function_call", "id": format!("f{n}"), "call_id": format!("c{n}"), "name": "shell", "arguments": "{}"}));
            // One of them longer than two pages.
            parent += &line(json!({"type": "function_call_output", "call_id": format!("c{n}"), "output": "x".repeat(if n == 20 { 2_500_000 } else { 100_000 })}));
        }
        fs::write(day.join("rollout-2026-12-20T10-00-00-one.jsonl"), &parent).unwrap();
        let fork = day.join("rollout-2026-12-20T11-00-00-two.jsonl");
        let meta = json!({"type": "session_meta", "payload": {"id": "two", "cwd": "/w", "forked_from_id": "one", "history_base": {"thread_id": "one", "end_byte_offset": parent.len()}}});
        fs::write(&fork, format!("{meta}\n{}", said(40))).unwrap();
        let told: Vec<String> = pages(&fork, Agent::Codex).iter().flat_map(|page| &page.turns).filter(|turn| turn["role"] == "user")
            .map(|turn| turn["blocks"][0]["text"].as_str().unwrap().to_owned()).collect();
        assert_eq!(told, (0..=40).map(|n| format!("ask {n}")).collect::<Vec<_>>());
        assert!(call(&step(&fork, Agent::Codex, "/w", "c3").unwrap().turns, "c3").unwrap()["output"].is_string());
    }

    #[test]
    fn a_page_stays_the_same_as_the_agent_goes_on() {
        let file = tempfile::NamedTempFile::new().unwrap();
        fs::write(file.path(), long(60, 1, 10)).unwrap();
        let latest = read(file.path(), Agent::Claude, "/w", None).unwrap();
        let before = |cursor: &str| read(file.path(), Agent::Claude, "/w", Some(cursor)).map(|page| (page.turns, page.cursor));
        let older = before(&latest.cursor).unwrap();
        fs::write(file.path(), long(61, 1, 10)).unwrap();
        assert_eq!(before(&latest.cursor), Some(older));
        // Written anew, or another conversation's.
        fs::write(file.path(), long(1, 1, 10)).unwrap();
        assert!(before(&latest.cursor).is_none());
        assert!(before("1:0").is_none() && before("nonsense").is_none());
    }

    /// Set `CASCADE_TRANSCRIPTS` to files, with `:` between them, to look at real ones: the last 24 MB of each.
    #[test]
    #[ignore = "reads transcripts named by the person who runs it"]
    fn real_transcripts_joined_from_pages_are_the_conversation() {
        for path in std::env::var("CASCADE_TRANSCRIPTS").unwrap_or_default().split(':').map(Path::new) {
            let agent = if path.to_string_lossy().contains("/.codex/") { Agent::Codex } else { Agent::Claude };
            let file = tempfile::NamedTempFile::new().unwrap();
            let size = fs::metadata(path).unwrap().len();
            let text = Text::File(path);
            let start = text.next(size.saturating_sub(24 << 20), size).unwrap();
            let mut end = text.from(start).unwrap().take(size - start);
            std::io::copy(&mut end, &mut fs::File::create(file.path()).unwrap()).unwrap();
            let pages = check(file.path(), agent);
            let started = std::time::Instant::now();
            for page in &pages {
                read(file.path(), agent, "/w", Some(&page.cursor));
            }
            assert!(pages.iter().skip(1).all(|page| !page.turns.is_empty()), "{path:?}");
            // Some of the calls from all over it, each by itself.
            let calls: Vec<Value> = pages.iter().flat_map(|page| blocks(&page.turns, None)).map(|(_, block)| block).filter(|block| block["type"] == "tool").collect();
            let (began, some) = (std::time::Instant::now(), calls.iter().step_by(calls.len() / 25 + 1).collect::<Vec<_>>());
            for one in &some {
                let id = one["id"].as_str().unwrap();
                assert_eq!(call(&step(file.path(), agent, "/w", id).unwrap().turns, id).as_ref(), Some(*one));
            }
            println!("{} of {} calls found by their ids, {} ms each", some.len(), calls.len(), began.elapsed().as_millis() / some.len().max(1) as u128);
            let items: Vec<_> = pages.iter().map(|page| blocks(&page.turns, None).len()).collect();
            println!("{:4} MB {agent:?}: {} pages, {:?} ms each, {} to {} items", size >> 20, pages.len(), started.elapsed().as_millis() / pages.len() as u128, items.iter().min().unwrap(), items.iter().max().unwrap());
        }
    }
}
