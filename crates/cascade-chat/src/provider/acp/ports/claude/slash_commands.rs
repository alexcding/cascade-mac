//! claude-agent-acp `src/slash-commands.ts`: the `available_commands_update` list, the slash
//! commands Claude Code reports minus the ones ACP clients can't run. The adapter's own
//! commands (`/mcp`, `/plugin`) are not ported: Claude Code's own `/mcp` is listed instead.
use super::claude_code_commands::offered_to_client;
use crate::provider::acp::commands::AvailableCommand;

/// One command as Claude Code reports it (`supportedCommands()`, the initialize response).
pub(crate) struct SlashCommand<'a> {
    pub name: &'a str,
    pub description: &'a str,
    pub argument_hint: Option<&'a str>,
    pub builtin: bool,
}

pub(crate) fn available_slash_commands(commands: &[SlashCommand], terminal_commands: &[String]) -> Vec<AvailableCommand> {
    let advertised = commands.iter().filter(|command| offered_to_client(command.name, command.builtin, terminal_commands)).map(|command| {
        let name = match command.name.strip_suffix(" (MCP)") {
            Some(prompt) => format!("mcp:{prompt}"),
            None => command.name.to_owned(),
        };
        AvailableCommand {
            name,
            description: command.description.to_owned(),
            hint: command.argument_hint.filter(|hint| !hint.is_empty()).map(str::to_owned),
            personal: !command.builtin,
        }
    });
    // Names must not contain whitespace and must be unique: the first of two is kept.
    let mut names = std::collections::HashSet::new();
    advertised.filter(|command| !command.name.chars().any(char::is_whitespace) && names.insert(command.name.clone())).collect()
}
