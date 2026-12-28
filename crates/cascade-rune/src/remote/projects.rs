//! Same project form on either Mac. Only a paired project uses commands
//! instead of the local repository API. Never run a peer path through a
//! local file chooser, metadata lookup, shell command or preferences.
use super::*;
pub(super) mod host;

fn expand(path: &str, home: &str) -> String {
    if !home.is_empty() && (path == "~" || path.starts_with("~/")) {
        format!("{}{}", home.trim_end_matches('/'), &path[1..])
    } else {
        path.to_owned()
    }
}
pub(crate) fn valid_path(path: &str) -> bool {
    path.starts_with('/')
        && !path.chars().any(char::is_control)
        && !path.split('/').any(|segment| matches!(segment, "." | ".."))
}
pub(super) fn fields(draft: &Value) -> Result<Value, String> {
    // Same allowlist at both ends, including for clients using an older
    // protocol. No IDE template, setup script or worktree copy list.
    let mut result = serde_json::Map::new();
    for k in ["name", "icon", "workspace", "repo", "jiraProjectKey", "ide"] {
        if let Some(s) = draft[k].as_str() {
            result.insert(k.into(), json!(s));
        }
    }
    for k in [
        "createFolder",
        "initGit",
        "forwardWebhooks",
        "issuesEnabled",
        "boardEnabled",
    ] {
        if let Some(b) = draft[k].as_bool() {
            result.insert(k.into(), json!(b));
        }
    }
    let mut data = Value::Object(result);
    if !valid_path(field(&data, "workspace")) || field(&data, "name").trim().is_empty() {
        return Err("Choose a project name and an absolute folder on the other Mac.".into());
    }
    let ide = field(&data, "ide");
    if ide == "custom" || !git_client::EDITORS.iter().any(|(id, _)| *id == ide) {
        data["ide"] = json!("")
    }
    Ok(data)
}

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Offer,
    Browse,
    Enter(String),
    Up,
    Home,
    Select(String),
    Choose,
    Cancel,
    Detect(bool),
    Save,
}
enum Pending {
    Offer,
    Browse(bool),
    Detect(String, Option<Value>),
    Save,
}
#[derive(Default)]
pub struct ProjectForm {
    home: String,
    pub browsing: bool,
    pub directory: Option<Directory>,
    pub selected: Option<String>,
    pending: Option<Pending>,
}
#[derive(serde::Deserialize)]
pub struct Directory {
    pub path: String,
    pub parent: Option<String>,
    pub home: String,
    pub folders: Vec<String>,
}
impl Directory {
    fn child(&self, name: &str) -> Option<String> {
        (self.folders.iter().any(|s| s == name)
            && !name.is_empty()
            && !name.contains('/')
            && name != "."
            && name != "..")
            .then(|| format!("{}/{}", self.path.trim_end_matches('/'), name))
    }
}
impl ProjectForm {
    pub fn expand(&self, path: &str) -> String {
        expand(path.trim(), &self.home)
    }
    pub fn chosen(&self) -> Option<String> {
        let dir = self.directory.as_ref()?;
        match &self.selected {
            Some(name) => dir.child(name),
            None => Some(dir.path.clone()),
        }
    }
}
impl Form {
    pub fn peer_project(&self) -> Option<&ProjectForm> {
        self.peer.as_ref()?.project.as_deref()
    }
    pub fn project_fields(&self) -> Value {
        json!({
            "name":self.name.text.trim(), "workspace":self.folder(), "repo":if self.create_folder{""}else{self.repo.text.trim()},
            "jiraProjectKey":self.jira.text.trim().to_uppercase(), "boardEnabled":!self.jira.text.trim().is_empty(),
            "ide":self.ide,"icon":self.icon,
            "initGit":!self.create_folder && self.needs_git && self.init_git,"createFolder":self.create_folder
        })
    }
    pub fn apply_detection(&mut self, path: String, save: bool, v: &Value) {
        self.detected_path = path;
        self.needs_git = v["git"] == false;
        if !self.editing || !save || self.repo.text.trim().is_empty() {
            self.repo = TextEdit::new(field(v, "repo"));
        }
        if self.ide.is_empty() {
            self.ide = field(v, "ide").into()
        }
    }
}
impl State {
    pub fn peer_folder(&mut self, cmd: Command, tx: &mut Tx) {
        use Command::*;
        let m = &mut self.model;
        let Some(d) = &m.form.peer else { return };
        if m.form.sheet != Sheet::Project
            || !m.online(&d.peer)
            || d.op != Op::Project
            || m.form.editing
            || (d.wait.is_some() && !matches!(cmd, Cancel))
        {
            return;
        }
        let Some(project) = m.form.peer_project() else {
            return;
        };
        let peer = d.peer.clone();
        let directory = project.directory.as_ref();
        let path = m.form.folder();
        let (pending, body) = match cmd {
            Offer => (Pending::Offer, json!({"op":"folders","args":{}})),
            Browse | Enter(_) | Up | Home => {
                let ask = match cmd {
                    Enter(ref name) => directory.and_then(|d| d.child(name)),
                    Up => directory.and_then(|d| d.parent.clone()),
                    Home => directory.map(|d| d.home.clone()),
                    _ => Some(project.expand(if m.form.create_folder {
                        &m.form.location.text
                    } else {
                        &m.form.path.text
                    })),
                };
                let Some(ask) = ask else { return };
                let initial = matches!(cmd, Browse);
                if !initial && !project.browsing {
                    return;
                }
                let args = if valid_path(&ask) {
                    json!({"path":ask})
                } else {
                    json!({})
                };
                (
                    Pending::Browse(initial && args["path"].is_string()),
                    json!({"op":"folders","args":args}),
                )
            }
            Choose | Cancel | Select(_) => {
                if !project.browsing {
                    return;
                }
                let d = m.form.peer.as_mut().unwrap();
                let browser = d.project.as_mut().unwrap();
                if let Select(name) = cmd {
                    if browser
                        .directory
                        .as_ref()
                        .and_then(|dir| dir.child(&name))
                        .is_some()
                    {
                        browser.selected = Some(name);
                    }
                    return;
                }
                let chosen = if matches!(cmd, Choose) {
                    let Some(path) = browser.chosen() else { return };
                    Some(path)
                } else {
                    None
                };
                d.wait = None;
                browser.pending = None;
                browser.browsing = false;
                browser.directory = None;
                browser.selected = None;
                m.error.clear();
                if let Some(path) = chosen {
                    self.act(Action::Folder(path), tx)
                }
                return;
            }
            Save | Detect(_) => {
                if project.browsing {
                    return;
                }
                let save = matches!(cmd, Save | Detect(true));
                if !valid_path(&path) || (save && !m.form.complete()) {
                    m.error = "Choose a folder and complete the required fields.".into();
                    return;
                }
                let draft = m.form.project_fields();
                if !m.form.create_folder && (m.form.detected_path != path || !save) {
                    let body = json!({"op":"detect","args":{"path":path}});
                    (Pending::Detect(path, save.then_some(draft)), body)
                } else if save {
                    let args = match fields(&draft) {
                        Ok(v) => v,
                        Err(e) => {
                            m.error = e;
                            return;
                        }
                    };
                    (Pending::Save, json!({"op":"create-project","args":args}))
                } else {
                    return;
                }
            }
        };
        let project = m.form.peer.as_mut().unwrap().project.as_mut().unwrap();
        project.browsing = matches!(pending, Pending::Browse(_));
        project.pending = Some(pending);
        self.send_peer_command(peer, body, tx)
    }
    pub(super) fn project_reply(&mut self, result: Result<Value, String>, tx: &mut Tx) {
        let m = &mut self.model;
        if m.form.sheet != Sheet::Project {
            return;
        }
        let Some(d) = m.form.peer.as_mut() else {
            return;
        };
        let peer = d.peer.clone();
        let Some(project) = &mut d.project else {
            return;
        };
        d.wait = None;
        let Some(pending) = project.pending.take() else {
            return;
        };
        let data = match result {
            Ok(v) => v,
            Err(error)
                if matches!(pending, Pending::Browse(true))
                    && error != "Not something a paired Mac may ask" =>
            {
                project.pending = Some(Pending::Browse(false));
                self.send_peer_command(peer, json!({"op":"folders","args":{}}), tx);
                return;
            }
            Err(error) => {
                m.error = if error == "Not something a paired Mac may ask" {
                    "Update Cascade on the paired Mac to create projects there.".into()
                } else {
                    error
                };
                return;
            }
        };
        match pending {
            Pending::Offer | Pending::Browse(_) => {
                let Ok(mut dir) = serde_json::from_value::<Directory>(data) else {
                    m.error = "The paired Mac returned an invalid folder listing.".into();
                    return;
                };
                if !valid_path(&dir.path)
                    || !valid_path(&dir.home)
                    || dir.parent.as_deref().is_some_and(|p| !valid_path(p))
                {
                    m.error = "The paired Mac returned an invalid folder path.".into();
                    return;
                }
                dir.folders.retain(|name| {
                    !name.is_empty()
                        && !name.starts_with('.')
                        && !name.contains('/')
                        && !name.chars().any(char::is_control)
                });
                project.home = dir.home.clone();
                if matches!(pending, Pending::Offer) {
                    if m.form.location.text.is_empty() {
                        m.form.location = TextEdit::new(dir.path);
                    }
                } else {
                    project.directory = Some(dir);
                    project.selected = None;
                    tx.scroll_to_instant("peer-directory", 0., 0.);
                }
            }
            Pending::Detect(path, draft) => {
                if m.form.create_folder || path != m.form.folder() {
                    return;
                }
                if !data["git"].is_boolean() {
                    m.error = "Could not check that repository on the paired Mac.".into();
                    return;
                }
                let save = draft
                    .as_ref()
                    .is_some_and(|d| *d == m.form.project_fields());
                m.form.apply_detection(path, save, &data);
                if m.form.ide == "custom" {
                    m.form.ide.clear()
                }
                if save && m.form.complete() {
                    self.peer_folder(Command::Save, tx)
                }
            }
            Pending::Save => {
                if field(&data, "id").is_empty() {
                    m.error = "Check the other Mac’s projects before trying again.".into();
                } else {
                    self.act(Action::Show(Sheet::Closed), tx);
                }
                self.peer_part(&peer, Part::Projects);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Command::*;
    fn setup() -> (State, Tx, mpsc::Receiver<api::Request>) {
        let mut s = State::new();
        preview::paired(&mut s);
        let (client, requests) = api::test_client();
        s.api = Some(client);
        let mut tx = Tx::default();
        s.act(
            Action::Peer("mac".into(), String::new(), Op::Project),
            &mut tx,
        );
        let req = requests.try_recv().unwrap();
        assert_eq!(req.path, "/api/remote/peers/mac/session-command");
        assert_eq!(req.body, json!({"op":"folders","args":{}}));
        s.event(json!({"type":"remote","peer":"mac","relayed":{"type":"session-command-done","key":"q","ok":true,"data":{
            "home":"/Users/Remote","path":"/Work","parent":"/","folders":["app","unrelated"]
        }}}),&mut tx);
        s.reply(req.target, Ok(json!({"key":"q"})), &mut tx);
        assert_eq!(s.model.form.location.text, "/Work");
        assert!(requests.try_recv().is_err());
        (s, tx, requests)
    }
    #[test]
    fn peer_folder_choice_checks_the_selected_mac_and_requires_consent_to_initialize_git() {
        let (mut s, mut tx, requests) = setup();
        s.model.form.path = TextEdit::new("~/apps");
        s.act(Action::PeerFolder(Browse), &mut tx);
        let req = requests.try_recv().unwrap();
        assert_eq!(
            req.body,
            json!({"op":"folders","args":{"path":"/Users/Remote/apps"}})
        );
        s.reply(req.target, Ok(json!({"done":true,"data":{
            "path":"/Users/Remote/apps","home":"/Users/Remote","parent":"/Users/Remote","folders":["alpha","bad/path",".secret"]
        }})),&mut tx);
        assert_eq!(
            s.model
                .form
                .peer_project()
                .unwrap()
                .directory
                .as_ref()
                .unwrap()
                .folders,
            ["alpha"]
        );
        s.act(Action::PeerFolder(Select("alpha".into())), &mut tx);
        s.act(Action::PeerFolder(Choose), &mut tx);
        assert_eq!(s.model.form.name.text, "alpha");
        let req = requests.try_recv().unwrap();
        assert_eq!(req.path, "/api/remote/peers/mac/session-command");
        assert_eq!(
            req.body,
            json!({"op":"detect","args":{"path":"/Users/Remote/apps/alpha"}})
        );
        s.reply(
            req.target,
            Ok(json!({"done":true,"data":{"repo":"","git":false,"ide":"zed"}})),
            &mut tx,
        );
        s.act(Action::Submit, &mut tx);
        assert!(requests.try_recv().is_err());
        s.act(Action::GitInit, &mut tx);
        s.model.form.command = TextEdit::new("local-only");
        s.act(Action::Submit, &mut tx);
        let req = requests.try_recv().unwrap();
        assert_eq!(req.path, "/api/remote/peers/mac/session-command");
        assert_eq!(req.body["op"], "create-project");
        let args = &req.body["args"];
        assert_eq!(args["workspace"], "/Users/Remote/apps/alpha");
        assert_eq!(args["initGit"], true);
        assert!(args.get("ideCmd").is_none());
        s.reply(
            req.target,
            Ok(json!({"done":true,"data":{"id":"new"}})),
            &mut tx,
        );
        assert_eq!(s.model.form.sheet, Sheet::Closed);
        assert_eq!(
            requests.try_recv().unwrap().path,
            "/api/remote/peers/mac/projects"
        );
        assert!(requests.try_recv().is_err());
    }
    #[test]
    fn peer_detection_cannot_create_a_changed_project_or_affect_a_new_sheet() {
        let (mut s, mut tx, requests) = setup();
        s.model.form.path = TextEdit::new("~/apps");
        s.model.form.name = TextEdit::new("Original");
        s.act(Action::Submit, &mut tx);
        let req = requests.try_recv().unwrap();
        assert_eq!(req.body["op"], "detect");
        s.model.form.name = TextEdit::new("Changed");
        s.reply(
            req.target,
            Ok(json!({"done":true,"data":{"git":true}})),
            &mut tx,
        );
        assert!(requests.try_recv().is_err());
        s.act(Action::PeerFolder(Browse), &mut tx);
        let req = requests.try_recv().unwrap();
        s.act(Action::PeerFolder(Cancel), &mut tx);
        s.act(Action::Show(Sheet::Closed), &mut tx);
        s.act(Action::Show(Sheet::Project), &mut tx);
        s.reply(
            req.target,
            Ok(json!({"done":true,"data":{"home":"/Other","path":"/Other/work","folders":[]}})),
            &mut tx,
        );
        assert!(s.model.form.peer.is_none() && s.model.form.path.text.is_empty());
        assert!(requests.try_recv().is_err());
    }
    #[test]
    fn peer_host_accepts_project_metadata_only() {
        let mut s = State::new();
        let (api, requests) = api::test_client();
        s.api = Some(api);
        let event = json!({"key":"add","op":"create-project","args":{"name":"Map","workspace":"/repo/map",
            "ide":"custom","ideCmd":"discard","worktreeSetup":"discard","worktreeInclude":"discard","id":"existing",
            "forwardWebhooks":false,"allowed":true}});
        s.incoming(event.clone());
        assert_eq!(requests.try_recv().unwrap().body["ok"], false);
        s.model.settings.remote = json!({"enabled":true});
        s.incoming(event);
        let req = requests.try_recv().unwrap();
        assert_eq!(req.path, "/api/projects");
        assert_eq!(
            req.body,
            json!({"name":"Map","workspace":"/repo/map","ide":"","forwardWebhooks":false})
        );
        s.incoming(json!({"key":"detect","op":"detect","args":{"path":"relative"}}));
        assert_eq!(requests.try_recv().unwrap().body["ok"], false);
    }
}
