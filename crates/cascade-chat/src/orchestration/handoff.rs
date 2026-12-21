//! Synara `apps/server/src/orchestration/handoff.ts`: the transcript recap a provider handoff
//! sends its new provider ahead of the first message (`buildImportedMessagesBootstrap`), and the
//! one a chat whose agent lost its conversation sends (`buildPriorTranscriptBootstrap`). Cascade
//! also uses the first for a chat that starts with what a terminal session's agent knows on
//! another provider (`ThreadKnowledgeSource`), whose messages come from the terminal's transcript
//! and never sit in the thread; so the filters that pick a thread's handed-off or forked messages
//! are not ported. Lengths count characters where Synara counts UTF-16 code units.

use crate::contracts::{
    base::MessageId,
    orchestration::{OrchestrationMessageRole, OrchestrationThread},
};

const RECENT_MESSAGE_COUNT: usize = 6;
const EARLIER_MESSAGE_CHAR_LIMIT: usize = 320;
const RECENT_MESSAGE_CHAR_LIMIT: usize = 2_400;
/// Hard ceiling for any bootstrap transcript: it replays as one uncached user message, so long
/// threads must drop their oldest summaries rather than grow.
pub const BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET: usize = 32_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecapRole {
    User,
    Assistant,
}

/// One settled message of the conversation recapped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecapMessage {
    pub role: RecapRole,
    pub text: String,
}

/// What the recap says about where the conversation took place.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RecapThread {
    pub title: String,
    pub branch: Option<String>,
    pub worktree_path: Option<String>,
}

/// Synara `normalizeMessageText`: `/\s+\n/g` → "\n" (a whitespace run up to its last line break
/// becomes that one break), `/\n{3,}/g` → "\n\n", trimmed.
fn normalize_message_text(value: &str) -> String {
    let chars: Vec<char> = value.chars().collect();
    let mut out = String::with_capacity(value.len());
    let mut i = 0;
    while i < chars.len() {
        if !chars[i].is_whitespace() {
            out.push(chars[i]);
            i += 1;
            continue;
        }
        let start = i;
        while i < chars.len() && chars[i].is_whitespace() {
            i += 1;
        }
        let run = &chars[start..i];
        match run.iter().rposition(|c| *c == '\n') {
            Some(last) => {
                out.push('\n');
                out.extend(&run[last + 1..]);
            }
            None => out.extend(run),
        }
    }
    let mut collapsed = out;
    while collapsed.contains("\n\n\n") {
        collapsed = collapsed.replace("\n\n\n", "\n\n");
    }
    collapsed.trim().to_owned()
}

/// Synara `truncateText`
fn truncate_text(value: &str, max_chars: usize) -> String {
    if value.chars().count() <= max_chars {
        return value.to_owned();
    }
    let end = max_chars.saturating_sub(3);
    let head: String = value.chars().take(end).collect();
    format!("{}...", head.trim_end())
}

fn role_label(role: RecapRole) -> &'static str {
    match role {
        RecapRole::Assistant => "Assistant",
        RecapRole::User => "User",
    }
}

fn earlier_summary_header(omitted_count: usize) -> String {
    if omitted_count > 0 {
        format!(
            "Earlier conversation summary ({omitted_count} older {} omitted to fit the context budget):",
            if omitted_count == 1 { "message" } else { "messages" }
        )
    } else {
        "Earlier conversation summary:".to_owned()
    }
}

/// Synara `TranscriptBootstrap`: a recap, and what it had to leave out.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranscriptBootstrap {
    pub text: String,
    pub omitted_messages: usize,
    pub shortened_messages: usize,
}

/// One message as the recap shows it.
struct Excerpt {
    text: String,
    /// How far into `text` the message itself starts, past its role.
    content_offset: usize,
    shortened: bool,
}

fn render_message(message: &RecapMessage, limit: usize, summary: bool) -> Excerpt {
    let normalized = normalize_message_text(&message.text);
    let role = role_label(message.role);
    let prefix = if summary { format!("- {role}: ") } else { format!("{role}:\n") };
    Excerpt {
        content_offset: prefix.chars().count(),
        text: format!("{prefix}{}", truncate_text(&normalized, limit)),
        shortened: normalized.chars().count() > limit,
    }
}

/// [`build_imported_messages_bootstrap`]'s text alone.
pub fn build_imported_messages_bootstrap_text(
    thread: &RecapThread,
    imported_messages: &[RecapMessage],
    intro: &str,
    max_chars: usize,
) -> Option<String> {
    build_imported_messages_bootstrap(thread, imported_messages, intro, max_chars).map(|bootstrap| bootstrap.text)
}

/// Synara `buildImportedMessagesBootstrap`: `intro`, where the conversation took place, a
/// summary line for each earlier message the budget keeps (newest first, the oldest dropped),
/// then the last six messages in full up to a limit each. None for no messages.
pub fn build_imported_messages_bootstrap(
    thread: &RecapThread,
    imported_messages: &[RecapMessage],
    intro: &str,
    max_chars: usize,
) -> Option<TranscriptBootstrap> {
    if imported_messages.is_empty() {
        return None;
    }
    let max_chars = max_chars.min(BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET);
    let split = imported_messages.len().saturating_sub(RECENT_MESSAGE_COUNT);
    let (earlier_messages, recent_messages) = imported_messages.split_at(split);
    let mut sections: Vec<String> = vec![intro.to_owned(), format!("Original conversation title: {}", thread.title)];
    if let Some(branch) = thread.branch.as_deref().filter(|b| !b.is_empty()) {
        sections.push(format!("Git branch: {branch}"));
    }
    if let Some(path) = thread.worktree_path.as_deref().filter(|p| !p.is_empty()) {
        sections.push(format!("Worktree path: {path}"));
    }
    let length = |sections: &[String]| sections.iter().map(|s| s.chars().count() + 2).sum::<usize>();
    // Where each message shown starts and ends in the whole, to tell what a final cut takes.
    let mut shown: Vec<(usize, usize, bool)> = Vec::new();
    let mut append = |sections: &mut Vec<String>, header: String, messages: Vec<Excerpt>, separator: &str| {
        let mut offset = length(sections) + header.chars().count() + 1;
        for message in &messages {
            let end = offset + message.text.chars().count();
            shown.push((offset + message.content_offset, end, message.shortened));
            offset = end + separator.len();
        }
        let texts: Vec<&str> = messages.iter().map(|m| m.text.as_str()).collect();
        sections.push(if texts.is_empty() { header } else { format!("{header}\n{}", texts.join(separator)) });
    };
    let recent: Vec<Excerpt> = recent_messages.iter().map(|m| render_message(m, RECENT_MESSAGE_CHAR_LIMIT, false)).collect();
    let recent_header = "Most recent imported messages:";
    if !earlier_messages.is_empty() {
        let recent_length = recent_header.len() + 1 + recent.iter().map(|m| m.text.chars().count()).sum::<usize>() + (recent.len() - 1) * 2;
        let mut remaining = max_chars as isize - length(&sections) as isize - (recent_length + 2) as isize;
        remaining -= earlier_summary_header(earlier_messages.len()).chars().count() as isize + 1;
        let mut summaries: Vec<Excerpt> = Vec::new();
        for message in earlier_messages.iter().rev() {
            let line = render_message(message, EARLIER_MESSAGE_CHAR_LIMIT, true);
            let cost = line.text.chars().count() as isize + 1;
            if remaining < cost {
                break;
            }
            remaining -= cost;
            summaries.push(line);
        }
        summaries.reverse();
        let header = earlier_summary_header(earlier_messages.len() - summaries.len());
        append(&mut sections, header, summaries, "\n");
    }
    append(&mut sections, recent_header.to_owned(), recent, "\n\n");
    let joined = sections.join("\n\n");
    let joined = joined.trim();
    let text = truncate_text(joined, max_chars);
    let retained = if text == joined { text.chars().count() } else { text.chars().count().saturating_sub(3) };
    let included: Vec<_> = shown.iter().filter(|(start, _, _)| *start < retained).collect();
    Some(TranscriptBootstrap {
        omitted_messages: imported_messages.len() - included.len(),
        shortened_messages: included.iter().filter(|(_, end, shortened)| *shortened || *end > retained).count(),
        text,
    })
}

/// Synara `listPriorTranscriptMessages`: the settled messages with text before `current`.
fn prior_transcript_messages(thread: &OrchestrationThread, current: &MessageId) -> Vec<RecapMessage> {
    let before = thread.messages.iter().position(|m| m.id == *current).unwrap_or(0);
    thread.messages[..before]
        .iter()
        .filter(|m| !m.streaming && !m.text.trim().is_empty())
        .filter_map(|m| {
            let role = match m.role {
                OrchestrationMessageRole::User => RecapRole::User,
                OrchestrationMessageRole::Assistant => RecapRole::Assistant,
                OrchestrationMessageRole::System => return None,
            };
            Some(RecapMessage { role, text: m.text.clone() })
        })
        .collect()
}

/// Whether the chat has anything before `current` that an agent of it knew: a reply, or a message
/// a turn was started from. One that never reached an agent is no history to lose.
pub fn has_prior_transcript(thread: &OrchestrationThread, current: &MessageId) -> bool {
    let mut before = thread.messages.iter().take_while(|m| m.id != *current);
    before.any(|m| m.turn_id.is_some() || m.role == OrchestrationMessageRole::Assistant)
        && !prior_transcript_messages(thread, current).is_empty()
}

/// Synara `buildPriorTranscriptBootstrap`: the chat so far, for an agent whose own conversation
/// of it is gone.
pub fn build_prior_transcript_bootstrap(thread: &OrchestrationThread, current: &MessageId, max_chars: usize) -> Option<TranscriptBootstrap> {
    build_imported_messages_bootstrap(
        &RecapThread { title: thread.title.clone(), branch: thread.branch.clone(), worktree_path: thread.worktree_path.clone() },
        &prior_transcript_messages(thread, current),
        "This provider session may have been restarted without native conversation state. Use this prior Cascade transcript as context for the latest user message.",
        max_chars,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(role: RecapRole, text: &str) -> RecapMessage {
        RecapMessage { role, text: text.to_owned() }
    }

    #[test]
    fn a_short_conversation_is_recapped_whole() {
        let thread = RecapThread { title: "Fix login".into(), branch: Some("fix-login".into()), worktree_path: Some("/w".into()) };
        let text = build_imported_messages_bootstrap_text(
            &thread,
            &[message(RecapRole::User, "Remember  \n\n\n\nPELICAN"), message(RecapRole::Assistant, "Noted.")],
            "Intro.",
            BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET,
        )
        .unwrap();
        assert_eq!(
            text,
            "Intro.\n\nOriginal conversation title: Fix login\n\nGit branch: fix-login\n\nWorktree path: /w\n\n\
             Most recent imported messages:\nUser:\nRemember\nPELICAN\n\nAssistant:\nNoted."
        );
        assert_eq!(build_imported_messages_bootstrap_text(&thread, &[], "Intro.", 100), None);
    }

    #[test]
    fn a_long_conversation_keeps_its_newest_summaries_within_the_budget() {
        let thread = RecapThread { title: "Long".into(), ..RecapThread::default() };
        let messages: Vec<RecapMessage> = (0..400)
            .map(|i| message(if i % 2 == 0 { RecapRole::User } else { RecapRole::Assistant }, &format!("message {i} {}", "x".repeat(500))))
            .collect();
        let text = build_imported_messages_bootstrap_text(&thread, &messages, "Intro.", BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET).unwrap();
        assert!(text.chars().count() <= BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET, "{}", text.len());
        assert!(text.contains("older messages omitted to fit the context budget"));
        assert!(text.contains("message 393 "), "the newest earlier message is summarized");
        assert!(!text.contains("message 0 "), "the oldest is dropped");
        assert!(text.contains(&format!("Assistant:\nmessage 399 {}", "x".repeat(500))));
        // A smaller budget is a hard cap.
        let small = build_imported_messages_bootstrap_text(&thread, &messages, "Intro.", 1_000).unwrap();
        assert!(small.chars().count() <= 1_000);
    }

    /// Synara `buildImportedMessagesBootstrap`'s coverage: what the recap dropped or cut is counted.
    #[test]
    fn a_recap_counts_what_it_left_out() {
        let thread = RecapThread { title: "Long".into(), ..RecapThread::default() };
        let recap = |messages: &[RecapMessage], max| build_imported_messages_bootstrap(&thread, messages, "Intro.", max).unwrap();
        let short: Vec<RecapMessage> = (0..10).map(|i| message(RecapRole::User, &format!("message {i}"))).collect();
        let whole = recap(&short, BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET);
        assert_eq!((whole.omitted_messages, whole.shortened_messages), (0, 0), "{}", whole.text);

        let mut long = short.clone();
        long[9].text = "x".repeat(RECENT_MESSAGE_CHAR_LIMIT + 1);
        long[0].text = "y".repeat(EARLIER_MESSAGE_CHAR_LIMIT + 1);
        let cut = recap(&long, BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET);
        assert_eq!((cut.omitted_messages, cut.shortened_messages), (0, 2));

        let many: Vec<RecapMessage> = (0..400).map(|i| message(RecapRole::User, &format!("message {i} {}", "x".repeat(100)))).collect();
        let dropped = recap(&many, 5_000);
        let shown = many.iter().filter(|m| dropped.text.contains(&m.text)).count();
        assert_eq!(dropped.omitted_messages, 400 - shown);
        assert!(shown > 6, "{shown}");
    }
}
