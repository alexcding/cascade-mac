//! What an agent asks before it acts, in the one shape every surface of the app draws: the bridge
//! between a CLI's `PermissionRequest` hook and the app's chat view (`agents::permission`).
//!
//! A CLI's hook says what it is about to ask in its own words, and takes its answer in its own
//! schema. Its adapter (`AgentProbe::prompt`, `AgentProbe::hook_reply`) reads the one into a
//! `Prompt` and writes a `Reply` back as the other; nothing else knows how a CLI asks. A reply an
//! adapter cannot turn into an answer is no answer at all: the hook then answers nothing, and the
//! CLI asks in its terminal as it would without Cascade.

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

/// What the agent asks.
#[derive(Serialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Prompt {
    /// `approval` (may it use a tool), `question` (it asks the person to choose), or `plan` (may it
    /// go ahead with the plan it wrote).
    pub kind: &'static str,
    /// The answers the card offers, in the CLI's order.
    pub choices: Vec<Choice>,
    /// A question's questions, each answered by picking from its options or writing one's own.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub questions: Vec<Question>,
    /// A plan's text, as the agent wrote it (Markdown).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
}

/// What a page that has only Synara's approval actions answers for its "Always allow"
/// (`acceptForSession`): the prompt's own allow that keeps something for this session alone
/// (`Prompt::lasting`), whatever the CLI calls it.
pub const LASTING: &str = "allow-lasting";

impl Prompt {
    /// The approval's allow that keeps something past this one call, for this session alone
    /// (`Choice::session_only`): what Synara's "Always allow" says it does. None when it offers
    /// none, and for a question or a plan, which that page cannot show whole.
    pub fn lasting(&self) -> Option<&'static str> {
        if self.kind != "approval" {
            return None;
        }
        self.choices.iter().find(|choice| choice.role == "allow" && choice.session_only).map(|choice| choice.id)
    }
}

/// One answer the card offers. The app names it by its `id`, which every CLI shares: `allow`,
/// `allow-always`, `allow-edits`, `answer` and `deny`.
#[derive(Serialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Choice {
    pub id: &'static str,
    /// `allow` lets the agent go on with what it asked; `deny` does not. A card that could not
    /// show the request whole offers no `allow`.
    pub role: &'static str,
    /// What choosing it also does, in the CLI's own words: the rules `allow-always` keeps.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// It takes a note for the agent, which the card offers to write.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub takes_text: bool,
    /// What it keeps past this call is kept for this session alone: no rule written to a settings
    /// file. Only such a choice answers a page's "Always allow", which names no other place.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub session_only: bool,
}

impl Choice {
    pub fn allow(id: &'static str) -> Self {
        Self { id, role: "allow", detail: None, takes_text: false, session_only: false }
    }
    /// A refusal that may tell the agent what to do instead.
    pub fn deny() -> Self {
        Self { id: "deny", role: "deny", detail: None, takes_text: true, session_only: false }
    }
}

#[derive(Serialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Question {
    /// What its answer is keyed by in a `Reply`.
    pub id: String,
    pub header: String,
    pub question: String,
    pub options: Vec<QuestionOption>,
    pub multi_select: bool,
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct QuestionOption {
    pub label: String,
    pub description: String,
}

/// The person's answer: the choice they made, the note they wrote for the agent, and for a
/// question each question's answer by its id, one label or several (`multiSelect`).
#[derive(Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Reply {
    pub choice: String,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub answers: Map<String, Value>,
}

impl Reply {
    pub fn choice(choice: &str) -> Self {
        Self { choice: choice.to_owned(), ..Self::default() }
    }

    /// The note, when one was written.
    pub fn note(&self) -> Option<&str> {
        self.text.as_deref().map(str::trim).filter(|text| !text.is_empty())
    }
}

/// A tool approval as every CLI asks one: yes, or no with a word for the agent.
pub fn approval() -> Prompt {
    Prompt { kind: "approval", choices: vec![Choice::allow("allow"), Choice::deny()], questions: Vec::new(), plan: None }
}

/// The `PermissionRequest` hook's output both CLIs share: allow, or deny with a message.
pub fn decision(decision: Value) -> Value {
    json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": decision}})
}

/// What a CLI that takes only allow and deny makes of a reply: a choice its prompt never offered
/// is no answer.
pub fn plain_reply(prompt: &Prompt, reply: &Reply) -> Option<Value> {
    let choice = prompt.choices.iter().find(|choice| choice.id == reply.choice)?;
    Some(match choice.role {
        "allow" => decision(json!({"behavior": "allow"})),
        _ => deny(reply),
    })
}

/// A refusal, with the person's note for the agent when they wrote one.
pub fn deny(reply: &Reply) -> Value {
    let message = reply.note().unwrap_or("The person declined this in Cascade.");
    decision(json!({"behavior": "deny", "message": message}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_approval_answers_only_its_own_choices() {
        let prompt = approval();
        assert_eq!(
            plain_reply(&prompt, &Reply::choice("allow")),
            Some(json!({"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}))
        );
        let deny = plain_reply(&prompt, &Reply { choice: "deny".into(), text: Some(" use rg ".into()), ..Reply::default() });
        assert_eq!(deny.unwrap()["hookSpecificOutput"]["decision"], json!({"behavior":"deny","message":"use rg"}));
        assert!(plain_reply(&prompt, &Reply::choice("allow-always")).is_none(), "never offered");
    }

    #[test]
    fn a_prompt_reads_as_the_app_decodes_it() {
        assert_eq!(
            serde_json::to_value(approval()).unwrap(),
            json!({"kind":"approval","choices":[{"id":"allow","role":"allow"},{"id":"deny","role":"deny","takesText":true}]})
        );
    }
}
