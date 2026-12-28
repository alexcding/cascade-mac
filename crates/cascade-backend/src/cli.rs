pub(crate) mod metrics;

use std::{
    ffi::{OsStr, OsString},
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    process::{Output, Stdio},
    sync::{Arc, Mutex, OnceLock},
    time::Duration,
};

use anyhow::{anyhow, Context, Result};
use tokio::process::{Child, Command};

/// One request to run a program: what production spawns, and what a scripted runner answers in
/// tests. `output_of` builds one from every `run*` call, so a test never meets a real process.
#[derive(Debug, Clone)]
pub struct Invocation {
    pub program: String,
    pub args: Vec<OsString>,
    pub cwd: Option<PathBuf>,
    pub env: Vec<(String, String)>,
    pub input: Option<Vec<u8>>,
    pub accept: Vec<i32>,
    /// An accepted code is an answer only with something on stdout; with nothing there the command
    /// failed, and stderr says why.
    pub accept_printed: bool,
    pub duration: Duration,
    /// Maximum captured bytes per pipe. Overflow fails the command without returning a partial result.
    pub output_limit: Option<usize>,
}

/// How a command gave no answer. A caller that treats a service it could not reach differently
/// from a request the service refused reads it with `Failure::of`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    /// The program could not be started.
    Start,
    /// It ran past its time and its group was killed.
    TimedOut,
    /// It exited with a status nobody accepted; the code is none when a signal ended it.
    Exited(Option<i32>),
}

impl Failure {
    /// How the command behind `error` failed, when a command is what failed: an error from
    /// anything else (a reply that did not parse, say) has none.
    pub fn of(error: &anyhow::Error) -> Option<Failure> {
        error.downcast_ref::<Failed>().map(|failed| failed.failure)
    }
}

/// A command's failure as an error: its text is what the command said, or what became of it.
/// A test scripts one from the text alone (`"…".into()`), which reads as an exit with status 1,
/// or as a timeout with `Failed::timed_out`.
#[derive(Debug, Clone)]
pub struct Failed {
    failure: Failure,
    message: String,
}

impl Failed {
    pub fn timed_out(program: &str, duration: Duration) -> Self {
        Self {
            failure: Failure::TimedOut,
            message: format!("{program} timed out after {}s", duration.as_secs()),
        }
    }
}

impl std::fmt::Display for Failed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Failed {}

impl From<String> for Failed {
    fn from(message: String) -> Self {
        Self { failure: Failure::Exited(Some(1)), message }
    }
}

impl From<&str> for Failed {
    fn from(message: &str) -> Self {
        message.to_owned().into()
    }
}

/// The one seam over processes. Production spawns them (`ProcessRunner`); a test scripts them
/// (`ScriptedRunner`, installed with `scoped`).
pub trait CommandRunner: Send + Sync {
    fn output<'a>(
        &'a self,
        invocation: Invocation,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<u8>>> + Send + 'a>>;
}

tokio::task_local! {
    /// The runner a test installed for the task it runs in; production has none and spawns.
    static SCRIPTED: Arc<dyn CommandRunner>;
}

/// Runs `future` with every command it issues answered by `runner` instead of a process. Tasks
/// the future spawns are not covered: they start without a scripted runner, unless whoever
/// spawns them hands `inherited()` on with another `scoped`.
pub async fn scoped<F: Future>(runner: Arc<dyn CommandRunner>, future: F) -> F::Output {
    SCRIPTED.scope(runner, future).await
}

/// The runner installed for the current task, if a test installed one: what a task spawned on
/// its behalf should run under, since a task-local does not follow a spawn.
pub fn inherited() -> Option<Arc<dyn CommandRunner>> {
    SCRIPTED.try_with(Arc::clone).ok()
}

/// Preserve a test's process seam across a detached task boundary.
pub(crate) fn spawn_inherited(future: impl Future<Output = ()> + Send + 'static) {
    let runner = inherited();
    let metrics = metrics::inherited();
    tokio::spawn(async move {
        let work = async move {
            match runner {
                Some(runner) => scoped(runner, future).await,
                None => future.await,
            }
        };
        match metrics {
            Some(metrics) => metrics.scope(work).await,
            None => work.await,
        }
    });
}

/// Spawns the program, as every call did before there was a seam.
pub struct ProcessRunner;

impl CommandRunner for ProcessRunner {
    fn output<'a>(
        &'a self,
        invocation: Invocation,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<u8>>> + Send + 'a>> {
        Box::pin(spawn_output(invocation))
    }
}

type Script = Box<dyn Fn(&[OsString]) -> Option<Result<Vec<u8>, Failed>> + Send + Sync>;

/// A runner for tests: each program is answered by the first script that has something for its
/// arguments, and everything asked is kept for the test to check.
#[derive(Default)]
pub struct ScriptedRunner {
    scripts: Vec<(String, Script)>,
    pub asked: Mutex<Vec<Invocation>>,
}

impl ScriptedRunner {
    pub fn new() -> Self {
        Self::default()
    }

    /// Answers `program` whenever `answer` gives something for its arguments.
    pub fn on(
        mut self,
        program: &str,
        answer: impl Fn(&[OsString]) -> Option<Result<Vec<u8>, Failed>> + Send + Sync + 'static,
    ) -> Self {
        self.scripts.push((program.to_owned(), Box::new(answer)));
        self
    }
}

impl CommandRunner for ScriptedRunner {
    fn output<'a>(
        &'a self,
        invocation: Invocation,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<u8>>> + Send + 'a>> {
        Box::pin(async move {
            self.asked.lock().unwrap().push(invocation.clone());
            for (program, answer) in &self.scripts {
                if *program == invocation.program {
                    if let Some(result) = answer(&invocation.args) {
                        return result.map_err(anyhow::Error::new);
                    }
                }
            }
            Err(anyhow!(
                "{} was not scripted for {:?}",
                invocation.program,
                invocation.args
            ))
        })
    }
}

/// The runtime the backend runs on, embedded (`ffi.rs`) or as its own process (`main.rs`). Each
/// of its threads, the blocking pool's included, spawns children, so each starts with no signal
/// blocked (`SignalsUnblocked`).
pub fn runtime() -> std::io::Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("cascade-backend")
        .on_thread_start(|| std::mem::forget(SignalsUnblocked::new()))
        .build()
}

/// Every signal unblocked on the calling thread until this is dropped, which puts its mask back.
///
/// A child starts with the signal mask of the thread that spawned it: std's `posix_spawn` hands it
/// on as it is, and so does a thread to the threads it makes. The host app starts and stops the
/// backend from a Swift concurrency thread, which blocks SIGCHLD with most other asynchronous
/// signals, so every CLI the backend started had them blocked too. Codex never unblocks them: it
/// never heard its hooks or its shell snapshot exit, and a chat turn waited on its
/// `UserPromptSubmit` hook for ever. Hold one wherever the host's thread runs the backend
/// (`ffi.rs`); the runtime's own threads keep one for good (`runtime`).
///
/// Those threads can then be handed a signal sent to the process — SIGTERM, SIGINT, SIGWINCH, a
/// child's SIGCHLD — that only the host's threads took before. That is intended: a handler runs
/// wherever the signal lands, and every wait the backend makes outside tokio (`run_briefly`)
/// takes an interrupted call as one cut short.
pub struct SignalsUnblocked(libc::sigset_t);

impl SignalsUnblocked {
    pub fn new() -> Self {
        // SAFETY: each pointer is to a live `sigset_t`, as `sigemptyset` and `pthread_sigmask`
        // take them.
        unsafe {
            let mut none: libc::sigset_t = std::mem::zeroed();
            let mut before: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut none);
            libc::pthread_sigmask(libc::SIG_SETMASK, &none, &mut before);
            Self(before)
        }
    }
}

impl Default for SignalsUnblocked {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for SignalsUnblocked {
    fn drop(&mut self) {
        // SAFETY: the mask this thread had, saved by `new`.
        unsafe { libc::pthread_sigmask(libc::SIG_SETMASK, &self.0, std::ptr::null_mut()) };
    }
}

/// A command for an external CLI (`gh`, `acli`, `git`, agent CLIs). Finder and Xcode
/// launches hand the app a minimal PATH, and the backend runs inside the app, so the
/// child gets the usual install locations too. Set per command: mutating the process
/// environment would race with every other thread in the host app.
pub(crate) fn command(program: &str) -> Command {
    // Resolved here rather than by the spawn: see `resolve`.
    let mut command = Command::new(locate(program));
    // The child still gets the same PATH, for the programs IT starts (`npx` runs `node`).
    command.env("PATH", search_path());
    // The agent socket the user's terminal has. A Finder launch inherits Apple's ssh-agent,
    // while 1Password and friends export their own in the shell rc; without this a `git`
    // over SSH (a private Swift package, a fetch) reaches an agent with no keys and fails
    // instead of showing the approval prompt the user gets in a terminal.
    if let Some(socket) = shell_ssh_auth_sock() {
        command.env("SSH_AUTH_SOCK", socket);
    }
    // Its own process group, because the backend runs INSIDE the app: a child left in the
    // host's group shares its fate in both directions. Anything group-directed would reach
    // the app itself, and helpers the child spawns (`git` starts `git-remote-https`) would
    // outlive it holding its output pipe open, which is what `wait_or_kill` below now ends.
    command.process_group(0);
    command
}

/// What `command` gives every child, for a spawner that starts long-lived processes of its own
/// (the chat engine's CLIs): the program resolved against the search path, and the variables
/// set on it. The spawner still owes the child its own process group.
pub(crate) fn launch(program: &str) -> (String, Vec<(String, String)>) {
    let mut env = vec![("PATH".to_owned(), search_path().to_owned())];
    if let Some(socket) = shell_ssh_auth_sock() {
        env.push(("SSH_AUTH_SOCK".to_owned(), socket.to_owned()));
    }
    (locate(program).to_string_lossy().into_owned(), env)
}

/// The app's own copy of `program` when it brings one, which is the one it was tested with, whatever else is
/// installed; else as `resolve` finds it on the search path.
fn locate(program: &str) -> OsString {
    bundled(program).map_or_else(|| resolve(program, search_path()), PathBuf::into_os_string)
}

/// A program the app brings with it, in `Contents/Helpers`, when this backend runs inside the app.
pub(crate) fn bundled(program: &str) -> Option<PathBuf> {
    static HELPERS: OnceLock<Option<PathBuf>> = OnceLock::new();
    let helpers = HELPERS.get_or_init(|| helpers_of(&std::env::current_exe().ok()?)).as_ref()?;
    Some(helpers.join(program)).filter(|path| is_executable(path))
}

fn helpers_of(executable: &Path) -> Option<PathBuf> {
    let folder = executable.parent()?;
    folder.ends_with("Contents/MacOS").then(|| folder.with_file_name("Helpers"))
}

/// Where `program` is, the app's own or one installed on the search path, or None when it is neither.
pub(crate) fn find(program: &str) -> Option<PathBuf> {
    let path = PathBuf::from(locate(program));
    is_executable(&path).then_some(path)
}

/// The program as an absolute path: the file `path` resolves it to, or — when nothing matches —
/// where it would have been, which fails at the spawn with the same ENOENT as before.
///
/// It must never answer with a bare name. `fork()` inside a live AppKit process deadlocks: the
/// atfork handlers take the malloc and ObjC locks, and the host's main thread holds them often
/// enough that a launch-time `ghostty_init` -> `setlocale` -> malloc wedged the whole app
/// against a usage poll's `ccusage`. std only takes its fork-free `posix_spawn` path when the
/// program is a path: with PATH set on the Command and a bare name it must fall back to
/// fork+exec, because `posix_spawnp` would resolve against the PARENT's PATH. That applies just
/// as much to a program that is not installed — `ccusage` usually is not — so the miss gets a
/// path of its own rather than the name back.
///
/// Deliberately not cached: a CLI installed while the app runs must be found.
fn resolve(program: &str, path: &str) -> std::ffi::OsString {
    if program.contains('/') {
        return program.into();
    }
    let mut first: Option<std::path::PathBuf> = None;
    for directory in path.split(':').filter(|entry| !entry.is_empty()) {
        let directory = Path::new(directory);
        // `execvp` resolves a relative entry against the CHILD's cwd, which `run_in` may have
        // changed. Only the child knows that directory, so skip the entry rather than name a
        // file resolved against ours.
        if !directory.is_absolute() {
            continue;
        }
        let candidate = directory.join(program);
        if is_executable(&candidate) {
            return candidate.into_os_string();
        }
        first.get_or_insert(candidate);
    }
    first
        .unwrap_or_else(|| Path::new("/").join(program))
        .into_os_string()
}

/// Whether the spawn could execute this file. `access(X_OK)` rather than the mode bits, because
/// "somebody may execute it" is not "we may": a root-owned 0700 binary earlier on PATH would
/// otherwise shadow the copy that actually runs, which is not what `execvp` does — it tries the
/// exec, takes the EACCES and keeps searching.
fn is_executable(candidate: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(path) = std::ffi::CString::new(candidate.as_os_str().as_bytes()) else {
        return false;
    };
    if unsafe { libc::access(path.as_ptr(), libc::X_OK) } != 0 {
        return false;
    }
    // `access` answers X_OK for a directory too, and a directory is not a program.
    std::fs::metadata(candidate).is_ok_and(|data| data.is_file())
}

/// The group a child leads, or `None` if it does not lead one. Read once while the child is
/// still alive: `kill_on_drop` reaps it as soon as a timeout drops the wait, and `getpgid` on
/// a reaped pid answers -1 — which would look exactly like "not a group leader" and silently
/// skip the kill, leaving the helpers running. The check itself is the safety property:
/// `command` puts every child in its own group, but were that ever to stop, the child's group
/// would be the APP'S, and signalling it would take the host process down with it.
fn leader_group(child: &Child) -> Option<i32> {
    let pid = child.id()? as i32;
    (unsafe { libc::getpgid(pid) } == pid).then_some(pid)
}

async fn bounded_output(mut child: Child, limit: usize) -> std::io::Result<Output> {
    use tokio::io::{AsyncRead, AsyncReadExt};

    async fn capture(pipe: impl AsyncRead + Unpin, limit: usize) -> std::io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        pipe.take(limit as u64 + 1).read_to_end(&mut bytes).await?;
        if bytes.len() > limit {
            return Err(std::io::Error::other(format!("output exceeded {limit} bytes")));
        }
        Ok(bytes)
    }

    let stdout = child.stdout.take().expect("piped stdout");
    let stderr = child.stderr.take().expect("piped stderr");
    let (status, stdout, stderr) = tokio::try_join!(child.wait(), capture(stdout, limit), capture(stderr, limit))?;
    Ok(Output { status, stdout, stderr })
}

/// Wait for `child`, or kill its whole process group when `duration` runs out. `output()`
/// alone is not recoverable: it waits for the output pipes to close, and a grandchild that
/// inherited them keeps it pending long after the child itself has exited.
async fn wait_or_kill(program: &str, child: Child, duration: Duration, limit: Option<usize>) -> Result<Output> {
    // Read before waiting: `getpgid` answers -1 once the leader is reaped, which would look
    // exactly like "not a group leader" and skip the kill, leaving the helpers running.
    let group = leader_group(&child);
    // The kill still reaches those helpers when the leader is already gone — a group lives as
    // long as any member does, and the wedged helper IS a member. What it cannot rule out is
    // the leader's pid being recycled between its reaping and this signal; that window is the
    // same one `tokio::time::timeout` had here, and it cannot touch the app, whose group is
    // never this pid.
    // Dropped before the command finished (its request went away, the backend is stopping):
    // `kill_on_drop` reaches only the leader, so the rest of the group goes too, rather than a
    // setup's `npm ci` running on in a worktree nobody is waiting for.
    let mut guard = GroupKill(group);
    let wait = std::pin::pin!(async move {
        match limit {
            Some(limit) => bounded_output(child, limit).await,
            None => child.wait_with_output().await,
        }
    });
    tokio::select! {
        // `timeout` polled the wait first; `select!` is otherwise random, and a tie would
        // report a command that actually finished as timed out.
        biased;
        result = wait => {
            // A capture error may leave children writing or sleeping. Keep the kill guard armed.
            if result.is_ok() { guard.0 = None; }
            result.with_context(|| format!("wait for {program}"))
        }
        _ = tokio::time::sleep(duration) => {
            Err(Failed::timed_out(program, duration).into())
        }
    }
}

/// Kills a process group when dropped while still armed.
struct GroupKill(Option<i32>);
impl Drop for GroupKill {
    fn drop(&mut self) {
        if let Some(group) = self.0 {
            unsafe { libc::killpg(group, libc::SIGKILL) };
        }
    }
}

/// `SSH_AUTH_SOCK` as the user's interactive login shell sets it, when that names a live socket
/// other than the one this process inherited. Filled by `prime_shell_environment`; until the
/// probe has answered, children keep the inherited socket rather than wait for it.
fn shell_ssh_auth_sock() -> Option<&'static str> {
    SHELL_SOCKET.get().and_then(Option::as_deref)
}

static SHELL_SOCKET: OnceLock<Option<String>> = OnceLock::new();
/// `PATH` as the user's interactive login shell sets it. However a tool was installed —
/// Homebrew, a vendor installer, `npm -g`, or a version manager (nvm, fnm, Volta, asdf,
/// mise) — the user's terminal finds it through this, so the backend searches it too.
static SHELL_PATH: OnceLock<Option<String>> = OnceLock::new();

/// Start the shell probe on its own thread. Called once at backend start: the probe sources
/// the user's rc files, which can take seconds, and nothing on the request path may block on
/// it. The result lands in `SHELL_SOCKET` whether the probe answered or gave up.
pub fn prime_shell_environment() {
    // Gate on "started", not on the result: a stop/start cycle inside the probe's deadline
    // must not run a second login shell. Tests never source the developer's rc files.
    static STARTED: std::sync::Once = std::sync::Once::new();
    if cfg!(test) || std::env::var_os("CASCADE_NO_SHELL_PROBE").is_some() {
        return;
    }
    STARTED.call_once(|| {
        let inherited = std::env::var("SSH_AUTH_SOCK").ok();
        let shell = std::env::var("SHELL").ok();
        std::thread::Builder::new()
            .name("cascade-shell-probe".into())
            .spawn(move || {
                let output = shell
                    .filter(|shell| shell.starts_with('/'))
                    .and_then(|shell| {
                        run_briefly(&shell, &["-ilc", SOCKET_PROBE], Duration::from_secs(5))
                    })
                    .map(|output| String::from_utf8_lossy(&output).into_owned());
                let _ = SHELL_PATH.set(output.as_deref().and_then(path_from_probe));
                let socket = output.and_then(|output| {
                    choose_socket(&output, inherited.as_deref(), |path| {
                        is_socket(Path::new(path))
                    })
                });
                let _ = SHELL_SOCKET.set(socket);
            })
            .ok();
    });
}

/// Markers, because an rc file may print anything before the value. The socket comes last:
/// its closing marker is what ends the read.
const SOCKET_PROBE: &str =
    "printf '\\n<cascade-path>%s</cascade-path>\\n<cascade-ssh>%s</cascade-ssh>\\n' \"$PATH\" \"$SSH_AUTH_SOCK\"";
const PROBE_END: &str = "</cascade-ssh>";

/// The shell's PATH, keeping only absolute entries: a relative one would resolve against
/// whatever directory a command runs in.
fn path_from_probe(output: &str) -> Option<String> {
    let start = output.rfind("<cascade-path>")? + "<cascade-path>".len();
    let end = output[start..].find("</cascade-path>")? + start;
    let entries: Vec<&str> = output[start..end]
        .trim()
        .split(':')
        .filter(|entry| entry.starts_with('/'))
        .collect();
    (!entries.is_empty()).then(|| entries.join(":"))
}

/// The socket to export, or nothing when the shell agrees with the inherited value or names a
/// path that is not a live socket.
fn choose_socket(
    output: &str,
    inherited: Option<&str>,
    live: impl Fn(&str) -> bool,
) -> Option<String> {
    let socket = socket_from_probe(output)?;
    if inherited == Some(socket.as_str()) {
        return None;
    }
    live(&socket).then_some(socket)
}

fn socket_from_probe(output: &str) -> Option<String> {
    let start = output.rfind("<cascade-ssh>")? + "<cascade-ssh>".len();
    let end = output[start..].find(PROBE_END)? + start;
    let value = output[start..end].trim();
    value.starts_with('/').then(|| value.to_owned())
}

fn is_socket(path: &Path) -> bool {
    use std::os::unix::fs::FileTypeExt;
    std::fs::metadata(path).is_ok_and(|data| data.file_type().is_socket())
}

/// A short synchronous run with no stdin, bounded on both the process and its output. The read
/// stops at the closing marker or the deadline, not at end of file: a grandchild the rc file
/// backgrounded (an agent, a version manager's daemon) inherits the pipe and would hold it
/// open indefinitely. Whatever is left of the group is then killed, as `wait_or_kill` does.
/// `program` is absolute, so std takes `posix_spawn`.
fn run_briefly(program: &str, args: &[&str], deadline: Duration) -> Option<Vec<u8>> {
    use std::{io::Read, os::unix::io::AsRawFd, os::unix::process::CommandExt};
    let mut child = std::process::Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
        .ok()?;
    let pid = child.id() as i32;
    let mut stdout = child.stdout.take()?;
    let fd = stdout.as_raw_fd();
    // Non-blocking is what makes the deadline real; without it the read below would wait for
    // end of file, so a failure here ends the probe rather than proceed unbounded.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        drop(stdout);
        end_group(&mut child, pid);
        return None;
    }
    let started = std::time::Instant::now();
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 4096];
    let complete = loop {
        let remaining = deadline.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            break false;
        }
        let mut poll = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let ready = unsafe {
            libc::poll(
                &mut poll,
                1,
                remaining.as_millis().min(i32::MAX as u128) as i32,
            )
        };
        if ready < 0 {
            // A signal — tokio's SIGCHLD handler, for one — interrupts `poll`, and Darwin does
            // not restart it. That is a wait cut short, not a failed probe.
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break false;
        }
        match stdout.read(&mut chunk) {
            Ok(0) => break true,
            Ok(count) => {
                buffer.extend_from_slice(&chunk[..count]);
                // The marker can only straddle the last chunk boundary, so scan that tail alone.
                let tail = buffer.len().saturating_sub(count + PROBE_END.len() - 1);
                if buffer[tail..]
                    .windows(PROBE_END.len())
                    .any(|window| window == PROBE_END.as_bytes())
                {
                    break true;
                }
                if buffer.len() > PROBE_OUTPUT_CAP {
                    break false;
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => break false,
        }
    };
    drop(stdout);
    end_group(&mut child, pid);
    complete.then_some(buffer)
}

/// More than any rc file has reason to print before one `printf`.
const PROBE_OUTPUT_CAP: usize = 1 << 20;

/// The shell normally exits on its own right after the printf; give it that moment, then take
/// the whole group so a wedged rc leaves no helpers behind. Skip the signal when the leader is
/// already reaped: its pid could have been reused by then.
fn end_group(child: &mut std::process::Child, pid: i32) {
    let exited = (0..10).any(|_| {
        matches!(child.try_wait(), Ok(Some(_))) || {
            std::thread::sleep(Duration::from_millis(10));
            false
        }
    });
    if !exited {
        if unsafe { libc::getpgid(pid) } == pid {
            unsafe { libc::killpg(pid, libc::SIGKILL) };
        }
        let _ = child.wait();
    }
}

/// The login shell's PATH ahead of the inherited one once the probe has answered, then the
/// usual install locations, then version managers' directories for a shell that set none.
/// Until the probe answers — or when it cannot — the fallbacks alone.
fn build_search_path(shell: Option<&str>) -> String {
    let inherited = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into());
    let path = match shell {
        Some(shell) => format!("{shell}:{inherited}"),
        None => inherited,
    };
    let home = std::env::var("HOME").ok();
    let path = with_install_locations(&path, home.as_deref());
    with_version_managers(&path, home.as_deref(), &|dir| {
        std::fs::read_dir(dir)
            .map(|entries| {
                entries
                    .flatten()
                    .map(|entry| entry.file_name().to_string_lossy().into_owned())
                    .collect()
            })
            .unwrap_or_default()
    })
}

/// The search path as last built, and whether the shell probe had answered by then. Each value
/// is leaked once so that callers can hold a `&'static str`: at start, and when the probe answers.
static SEARCH_PATH: std::sync::RwLock<Option<(bool, &'static str)>> = std::sync::RwLock::new(None);

fn probed_shell_path() -> Option<&'static str> {
    SHELL_PATH.get().and_then(|shell| shell.as_deref())
}

fn search_path() -> &'static str {
    let shell = probed_shell_path();
    if let Some((probed, path)) = *SEARCH_PATH.read().unwrap() {
        if probed == shell.is_some() {
            return path;
        }
    }
    let path: &'static str = Box::leak(build_search_path(shell).into_boxed_str());
    *SEARCH_PATH.write().unwrap() = Some((shell.is_some(), path));
    path
}

/// Where version managers keep the tools they install, for a login shell that never set them
/// up on PATH (or did not answer in time). Each is appended only when missing, behind
/// everything else. nvm and a keg-only Homebrew Node have one directory per version: the
/// newest installed one is used, which is what `nvm install node` would leave as default.
fn with_version_managers(
    path: &str,
    home: Option<&str>,
    list: &dyn Fn(&str) -> Vec<String>,
) -> String {
    let mut entries: Vec<String> = path.split(':').map(String::from).collect();
    let mut extras = Vec::new();
    if let Some(home) = home.filter(|home| !home.is_empty()) {
        let home = home.trim_end_matches('/');
        extras.extend(
            [
                ".volta/bin",
                ".asdf/shims",
                ".local/share/mise/shims",
                ".nodenv/shims",
                "Library/Application Support/fnm/aliases/default/bin",
                ".fnm/aliases/default/bin",
            ]
            .iter()
            .map(|dir| format!("{home}/{dir}")),
        );
        let nvm = format!("{home}/.nvm/versions/node");
        if let Some(version) = newest_version(list(&nvm), "v") {
            extras.push(format!("{nvm}/{version}/bin"));
        }
    }
    for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
        if let Some(keg) = newest_version(list(prefix), "node@") {
            extras.push(format!("{prefix}/{keg}/bin"));
        }
    }
    for extra in extras {
        if !entries.iter().any(|entry| entry.trim_end_matches('/') == extra) {
            entries.push(extra);
        }
    }
    entries.join(":")
}

/// The name in `names` with the highest numeric version after `prefix`: `v22.1.0` over
/// `v9.0.0`, `node@22` over `node@20`.
fn newest_version(names: Vec<String>, prefix: &str) -> Option<String> {
    names
        .into_iter()
        .filter_map(|name| {
            let version: Vec<u32> = name
                .strip_prefix(prefix)?
                .split('.')
                .map(|part| part.parse().ok())
                .collect::<Option<_>>()?;
            Some((version, name))
        })
        .max()
        .map(|(_, name)| name)
}

/// Homebrew, plus the per-user directories the agent CLIs install into: the Claude Code
/// and Codex native installers both drop their launcher in `~/.local/bin`, which a Finder
/// or Xcode launch never has on PATH, so without this the CLIs read as "not found".
fn with_install_locations(path: &str, home: Option<&str>) -> String {
    // A trailing slash names the same directory, and a shell rc exports either spelling,
    // so the inherited entries are matched on the trimmed form rather than verbatim.
    let key = |entry: &str| match entry.trim_end_matches('/') {
        "" => "/".to_string(),
        trimmed => trimmed.to_string(),
    };
    let mut entries: Vec<String> = path
        .split(':')
        .filter(|entry| !entry.is_empty())
        .map(String::from)
        .collect();
    let mut seen: Vec<String> = entries.iter().map(|entry| key(entry)).collect();
    // Per-user directories first, as a login shell has them: the native installers prepend
    // `~/.local/bin` in the shell rc, so the copy the user's terminal runs must win here too.
    // Behind Homebrew, a stale `npm -g` launcher there shadowed a working native install and
    // the CLI read as "not found".
    let mut extras = Vec::new();
    if let Some(home) = home.filter(|home| !home.is_empty()) {
        let home = home.trim_end_matches('/');
        extras.extend(
            [".local/bin", ".bun/bin", ".cargo/bin"]
                .iter()
                .map(|dir| format!("{home}/{dir}")),
        );
    }
    extras.extend(["/opt/homebrew/bin".to_string(), "/usr/local/bin".to_string()]);
    for extra in extras {
        let extra_key = key(&extra);
        if !seen.contains(&extra_key) {
            seen.push(extra_key);
            entries.push(extra);
        }
    }
    entries.join(":")
}

pub async fn run<I, S>(program: &str, args: I, duration: Duration) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    run_in(program, args, duration, None).await
}

pub async fn run_in<I, S>(
    program: &str,
    args: I,
    duration: Duration,
    cwd: Option<&Path>,
) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    run_in_env(program, args, duration, cwd, &[]).await
}

/// `run_in`, with extra environment variables for the child.
pub async fn run_in_env<I, S>(
    program: &str,
    args: I,
    duration: Duration,
    cwd: Option<&Path>,
    env: &[(&str, &str)],
) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let stdout = output_of(program, args, duration, cwd, env, None, &[]).await?;
    Ok(String::from_utf8_lossy(&stdout).trim().to_owned())
}

pub async fn run_with_input<I, S>(
    program: &str,
    args: I,
    input: &[u8],
    duration: Duration,
    cwd: Option<&Path>,
) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let stdout = output_of(program, args, duration, cwd, &[], Some(input.to_vec()), &[]).await?;
    Ok(String::from_utf8_lossy(&stdout).trim().to_owned())
}

/// `run`, taking `accept`'s exit codes as answers too when something was printed: `gh api` exits 1
/// for a refusal and prints what GitHub said, which the caller reads; it exits 1 with nothing on
/// stdout when it never reached GitHub, which is a failure like any other.
pub async fn run_accepting<I, S>(
    program: &str,
    args: I,
    input: Option<&[u8]>,
    duration: Duration,
    accept: &[i32],
) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let invocation = Invocation {
        accept_printed: true,
        ..invocation(program, args, duration, None, &[], input.map(<[u8]>::to_vec), accept)
    };
    Ok(String::from_utf8_lossy(&output(invocation).await?).trim().to_owned())
}

/// `run_in_env`'s stdout as it was printed, untrimmed and undecoded.
pub(crate) async fn run_raw<I, S>(
    program: &str,
    args: I,
    duration: Duration,
    cwd: Option<&Path>,
    env: &[(&str, &str)],
) -> Result<Vec<u8>>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    output_of(program, args, duration, cwd, env, None, &[]).await
}

/// The NUL-separated records of a `-z` command as raw bytes: untrimmed, since a trim would eat
/// the leading space of a path that sorts first, and undecoded, since a path need not be UTF-8.
/// `accept` names exit codes besides 0 that are answers rather than failures.
pub async fn run_nul<I, S>(
    program: &str,
    args: I,
    input: Option<&[u8]>,
    duration: Duration,
    cwd: Option<&Path>,
    accept: &[i32],
) -> Result<Vec<Vec<u8>>>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let input = input.map(<[u8]>::to_vec);
    let stdout = output_of(program, args, duration, cwd, &[], input, accept).await?;
    Ok(stdout
        .split(|b| *b == 0)
        .filter(|record| !record.is_empty())
        .map(<[u8]>::to_vec)
        .collect())
}

/// The first stdout line `answer` accepts, from a CLI that serves requests over stdio
/// (`codex app-server`). Such a server quits the moment its stdin closes, before it has
/// answered, so stdin stays open until the answer arrives; and it never exits on its own, so the
/// whole group is killed once there is one, or once `duration` runs out.
pub async fn first_line<I, S>(
    program: &str,
    args: I,
    input: &[u8],
    duration: Duration,
    answer: impl Fn(&str) -> bool,
) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let mut command = command(program);
    command
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let mut child = command
        .spawn()
        .with_context(|| format!("start {program}"))?;
    // Declared after `child`, so it drops first: the group goes before the leader is reaped.
    let _group = GroupKill(leader_group(&child));
    let mut stdin = child.stdin.take().context("no stdin")?;
    let stdout = child.stdout.take().context("no stdout")?;
    let read = async {
        stdin.write_all(input).await?;
        let mut lines = BufReader::new(stdout).lines();
        while let Some(line) = lines.next_line().await? {
            if answer(&line) {
                return Ok(line);
            }
        }
        Err(anyhow!("{program} exited without answering"))
    };
    tokio::time::timeout(duration, read)
        .await
        .map_err(|_| Failed::timed_out(program, duration))?
}

/// Stdout of a command that must exit 0 (or with a code in `accept`). Input is written from its
/// own task, alongside the wait: a child that answers while it reads (`check-ignore --stdin`)
/// fills its stdout pipe and stops reading, and a write finished before the wait began would then
/// never finish at all.
async fn output_of<I, S>(
    program: &str,
    args: I,
    duration: Duration,
    cwd: Option<&Path>,
    env: &[(&str, &str)],
    input: Option<Vec<u8>>,
    accept: &[i32],
) -> Result<Vec<u8>>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    output(invocation(program, args, duration, cwd, env, input, accept)).await
}

fn invocation<I, S>(
    program: &str,
    args: I,
    duration: Duration,
    cwd: Option<&Path>,
    env: &[(&str, &str)],
    input: Option<Vec<u8>>,
    accept: &[i32],
) -> Invocation
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    Invocation {
        program: program.to_owned(),
        args: args.into_iter().map(|arg| arg.as_ref().to_os_string()).collect(),
        cwd: cwd.map(Path::to_path_buf),
        env: env.iter().map(|(key, value)| (key.to_string(), value.to_string())).collect(),
        input,
        accept: accept.to_vec(),
        accept_printed: false,
        duration,
        output_limit: None,
    }
}

/// A verbose validator must not fill the embedded application's heap.
pub(crate) async fn run_in_bounded(
    program: &str, args: &[&str], duration: Duration, cwd: &Path, limit: usize,
) -> Result<String> {
    let request = Invocation {
        output_limit: Some(limit),
        ..invocation(program, args, duration, Some(cwd), &[], None, &[])
    };
    let stdout = output(request).await?;
    anyhow::ensure!(stdout.len() <= limit, "output exceeded {limit} bytes");
    Ok(String::from_utf8_lossy(&stdout).trim().to_owned())
}

async fn output(invocation: Invocation) -> Result<Vec<u8>> {
    let started = (invocation.program == "gh").then(std::time::Instant::now);
    let result = match SCRIPTED.try_with(Arc::clone) {
        Ok(runner) => runner.output(invocation).await,
        Err(_) => ProcessRunner.output(invocation).await,
    };
    if let Some(started) = started {
        metrics::record(started, result.is_err());
    }
    result
}

async fn spawn_output(invocation: Invocation) -> Result<Vec<u8>> {
    use tokio::io::AsyncWriteExt;
    let Invocation {
        program,
        args,
        cwd,
        env,
        input,
        accept,
        accept_printed,
        duration,
        output_limit,
    } = invocation;
    let mut command = command(&program);
    command
        .envs(env.iter().map(|(key, value)| (key.as_str(), value.as_str())))
        .args(&args)
        .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if let Some(cwd) = cwd {
        command.current_dir(cwd);
    }
    let mut child = command.spawn().map_err(|error| Failed {
        failure: Failure::Start,
        message: format!("start {program}: {error}"),
    })?;
    if let (Some(mut stdin), Some(input)) = (child.stdin.take(), input) {
        // A child that exits without reading it all breaks the pipe; its exit status says more.
        tokio::spawn(async move {
            let _ = stdin.write_all(&input).await;
        });
    }
    let output = wait_or_kill(&program, child, duration, output_limit).await?;
    let accepted = output.status.code().is_some_and(|code| accept.contains(&code))
        && !(accept_printed && output.stdout.trim_ascii().is_empty());
    if !output.status.success() && !accepted {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_owned();
        return Err(Failed {
            failure: Failure::Exited(output.status.code()),
            message: if stderr.is_empty() {
                format!("{program} exited {}", output.status)
            } else {
                stderr
            },
        }
        .into());
    }
    Ok(output.stdout)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn bounded_command_stops_at_overflow_without_waiting_for_exit() {
        async fn run(script: &str) -> Result<String> {
            run_in_bounded("/bin/sh", &["-c", script], Duration::from_secs(10), Path::new("/tmp"), 4).await
        }
        assert_eq!(run("printf 1234").await.unwrap(), "1234");
        for script in ["printf 12345; sleep 30", "printf 12345 >&2; sleep 30"] {
            let result = tokio::time::timeout(Duration::from_secs(3), run(script)).await.unwrap();
            assert!(result.unwrap_err().root_cause().to_string().contains("output exceeded"));
        }
    }

    /// The app's own programs are beside its executable; a backend that runs by itself has none, and a
    /// program is then found as before.
    #[test]
    fn a_program_is_the_apps_own_only_inside_the_app() {
        let app = Path::new("/Applications/Cascade.app/Contents");
        assert_eq!(helpers_of(&app.join("MacOS/Cascade")), Some(app.join("Helpers")));
        assert_eq!(helpers_of(Path::new("/usr/local/bin/cascade-backend")), None);
        assert_eq!(bundled("codex-acp"), None);
        assert_eq!(find("sh"), Some(PathBuf::from(resolve("sh", search_path()))));
    }

    /// The signals blocked on the calling thread, by number.
    fn blocked_here() -> Vec<i32> {
        // SAFETY: a null set leaves the mask as it is and only reads it into `mask`.
        let mut mask: libc::sigset_t = unsafe { std::mem::zeroed() };
        unsafe { libc::pthread_sigmask(libc::SIG_BLOCK, std::ptr::null(), &mut mask) };
        (1..32).filter(|signal| unsafe { libc::sigismember(&mask, *signal) } == 1).collect()
    }

    /// The host app runs the backend from a thread with SIGCHLD blocked, and a child starts with
    /// its spawner's mask: Codex, started so, never heard its hooks exit and a chat turn hung. A
    /// child of the backend starts with nothing blocked, spawned on the runtime or on the host's
    /// thread, which gets its own mask back afterwards.
    #[test]
    fn a_child_starts_with_no_signal_blocked_whatever_the_host_blocked() {
        // Perl prints its own blocked signals; `ps -o sigmask` reads 0 whatever the thread's.
        const BLOCKED: &str = "use POSIX; my $m = POSIX::SigSet->new; sigprocmask(SIG_BLOCK, POSIX::SigSet->new, $m); print join(',', grep { $m->ismember($_) } 1..31)";
        std::thread::spawn(|| {
            // SAFETY: a live set, as `sigaddset` and `pthread_sigmask` take it.
            unsafe {
                let mut chld: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut chld);
                libc::sigaddset(&mut chld, libc::SIGCHLD);
                libc::pthread_sigmask(libc::SIG_BLOCK, &chld, std::ptr::null_mut());
            }
            let unblocked = SignalsUnblocked::new();
            let runtime = runtime().unwrap();
            let on_runtime = runtime
                .block_on(async { tokio::spawn(run("perl", ["-e", BLOCKED], Duration::from_secs(10))).await.unwrap() })
                .unwrap();
            assert_eq!(on_runtime, "", "a child spawned on the runtime's threads");
            let on_host = runtime.block_on(run("perl", ["-e", BLOCKED], Duration::from_secs(10))).unwrap();
            assert_eq!(on_host, "", "a child spawned on the host's thread");
            drop(unblocked);
            assert_eq!(blocked_here(), vec![libc::SIGCHLD], "the host's thread has its mask back");
        })
        .join()
        .unwrap();
    }

    /// A failed command says how it failed, apart from its text: a caller tells a service that
    /// did not answer from a request that was refused without reading the message.
    #[tokio::test]
    async fn a_failed_command_says_whether_it_timed_out_exited_or_never_started() {
        let slow = run("sh", ["-c", "sleep 5"], Duration::from_millis(100)).await.unwrap_err();
        assert_eq!(Failure::of(&slow), Some(Failure::TimedOut));
        assert_eq!(slow.to_string(), "sh timed out after 0s");
        let refused = run("sh", ["-c", "echo no >&2; exit 3"], Duration::from_secs(5)).await.unwrap_err();
        assert_eq!(Failure::of(&refused), Some(Failure::Exited(Some(3))));
        assert_eq!(refused.to_string(), "no");
        let missing = run("/nonexistent/cascade-test-program", [""; 0], Duration::from_secs(5)).await.unwrap_err();
        assert_eq!(Failure::of(&missing), Some(Failure::Start));
        assert_eq!(Failure::of(&anyhow!("a reply that did not parse")), None);
        // A scripted failure is an exit unless the script says it timed out.
        let runner = Arc::new(ScriptedRunner::new().on("gh", |args| {
            Some(if args.is_empty() { Err("refused".into()) } else { Err(Failed::timed_out("gh", Duration::from_secs(20))) })
        }));
        let exited = scoped(runner.clone(), run("gh", [""; 0], Duration::from_secs(1))).await.unwrap_err();
        assert_eq!(Failure::of(&exited), Some(Failure::Exited(Some(1))));
        let timed_out = scoped(runner, run("gh", ["api"], Duration::from_secs(1))).await.unwrap_err();
        assert_eq!(Failure::of(&timed_out), Some(Failure::TimedOut));
        assert_eq!(timed_out.to_string(), "gh timed out after 20s");
    }

    #[tokio::test]
    async fn an_accepted_exit_with_nothing_printed_says_what_went_wrong() {
        let answered = run_accepting("sh", ["-c", "echo body; echo why >&2; exit 1"], None, Duration::from_secs(5), &[1]).await;
        assert_eq!(answered.unwrap(), "body");
        let failed = run_accepting("sh", ["-c", "echo why >&2; exit 1"], None, Duration::from_secs(5), &[1]).await;
        assert_eq!(failed.unwrap_err().to_string(), "why");
    }

    #[tokio::test]
    async fn a_scripted_runner_answers_in_place_of_a_process_and_keeps_what_was_asked() {
        let runner = Arc::new(ScriptedRunner::new().on("echo", |args| {
            args.iter().any(|arg| arg == "real").then(|| Ok(b"scripted\n".to_vec()))
        }));
        let answer = scoped(runner.clone(), run("echo", ["real"], Duration::from_secs(1))).await;
        assert_eq!(answer.unwrap(), "scripted");
        let refused = scoped(runner.clone(), run("echo", ["other"], Duration::from_secs(1))).await;
        assert!(refused.unwrap_err().to_string().contains("not scripted"));
        let asked = runner.asked.lock().unwrap();
        assert_eq!(asked.len(), 2);
        assert_eq!(asked[0].program, "echo");
        assert_eq!(asked[0].args, vec![OsString::from("real")]);
        // Outside the scope a process runs, as before.
        assert_eq!(run("echo", ["real"], Duration::from_secs(5)).await.unwrap(), "real");
    }

    #[test]
    fn socket_probe_reads_the_marked_value_past_rc_noise() {
        assert_eq!(
            socket_from_probe("Last login: today\nmotd\n<cascade-ssh>/tmp/agent.sock</cascade-ssh>\n"),
            Some("/tmp/agent.sock".to_owned())
        );
        assert_eq!(socket_from_probe("<cascade-ssh></cascade-ssh>\n"), None);
        assert_eq!(
            socket_from_probe("<cascade-ssh>relative.sock</cascade-ssh>"),
            None
        );
        assert_eq!(socket_from_probe("no marker at all"), None);
    }

    #[test]
    fn shell_socket_is_exported_only_when_it_is_new_and_live() {
        let probe = "<cascade-ssh>/tmp/agent.sock</cascade-ssh>";
        assert_eq!(
            choose_socket(probe, None, |_| true),
            Some("/tmp/agent.sock".to_owned())
        );
        assert_eq!(
            choose_socket(probe, Some("/tmp/agent.sock"), |_| true),
            None
        );
        assert_eq!(
            choose_socket(probe, Some("/var/run/other"), |_| false),
            None
        );
        assert_eq!(choose_socket("garbage", None, |_| true), None);
    }

    #[test]
    fn brief_run_returns_at_the_marker_while_a_grandchild_holds_the_pipe() {
        // `sleep` inherits stdout and outlives the shell: a read to end of file would wait 30s.
        let started = std::time::Instant::now();
        let output = run_briefly(
            "/bin/sh",
            &[
                "-c",
                "(sleep 30 &); printf '<cascade-ssh>/x</cascade-ssh>\\n'; sleep 30",
            ],
            Duration::from_secs(5),
        )
        .expect("marker read");
        assert!(String::from_utf8_lossy(&output).contains("</cascade-ssh>"));
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "{:?}",
            started.elapsed()
        );
    }

    #[test]
    fn brief_run_finds_a_marker_split_across_chunks_and_caps_runaway_output() {
        // 5000 bytes of noise pushes the marker past the first 4096-byte chunk.
        let output = run_briefly(
            "/bin/sh",
            &[
                "-c",
                "head -c 5000 /dev/zero | tr '\\0' x; printf '<cascade-ssh>/y</cascade-ssh>\\n'",
            ],
            Duration::from_secs(5),
        )
        .expect("marker read");
        assert_eq!(
            socket_from_probe(&String::from_utf8_lossy(&output)),
            Some("/y".to_owned())
        );
        let started = std::time::Instant::now();
        assert!(run_briefly(
            "/bin/sh",
            &["-c", "yes | head -c 3000000"],
            Duration::from_secs(5)
        )
        .is_none());
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "{:?}",
            started.elapsed()
        );
    }

    #[test]
    fn brief_run_gives_up_at_the_deadline_and_kills_the_group() {
        let started = std::time::Instant::now();
        assert!(run_briefly("/bin/sh", &["-c", "sleep 30"], Duration::from_millis(300)).is_none());
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "{:?}",
            started.elapsed()
        );
    }

    #[test]
    fn install_locations_are_appended_once_after_the_inherited_path() {
        assert_eq!(
            with_install_locations("/usr/bin:/bin", None),
            "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
        );
        assert_eq!(
            with_install_locations("/opt/homebrew/bin::/usr/bin", None),
            "/opt/homebrew/bin:/usr/bin:/usr/local/bin"
        );
    }

    // The agent CLIs' native installers put their launcher here, so a Finder launch finds them.
    #[test]
    fn per_user_install_directories_come_from_home() {
        assert_eq!(
            with_install_locations("/usr/bin", Some("/Users/me/")),
            "/usr/bin:/Users/me/.local/bin:/Users/me/.bun/bin:/Users/me/.cargo/bin:/opt/homebrew/bin:/usr/local/bin"
        );
        assert_eq!(
            with_install_locations("/Users/me/.local/bin:/usr/bin", Some("/Users/me")),
            "/Users/me/.local/bin:/usr/bin:/Users/me/.bun/bin:/Users/me/.cargo/bin:/opt/homebrew/bin:/usr/local/bin"
        );
        // Same directory, other spelling: appending it again would only cost a second lookup.
        assert_eq!(
            with_install_locations("/Users/me/.local/bin/:/usr/bin", Some("/Users/me")),
            "/Users/me/.local/bin/:/usr/bin:/Users/me/.bun/bin:/Users/me/.cargo/bin:/opt/homebrew/bin:/usr/local/bin"
        );
    }

    #[test]
    fn the_login_shell_path_is_read_past_rc_noise_and_keeps_absolute_entries() {
        let output = "motd\n<cascade-path>/Users/me/.nvm/versions/node/v22.1.0/bin:bin:/usr/bin</cascade-path>\n<cascade-ssh></cascade-ssh>\n";
        assert_eq!(
            path_from_probe(output).as_deref(),
            Some("/Users/me/.nvm/versions/node/v22.1.0/bin:/usr/bin")
        );
        assert_eq!(path_from_probe("<cascade-path></cascade-path>"), None);
        assert_eq!(path_from_probe("no marker"), None);
        // The socket still reads from the same output.
        assert_eq!(
            socket_from_probe("<cascade-path>/usr/bin</cascade-path>\n<cascade-ssh>/tmp/a.sock</cascade-ssh>\n").as_deref(),
            Some("/tmp/a.sock")
        );
    }

    #[test]
    fn version_managers_are_appended_after_everything_else() {
        let list = |dir: &str| -> Vec<String> {
            match dir {
                "/Users/me/.nvm/versions/node" => vec!["v9.11.2".into(), "v22.1.0".into(), "v20.18.0".into(), "junk".into()],
                "/opt/homebrew/opt" => vec!["node@20".into(), "node@22".into(), "openssl@3".into()],
                _ => vec![],
            }
        };
        let path = with_version_managers("/Users/me/.volta/bin:/usr/bin", Some("/Users/me"), &list);
        let entries: Vec<&str> = path.split(':').collect();
        assert_eq!(&entries[..2], ["/Users/me/.volta/bin", "/usr/bin"], "the shell's order wins");
        assert_eq!(entries.iter().filter(|e| **e == "/Users/me/.volta/bin").count(), 1);
        assert!(entries.contains(&"/Users/me/.asdf/shims"));
        assert!(entries.contains(&"/Users/me/.local/share/mise/shims"));
        assert!(entries.contains(&"/Users/me/.nvm/versions/node/v22.1.0/bin"), "{path}");
        assert!(entries.contains(&"/opt/homebrew/opt/node@22/bin"), "{path}");
        assert!(!path.contains("v9.11.2") && !path.contains("node@20"));
        // No home: only the Homebrew kegs.
        assert_eq!(with_version_managers("/usr/bin", None, &|_| vec![]), "/usr/bin");
    }

    // A program is resolved to its file before the spawn, so std never reaches for fork().
    #[tokio::test]
    async fn a_command_resolves_programs_against_the_search_path() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let tool = dir.path().join("cascade-path-probe");
        std::fs::write(&tool, "#!/bin/sh\necho found\n").unwrap();
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = format!("{}:/usr/bin:/bin", dir.path().display());

        assert_eq!(resolve("cascade-path-probe", &path), tool.as_os_str());
        // A path of its own is already spawnable, and may be relative to the CHILD's cwd.
        assert_eq!(resolve("./cascade-path-probe", &path), "./cascade-path-probe");
        // A directory on PATH is not a program, so it is no match. The answer is still a path,
        // never the bare name — a bare name is what makes std fork — and the spawn fails on it.
        std::fs::create_dir(dir.path().join("cascade-path-dir")).unwrap();
        let miss = resolve("cascade-path-dir", &path);
        assert_ne!(miss, "cascade-path-dir");
        assert!(Path::new(&miss).is_absolute(), "{miss:?}");
        // Nothing on PATH matches at all: still a path, and still where it would have been.
        let missing = resolve("cascade-path-probe", "/usr/bin:/bin");
        assert_eq!(missing, "/usr/bin/cascade-path-probe");
        // A file nobody may execute is not a match, and does not shadow the one further along.
        let blocked = tempfile::tempdir().unwrap();
        let shadow = blocked.path().join("cascade-path-probe");
        std::fs::write(&shadow, "#!/bin/sh\necho shadow\n").unwrap();
        std::fs::set_permissions(&shadow, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            resolve(
                "cascade-path-probe",
                &format!("{}:{}", blocked.path().display(), dir.path().display())
            ),
            tool.as_os_str()
        );

        // The property that keeps the app off fork(): what `command` spawns is always a path.
        for program in ["sh", "cascade-definitely-not-installed"] {
            let built = command(program);
            let spawned = Path::new(built.as_std().get_program());
            assert!(spawned.is_absolute(), "{program} spawned as {spawned:?}");
        }

        // And the resolved command still runs.
        let output = Command::new(resolve("cascade-path-probe", &path))
            .output()
            .await
            .unwrap();
        assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "found");
    }

    // A timed-out command must take its helpers with it. `git fetch` froze New Session for a
    // minute this way: git died, its `git-remote-https` child kept the output pipe open, and
    // the wait stayed pending. The marker file is the grandchild's proof of life.
    #[tokio::test]
    async fn a_timeout_kills_the_helpers_the_child_started() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("grandchild-survived");
        let script = format!(
            "(sleep 1; touch {}) & sleep 30",
            marker.display()
        );
        let started = std::time::Instant::now();
        let error = run("sh", ["-c", script.as_str()], Duration::from_millis(200))
            .await
            .expect_err("the command outlived its timeout");
        assert!(error.to_string().contains("timed out"), "{error}");
        // Returns on the timeout rather than waiting for the pipe the grandchild holds.
        assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(
            !marker.exists(),
            "the grandchild outlived the timeout and kept running"
        );
    }

    // A stdio server answers and then waits for more; the call returns on the answer and takes
    // the server down with it rather than leaving it waiting on a pipe nobody reads.
    #[tokio::test]
    async fn first_line_returns_the_answer_and_stops_the_server() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("server-survived");
        let script = format!(
            "read request; echo noise; echo \"re:$request\"; sleep 1; touch {}",
            marker.display()
        );
        let started = std::time::Instant::now();
        let line = first_line("sh", ["-c", script.as_str()], b"ping\n", Duration::from_secs(5), |line| {
            line.starts_with("re:")
        })
        .await
        .unwrap();
        assert_eq!(line, "re:ping");
        assert!(started.elapsed() < Duration::from_secs(1), "{:?}", started.elapsed());
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(!marker.exists(), "the server outlived its answer");
    }
}

/// `value` as one shell word, whatever it contains.
pub fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace(char::from(39), "'\"'\"'"))
}
