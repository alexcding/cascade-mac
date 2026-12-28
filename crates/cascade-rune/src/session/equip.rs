//! What a session's agent is given for one launch, as the Mac app gives it:
//! Cascade's own tools, and a status line. No configuration file is written.
use super::*;
use std::path::{Path, PathBuf};

pub(super) const PLAIN: &str = r#"exec "$@""#;
// The shell fills in the port file and run id, which only the terminal knows.
const CLAUDE: &str = r#"proxy=$1; cli=$2; shift 2; exec "$cli" --mcp-config="{\"mcpServers\":{\"cascade\":{\"type\":\"stdio\",\"command\":\"/bin/sh\",\"args\":[\"$proxy\",\"$CASCADE_PORT_FILE\",\"$CASCADE_RUN_ID\"]}}}" "$@""#;
const CODEX: &str = r#"proxy=$1; cli=$2; shift 2; exec "$cli" -c 'mcp_servers.cascade.command="/bin/sh"' -c "mcp_servers.cascade.args=[\"$proxy\",\"$CASCADE_PORT_FILE\",\"$CASCADE_RUN_ID\"]" "$@""#;
const FOOTER: &str = r#"tui.status_line=["model-with-reasoning","context-used","git-branch"]"#;

fn script(name: &str) -> Option<PathBuf> {
    let folder = match name {
        "cascade-mcp-proxy.sh" => "AgentGateway",
        _ => "AgentStatusLine",
    };
    let bundled = std::env::current_exe()
        .ok()
        .and_then(|bin| Some(bin.parent()?.parent()?.to_owned()))
        .filter(|p| p.ends_with("Contents"))
        .map(|p| p.join("Resources").join(folder).join(name));
    bundled
        .unwrap_or_else(|| {
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../macos/Resources")
                .join(folder)
                .join(name)
        })
        .canonicalize()
        .ok()
}
/// Adds them to a command `launch_terminal` made. A plain shell is left alone.
pub(super) fn equip(cmd: &mut CommandBuilder, task: &str) {
    let config = || {
        let home = std::env::var_os("CODEX_HOME")
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .or_else(|| Some(std::env::home_dir()?.join(".codex")))?;
        std::fs::read_to_string(home.join("config.toml")).ok()
    };
    equip_with(
        cmd,
        task,
        script("cascade-mcp-proxy.sh").as_deref(),
        script("cascade-statusline.sh").as_deref(),
        config,
    )
}
pub(super) fn equip_with(
    cmd: &mut CommandBuilder,
    task: &str,
    proxy: Option<&Path>,
    line: Option<&Path>,
    config: impl Fn() -> Option<String>,
) {
    let argv = cmd.get_argv_mut();
    let Some(at) = argv
        .windows(2)
        .position(|w| w[0] == PLAIN && w[1] == "cascade")
    else {
        return;
    };
    let Some(agent) = argv.get(at + 2).and_then(|c| Agent::for_cli(c.to_str()?)) else {
        return;
    };
    let extra: Vec<String> = match (agent, line.and_then(Path::to_str)) {
        (Agent::Claude, Some(line)) => {
            let quote = |s: &str| format!("'{}'", s.replace('\'', "'\"'\"'"));
            let command = format!("/bin/sh {} {}", quote(line), quote(task));
            let settings =
                json!({"statusLine":{"type":"command","command":command,"refreshInterval":2}});
            vec!["--settings".into(), settings.to_string()]
        }
        (Agent::Codex, Some(_)) if !chooses_footer(&config().unwrap_or_default()) => {
            vec!["-c".into(), FOOTER.into()]
        }
        _ => vec![],
    };
    argv.splice(at + 3..at + 3, extra.into_iter().map(Into::into));
    if let Some(proxy) = proxy.and_then(Path::to_str) {
        argv[at] = if agent == Agent::Claude { CLAUDE } else { CODEX }.into();
        let proxy = proxy.replace('\\', "\\\\").replace('"', "\\\"");
        argv.insert(at + 2, proxy.into());
    }
}

/// Whether a `config.toml` sets `tui.status_line`: a footer the person chose is
/// kept. Read line by line, as the Mac app reads it.
fn chooses_footer(toml: &str) -> bool {
    let clean = |s: &str| s.replace([' ', '"'], "");
    let mut table = String::new();
    let mut paths: Vec<(String, &str)> = vec![];
    let mut open = 0;
    for line in toml.lines().map(str::trim) {
        if open > 0 {
            open += depth(line);
            continue;
        }
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            let header = line.split('#').next().unwrap_or_default().trim();
            table = if header.starts_with("[[") {
                "[[]]".into()
            } else {
                clean(header.trim_matches(['[', ']', ' ']))
            };
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        open = depth(value);
        let key = clean(key);
        paths.push((
            if table.is_empty() { key } else { format!("{table}.{key}") },
            value,
        ));
    }
    let profile = paths
        .iter()
        .find(|p| p.0 == "profile")
        .and_then(|p| p.1.split('#').next())
        .map(|v| format!("profiles.{}.", v.trim_matches([' ', '"', '\''])));
    let sets = |prefix: &str| {
        paths.iter().any(|(path, value)| {
            path.strip_prefix(prefix).is_some_and(|p| {
                p == "tui.status_line" || p == "tui" && value.contains("status_line")
            })
        })
    };
    sets("") || profile.is_some_and(|p| sets(&p))
}
/// How many more brackets a line opens than it closes, outside strings and comments.
fn depth(line: &str) -> i32 {
    let (mut count, mut quote, mut escaped) = (0, None, false);
    for c in line.chars() {
        if let Some(q) = quote {
            if escaped {
                escaped = false
            } else if c == '\\' && q == '"' {
                escaped = true
            } else if c == q {
                quote = None
            }
            continue;
        }
        match c {
            '"' | '\'' => quote = Some(c),
            '[' | '{' => count += 1,
            ']' | '}' => count -= 1,
            '#' => return count,
            _ => {}
        }
    }
    count
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// Runs the shell line for real, with a stand-in for the agent that records its arguments.
    fn run(cli: &str, config: &str) -> Vec<String> {
        let dir = tempfile::tempdir().unwrap();
        let stub = dir.path().join(cli);
        std::fs::write(&stub, "#!/bin/sh\nprintf '%s\\0' \"$@\"\n").unwrap();
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
        let mut cmd = CommandBuilder::new("/bin/sh");
        cmd.args(["-c", PLAIN, "cascade", cli, "--", "hi $(id) \"there\""]);
        equip_with(
            &mut cmd,
            "task-1",
            Some(Path::new("/My \"App\"/proxy.sh")),
            Some(Path::new("/it's here/line.sh")),
            || Some(config.into()),
        );
        let argv = cmd.get_argv();
        let out = std::process::Command::new(&argv[0])
            .args(&argv[1..])
            .env("PATH", format!("{}:/usr/bin:/bin", dir.path().display()))
            .env("CASCADE_PORT_FILE", "/Data Folder/.server-port")
            .env("CASCADE_RUN_ID", "run-7")
            .output()
            .unwrap();
        assert!(out.status.success(), "{out:?}");
        String::from_utf8(out.stdout)
            .unwrap()
            .split_terminator('\0')
            .map(Into::into)
            .collect()
    }
    #[test]
    fn claude_gets_the_gateway_and_a_status_line_before_its_prompt() {
        let args = run("claude", "");
        let config: Value =
            serde_json::from_str(args[0].strip_prefix("--mcp-config=").unwrap()).unwrap();
        assert_eq!(
            config["mcpServers"]["cascade"]["args"],
            json!(["/My \"App\"/proxy.sh", "/Data Folder/.server-port", "run-7"])
        );
        assert_eq!(args[1], "--settings");
        let settings: Value = serde_json::from_str(&args[2]).unwrap();
        assert_eq!(
            settings["statusLine"]["command"],
            r#"/bin/sh '/it'"'"'s here/line.sh' 'task-1'"#
        );
        assert_eq!(args[3..], ["--", "hi $(id) \"there\""]);
    }
    #[test]
    fn codex_gets_the_gateway_and_keeps_a_footer_the_person_chose() {
        let args = run("codex", "model = \"x\"\n");
        assert_eq!(args[1], "mcp_servers.cascade.command=\"/bin/sh\"");
        assert_eq!(
            args[3],
            r#"mcp_servers.cascade.args=["/My \"App\"/proxy.sh","/Data Folder/.server-port","run-7"]"#
        );
        assert_eq!(args[4..], ["-c", FOOTER, "--", "hi $(id) \"there\""]);
        assert_eq!(run("codex", "[tui]\nstatus_line = []\n")[4], "--");
    }
    #[test]
    fn a_footer_is_found_however_it_is_written() {
        for yes in [
            "tui.status_line = [\"a\"]",
            "[ tui ] # mine\n\"status_line\" = [\n\"a\",\n]",
            "tui = { status_line = [] }",
            "profile = 'work' # now\n[profiles.work.tui]\nstatus_line = []",
        ] {
            assert!(chooses_footer(yes), "{yes}");
        }
        for no in [
            "",
            "# tui.status_line = []",
            "[tui]\ntheme = \"x\"",
            "x = [\n\"[tui]\",\n]\nstatus_line = 1",
            "[profiles.other.tui]\nstatus_line = []",
        ] {
            assert!(!chooses_footer(no), "{no}");
        }
    }
    #[test]
    fn a_plain_shell_is_left_alone() {
        let mut cmd = launch("/work", None, "");
        let before = cmd.get_argv().clone();
        equip(&mut cmd, "x");
        assert_eq!(cmd.get_argv(), &before);
        assert!(script("cascade-mcp-proxy.sh").is_some());
        assert!(script("cascade-statusline.sh").is_some());
    }
}
