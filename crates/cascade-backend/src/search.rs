//! The sidebar's Search, by content: the chats' messages, from the chat engine's own index, and
//! each session's agent conversation, from the transcript its CLI writes for the worktree (what
//! the chat view over a terminal reads). A terminal's own output is kept nowhere, so it is not
//! searched. Both are FTS5 trigram indexes, so any part of a word matches, as titles do, ranked
//! by BM25. A transcript is indexed as it is searched, only the bytes it gained since, and at most
//! `BUDGET` a search: a first search answers from what is indexed and the next ones catch up.
//! Titles are the app's to match; this answers only which threads say the words, with them in
//! context.

use std::{
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::Path,
};

use axum::{extract::State, Json};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::{agents::Agent, db::TranscriptPiece, AppState};

/// Results of each kind, at most.
const LIMIT: usize = 50;
/// Transcript bytes one search reads into the index, at most, so it never holds the cache
/// database long.
const BUDGET: u64 = 8 * 1024 * 1024;
/// Characters of context each side of the first word found.
const CONTEXT: usize = 60;

#[derive(Deserialize)]
pub struct SearchRequest {
    q: String,
    /// The sessions to search, as the app knows them.
    #[serde(default)]
    sessions: Vec<SessionRef>,
    /// The chats to search: those the app lists.
    #[serde(default)]
    chats: Vec<String>,
}

#[derive(Deserialize, Clone)]
pub struct SessionRef {
    pub id: String,
    pub cli: String,
    pub worktree: String,
    /// The agent's conversation, when the app knows it.
    #[serde(default)]
    pub conversation: Option<String>,
}

/// A session's transcript as found for this search.
struct Found {
    session: String,
    agent: Agent,
    worktree: String,
    path: String,
    size: u64,
}

/// The typed words as the indexes are asked them: words of three characters or more as an FTS5
/// query, each as a phrase that may sit inside a word; shorter ones, which a trigram index cannot
/// look up, as `LIKE` patterns.
struct Terms {
    words: Vec<String>,
    fts: String,
    likes: Vec<String>,
}

impl Terms {
    fn of(typed: &str) -> Terms {
        let words: Vec<String> = typed.split_whitespace().map(str::to_lowercase).collect();
        let (long, short): (Vec<&String>, Vec<&String>) = words.iter().partition(|word| word.chars().count() >= 3);
        Terms {
            fts: long.iter().map(|word| format!("\"{}\"", word.replace('"', "\"\""))).collect::<Vec<_>>().join(" "),
            likes: short.iter().map(|word| format!("%{}%", word.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"))).collect(),
            words,
        }
    }
}

/// `POST /api/search` `{q, sessions, chats}` → `{"hits": [{kind: "chat"|"session", id, snippet}]}`:
/// each kind best first, the two taken in turn, since their scores come from different indexes.
pub async fn search(State(app): State<AppState>, Json(request): Json<SearchRequest>) -> Json<Value> {
    let terms = Terms::of(&request.q);
    if terms.words.is_empty() {
        return Json(json!({"hits": []}));
    }
    let chats = match app.chat.engine() {
        Some(engine) => engine
            .search_messages(terms.fts.clone(), terms.likes.clone(), request.chats, LIMIT)
            .await
            .unwrap_or_else(|error| {
                tracing::warn!("search: the chats could not be searched: {error}");
                Vec::new()
            }),
        None => Vec::new(),
    };
    let sessions = search_sessions(&app, request.sessions, &terms).await;
    let hit = |kind: &str, (id, text, _): (String, String, f64)| json!({"kind": kind, "id": id, "snippet": snippet(&text, &terms.words)});
    let (mut chats, mut sessions) = (chats.into_iter().map(|h| hit("chat", h)), sessions.into_iter().map(|h| hit("session", h)));
    let mut hits = Vec::new();
    loop {
        let (chat, session) = (chats.next(), sessions.next());
        if chat.is_none() && session.is_none() {
            break;
        }
        hits.extend(chat);
        hits.extend(session);
    }
    Json(json!({"hits": hits}))
}

/// Brings the sessions' transcript index up to their files, within `BUDGET`, then searches it.
async fn search_sessions(app: &AppState, sessions: Vec<SessionRef>, terms: &Terms) -> Vec<(String, String, f64)> {
    // A blocking job can survive its awaiting future. Stop between files and
    // while parsing individual transcripts when the caller has moved on to another query.
    let token = tokio_util::sync::CancellationToken::new();
    let _guard = token.clone().drop_guard();
    let checking = token.clone();
    let found = tokio::task::spawn_blocking(move || locate(&sessions, &checking)).await.unwrap_or_else(|error| {
        tracing::warn!("search: the transcripts could not be found: {error}");
        Vec::new()
    });
    if found.is_empty() {
        return Vec::new();
    }
    let paths: Vec<String> = found.iter().map(|f| f.path.clone()).collect();
    let offsets = app.db.transcript_offsets(paths.clone()).await.unwrap_or_default();
    let stale: Vec<(Agent, String, String, u64, u64)> = found
        .iter()
        .filter_map(|f| {
            let indexed = offsets.get(&f.path).copied();
            // A file shorter than what was read is a new one: read again from its start.
            let from = indexed.filter(|&at| at <= f.size).unwrap_or(0);
            (indexed != Some(f.size)).then(|| (f.agent, f.worktree.clone(), f.path.clone(), from, f.size))
        })
        .collect();
    if !stale.is_empty() {
        let pieces = tokio::task::spawn_blocking(move || {
            let mut left = BUDGET;
            let mut pieces = Vec::new();
            for (agent, worktree, path, from, size) in stale {
                if left == 0 || token.is_cancelled() {
                    break;
                }
                let take = (size - from).min(left);
                left -= take;
                pieces.extend(read_piece(agent, &worktree, &path, from, take, size, || token.is_cancelled()));
            }
            pieces
        })
        .await
        .unwrap_or_default();
        // One file a job, so the cache database's other work goes between them.
        for piece in pieces {
            if let Err(error) = app.db.index_transcripts(vec![piece]).await {
                tracing::warn!("search: a transcript could not be indexed: {error}");
            }
        }
    }
    let hits = app.db.search_transcripts(terms.fts.clone(), terms.likes.clone(), paths, LIMIT).await.unwrap_or_else(|error| {
        tracing::warn!("search: the transcripts could not be searched: {error}");
        Vec::new()
    });
    hits.into_iter()
        .flat_map(|(path, text, score)| {
            found.iter().filter(move |f| f.path == path).map(move |f| (f.session.clone(), text.clone(), score)).collect::<Vec<_>>()
        })
        .collect()
}

/// Each session's transcript and its size. Looks through the CLIs' files: call it off the runtime.
fn locate(sessions: &[SessionRef], token: &tokio_util::sync::CancellationToken) -> Vec<Found> {
    let Some(home) = crate::agents::home() else { return Vec::new() };
    sessions
        .iter()
        .take_while(|_| !token.is_cancelled())
        .filter_map(|session| {
            let (agent, path) = crate::agents::transcript_path(&home, &session.cli, &session.worktree, session.conversation.as_deref())?;
            let size = std::fs::metadata(&path).ok()?.len();
            Some(Found { session: session.id.clone(), agent, worktree: session.worktree.clone(), path: path.to_string_lossy().into_owned(), size })
        })
        .collect()
}

/// The messages in the whole lines of up to `take` bytes of `path` from byte `from`. A line still
/// being written waits for the next search; a line longer than `take` (a tool's output) is passed
/// over, and the rest of it, which reads as no line, is skipped next time. Reads the file: call
/// it off the runtime.
fn read_piece(agent: Agent, worktree: &str, path: &str, from: u64, take: u64, size: u64, mut cancelled: impl FnMut() -> bool) -> Option<TranscriptPiece> {
    let mut file = File::open(Path::new(path)).ok()?;
    file.seek(SeekFrom::Start(from)).ok()?;
    let mut bytes = Vec::with_capacity(take as usize);
    while bytes.len() < take as usize {
        if cancelled() {
            return None;
        }
        let chunk = (take - bytes.len() as u64).min(256 * 1024);
        if file.by_ref().take(chunk).read_to_end(&mut bytes).ok()? == 0 {
            break;
        }
    }
    let whole = match bytes.iter().rposition(|&byte| byte == b'\n') {
        Some(end) => end + 1,
        None if from + take < size => bytes.len(),
        None => return None,
    };
    bytes.truncate(whole);
    let lines = String::from_utf8_lossy(&bytes);
    Some(TranscriptPiece {
        path: path.to_string(),
        from,
        to: from + whole as u64,
        messages: crate::agents::transcript_messages(agent, worktree, &lines, cancelled)?,
    })
}

/// The text around the first word found, on one line; from the start when no word is found as
/// typed (an accent the index folded).
fn snippet(text: &str, words: &[String]) -> String {
    let line: String = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let chars: Vec<char> = line.chars().collect();
    // Each lowercased character with the index of the one it came from, since lowercasing can
    // make one character two.
    let lower: Vec<(char, usize)> = chars.iter().enumerate().flat_map(|(index, c)| c.to_lowercase().map(move |l| (l, index))).collect();
    let at = words
        .iter()
        .find_map(|word| {
            let word: Vec<char> = word.chars().collect();
            lower.windows(word.len().max(1)).position(|window| window.iter().map(|(c, _)| *c).eq(word.iter().copied()))
        })
        .map_or(0, |position| lower[position].1);
    let start = at.saturating_sub(CONTEXT);
    let end = (at + CONTEXT * 2).min(chars.len());
    let mut out: String = chars[start..end].iter().collect();
    if start > 0 {
        out = format!("…{}", out.trim_start());
    }
    if end < chars.len() {
        out = format!("{}…", out.trim_end());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn long_words_are_looked_up_and_short_ones_matched_as_they_are() {
        let terms = Terms::of(r#"Sync  好 say "hi"  %_"#);
        assert_eq!(terms.fts, r#""sync" "say" """hi""""#);
        assert_eq!(terms.likes, ["%好%", r"%\%\_%"]);
        assert!(Terms::of("   ").words.is_empty());
    }

    #[test]
    fn a_snippet_shows_the_words_in_context_on_one_line() {
        let words = Terms::of("sync engine").words;
        assert_eq!(snippet("how does the\nsync   engine work", &words), "how does the sync engine work");
        let long = format!("İstanbul {} the sync engine {}", "a ".repeat(80), "b ".repeat(80));
        let cut = snippet(&long, &words);
        assert!(cut.starts_with('…') && cut.ends_with('…') && cut.contains("sync engine"), "{cut}");
    }

    // A transcript is read a piece at a time: what it gained since, in whole lines, within what
    // one search may read.
    #[test]
    fn a_piece_is_whole_lines_from_where_the_index_stood() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("t.jsonl");
        let line = |text: &str| json!({"type": "user", "uuid": text, "message": {"role": "user", "content": text}}).to_string() + "\n";
        let (first, second) = (line("first message"), line("second message"));
        std::fs::write(&path, format!("{first}{second}{{\"type\":\"us")).unwrap();
        let size = std::fs::metadata(&path).unwrap().len();
        let path = path.to_string_lossy().into_owned();
        let from = first.len() as u64;
        let piece = read_piece(Agent::Claude, "/w", &path, from, size - from, size, || false).unwrap();
        assert_eq!(piece.messages, ["second message"]);
        assert_eq!(piece.to, (first.len() + second.len()) as u64, "the unfinished line waits");
        let cut = read_piece(Agent::Claude, "/w", &path, 0, from + 5, size, || false).unwrap();
        assert_eq!((cut.messages.len(), cut.to), (1, from), "a budget ends at the last whole line");
        let over = read_piece(Agent::Claude, "/w", &path, from, 5, size, || false).unwrap();
        assert_eq!((over.messages.len(), over.to), (0, from + 5), "a line longer than the budget is passed over");
    }

    #[test]
    fn cancellation_inside_one_long_record_preserves_the_offset_and_unicode() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("one.jsonl");
        let text = "检查🦀".repeat(100_000);
        let line = json!({"type":"user","uuid":"one","message":{"role":"user","content":text}}).to_string() + "\n";
        let size = line.len() as u64;
        std::fs::write(&path, line).unwrap();
        let mut checks = 0;
        // Four file chunks and one line check. Cancel in the JSON reader.
        let stop = size.div_ceil(256 * 1024) + 4;
        let cancelled = read_piece(Agent::Claude, "/w", path.to_str().unwrap(), 0, size, size, || {
            checks += 1;
            checks == stop
        });
        assert!(cancelled.is_none());
        assert_eq!(checks, stop);
        let full = read_piece(Agent::Claude, "/w", path.to_str().unwrap(), 0, size, size, || false).unwrap();
        assert_eq!(full.to, size);
        assert_eq!(full.messages, [text]);
    }

    #[test]
    fn cancelled_reads_and_parses_never_advance_the_transcript_offset() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("long.jsonl");
        let line = json!({"type":"user","uuid":"one","message":{"role":"user","content":"search"}}).to_string() + "\n";
        let bytes = line.repeat(BUDGET as usize / line.len() + 1);
        std::fs::write(&path, &bytes).unwrap();
        for stop in [2, 1000] {
            let mut calls = 0;
            let mut start = None;
            let result = read_piece(Agent::Claude, "/w", path.to_str().unwrap(), 0, BUDGET, bytes.len() as u64, || {
                calls += 1;
                if calls == stop {
                    start = Some(std::time::Instant::now());
                }
                calls >= stop
            });
            assert!(result.is_none());
            assert_eq!(calls, stop);
            eprintln!("Dropped an 8 MiB search after check {stop} in {:?}", start.unwrap().elapsed());
        }
    }

    // The index grows by pieces, never takes one twice, starts over for a file read from its
    // start, finds any part of a word, and only answers for the transcripts asked about.
    #[tokio::test]
    async fn the_transcript_index_grows_by_pieces_and_ranks_the_best_first() {
        let folder = tempfile::tempdir().unwrap();
        let db = crate::db::Database::open(folder.path()).unwrap();
        let piece = |path: &str, from: u64, to: u64, messages: &[&str]| TranscriptPiece {
            path: path.into(), from, to, messages: messages.iter().map(|m| m.to_string()).collect(),
        };
        db.index_transcripts(vec![
            piece("/a", 0, 10, &["how the sync engine works in this rather long message", "你好世界"]),
            piece("/b", 0, 10, &["sync engine"]),
        ]).await.unwrap();
        db.index_transcripts(vec![piece("/a", 10, 20, &["the café is open"])]).await.unwrap();
        db.index_transcripts(vec![piece("/a", 10, 20, &["the café is open"])]).await.unwrap();
        assert_eq!(db.transcript_offsets(vec!["/a".into()]).await.unwrap()["/a"], 20);
        let search = |typed: &str, paths: &[&str]| {
            let (db, terms, paths) = (&db, Terms::of(typed), paths.iter().map(|p| p.to_string()).collect());
            async move { db.search_transcripts(terms.fts, terms.likes, paths, 10).await.unwrap().into_iter().map(|hit| hit.0).collect::<Vec<_>>() }
        };
        assert_eq!(search("sync engine", &["/a", "/b"]).await, ["/b", "/a"], "the closer match first");
        assert_eq!(search("ngin", &["/a"]).await, ["/a"], "inside a word");
        assert_eq!(search("好", &["/a", "/b"]).await, ["/a"], "a short word, Chinese");
        assert_eq!(search("cafe", &["/a", "/b"]).await, ["/a"], "once, accents folded");
        db.index_transcripts(vec![piece("/a", 0, 5, &["a new file"])]).await.unwrap();
        assert!(search("cafe", &["/a"]).await.is_empty(), "a file read from its start replaces what it had");
        assert_eq!(search("new", &["/a"]).await, ["/a"]);
    }
}
