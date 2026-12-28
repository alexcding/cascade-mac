//! Product commands. Metadata always comes from the backend. A build owns
//! one process group and a bounded tail of its output, independent of the PTY.
use super::*;
use rune::machine::Attempt;
use std::{
    io::Read as _,
    path::Path,
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
};
#[derive(Debug, Clone, PartialEq)]
pub enum Control {
    Open,
    Scheme(String),
    Destination(String),
    Start(bool),
    Stop,
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Step {
    Schemes,
    Destinations,
    Settings,
    Boot,
}
enum Stage {
    Boot,
    Install(Command),
    Launch(Command),
}
#[derive(Default)]
pub struct Product {
    pub root: String,
    rel: String,
    target: String,
    pub schemes: Vec<String>,
    pub destinations: Vec<Value>,
    pub scheme: String,
    pub destination: String,
    pub pending: Option<(Attempt, Step)>,
    pub status: String,
    child: Option<Child>,
    stages: std::collections::VecDeque<Stage>,
    booted: Option<Value>,
    tail: Arc<Mutex<String>>,
    stopping: bool,
    check_after: f64,
}
impl Product {
    pub fn active(&self) -> bool {
        self.child.is_some() || matches!(self.pending, Some((_, Step::Settings | Step::Boot)))
    }
    pub fn tail(&self) -> String {
        self.tail.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
    fn kind(&self) -> &str {
        self.destinations
            .iter()
            .find(|d| d["udid"] == self.destination)
            .map(|d| field(d, "kind"))
            .unwrap_or_default()
    }
    pub fn runnable(&self) -> bool {
        self.destinations
            .iter()
            .find(|d| d["udid"] == self.destination)
            .is_some_and(|d| match field(d, "kind") {
                "mac" | "device" => true,
                "simulator" => matches!(field(d, "platform"), "" | "iOS Simulator"),
                _ => false,
            })
    }
    // The scheme is authoritative for arguments and environment. Keep every
    // value a separate OS string, including leading dashes and embedded spaces.
    fn plan(&self, v: &Value) -> Result<std::collections::VecDeque<Stage>, String> {
        let app = Path::new(field(v, "appPath"));
        let bundle = field(v, "bundleId");
        let platform = field(v, "platform");
        let dest = self.destination.as_str();
        if self.scheme.is_empty()
            || dest.is_empty()
            || dest.starts_with('-')
            || v["target"] != self.target
            || !app.is_absolute()
            || app.extension().is_none_or(|s| s != "app")
            || bundle.is_empty()
            || bundle.starts_with('-')
            || v.get("configuration").is_some_and(|c| c != "Debug")
        {
            return Err(
                "Select a scheme that builds a runnable application for this destination.".into(),
            );
        }
        let args = list(&v["launchArguments"]);
        let mut stages = std::collections::VecDeque::new();
        let (mut launch, prefix) = match (self.kind(), platform) {
            ("mac", "macosx") => {
                let exe = Path::new(field(v, "executablePath"));
                if !exe.starts_with(app)
                    || exe == app
                    || exe
                        .components()
                        .any(|c| c == std::path::Component::ParentDir)
                {
                    return Err("The scheme has no runnable Mac executable.".into());
                }
                // A copy already running would keep the new build from taking its place.
                // The pattern is escaped and held to the start of the command line, so an
                // editor or debugger opened on the executable is left alone.
                let mut pattern = String::from("^");
                for c in exe.to_str().ok_or("Invalid executable path.")?.chars() {
                    if !c.is_alphanumeric() && !matches!(c, '/' | ' ' | '-' | '_') {
                        pattern.push('\\')
                    }
                    pattern.push(c)
                }
                pattern.push_str("( |$)");
                let mut end = Command::new("/bin/sh");
                end.args(["-c", r#"/usr/bin/pkill -f -- "$1"; exit 0"#, "end", &pattern]);
                stages.push_back(Stage::Install(end));
                (Command::new(exe), "")
            }
            ("simulator", "iphonesimulator") => {
                // Ask Cascade's device manager to enforce the shared boot limit.
                stages.push_back(Stage::Boot);
                let mut install = Command::new("/usr/bin/xcrun");
                install.args(["simctl", "install", dest]).arg(app);
                stages.push_back(Stage::Install(install));
                let mut cmd = Command::new("/usr/bin/xcrun");
                cmd.args([
                    "simctl",
                    "launch",
                    "--console-pty",
                    "--terminate-running-process",
                    dest,
                    bundle,
                ]);
                (cmd, "SIMCTL_CHILD_")
            }
            ("device", "iphoneos" | "appletvos" | "xros" | "watchos") => {
                let mut install = Command::new("/usr/bin/xcrun");
                install
                    .args(["devicectl", "device", "install", "app", "--device", dest])
                    .arg(app);
                stages.push_back(Stage::Install(install));
                let mut cmd = Command::new("/usr/bin/xcrun");
                cmd.args([
                    "devicectl",
                    "device",
                    "process",
                    "launch",
                    "--console",
                    "--terminate-existing",
                    "--device",
                    dest,
                ]);
                if !args.is_empty() {
                    cmd.arg("--");
                }
                cmd.arg(bundle);
                (cmd, "DEVICECTL_CHILD_")
            }
            _ => return Err("This product cannot run on the selected destination.".into()),
        };
        launch.current_dir(&self.root);
        launch.args(args.iter().filter_map(Value::as_str));
        if let Some(env) = v["launchEnvironment"].as_object() {
            for (key, value) in env {
                if !key.is_empty()
                    && !key.starts_with("DYLD_")
                    && key.bytes().enumerate().all(|(i, b)| {
                        b == b'_' || b.is_ascii_alphabetic() || i != 0 && b.is_ascii_digit()
                    })
                    && let Some(s) = value.as_str()
                {
                    launch.env(format!("{prefix}{key}"), s);
                }
            }
        }
        stages.push_back(Stage::Launch(launch));
        Ok(stages)
    }
    fn command(&self) -> Command {
        let mut c = Command::new("/usr/bin/xcodebuild");
        let target = Path::new(&self.target);
        c.current_dir(&self.root);
        if self.target.ends_with(".xcworkspace") {
            c.arg("-workspace").arg(target);
        } else if self.target.ends_with(".xcodeproj") {
            c.arg("-project").arg(target);
        } else if self.target.ends_with("Package.swift") {
            c.current_dir(target.parent().unwrap_or(Path::new(&self.root)));
        } else {
            c.current_dir(target);
        }
        c.args([
            "-scheme",
            &self.scheme,
            "-configuration",
            "Debug",
            "-destination",
            &format!("id={}", self.destination),
            "-hideShellScriptEnvironment",
            "build",
        ]);
        c
    }
    fn start(&mut self, mut cmd: Command, building: bool) -> std::io::Result<()> {
        use std::io::pipe;
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            cmd.process_group(0);
        }
        for (k, _) in std::env::vars_os().filter(|(k, _)| k.to_string_lossy().starts_with("DYLD_"))
        {
            cmd.env_remove(k);
        }
        let (mut reader, writer) = pipe()?;
        let child = cmd
            .stdin(Stdio::null())
            .stdout(writer.try_clone()?)
            .stderr(writer)
            .spawn()?;
        self.child = Some(child);
        self.check_after = 0.;
        self.stopping = false;
        self.status = if building { "Building…" } else { "Running" }.into();
        if building {
            self.tail = Default::default();
        }
        let tail = self.tail.clone();
        std::thread::spawn(move || {
            let mut buf = [0u8; 4096];
            while let Ok(n) = reader.read(&mut buf) {
                if n == 0 {
                    break;
                }
                let mut t = tail.lock().unwrap_or_else(|e| e.into_inner());
                t.push_str(&String::from_utf8_lossy(&buf[..n]));
                let mut cut = t.len().saturating_sub(8192);
                while !t.is_char_boundary(cut) {
                    cut += 1
                }
                t.drain(..cut);
            }
        });
        Ok(())
    }
    fn stop(&mut self) {
        self.stages.clear();
        self.booted = None;
        self.pending = None;
        self.status = "Stopped".into();
        if let Some(c) = self.child.as_mut() {
            if self.stopping {
                return;
            }
            self.stopping = true;
            #[cfg(unix)]
            if Command::new("/bin/kill")
                .args(["-TERM", "--", &format!("-{}", c.id())])
                .status()
                .is_ok_and(|s| s.success())
            {
                return;
            }
            let _ = c.kill();
        }
    }
    fn build(&mut self, settings: Option<Value>) -> Result<(), String> {
        self.stages.clear();
        self.booted = None;
        if let Some(v) = settings {
            self.stages = self.plan(&v)?;
        }
        self.start(self.command(), true).map_err(|e| {
            self.stages.clear();
            e.to_string()
        })
    }
}
impl Drop for Product {
    fn drop(&mut self) {
        if self.child.is_some() {
            self.stop();
            if let Some(mut c) = self.child.take() {
                std::thread::spawn(move || {
                    let _ = c.wait();
                });
            }
        }
    }
}
impl State {
    fn advance_product(&mut self, tx: &mut Tx) {
        let p = &mut self.product;
        let stage = p.stages.pop_front();
        let presenting = matches!(stage, Some(Stage::Launch(_)));
        let cmd = match stage {
            Some(Stage::Boot) => {
                let id = self.model.requests.serial.next();
                p.pending = Some((id, Step::Boot));
                p.status = "Starting simulator…".into();
                let body = json!({"method":"device.boot","params":{"udid":p.destination}});
                self.issue(api::Request {
                    target: Target::Product(id),
                    method: "POST",
                    path: "/api/device/rpc".into(),
                    body,
                });
                return;
            }
            Some(Stage::Install(cmd)) => (cmd, "Installing…"),
            Some(Stage::Launch(cmd)) => (cmd, "Running"),
            None => {
                p.status = "Finished".into();
                return;
            }
        };
        match p.start(cmd.0, false) {
            Ok(()) => {
                p.status = cmd.1.into();
                tx.wake_at(tx.clock() + 0.25);
                if presenting
                    && let Some(device) = p.booted.take()
                    && self.model.form.sheet == Sheet::Product
                    && self.model.folder() == p.root
                {
                    self.act(Action::Show(Sheet::Closed), tx);
                    self.show_simulator(device);
                }
            }
            Err(e) => {
                p.stages.clear();
                p.status = e.to_string()
            }
        }
    }
    pub fn poll_product(&mut self, tx: &mut Tx) -> bool {
        let p = &mut self.product;
        let Some(c) = &mut p.child else { return false };
        if tx.clock() < p.check_after {
            return false;
        }
        p.check_after = tx.clock() + 0.25;
        match c.try_wait() {
            Ok(None) => {
                tx.wake_at(tx.clock() + 0.25);
                return self.model.form.sheet == Sheet::Product;
            }
            Ok(Some(status)) => {
                p.child = None;
                if p.stopping {
                    p.status = "Stopped".into()
                } else if !status.success() {
                    p.status = trf("Failed · %@", &[&status]);
                    p.stages.clear();
                } else {
                    self.advance_product(tx);
                }
            }
            Err(e) => {
                p.stop();
                p.child = None;
                p.status = e.to_string()
            }
        }
        true
    }
    fn product_read(&mut self, step: Step) {
        let p = &mut self.product;
        let id = self.model.requests.serial.next();
        p.pending = Some((id, step));
        p.status = "Loading…".into();
        let endpoint = match step {
            Step::Schemes => "schemes",
            Step::Destinations => "destinations",
            Step::Settings => "build-settings",
            Step::Boot => unreachable!("device boot uses the device manager"),
        };
        let path = api::query(
            &format!("/api/xcode/{endpoint}"),
            &[
                ("path", &p.root),
                ("rel", &p.rel),
                ("scheme", &p.scheme),
                ("sim", &p.destination),
            ],
        );
        self.issue(api::Request {
            method: "GET",
            path,
            target: Target::Product(id),
            body: Value::Null,
        })
    }
    pub fn product_control(&mut self, c: Control, tx: &mut Tx) {
        use Control::*;
        if c == Stop {
            self.product.stop();
            return;
        }
        if c == Open {
            if self.product.active() || self.model.folder().is_empty() {
                if !self.product.root.is_empty() {
                    self.act(Action::Show(Sheet::Product), tx)
                }
                return;
            }
            let root = self.model.folder().to_owned();
            let rel = self
                .model
                .task()
                .and_then(|task| {
                    self.model
                        .library
                        .projects
                        .iter()
                        .find(|p| p.info.id == task.project_id)
                })
                .map(|p| p.info.ide_target.clone())
                .unwrap_or_default();
            self.act(Action::Show(Sheet::Product), tx);
            if self.model.form.sheet != Sheet::Product {
                return;
            }
            if self.product.root == root
                && self.product.rel == rel
                && !self.product.destinations.is_empty()
            {
                return;
            }
            self.product = Product::default();
            self.product.root = root;
            self.product.rel = rel;
            return self.product_read(Step::Schemes);
        }
        let p = &mut self.product;
        if self.model.form.sheet != Sheet::Product || p.active() || self.model.folder() != p.root {
            return;
        }
        match c {
            Scheme(s) if p.schemes.contains(&s) => {
                p.scheme = s;
                p.destinations.clear();
                p.destination.clear();
                self.product_read(Step::Destinations)
            }
            Destination(s) if p.destinations.iter().any(|d| d["udid"] == s) => p.destination = s,
            Start(run) if !p.destination.is_empty() && !self.preview && p.pending.is_none() => {
                if self.model.work.dirty_file().is_some() {
                    p.status = "Save your edits before building.".into();
                    return;
                }
                if run && p.runnable() {
                    self.product_read(Step::Settings)
                } else if !run {
                    if let Err(e) = p.build(None) {
                        p.status = e
                    }
                    tx.wake_at(tx.clock() + 0.25)
                }
            }
            _ => {}
        }
    }
    pub fn product_reply(
        &mut self,
        id: Attempt,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) -> bool {
        let p = &mut self.product;
        let Some((_, step)) = p.pending.filter(|(a, _)| *a == id) else {
            return false;
        };
        p.pending = None;
        let v = match result {
            Ok(v) => v,
            Err(e) => {
                p.stages.clear();
                p.status = e;
                return true;
            }
        };
        p.status.clear();
        match step {
            Step::Schemes => {
                p.target = field(&v, "target").into();
                p.schemes = list(&v["schemes"])
                    .iter()
                    .filter_map(|x| x.as_str().map(String::from))
                    .collect();
                if let Some(s) = p
                    .schemes
                    .first()
                    .filter(|_| Path::new(&p.target).is_absolute())
                {
                    p.scheme = s.clone();
                    self.product_read(Step::Destinations)
                } else {
                    p.status = "No buildable schemes found.".into()
                }
            }
            Step::Destinations => {
                p.destinations = list(&v).to_vec();
                if let Some(d) = p.destinations.first() {
                    p.destination = field(d, "udid").into()
                } else {
                    p.status = "No eligible destinations.".into()
                }
            }
            Step::Settings if !self.preview => {
                if let Err(e) = p.build(Some(v)) {
                    p.status = e
                }
                tx.wake_at(tx.clock() + 0.25)
            }
            Step::Settings => {}
            Step::Boot => {
                if v["kind"] == "booted" && v["device"]["udid"] == p.destination && !self.preview {
                    p.booted = Some(v["device"].clone());
                    self.advance_product(tx)
                } else {
                    p.stages.clear();
                    let message = if v["kind"] == "boot-limit-reached" {
                        "Simulator limit reached. Shut down an unused simulator before running again."
                    } else {
                        "The selected simulator did not start."
                    };
                    p.status = message.into()
                }
            }
        }
        true
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scheme_arguments_are_separate_and_packages_build_from_their_directory() {
        let mut p = Product::default();
        p.root = "/tmp".into();
        p.target = "/tmp/Example/Package.swift".into();
        p.scheme = "Demo ' & App".into();
        p.destination = "mac".into();
        let c = p.command();
        assert_eq!(c.get_current_dir(), Some(Path::new("/tmp/Example")));
        assert_eq!(c.get_args().nth(1).unwrap(), "Demo ' & App");
        p.target = "/tmp/Example.xcworkspace".into();
        assert_eq!(p.command().get_args().next().unwrap(), "-workspace");
    }
    #[test]
    #[cfg(unix)]
    fn stop_ends_only_our_test_process() {
        let mut p = Product::default();
        let mut c = Command::new("/bin/sleep");
        c.arg("10");
        p.start(c, true).unwrap();
        p.stop();
        assert!(!p.child.take().unwrap().wait().unwrap().success());
    }
}

#[cfg(test)]
mod destinations;
