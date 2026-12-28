//! Local desktop app launcher. Match WorkspaceLaunchCommand's argument grammar.
//! Never send a user's command template to the backend or through a shell.
use super::*;
use std::{
    path::Path,
    process::{Command, Stdio},
};

pub const EDITORS: &[(&str, &str)] = &[
    ("", "None"),
    ("vscode", "VS Code"),
    ("zed", "Zed"),
    ("xcode", "Xcode"),
    ("intellij", "IntelliJ IDEA"),
    ("webstorm", "WebStorm"),
    ("android", "Android Studio"),
    ("custom", "Custom"),
];

pub fn editor_label(id: &str) -> Option<String> {
    match id {
        "" => None,
        "custom" => Some(tr("Open in IDE").into()),
        _ => EDITORS
            .iter()
            .find(|(key, _)| *key == id)
            .map(|(_, name)| trf("Open in %@", &[name])),
    }
}
pub const CHOICES: &[(&str, &str)] = &[
    ("none", "None"),
    #[cfg(target_os = "macos")]
    ("fork", "Fork"),
    #[cfg(target_os = "macos")]
    ("tower", "Tower"),
    #[cfg(target_os = "macos")]
    ("sourcetree", "Sourcetree"),
    #[cfg(target_os = "macos")]
    ("github", "GitHub Desktop"),
    ("custom", "Custom…"),
];
pub fn name(id: &str) -> Option<&'static str> {
    CHOICES.iter().find(|c| c.0 == id).map(|c| c.1)
}
pub fn label(id: &str) -> Option<String> {
    match id {
        "" | "none" => None,
        "custom" => Some(tr("Open in Git client").into()),
        _ => name(id).map(|app| trf("Open in %@", &[&app])),
    }
}
pub fn tokenize(template: &str) -> Result<Vec<String>, &'static str> {
    if template.len() > 16384 || template.contains('\0') {
        return Err("The command is too long or contains a null character.");
    }
    let mut quote = None;
    let mut tokens = vec![];
    let mut token = String::new();
    let mut started = false;
    for c in template.chars() {
        if let Some(q) = quote {
            if c == q { quote = None } else { token.push(c) }
        } else if matches!(c, '"' | '\'') {
            started = true;
            quote = Some(c)
        } else if c.is_whitespace() {
            if started || !token.is_empty() {
                tokens.push(std::mem::take(&mut token));
                started = false;
            }
        } else {
            token.push(c)
        }
    }
    if quote.is_some() {
        return Err("Close the quote in the command template.");
    }
    if started || !token.is_empty() {
        tokens.push(token)
    }
    if tokens.len() > 256 || tokens.first().is_none_or(String::is_empty) {
        return Err("Enter an executable and up to 256 arguments in Settings → General.");
    }
    Ok(tokens)
}
fn arguments(id: &str, template: &str, path: &str) -> Result<Vec<String>, &'static str> {
    if !Path::new(path).is_absolute() || path.contains('\0') {
        return Err("Choose a local checkout.");
    }
    if id == "custom" {
        return Ok(tokenize(template)?
            .into_iter()
            .map(|s| s.replace("{path}", path))
            .collect());
    }
    #[cfg(target_os = "macos")]
    if let Some(app) = name(id).filter(|_| id != "none").or_else(|| match id {
        "vscode" => Some("Visual Studio Code"),
        "" => None,
        _ => EDITORS
            .iter()
            .find(|(key, _)| *key == id)
            .map(|(_, title)| *title),
    }) {
        return Ok(vec![
            "/usr/bin/open".into(),
            "-a".into(),
            app.into(),
            path.into(),
        ]);
    }
    Err("Choose a Git client in Settings → General.")
}

#[cfg(test)]
fn launch(id: &str, template: &str, path: &str) -> Result<(), String> {
    launch_at(id, template, path, path)
}
fn launch_at(id: &str, template: &str, path: &str, root: &str) -> Result<(), String> {
    let args = arguments(id, template, path)?;
    let mut command = Command::new(&args[0]);
    command
        .args(&args[1..])
        .current_dir(root)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.process_group(0);
        let mut dirs: Vec<_> = std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
            .filter(|p| p.is_absolute())
            .collect();
        dirs.extend(["/usr/bin", "/bin", "/opt/homebrew/bin", "/usr/local/bin"].map(Into::into));
        if let Some(home) = std::env::home_dir() {
            dirs.extend([home.join(".local/bin"), home.join(".bun/bin")]);
        }
        command.env(
            "PATH",
            std::env::join_paths(dirs).map_err(|e| e.to_string())?,
        );
    }
    let mut child = command
        .spawn()
        .map_err(|e| trf("Could not launch %@. %@", &[&args[0], &e]))?;
    let status = child.wait().map_err(|e| e.to_string())?;
    if id != "custom" && !status.success() {
        return Err(trf("Could not open %@. Check that it is installed.", &[&args[2]]));
    }
    Ok(())
}

impl State {
    pub fn open_editor(&mut self, path: String) {
        let Some(p) = self.model.task_project() else {
            return;
        };
        if editor_label(&p.ide).is_none() {
            return;
        }
        self.open_tool(
            p.ide.clone(),
            p.ide_cmd.clone(),
            path,
            self.model.folder().to_owned(),
        );
    }
    pub fn open_git_client(&mut self, path: String) {
        self.open_tool(
            self.model.prefs.git_client.clone(),
            self.model.prefs.git_command.clone(),
            path.clone(),
            path,
        )
    }
    fn open_tool(&self, id: String, template: String, path: String, root: String) {
        if self.preview {
            return;
        }
        let Some(wake) = self.wake.get().cloned() else {
            return;
        };
        let send = self.send.clone();
        std::thread::spawn(move || {
            if let Err(error) = launch_at(&id, &template, &path, &root) {
                let _ = send.send(Interaction::LaunchError(error));
                wake()
            }
        });
    }
}

#[test]
fn checkout_is_one_literal_argument() {
    let path = "/tmp/a b/'$(whoami)'";
    assert_eq!(
        arguments("custom", r#""my app" -C {path} '' a\b | $HOME"#, path).unwrap(),
        ["my app", "-C", path, "", r"a\b", "|", "$HOME"]
    );
    assert!(tokenize("app 'open").is_err());
    assert!(tokenize("''").is_err());
    assert!(tokenize(&"arg ".repeat(257)).is_err());
    assert!(arguments("custom", "app", "relative").is_err());
    #[cfg(target_os = "macos")]
    assert_eq!(
        arguments("github", "", path).unwrap(),
        ["/usr/bin/open", "-a", "GitHub Desktop", path]
    );
}

#[cfg(unix)]
#[test]
fn launch_custom_with_a_literal_checkout() {
    let tmp = tempfile::tempdir().unwrap();
    let folder = tmp.path().join("data 'quoted' $HOME");
    std::fs::create_dir(&folder).unwrap();
    launch(
        "custom",
        "/bin/ln -s {path} proof",
        folder.to_str().unwrap(),
    )
    .unwrap();
    assert_eq!(std::fs::read_link(folder.join("proof")).unwrap(), folder);
}
