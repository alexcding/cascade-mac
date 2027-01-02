use super::{percent, tail, AgentProbe, Hooks, Profile};
use crate::cli;
use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

pub struct Codex;

impl AgentProbe for Codex {
    /// Over `codex app-server`'s JSON-RPC.
    fn acp() -> (cascade_chat::provider::acp::AcpAgent, Box<dyn cascade_chat::provider::adapter::ProviderAdapter>) {
        (cascade_chat::provider::acp::AcpAgent::Codex, Box::new(cascade_chat::provider::codex::CodexAdapter::new()))
    }

    /// Codex takes a message entered mid-turn into the running turn at once, as its own composer
    /// does, but refuses most commands then; Tab queues those until the turn ends (checked against
    /// 0.179.0). Its approvals go through the hook, and a question that holds its turn up shows in
    /// its transcript (`transcript::Builder::question`), so the chat types into neither.
    const PROFILE: Profile = Profile {
        id: "codex", command: "codex", queues_mid_turn: true, queue_key: "\t", chat_provider: "codex",
        display_name: "Codex",
        compact_prompt: Some("/compact"),
    };
    /// How Codex spawns its hooks has not been checked, so none is guarded: a wrong guard would
    /// silence them.
    const HOOKS: Hooks = Hooks {
        file: ".codex/hooks.json",
        empty: r#"{"hooks":{}}"#,
        reports_sessions: false,
        foreground_only: false,
        matches_tools: false,
        // Only a subagent's start and stop: Codex 0.156.1 takes `async` but runs the hook in the
        // foreground anyway ("running async … hook synchronously"), so two per tool call would hold
        // up every one. Two per subagent cost
        // nothing, and they are how a turn that ends with one still at work is told from the agent
        // done (`integrations::Subagents`). Checked against Codex 0.177.4, whose hooks carry
        // `agent_id` and `agent_type`.
        tool_events: &["SubagentStart", "SubagentStop"],
    };

    async fn usage() -> Option<Value> {
        super::usage::daily(Self::PROFILE.id).await
    }

    async fn limits() -> Option<Value> {
        super::usage::codex_limits().await
    }

    /// `apply_patch` has a kind of its own: a patch may touch several files, and asks as one. Its
    /// hooks name the shell `Bash` (`hook_names.rs` in Codex 0.156.1), its transcript `shell`.
    fn tool_kind(name: &str) -> &'static str {
        match name {
            "shell" | "exec" | "exec_command" | "local_shell" | "Bash" => "run",
            "apply_patch" => "patch",
            "web_search" => "web",
            "spawn_agent" => "delegate",
            "update_plan" => "plan",
            _ => "other",
        }
    }

    /// Codex names a session file by its start, not by a conversation the app could ask for.
    fn transcript_file(home: &Path, worktree: &str, _conversation: Option<&str>) -> Option<PathBuf> {
        session_file(home, worktree)
    }

    /// `codex fork` takes the conversation's id. One the hooks have not reported yet is the id the
    /// worktree's newest session file opens with — the agent's own, not a subagent's, which runs
    /// in the same directory under a thread of its own.
    fn fork_source(home: &Path, worktree: &str, conversation: Option<&str>) -> Option<String> {
        if let Some(id) = conversation {
            return Some(id.to_owned());
        }
        let (_, meta) = newest_session(home, worktree, |meta| meta["payload"]["parent_thread_id"].is_null())?;
        meta["payload"]["id"]
            .as_str()
            .filter(|id| !id.is_empty() && super::is_name(id))
            .map(str::to_owned)
    }

    /// The session file named after this conversation (`rollout-<time>-<id>.jsonl`) whose
    /// opening `session_meta` is this conversation's, run in this worktree.
    fn conversation_in_worktree(home: &Path, worktree: &str, id: &str) -> Option<PathBuf> {
        let suffix = format!("-{id}.jsonl");
        let mut pending = vec![home.join(".codex/sessions")];
        while let Some(directory) = pending.pop() {
            let Ok(entries) = fs::read_dir(directory) else { continue };
            for path in entries.filter_map(Result::ok).map(|entry| entry.path()) {
                if path.is_dir() {
                    pending.push(path);
                    continue;
                }
                if !path.file_name().and_then(|n| n.to_str()).is_some_and(|name| name.ends_with(&suffix)) {
                    continue;
                }
                let mut first = String::new();
                let read = fs::File::open(&path).ok().and_then(|file| BufReader::new(file).read_line(&mut first).ok());
                let meta: Option<Value> = read.and_then(|_| serde_json::from_str(&first).ok());
                let matches = meta.is_some_and(|meta| {
                    meta["type"] == "session_meta" && meta["payload"]["id"] == id && meta["payload"]["cwd"] == worktree
                });
                if matches {
                    return Some(path);
                }
            }
        }
        None
    }

    /// Codex 0.177 and later write a fork as a pointer (`history_mode: "paginated"`): its
    /// `session_meta` names the session it was forked from and where in that file the fork begins
    /// (`history_base`), which may be a fork itself. A subagent's file names a parent with no
    /// `history_base`, and holds what the subagent was given.
    fn inherited_transcript(path: &Path, window: u64) -> String {
        let Some(home) = path
            .ancestors()
            .find(|folder| folder.file_name().is_some_and(|name| SESSION_FOLDERS.iter().any(|known| name == *known)))
            .and_then(Path::parent)
        else {
            return String::new();
        };
        let mut history = String::new();
        let mut opening = opening_meta(path);
        let mut seen: Vec<String> = Vec::new();
        while let Some(meta) = opening.take() {
            let base = &meta["payload"]["history_base"];
            let Some(id) = base["thread_id"].as_str().filter(|id| !id.is_empty() && super::is_name(id)) else { break };
            let left = window.saturating_sub(history.len() as u64);
            if left == 0 || seen.iter().any(|known| known == id) {
                break;
            }
            seen.push(id.to_owned());
            let Some(file) = rollout_of(home, id) else { break };
            let end = base["end_byte_offset"].as_u64().or_else(|| offset_of(&file, base["end_ordinal_exclusive"].as_u64()?));
            let Some(mut earlier) = super::window_before(&file, end.unwrap_or(u64::MAX), left) else { break };
            if !earlier.ends_with('\n') {
                earlier.push('\n');
            }
            history.insert_str(0, &earlier);
            opening = opening_meta(&file);
        }
        history
    }

    /// `codex debug models` is the CLI's own catalog, reasoning levels included.
    async fn catalog(_home: &Path) -> Value {
        let raw = cli::run("codex", ["debug", "models"], Duration::from_secs(20)).await;
        let parsed = raw.ok().and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
        json!({"models": parsed.as_ref().map(models).unwrap_or_default()})
    }

    /// Codex writes its session file as it goes: each turn's model and effort, and after every
    /// response the tokens it used and the window they count against.
    fn status(home: &Path, worktree: &str, _task: &str) -> Option<Value> {
        let text = tail(&session_file(home, worktree)?)?;
        let mut context = Value::Null;
        let mut usage = Value::Null;
        for line in text.lines().rev() {
            if !context.is_null() && !usage.is_null() {
                break;
            }
            let wanted = (context.is_null() && line.contains("\"turn_context\""))
                || (usage.is_null() && line.contains("\"token_count\""));
            if !wanted {
                continue;
            }
            let Ok(value) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            if context.is_null() && value["type"] == "turn_context" {
                context = value["payload"].clone();
            } else if usage.is_null() && value["payload"]["type"] == "token_count" && value["payload"]["info"].is_object() {
                usage = value["payload"]["info"].clone();
            }
        }
        // The last response's total is what the next turn carries forward.
        let tokens = usage
            .pointer("/last_token_usage/total_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let window = usage["model_context_window"].as_u64();
        Some(json!({
            "model": context["model"],
            "effort": context["effort"],
            "tokens": tokens,
            "window": window,
            "percent": percent(tokens, window),
        }))
    }
}

/// Where Codex keeps its session files, under its home: one it archives moves from the first to
/// the second, and its forks still read it there.
const SESSION_FOLDERS: [&str; 2] = ["sessions", "archived_sessions"];

/// The `session_meta` a session file opens with.
fn opening_meta(path: &Path) -> Option<Value> {
    let mut first = String::new();
    BufReader::new(fs::File::open(path).ok()?).read_line(&mut first).ok()?;
    serde_json::from_str(&first).ok().filter(|meta: &Value| meta["type"] == "session_meta")
}

/// Where the line numbered `ordinal` starts in a session file, or the file's end.
fn offset_of(path: &Path, ordinal: u64) -> Option<u64> {
    let mut file = BufReader::new(fs::File::open(path).ok()?);
    let (mut offset, mut line) = (0, Vec::new());
    while file.read_until(b'\n', &mut line).ok()? > 0 {
        let numbered = serde_json::from_slice::<Value>(&line).ok().and_then(|line| line["ordinal"].as_u64());
        if numbered.is_some_and(|found| found >= ordinal) {
            break;
        }
        offset += line.len() as u64;
        line.clear();
    }
    Some(offset)
}

/// Session `id`'s file (`rollout-<time>-<id>.jsonl`), archived or not.
fn rollout_of(home: &Path, id: &str) -> Option<PathBuf> {
    let suffix = format!("-{id}.jsonl");
    let mut pending: Vec<PathBuf> = SESSION_FOLDERS.iter().rev().map(|folder| home.join(folder)).collect();
    while let Some(directory) = pending.pop() {
        let Ok(entries) = fs::read_dir(directory) else { continue };
        for path in entries.filter_map(Result::ok).map(|entry| entry.path()) {
            if path.is_dir() {
                pending.push(path);
            } else if path.file_name().and_then(|name| name.to_str()).is_some_and(|name| name.ends_with(&suffix)) {
                return Some(path);
            }
        }
    }
    None
}

fn models(catalog: &Value) -> Vec<Value> {
    catalog["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|model| model["visibility"] == "list")
        .filter_map(|model| {
            let slug = model["slug"].as_str()?;
            let efforts: Vec<Value> = model["supported_reasoning_levels"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|level| level["effort"].as_str().or_else(|| level.as_str()))
                .map(|id| json!({"id": id, "name": effort_name(id)}))
                .collect();
            let mut row = json!({
                "id": slug,
                "alias": slug,
                "name": model["display_name"].as_str().unwrap_or(slug),
                "efforts": efforts,
                "defaultEffort": model["default_reasoning_level"],
            });
            speed_tiers(model, &mut row);
            Some(row)
        })
        .collect()
}

/// Synara `codexDiscoveryCatalog` (f24f9eaef): the speeds a model offers this account, from
/// `service_tiers` or, in an older CLI, `additional_speed_tiers`. Fast is the `priority` (or
/// `fast`) tier and Ultrafast the `ultrafast` one; each keeps its description for the picker.
fn speed_tiers(model: &Value, row: &mut Value) {
    let tiers = model["service_tiers"].as_array().or_else(|| model["additional_speed_tiers"].as_array());
    let tiers: Vec<(String, Option<&str>)> = tiers
        .into_iter()
        .flatten()
        .filter_map(|tier| {
            let id = tier.as_str().or_else(|| tier["id"].as_str())?.trim().to_lowercase();
            let description = tier["description"].as_str().map(str::trim).filter(|text| !text.is_empty());
            Some((id, description))
        })
        .collect();
    if let Some((_, description)) = tiers.iter().find(|(id, _)| id == "priority" || id == "fast") {
        row["fast"] = json!(true);
        if let Some(description) = description {
            row["fastDescription"] = json!(description);
        }
    }
    if let Some((_, description)) = tiers.iter().find(|(id, _)| id == "ultrafast") {
        row["ultrafast"] = json!(true);
        if let Some(description) = description {
            row["ultrafastDescription"] = json!(description);
        }
    }
}

fn effort_name(id: &str) -> String {
    match id {
        "xhigh" => "Extra".into(),
        _ => {
            let mut letters = id.chars();
            letters.next().map_or_else(String::new, |first| first.to_uppercase().chain(letters).collect())
        }
    }
}

/// The session file most recently written for this worktree. A resumed conversation keeps
/// appending to the file from the day it began, so recency is by modification time across every
/// day, not by the dated folder; the first line of each names the directory it ran in.
pub(super) fn session_file(home: &Path, worktree: &str) -> Option<PathBuf> {
    newest_session(home, worktree, |_| true).map(|(path, _)| path)
}

/// The newest of the worktree's conversations, a subagent's left out, that is not in `except`.
pub(super) fn newest_conversation(home: &Path, worktree: &str, except: &std::collections::HashSet<String>) -> Option<String> {
    let own = |meta: &Value| {
        let id = meta["payload"]["id"].as_str().unwrap_or_default();
        meta["payload"]["parent_thread_id"].is_null() && !id.is_empty() && !except.contains(id)
    };
    newest_session(home, worktree, own)?.1["payload"]["id"].as_str().map(str::to_owned)
}

/// The shell commands in one of Codex's scripts (`tools.exec_command({cmd: "…"})`), a line each.
/// None when it has none, or is no script.
pub(super) fn script_commands(script: &str) -> Option<String> {
    let mut commands = Vec::new();
    let mut rest = script;
    while let Some(at) = rest.find("exec_command(") {
        rest = &rest[at + "exec_command(".len()..];
        let Some(start) = rest.find("cmd").map(|at| at + 3) else { break };
        let value = rest[start..].trim_start_matches(['"', '\'']).trim_start();
        let Some(value) = value.strip_prefix(':').map(str::trim_start) else { continue };
        let Some(quote) = value.chars().next().filter(|c| matches!(c, '"' | '\'' | '`')) else { continue };
        let (mut command, mut escaped) = (String::new(), false);
        for c in value.chars().skip(1) {
            match c {
                _ if escaped => {
                    command.push(if c == 'n' { '\n' } else { c });
                    escaped = false;
                }
                '\\' => escaped = true,
                _ if c == quote => break,
                _ => command.push(c),
            }
        }
        commands.push(command);
    }
    (!commands.is_empty()).then(|| commands.join("\n"))
}

/// The newest session file for this worktree whose opening `session_meta` `accept`s.
fn newest_session(home: &Path, worktree: &str, accept: impl Fn(&Value) -> bool) -> Option<(PathBuf, Value)> {
    let mut files: Vec<(SystemTime, PathBuf)> = Vec::new();
    let mut pending = vec![home.join(".codex/sessions")];
    while let Some(directory) = pending.pop() {
        for entry in fs::read_dir(directory).ok()?.filter_map(Result::ok) {
            let path = entry.path();
            if path.is_dir() {
                pending.push(path);
            } else if path.extension().is_some_and(|e| e == "jsonl") {
                if let Ok(modified) = entry.metadata().and_then(|m| m.modified()) {
                    files.push((modified, path));
                }
            }
        }
    }
    files.sort_by(|a, b| b.0.cmp(&a.0));
    // Reading one line each is cheap; the cap only bounds a history of thousands.
    files.into_iter().take(500).map(|(_, path)| path).find_map(|path| {
        let mut first = String::new();
        fs::File::open(&path).ok().and_then(|file| BufReader::new(file).read_line(&mut first).ok())?;
        let meta: Value = serde_json::from_str(&first).ok()?;
        (meta["type"] == "session_meta" && meta["payload"]["cwd"] == worktree && accept(&meta)).then_some((path, meta))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Synara f24f9eaef's discovery cases: the tier list wins over the legacy one, Fast is
    /// `priority` or `fast`, Ultrafast `ultrafast`, and each carries its description.
    #[test]
    fn a_model_reports_the_speed_tiers_it_offers() {
        let model = |extra: Value| {
            let mut model = json!({"slug": "m", "visibility": "list", "supported_reasoning_levels": []});
            model.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            model
        };
        let catalog = json!({"models": [
            model(json!({"slug": "sol", "service_tiers": [
                {"id": "priority", "name": "Fast", "description": "2x speed, increased usage"},
                {"id": "ultrafast", "description": "Lowest latency"},
            ]})),
            model(json!({"slug": "astra", "service_tiers": [{"id": "priority"}], "additional_speed_tiers": ["fast", "ultrafast"]})),
            model(json!({"slug": "legacy", "additional_speed_tiers": ["ultrafast"]})),
            model(json!({"slug": "plain"})),
        ]});
        let found = models(&catalog);
        let speeds: Vec<Value> = found
            .iter()
            .map(|row| json!([row["fast"], row["fastDescription"], row["ultrafast"], row["ultrafastDescription"]]))
            .collect();
        assert_eq!(speeds, [
            json!([true, "2x speed, increased usage", true, "Lowest latency"]),
            json!([true, null, null, null]),
            json!([null, null, true, null]),
            json!([null, null, null, null]),
        ]);
    }

    #[test]
    fn a_fork_starts_from_the_agents_own_conversation_not_a_subagents() {
        let home = std::env::temp_dir().join(format!("cascade-codex-fork-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        let day = home.join(".codex/sessions/2026/09/28");
        fs::create_dir_all(&day).unwrap();
        let meta = |id: &str, parent: Value| json!({"type":"session_meta","payload":{"id":id,"cwd":"/r/a","parent_thread_id":parent}});
        fs::write(day.join("main.jsonl"), format!("{}\n", meta("main-1", Value::Null))).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        fs::write(day.join("sub.jsonl"), format!("{}\n", meta("sub-1", json!("main-1")))).unwrap();
        assert_eq!(Codex::fork_source(&home, "/r/a", None).as_deref(), Some("main-1"));
        assert_eq!(Codex::fork_source(&home, "/r/a", Some("known")).as_deref(), Some("known"));
        assert_eq!(Codex::fork_source(&home, "/r/b", None), None);
        let _ = fs::remove_dir_all(&home);
    }

    /// A fork is written as a pointer into the session it was forked from, up to the fork's own
    /// start; that one may be a fork too, or archived since. A subagent's parent is not followed.
    #[test]
    fn a_forks_transcript_starts_with_the_history_it_was_forked_from() {
        let home = std::env::temp_dir().join(format!("cascade-codex-history-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        let sessions = home.join(".codex/sessions/2026/12/20");
        let archived = home.join(".codex/archived_sessions");
        fs::create_dir_all(&sessions).unwrap();
        fs::create_dir_all(&archived).unwrap();
        let said = |ordinal: u64, text: &str| {
            json!({"type":"response_item","ordinal":ordinal,"payload":{"type":"message","role":"user","content":[{"type":"input_text","text":text}]}}).to_string()
        };
        let meta = |id: &str, more: Value| {
            let mut payload = json!({"id":id,"cwd":"/r/a"});
            payload.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            json!({"type":"session_meta","ordinal":0,"payload":payload}).to_string()
        };
        let texts = |path: &Path| -> Vec<String> {
            let read = super::super::transcript::read_file(path, super::super::Agent::Codex, "/r/a", None, false);
            read["turns"].as_array().unwrap().iter().flat_map(|turn| turn["blocks"].as_array().unwrap().clone()).map(|block| block["text"].as_str().unwrap().to_owned()).collect()
        };

        let first = format!("{}\n{}\n", meta("one", json!({})), said(1, "first"));
        fs::write(archived.join("rollout-2026-12-19T10-00-00-one.jsonl"), format!("{first}{}\n", said(2, "after the first fork"))).unwrap();
        let by_offset = json!({"forked_from_id":"one","history_base":{"thread_id":"one","end_ordinal_exclusive":2,"end_byte_offset":first.len()}});
        fs::write(sessions.join("rollout-2026-12-20T10-00-00-two.jsonl"), format!("{}\n{}\n{}\n", meta("two", by_offset), said(1, "second"), said(2, &"after the second fork ".repeat(250_000)))).unwrap();
        let by_ordinal = json!({"forked_from_id":"two","history_base":{"thread_id":"two","end_ordinal_exclusive":2}});
        let three = sessions.join("rollout-2026-12-20T11-00-00-three.jsonl");
        fs::write(&three, format!("{}\n{}\n", meta("three", by_ordinal), said(1, "third"))).unwrap();
        assert_eq!(texts(&three), ["first", "second", "third"]);

        let subagent = sessions.join("rollout-2026-12-20T12-00-00-sub.jsonl");
        fs::write(&subagent, format!("{}\n{}\n", meta("sub", json!({"forked_from_id":"two"})), said(1, "its own"))).unwrap();
        assert_eq!(texts(&subagent), ["its own"]);
        // A base that is gone, or that points back, leaves what there is.
        let looped = sessions.join("rollout-2026-12-20T13-00-00-loop.jsonl");
        fs::write(&looped, format!("{}\n{}\n", meta("loop", json!({"history_base":{"thread_id":"loop"}})), said(1, "once"))).unwrap();
        assert!(!texts(&looped).is_empty());
        let orphan = sessions.join("rollout-2026-12-20T14-00-00-orphan.jsonl");
        fs::write(&orphan, format!("{}\n{}\n", meta("orphan", json!({"history_base":{"thread_id":"gone"}})), said(1, "still here"))).unwrap();
        assert_eq!(texts(&orphan), ["still here"]);
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn status_reads_the_worktrees_newest_session() {
        let home = std::env::temp_dir().join(format!("cascade-codex-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        let day = home.join(".codex/sessions/2026/09/19");
        fs::create_dir_all(&day).unwrap();
        let meta = |cwd: &str| json!({"type":"session_meta","payload":{"cwd":cwd}}).to_string();
        let lines = [
            meta("/tmp/work"),
            json!({"type":"turn_context","payload":{"model":"gpt-5.5","effort":"low"}}).to_string(),
            json!({"type":"event_msg","payload":{"type":"token_count","info":null}}).to_string(),
            json!({"type":"turn_context","payload":{"model":"gpt-6-astra","effort":"high"}}).to_string(),
            json!({"type":"event_msg","payload":{"type":"token_count","info":{
                "last_token_usage":{"total_tokens":20_839},"model_context_window":258_400}}}).to_string(),
        ];
        fs::write(day.join("rollout-a.jsonl"), lines.join("\n")).unwrap();
        fs::write(day.join("rollout-b.jsonl"), meta("/tmp/elsewhere")).unwrap();

        let found = Codex::status(&home, "/tmp/work", "").unwrap();
        assert_eq!(found["model"], "gpt-6-astra");
        assert_eq!(found["effort"], "high");
        assert_eq!(found["tokens"], 20_839);
        assert_eq!(found["window"], 258_400);
        assert!(Codex::status(&home, "/tmp/nowhere", "").is_none());
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn catalog_lists_only_visible_models() {
        let catalog = json!({"models":[
            {"slug":"gpt-5.5","display_name":"GPT-5.5","visibility":"list","default_reasoning_level":"medium",
             "supported_reasoning_levels":[{"effort":"low"},{"effort":"xhigh"}]},
            {"slug":"hidden","display_name":"Hidden","visibility":"hide","supported_reasoning_levels":[]}]});
        let found = models(&catalog);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0]["alias"], "gpt-5.5");
        assert_eq!(found[0]["efforts"][1], json!({"id":"xhigh","name":"Extra"}));
        assert_eq!(effort_name("low"), "Low");
        assert_eq!(effort_name(""), "");
        assert_eq!(effort_name("élevé"), "Élevé");
    }
}
