//! The ACP bridge's `/` commands: what a chat is offered (`available`, ACP's
//! `available_commands_update`) and what the bridge does with a prompt that is one (`turn`).
//! The rules are the upstream adapters' (`ports::claude::slash_commands`,
//! `ports::codex::codex_commands`), with Cascade's own beside them (`extensions::commands`).
//! The chat sends a command as the words typed; the bridge runs it. See docs/CHAT-COMMANDS.md.
use serde_json::{json, Value};

use super::{
    extensions::commands as ours,
    ports::{
        claude::slash_commands::{available_slash_commands, SlashCommand},
        codex::codex_commands::{self, Handled},
    },
    AcpAgent,
};
use crate::contracts::orchestration::{ProviderKind, ProviderReviewTarget};

/// ACP's `AvailableCommand`: a name, what it does, and what to write after it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AvailableCommand {
    pub name: String,
    pub description: String,
    pub hint: Option<String>,
    /// The person's own, a project's or a plugin's, not the agent's built-in: a client lets it keep its name
    /// over a command of its own (Cascade's `"personal"`, beside ACP's fields).
    pub personal: bool,
}

impl AvailableCommand {
    pub fn json(&self) -> Value {
        let mut value = json!({ "name": self.name, "description": self.description });
        if let Some(hint) = &self.hint {
            value["hint"] = json!(hint);
        }
        if self.personal {
            value["personal"] = json!(true);
        }
        value
    }
}

/// The commands a chat with `provider` is offered. `cli` is what the CLI says it has, each
/// `{name, description, hint, source}` with `source` "builtin" for its own: Claude's list is
/// filtered as its adapter filters it; Codex lists only what the bridge runs, since app-server
/// runs no slash command itself.
pub fn available(provider: ProviderKind, cli: &[Value]) -> Vec<AvailableCommand> {
    match AcpAgent::of(provider) {
        Some(AcpAgent::Claude) => {
            let reported: Vec<SlashCommand> = cli
                .iter()
                .filter_map(|command| {
                    let name = command["name"].as_str()?;
                    let builtin = command["source"] == "builtin";
                    (!(builtin && ours::CLAUDE_UNAVAILABLE_HEADLESS.contains(&name))).then(|| SlashCommand {
                        name,
                        description: command["description"].as_str().unwrap_or_default(),
                        argument_hint: command["hint"].as_str(),
                        builtin,
                    })
                })
                .collect();
            available_slash_commands(&reported, &[])
        }
        Some(AcpAgent::Codex) => codex_commands::builtin_commands().into_iter().chain(ours::codex_commands()).collect(),
        None => Vec::new(),
    }
}

/// What the bridge does with a message.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Turn {
    /// The words to send: the message itself, or the prompt a command stands for.
    Send(Option<String>),
    /// A native review turn in its place.
    Review(ProviderReviewTarget),
    /// Not sent, and why.
    Refuse(String),
}

/// Whether the bridge runs `text` itself for `provider` (a native review, a compaction, a prompt of
/// its own) rather than send it as the message: such a turn must reach it bare, with no recap around it.
pub(crate) fn runs_itself(provider: ProviderKind, text: &str) -> bool {
    match AcpAgent::of(provider) {
        Some(AcpAgent::Codex) => {
            codex_commands::parse_command(text).is_some_and(|(name, _)| name == "init" || codex_commands::builtin_commands().iter().any(|c| c.name == name))
        }
        _ => false,
    }
}

pub(crate) fn turn(agent: AcpAgent, text: Option<String>) -> Turn {
    let Some(words) = text.as_deref() else { return Turn::Send(text) };
    let Some((name, rest)) = codex_commands::parse_command(words) else { return Turn::Send(text) };
    match agent {
        // claude-agent-acp `adapterCommand`: `/clear` would leave the session naming a conversation
        // that is no longer Claude's.
        AcpAgent::Claude if name == "clear" => {
            Turn::Refuse("/clear would start a conversation this chat does not know of. Start a new chat instead.".into())
        }
        AcpAgent::Claude => Turn::Send(text),
        AcpAgent::Codex if name == "init" => Turn::Send(Some(match rest {
            "" => ours::CODEX_INIT_PROMPT.trim_end().to_owned(),
            rest => format!("{}\n\n{rest}", ours::CODEX_INIT_PROMPT.trim_end()),
        })),
        AcpAgent::Codex => match codex_commands::try_handle_command(words) {
            Handled::Prompt => Turn::Send(text),
            Handled::Review(target) => Turn::Review(target),
            Handled::Compact => Turn::Send(Some(crate::provider::codex::COMPACT.to_owned())),
            Handled::Usage(message) => Turn::Refuse(message),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_is_offered_what_its_adapter_offers() {
        let cli = [
            json!({"name": "context", "description": "Context", "source": "builtin"}),
            json!({"name": "clear", "description": "Clear", "source": "builtin"}),
            json!({"name": "fast", "description": "Fast", "source": "builtin"}),
            json!({"name": "color", "description": "Colour", "source": "builtin"}),
            json!({"name": "status", "description": "Status", "source": "builtin"}),
            json!({"name": "status", "description": "Mine", "source": "user"}),
            json!({"name": "deploy", "description": "Ship it", "hint": "<env>", "source": "project"}),
            json!({"name": "two words", "description": "No", "source": "user"}),
            json!({"name": "deploy", "description": "Second", "source": "user"}),
            json!({"name": "search (MCP)", "description": "Search", "source": "user"}),
        ];
        let names: Vec<String> = available(ProviderKind::ClaudeAgent, &cli).into_iter().map(|c| c.name).collect();
        assert_eq!(names, ["context", "status", "deploy", "mcp:search"], "a person's own `status` stays; Claude's is not run headless");
        let deploy = available(ProviderKind::ClaudeAgent, &cli).into_iter().find(|c| c.name == "deploy").unwrap();
        assert_eq!((deploy.description.as_str(), deploy.hint.as_deref(), deploy.personal), ("Ship it", Some("<env>"), true));
        assert!(!available(ProviderKind::ClaudeAgent, &cli)[0].personal, "Claude's own `context`");
    }

    #[test]
    fn codex_is_offered_what_the_bridge_runs() {
        let names: Vec<String> = available(ProviderKind::Codex, &[json!({"name": "mcp", "source": "builtin"})]).into_iter().map(|c| c.name).collect();
        assert_eq!(names, ["review", "review-branch", "review-commit", "compact", "init"]);
    }

    #[test]
    fn the_bridge_runs_codex_commands() {
        let send = |text: &str| turn(AcpAgent::Codex, Some(text.into()));
        assert_eq!(send("/review"), Turn::Review(ProviderReviewTarget::UncommittedChanges));
        assert_eq!(send(" /Review  look at auth "), Turn::Review(ProviderReviewTarget::Custom { instructions: "look at auth".into() }));
        assert_eq!(send("/review-branch main"), Turn::Review(ProviderReviewTarget::BaseBranch { branch: "main".into() }));
        assert_eq!(send("/review-commit abc123"), Turn::Review(ProviderReviewTarget::Commit { sha: "abc123".into() }));
        assert_eq!(send("/review-branch"), Turn::Refuse("Command \"/review-branch\" requires branch name.".into()));
        assert_eq!(send("/compact"), Turn::Send(Some("/compact".into())), "app-server's transport compacts it");
        assert_eq!(send("/compact keep the API"), Turn::Send(Some("/compact".into())), "Codex compacts with no words");
        let Turn::Send(Some(init)) = send("/init keep it short") else { panic!() };
        assert!(init.starts_with("Generate a file named AGENTS.md") && init.ends_with("\n\nkeep it short"));
        assert_eq!(send("fix /review"), Turn::Send(Some("fix /review".into())));
        assert_eq!(send("/unknown x"), Turn::Send(Some("/unknown x".into())));
    }

    #[test]
    fn codex_commands_go_bare() {
        for text in ["/review", "/review-branch main", "/compact", "/init"] {
            assert!(runs_itself(ProviderKind::Codex, text), "{text}");
        }
        assert!(!runs_itself(ProviderKind::Codex, "/context") && !runs_itself(ProviderKind::ClaudeAgent, "/review"));
    }

    #[test]
    fn claude_runs_its_own_but_clear() {
        assert_eq!(turn(AcpAgent::Claude, Some("/context".into())), Turn::Send(Some("/context".into())));
        assert_eq!(turn(AcpAgent::Claude, Some("/review".into())), Turn::Send(Some("/review".into())));
        assert!(matches!(turn(AcpAgent::Claude, Some("/clear".into())), Turn::Refuse(_)));
        assert_eq!(turn(AcpAgent::Claude, None), Turn::Send(None));
    }
}
