//! Read only the current input area. History may contain earlier prompts,
//! menus and status messages that look just like a live one.
use super::*;

#[derive(Debug, PartialEq)]
pub(in crate::session) struct ComposerLine {
    pub draft: String,
    pub working: bool,
}
fn rule(line: &str) -> bool {
    let line = line.trim();
    line.starts_with("──────────") && line.chars().all(|c| c == '─')
}
fn compact_footer(line: &str) -> bool {
    static FOOTER: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(r"^GPT-[0-9.]+(?: [A-Za-z0-9-]+)? (?:low|medium|high|xhigh|max|ultra)$")
            .unwrap()
    });
    FOOTER.is_match(line)
}
impl Agent {
    pub(in crate::session) fn empty_prompt(self, rows: &[String]) -> bool {
        self.composer_line(rows)
            .is_some_and(|line| !line.working && line.draft.is_empty())
    }
    pub(in crate::session) fn composer_line(self, rows: &[String]) -> Option<ComposerLine> {
        let shown = rows
            .iter()
            .rev()
            .filter(|line| !line.trim().is_empty())
            .take(12);
        let working = shown.clone().any(|line| line.contains("esc to interrupt"));
        let marker = match self {
            Self::Codex => '›',
            Self::Claude => '❯',
            Self::Shell => return None,
        };
        let i = rows.iter().rposition(|row| row.starts_with(marker))?;
        let first = rows[i].strip_prefix(marker)?.trim();
        let rest = &rows[i + 1..];
        if rest.iter().any(|line| {
            [
                "Enter to",
                "Esc to cancel",
                "esc back",
                "esc cancel",
                "esc close",
            ]
            .iter()
            .any(|s| line.contains(s))
        }) {
            return None;
        }
        let draft = match self {
            Self::Claude => {
                if i == 0 || !rule(&rows[i - 1]) {
                    return None;
                }
                let end = rest.iter().position(|line| rule(line))?;
                let mut text = first.to_owned();
                for line in &rest[..end] {
                    text.push('\n');
                    text.push_str(line.trim());
                }
                text.trim().to_owned()
            }
            Self::Codex => {
                if !shown.clone().any(|row| row.starts_with('›')) {
                    return None;
                }
                let mut end = rest.len();
                let trim_end = |n: &mut usize| {
                    while *n > 0 && rest[*n - 1].trim().is_empty() {
                        *n -= 1
                    }
                };
                trim_end(&mut end);
                if end > 0 && rest[end - 1].trim().starts_with("← for agents") {
                    end -= 1;
                    trim_end(&mut end)
                }
                if end > 0 {
                    let line = rest[end - 1].trim();
                    if line == "? for shortcuts"
                        || (line.to_ascii_lowercase().starts_with("gpt-") && line.contains(" · "))
                        || (end > 1
                            && (rest[end - 2].trim().is_empty() || rule(&rest[end - 2]))
                            && compact_footer(line))
                    {
                        end -= 1;
                        trim_end(&mut end)
                    }
                }
                if end > 0 && rule(&rest[end - 1]) {
                    end -= 1;
                    trim_end(&mut end)
                }
                let words = first.replace(|c: char| ('\u{2800}'..='\u{28ff}').contains(&c), " ");
                if words.trim() == "Ask Codex to do anything" {
                    if end != 0 {
                        return None;
                    }
                    String::new()
                } else {
                    if rest[..end].iter().any(|r| r.contains("esc to interrupt")) {
                        return None;
                    }
                    let mut text = first.to_owned();
                    for line in &rest[..end] {
                        text.push('\n');
                        text.push_str(line.trim());
                    }
                    if text.trim().is_empty() {
                        return None;
                    }
                    text.trim().to_owned()
                }
            }
            Self::Shell => return None,
        };
        Some(ComposerLine { working, draft })
    }
    pub(crate) fn submit_key(self, queue: bool, line: &str) -> &'static str {
        if queue && self == Self::Codex && line.trim_start().starts_with('/') {
            "\t"
        } else {
            "\r"
        }
    }
}
impl Terminal {
    pub(in crate::session) fn composer_line(&self, driver: Agent) -> Option<ComposerLine> {
        let screen = self.parser.screen();
        if screen.scrollback() != 0 || self.disconnected || self.ended.is_some() {
            return None;
        }
        driver.composer_line(&screen.rows(0, screen.size().1).collect::<Vec<_>>())
    }
    pub(crate) fn working_prompt(&self, agent: Agent) -> bool {
        self.composer_line(agent)
            .is_some_and(|line| line.working && line.draft.is_empty())
    }
}
