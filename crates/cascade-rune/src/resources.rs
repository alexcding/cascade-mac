//! One sample at a time, only while System is visible. No process arguments are displayed.
use super::*;
use std::{collections::HashSet, time::Instant};
#[cfg(target_os = "macos")]
mod mac;
#[cfg(not(target_os = "macos"))]
mod portable;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Group {
    App,
    Backend,
    Helpers,
    Terminals,
    WebKit,
}

impl Group {
    pub fn title(self) -> &'static str {
        match self {
            Self::App => tr("App"),
            Self::Backend => tr("Backend"),
            Self::Helpers => tr("Helpers"),
            Self::Terminals => tr("Terminals"),
            Self::WebKit => tr("WebKit"),
        }
    }
}

const LIMIT: usize = 512;

#[derive(Default)]
struct Roots {
    terminals: HashSet<u32>,
    services: HashSet<u32>,
}

impl Roots {
    // The embedded backend shares our PID. A detached daemon is ours,
    // whereas a shell or build it owns belongs to the terminal total.
    fn group(&self, pid: u32, inherited: Group) -> (Group, Group) {
        if pid == std::process::id() {
            (Group::App, Group::Backend)
        } else if self.services.contains(&pid) {
            (Group::Helpers, Group::Terminals)
        } else if self.terminals.contains(&pid) {
            (Group::Terminals, Group::Terminals)
        } else {
            (inherited, inherited)
        }
    }

    fn ids(&self) -> impl Iterator<Item = u32> + '_ {
        std::iter::once(std::process::id()).chain(
            self.services
                .iter()
                .chain(&self.terminals)
                .copied()
                .filter(|p| *p > 1),
        )
    }
}

#[derive(Default)]
pub struct Monitor {
    pub sample: Option<Sample>,
    pub loading: bool,
    pub error: String,
    pub due: Option<f64>,
    pub database_due: Option<f64>,
    pub database_pending: bool,
    pub database_error: String,
    pub updated: Option<String>,
    generation: u64,
    pub selected: Option<(u32, u64)>,
}
pub struct Sample {
    pub rows: Vec<Process>,
    pub time: String,
    pub notes: Vec<String>,
    instant: Instant,
}
pub struct Process {
    pub pid: u32,
    pub name: String,
    pub group: Group,
    pub bytes: u64,
    pub cpu: Option<f64>,
    pub started: u64,
    cpu_ns: u64,
}
impl Sample {
    pub fn memory(&self, terminal: bool) -> u64 {
        self.rows
            .iter()
            .filter(|p| (p.group == Group::Terminals) == terminal)
            .fold(0u64, |total, p| total.saturating_add(p.bytes))
    }
    pub fn cpu(&self) -> String {
        let total = self.rows.iter().filter_map(|p| p.cpu);
        let count = total.clone().count();
        let value = cpu(total.reduce(|a, b| a + b));
        if count > 0 && count < self.rows.len() {
            format!("{value} (partial)")
        } else {
            value
        }
    }
    fn since(&mut self, old: &Self) {
        let elapsed = self.instant.duration_since(old.instant).as_secs_f64();
        if !(0.1..=12.).contains(&elapsed) {
            return;
        }
        let previous: HashMap<_, _> = old
            .rows
            .iter()
            .map(|p| ((p.pid, p.started), p.cpu_ns))
            .collect();
        for p in &mut self.rows {
            if let Some(prev) = previous.get(&(p.pid, p.started))
                && let Some(ns) = p.cpu_ns.checked_sub(*prev)
            {
                p.cpu = Some(ns as f64 / (10_000_000. * elapsed))
            }
        }
    }
}
pub fn memory(n: u64) -> String {
    if n >= 1_073_741_824 {
        format!("{:.2} GB", n as f64 / 1073741824.)
    } else {
        format!("{:.1} MB", n as f64 / 1048576.)
    }
}
pub fn cpu(cpu: Option<f64>) -> String {
    cpu.map(|n| format!("{n:.1}%"))
        .unwrap_or_else(|| "Sampling…".into())
}
fn sample(roots: Roots) -> Result<Sample, String> {
    let mut result = Sample {
        rows: vec![],
        notes: vec![],
        instant: Instant::now(),
        time: chrono::Local::now().format("%H:%M:%S").to_string(),
    };
    #[cfg(target_os = "macos")]
    mac::collect(roots, &mut result)?;
    #[cfg(not(target_os = "macos"))]
    portable::collect(roots, &mut result)?;
    if !result.rows.iter().any(|p| p.group == Group::App) {
        return Err("Could not read the application process.".into());
    }
    result.rows.sort_by_key(|p| (p.group, p.pid));
    Ok(result)
}

impl Sample {
    fn report(&mut self, skipped: usize, truncated: bool) {
        if skipped > 0 {
            self.notes
                .push(trf("Unavailable or changed process reads: %@.", &[&skipped]));
        }
        if truncated {
            self.notes.push(trf("Process sampling reached its %@-process limit. Totals are partial.", &[&LIMIT]));
        }
    }
}
impl State {
    pub fn resources_active(&self) -> bool {
        self.visible
            && self.focused
            && self.model.form.sheet == Sheet::Settings
            && self.model.settings.section == Section::System
    }
    pub fn attend_resources(&mut self, tx: &mut Tx) {
        if !self.resources_active() {
            self.model.requests.pending.remove(&Read::Database);
            let monitor = &mut self.resources;
            if monitor.database_due.take().is_some() {
                tx.cancel_wake(crate::wakes::DATABASE)
            }
            monitor.database_pending = false;
            if monitor.due.take().is_some() {
                tx.cancel_wake(crate::wakes::RESOURCES)
            }
            monitor.loading = false;
            monitor.generation = monitor.generation.wrapping_add(1);
            if !self.model.in_settings(Section::System) && !self.preview {
                monitor.sample = None;
                monitor.selected = None;
                monitor.updated = None;
                monitor.database_error.clear();
                monitor.error.clear();
                self.model.settings.database = Value::Null;
            }
            return;
        }
        self.sample_resources(tx);
        if !self.model.requests.pending.contains_key(&Read::Database) {
            self.read(Read::Database, false);
        }
    }

    pub fn poll_resources(&mut self, now: f64, tx: &mut Tx) {
        if self.resources.due.is_some_and(|t| t <= now) {
            self.resources.due = None;
            self.sample_resources(tx)
        }
        if self.resources.database_due.is_some_and(|t| t <= now) {
            self.resources.database_due = None;
            self.read(Read::Database, false)
        }
    }

    pub fn database_received(&mut self, error: Option<String>, tx: &mut Tx) {
        if let Some(error) = error {
            self.resources.database_error = error;
        } else {
            self.resources.database_error.clear();
            self.resources.updated = Some(
                chrono::Local::now()
                    .format("%b %-d, %Y, %H:%M:%S")
                    .to_string(),
            );
        }
        if !self.resources_active() {
            return;
        }
        if std::mem::take(&mut self.resources.database_pending) {
            self.read(Read::Database, false);
        } else {
            let due = tx.clock() + 30.;
            self.resources.database_due = Some(due);
            tx.wake_at_key(crate::wakes::DATABASE, due);
        }
    }

    pub fn sample_resources(&mut self, tx: &mut Tx) {
        let Some(handle) = self.menu_handle.clone() else {
            return;
        };
        if !self.resources_active() || self.resources.loading {
            return;
        }
        self.resources.due = None;
        self.resources.loading = true;
        let generation = self.resources.generation;
        let mut roots = Roots::default();
        for terminal in self.shells.values().chain(self.web_views.shells.values()) {
            if terminal.ended.is_none() {
                roots.terminals.extend(terminal.pid);
                roots.services.extend(terminal.service);
            }
        }
        std::thread::spawn(move || {
            #[cfg(target_os = "macos")]
            if roots.services.is_empty() {
                roots
                    .services
                    .extend(session::daemon::running_service(&api::data_dir()));
            }
            let result = sample(roots);
            handle.update(move |s, tx| {
                if s.resources.generation != generation {
                    return;
                }
                let active = s.resources_active();
                let monitor = &mut s.resources;
                monitor.loading = false;
                match result {
                    Ok(mut current) => {
                        if let Some(old) = &monitor.sample {
                            current.since(old)
                        }
                        monitor.selected = monitor
                            .selected
                            .filter(|id| current.rows.iter().any(|p| (p.pid, p.started) == *id));
                        monitor.sample = Some(current);
                        monitor.error.clear()
                    }
                    Err(e) => monitor.error = e,
                }
                if active {
                    let due = tx.clock() + 3.;
                    monitor.due = Some(due);
                    tx.wake_at_key(crate::wakes::RESOURCES, due)
                }
                tx.instant()
            });
        });
        tx.instant()
    }
}
pub(super) fn fixture() -> Sample {
    Sample {
        instant: Instant::now(),
        time: "12:25:00".into(),
        notes: vec![],
        rows: [
            ("Cascade Rune", false, 128, 2.),
            ("Codex", true, 55, 0.3),
            ("Claude", true, 71, 0.1),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, (name, terminal, mib, cpu))| Process {
            pid: if i == 0 {
                std::process::id()
            } else {
                800 + i as u32
            },
            name: name.into(),
            group: if terminal {
                Group::Terminals
            } else {
                Group::App
            },
            bytes: mib * 1048576,
            cpu: Some(cpu),
            started: 0,
            cpu_ns: 0,
        })
        .collect(),
    }
}
#[cfg(unix)]
#[test]
fn sampler_finds_the_app_and_terminal_child() {
    let mut child = std::process::Command::new("sleep")
        .arg("5")
        .spawn()
        .unwrap();
    let result = sample(Roots {
        terminals: HashSet::from([child.id()]),
        ..Default::default()
    });
    let _ = child.kill();
    let _ = child.wait();
    let data = result.unwrap();
    assert_eq!(data.rows[0].pid, std::process::id());
    assert!(data.memory(false) > 0);
    assert!(
        data.rows
            .iter()
            .any(|p| p.group == Group::Terminals && p.pid == child.id())
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn database_inspector_coalesces_invalidations_and_pauses_while_hidden() {
        let mut s = State::new();
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.model.connected = true;
        let mut tx = Tx::default();
        let pending = || {
            requests
                .try_iter()
                .filter(|r| r.path == "/api/db")
                .collect::<Vec<_>>()
        };
        s.act(Action::Preferences(Section::System), &mut tx);
        let mut first = pending();
        assert_eq!(first.len(), 1);
        for _ in 0..5 {
            s.event(json!({"type":"jira-sync","id":"board:p"}), &mut tx);
        }
        assert!(pending().is_empty());
        let data = json!({"projects":[{"id":"p","name":"Project","repo":"a/b"}], "jiraSnapshots":{"board:p":{"tickets":5}}});
        s.reply(first.pop().unwrap().target, Ok(data), &mut tx);
        let mut trailing = pending();
        assert_eq!(trailing.len(), 1);
        s.reply(
            trailing.pop().unwrap().target,
            Err("offline".into()),
            &mut tx,
        );
        assert_eq!(s.resources.database_error, "offline");
        assert_eq!(
            s.model.settings.database["jiraSnapshots"]["board:p"]["tickets"],
            5
        );
        assert!(s.model.error.is_empty());
        let due = s.resources.database_due.unwrap();
        assert_eq!(due, tx.clock() + 30.);
        s.poll_resources(due - 1., &mut tx);
        assert!(pending().is_empty());
        s.poll_resources(due, &mut tx);
        let mut late = pending();
        assert_eq!(late.len(), 1);
        s.visible = false;
        s.attention(&mut tx);
        s.poll_resources(due + 60., &mut tx);
        s.event(json!({"type":"jira-sync","id":"board:p"}), &mut tx);
        assert!(pending().is_empty());
        assert!(!s.reply(late.pop().unwrap().target, Err("stale".into()), &mut tx));
        assert_eq!(s.resources.database_error, "offline");
        s.visible = true;
        s.attention(&mut tx);
        assert_eq!(pending().len(), 1);
        s.act(Action::Preferences(Section::Worktrees), &mut tx);
        assert!(!s.model.requests.pending.contains_key(&Read::Database));
        assert!(s.model.settings.database.is_null());
    }

    #[test]
    fn cpu_uses_elapsed_time_and_rejects_reused_pids() {
        let previous = fixture();
        let mut current = fixture();
        current.instant = previous.instant + std::time::Duration::from_secs(3);
        current.rows[0].cpu_ns = 1_500_000_000;
        current.rows[1].started = 5;
        for p in &mut current.rows {
            p.cpu = None;
        }
        current.since(&previous);
        assert_eq!(current.rows[0].cpu, Some(50.));
        assert_eq!(current.rows[1].cpu, None);
        assert_eq!(current.cpu(), "50.0% (partial)");
        assert_eq!(current.memory(false), 128 * 1048576);
        assert_eq!(current.memory(true), 126 * 1048576);
    }

    #[test]
    fn daemon_is_ours_and_its_shells_are_terminal_jobs() {
        let mut roots = Roots::default();
        let id = std::process::id() + 1;
        roots.services.insert(id);
        roots.terminals.insert(id + 1);
        assert_eq!(
            roots.group(std::process::id(), Group::Helpers),
            (Group::App, Group::Backend)
        );
        let (daemon, child) = roots.group(id, Group::Backend);
        assert_eq!(daemon, Group::Helpers);
        assert_eq!(child, Group::Terminals);
        assert_eq!(
            roots.group(id + 1, Group::Backend),
            (Group::Terminals, Group::Terminals)
        );
        assert_eq!(
            roots.group(id + 2, child),
            (Group::Terminals, Group::Terminals)
        );
    }
}
