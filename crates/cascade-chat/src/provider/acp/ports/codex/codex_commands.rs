//! codex-acp `src/CodexCommands.ts`: the commands the adapter lists and runs itself against
//! app-server, where a slash is otherwise only words. Ported: the review commands and
//! `/compact`. Not yet: `/plan`, `/status`, `/rename` (each the chat's own here), `/mcp`,
//! `/skills`, `/goal`, `/logout` and the `$skill` entries; a typed one goes to Codex as words.
use crate::{contracts::orchestration::ProviderReviewTarget, provider::acp::commands::AvailableCommand};

/// `parseCommand`: the name, lowercased, and the words after it.
pub(crate) fn parse_command(text: &str) -> Option<(String, &str)> {
    let command = text.trim().strip_prefix('/')?.trim();
    let name = command.split_whitespace().next()?;
    Some((name.to_lowercase(), command[name.len()..].trim()))
}

/// `getBuiltinCommands`, the ported ones.
pub(crate) fn builtin_commands() -> Vec<AvailableCommand> {
    let command = |name: &str, description: &str, hint: Option<&str>| AvailableCommand {
        name: name.into(),
        description: description.into(),
        hint: hint.map(Into::into),
        personal: false,
    };
    vec![
        command("review", "Review uncommitted changes, or review with custom instructions.", Some("optional review instructions")),
        command("review-branch", "Review changes relative to a base branch.", Some("branch name")),
        command("review-commit", "Review a specific commit.", Some("commit sha")),
        command("compact", "Summarize conversation to avoid hitting the context limit.", None),
    ]
}

/// What `tryHandleCommand` does with a prompt.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Handled {
    /// Not a command of the adapter's: the prompt goes to Codex as it is.
    Prompt,
    /// A native review turn.
    Review(ProviderReviewTarget),
    /// `sendCommandUsageMessage`: the command needs words it was not given.
    Usage(String),
    /// `runCompact`.
    Compact,
}

pub(crate) fn try_handle_command(text: &str) -> Handled {
    let Some((name, rest)) = parse_command(text) else { return Handled::Prompt };
    let usage = |hint: &str| Handled::Usage(format!("Command \"/{name}\" requires {hint}."));
    match name.as_str() {
        "review" if rest.is_empty() => Handled::Review(ProviderReviewTarget::UncommittedChanges),
        "review" => Handled::Review(ProviderReviewTarget::Custom { instructions: rest.to_owned() }),
        "review-branch" if rest.is_empty() => usage("branch name"),
        "review-branch" => Handled::Review(ProviderReviewTarget::BaseBranch { branch: rest.to_owned() }),
        "review-commit" if rest.is_empty() => usage("commit sha"),
        "review-commit" => Handled::Review(ProviderReviewTarget::Commit { sha: rest.to_owned() }),
        // codex-acp's `runCompact` takes no words: the app-server transport turns a bare `/compact` into
        // `thread/compact/start`.
        "compact" => Handled::Compact,
        _ => Handled::Prompt,
    }
}
