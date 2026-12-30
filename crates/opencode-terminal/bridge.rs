//! Cascade socket adapter for OpenCode's process-daemon crate. OpenCode owns
//! PTYs, child supervision, VT replies, checkpointing, replay and fanout.
use anyhow::{Result, anyhow, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD as BASE64};
use opencode_pty::{
    protocol::AttachmentRole,
    service::{CreatePty, StreamEvent, TerminalService},
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Read, Write},
    os::fd::{AsRawFd, OwnedFd},
    os::unix::{
        fs::{FileTypeExt, MetadataExt, OpenOptionsExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, RwLock, Weak,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

const REV: &str = "opencode-pty-9-vt";
const CHUNK: usize = 128 * 1024;
struct Shell {
    id: u64,
    info: Value,
    has_context: AtomicBool,
    // A second stop must wait for the first to finish reaping this shell.
    stopping: Mutex<()>,
    input: Mutex<Input>,
    // PTY bytes are replayed by offset. Resizes have no byte offset of their own.
    geometry: Mutex<()>,
}
#[derive(Default)]
struct Input {
    reservation: Option<Reservation>,
    // A timed-out request can still be inside a blocking PTY write.
    in_flight: Weak<Vec<u8>>,
}
struct Reservation {
    owner: Weak<u64>,
    agent: Option<i64>,
    expires: Instant,
}
struct Host {
    service: TerminalService,
    shells: Mutex<HashMap<String, Arc<Shell>>>,
    exited: crossbeam_channel::Sender<String>,
    // Quit drains the service exclusively. Individual creates and stops run concurrently.
    lifecycle: RwLock<()>,
    last_release: Mutex<Instant>,
    dir: PathBuf,
    browser: Option<PathBuf>,
}
type Output = Arc<Mutex<UnixStream>>;
const FRAME_TIMEOUT: Duration = Duration::from_secs(5);

// On macOS a timed-out write can return a short count. write_all would then
// start another full socket timeout for the rest of the same frame.
fn write_frame(socket: &mut UnixStream, mut bytes: &[u8]) -> std::io::Result<()> {
    let deadline = Instant::now() + FRAME_TIMEOUT;
    let mut shortened = false;
    loop {
        match socket.write(bytes) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(n) if n == bytes.len() => break,
            Ok(n) => bytes = &bytes[n..],
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(std::io::ErrorKind::TimedOut.into());
        }
        socket.set_write_timeout(Some(remaining))?;
        shortened = true;
    }
    if shortened {
        socket.set_write_timeout(Some(FRAME_TIMEOUT))?;
    }
    Ok(())
}

fn send(out: &Output, frame: Value) -> Result<()> {
    let mut bytes = serde_json::to_vec(&frame)?;
    bytes.push(b'\n');
    let mut socket = out.lock().unwrap();
    if let Err(error) = write_frame(&mut socket, &bytes) {
        // A partial frame or missed event requires a new checkpoint. Break
        // both halves before another producer can append to the broken feed.
        let _ = socket.shutdown(std::net::Shutdown::Both);
        return Err(error.into());
    }
    Ok(())
}
fn foreground(service: &TerminalService, shell: &Shell) -> Result<Value> {
    let pgid = service.foreground_group(shell.id)?;
    let pid = shell.info["pid"].as_i64().unwrap() as i32;
    let path = proc_path(pgid);
    let process = path.rsplit('/').next().unwrap_or("");
    Ok(
        json!({"pgid":pgid,"atShell":pgid==pid,"process":process,"processPath":path,
        "loginAgent":shell.info["loginAgent"],"subshell":path.is_empty() || path==proc_path(pid)}),
    )
}
// Run only on OpenCode's writer thread. The master shares its file status
// flags with the reader, so setting O_NONBLOCK would break ordinary reads.
// Reserved submissions recheck the foreground before every byte. Ordinary
// pastes use small batches, checking the deadline between writes.
fn submit_input(
    writer: &mut dyn Write,
    master: OwnedFd,
    reserved_shell: Option<i32>,
    agent: Option<i64>,
    deadline: Instant,
    mut data: &[u8],
) -> Result<()> {
    let fd = master.as_raw_fd();
    let mut poll = libc::pollfd {
        fd,
        events: libc::POLLOUT,
        revents: 0,
    };
    let mut checked = false;
    while !data.is_empty() {
        ensure!(Instant::now() < deadline, "submission stalled");
        match unsafe { libc::poll(&mut poll, 1, 10) } {
            -1 => {
                let error = std::io::Error::last_os_error();
                if error.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error.into());
            }
            0 => {}
            _ => ensure!(poll.revents == libc::POLLOUT, "terminal input unavailable"),
        }
        if let Some(shell) = reserved_shell {
            let current = unsafe { libc::tcgetpgrp(fd) };
            if let Some(expected) = agent {
                ensure!(
                    current > 1 && current != shell && i64::from(current) == expected,
                    "the launched agent is no longer in the foreground"
                );
                if !checked {
                    let path = proc_path(current);
                    ensure!(
                        !path.is_empty() && path != proc_path(shell),
                        "the launched agent is no longer in the foreground"
                    );
                    checked = true;
                }
            } else {
                ensure!(current == shell, "the shell is no longer in the foreground");
            }
        }
        if poll.revents == 0 {
            continue;
        }
        ensure!(Instant::now() < deadline, "submission stalled");
        let size = if reserved_shell.is_some() {
            1
        } else {
            data.len().min(256)
        };
        match writer.write(&data[..size]) {
            Ok(0) => bail!("terminal input writer made no progress"),
            Ok(n) => data = &data[n..],
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::Interrupted | std::io::ErrorKind::WouldBlock
                ) =>
            {
                continue;
            }
            Err(error) => return Err(error.into()),
        }
    }
    writer.flush()?;
    Ok(())
}

fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}
impl Host {
    fn create(&self, opts: &Value) -> Result<Value> {
        let pair = opts["pairKey"].as_str().unwrap_or("");
        let paired = opts["paired"].as_bool().unwrap_or(false);
        let name = format!("pty{:032x}", rand::random::<u128>());
        let program = opts["shell"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| std::env::var("SHELL").ok())
            .unwrap_or_else(|| "/bin/zsh".into());
        let mut args = vec!["-l".into(), "-i".into()];
        if let Some(values) = opts["loginArgv"].as_array() {
            // Rune supplies an argument vector, including potentially multiline
            // prompts. Never evaluate its contents or add them to shell history.
            ensure!(
                values
                    .first()
                    .and_then(Value::as_str)
                    .is_some_and(|v| matches!(v, "codex" | "claude")),
                "expected an agent"
            );
            // Interactive, as a startup command is: many people set PATH in .zshrc alone.
            args = vec![
                "-l".into(),
                "-i".into(),
                "-c".into(),
                opts["loginScript"].as_str().unwrap_or("exec \"$@\"").into(),
                "cascade".into(),
            ];
            // What the script takes before the agent and its arguments.
            args.extend(
                opts["loginLead"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(str::to_owned),
            );
            for value in values {
                args.push(
                    value
                        .as_str()
                        .ok_or_else(|| anyhow!("expected string argument"))?
                        .to_owned(),
                );
            }
        } else if let Some(line) = opts["startupCommand"].as_str() {
            ensure!(
                Path::new(&program).file_name().is_some_and(|v| v == "zsh")
                    && !line.trim().is_empty()
                    && !line.contains(['\r', '\n', '\0']),
                "expected a single zsh startup command"
            );
            let q = quote(line);
            args.extend(["-c".into(),format!("{{ print -sr -- {q}; fc -AI 2>/dev/null; eval {q}; }} always {{ exec {} -l -i; }}",quote(&program))]);
        }
        let cwd = opts["cwd"]
            .as_str()
            .ok_or_else(|| anyhow!("expected working directory"))?;
        // portable-pty otherwise silently substitutes the user's home directory.
        ensure!(
            Path::new(cwd).is_dir(),
            "working directory is missing or inaccessible: {cwd}"
        );
        let mut env = HashMap::new();
        if std::env::var("LANG").unwrap_or_default().is_empty() {
            env.insert("LANG".into(), "en_US.UTF-8".into());
        }
        env.insert("TERM".into(), "xterm-256color".into());
        env.insert("COLORTERM".into(), "truecolor".into());
        env.insert("CASCADE_RUN_ID".into(), name.clone());
        env.insert(
            "CASCADE_PORT_FILE".into(),
            self.dir
                .parent()
                .unwrap()
                .join(".server-port")
                .to_string_lossy()
                .into_owned(),
        );
        if let Ok(home) = std::env::var("HOME") {
            env.insert(
                "PATH".into(),
                format!(
                    "{home}/.cascade/bin:{}",
                    std::env::var("PATH").as_deref().unwrap_or("/usr/bin:/bin")
                ),
            );
        }
        if let Some(browser) = &self.browser {
            env.insert("BROWSER".into(), browser.to_string_lossy().into_owned());
        }
        let (cols, rows) = grid(&opts["geometry"])?;
        let _lifecycle = self.lifecycle.read().unwrap();
        let theme = serde_json::from_value(opts["theme"].clone())?;
        let p = self.service.create_pty_with_theme(
            CreatePty {
                program,
                args,
                cwd: cwd.into(),
                env,
                group_id: pair.into(),
                title: pair.into(),
                cols,
                rows,
            },
            theme,
        )?;
        let info = json!({"loginAgent":opts["loginArgv"][0],"id":name,"title":pair,"pid":p.pid,"created":p.started_at,"paired":paired,"pairKey":pair,"cwd":cwd,"hasContext":false});
        self.shells.lock().unwrap().insert(
            name.clone(),
            Arc::new(Shell {
                id: p.id,
                info: info.clone(),
                has_context: AtomicBool::new(false),
                stopping: Mutex::default(),
                input: Mutex::default(),
                geometry: Mutex::default(),
            }),
        );
        // Register after insertion. OpenCode also notifies us if a short-lived
        // shell already exited. Its actor must never join itself.
        let exited = self.exited.clone();
        let key = name.clone();
        if let Err(error) = self.service.on_pty_exit(p.id, move || {
            let _ = exited.send(key);
        }) {
            self.shells.lock().unwrap().remove(&name);
            let _ = self.service.terminate(p.id);
            return Err(error);
        }
        Ok(info)
    }
    // Only hold the registry for lookups and membership changes. Any service
    // call can wait for a busy PTY, including writes and foreground queries.
    fn shell(&self, name: &str) -> Result<Arc<Shell>> {
        self.shells
            .lock()
            .unwrap()
            .get(name)
            .cloned()
            .ok_or_else(|| anyhow!("terminal exited"))
    }
    fn write(&self, client: &Arc<u64>, name: &str, req: &Value) -> Result<Value> {
        let data = if let Some(b) = req["bytes"].as_str() {
            BASE64.decode(b)?
        } else {
            req["data"].as_str().unwrap_or("").as_bytes().to_vec()
        };
        let shell = self.shell(name)?;
        let agent = req["agentPgid"].as_i64();
        let part = req["linePart"].as_str();
        // A menu key or Escape is a single checked write, not a paste
        // followed by Return. Never leave the writer reserved for that key.
        let group = req["checkGroup"].as_i64();
        let leader = shell.info["pid"].as_i64().unwrap();
        if let Some(group) = group {
            ensure!(
                group > 1 && agent.is_none() && part.is_none(),
                "invalid input target"
            );
            ensure!(
                group != leader || shell.info["loginAgent"].is_string(),
                "no login agent"
            );
        }
        let reserved = agent.is_some() || part.is_some();
        // Never let a competing key wait through a failed paste. By the time
        // the lock clears, the foreground job may already have changed.
        let mut input = shell.input.try_lock().map_err(|_| anyhow!("inputBusy"))?;
        let submit = matches!(data.as_slice(), b"\r" | b"\t");
        let finish = part == Some("return") || (agent.is_some() && submit);
        if let Some(pending) = input
            .reservation
            .as_ref()
            .filter(|r| r.expires > Instant::now() && r.owner.strong_count() != 0)
        {
            ensure!(
                pending.owner.ptr_eq(&Arc::downgrade(client))
                    && finish
                    && pending.agent.is_some() == agent.is_some(),
                "inputBusy"
            );
            ensure!(submit, "invalid submission");
            let expected = pending.agent;
            input.reservation = None;
            ensure!(
                expected == agent,
                "the launched agent is no longer in the foreground"
            );
        } else {
            ensure!(!finish, "no matching submission in progress");
        }
        // Only one write per shell can be outstanding. Keep the reservation
        // lock until the writer confirms delivery or reports its error.
        ensure!(input.in_flight.strong_count() == 0, "inputBusy");
        ensure!(
            !data.is_empty() && data.len() <= 1024 * 1024,
            "invalid input length"
        );
        // Keys only for the program `foregroundPgid` leads, with no Return to follow: nothing is held for one.
        let only = req["foregroundPgid"].as_i64();
        let pid = (reserved || group.is_some() || only.is_some()).then_some(leader as i32);
        let expected = agent.or(only).or(group.filter(|&g| g != leader));
        let data = Arc::new(data);
        input.in_flight = Arc::downgrade(&data);
        let deadline = Instant::now() + Duration::from_secs(2);
        self.service
            .with_writer(shell.id, deadline, move |writer, fd| {
                submit_input(writer, fd, pid, expected, deadline, &data)
            })?;
        shell.has_context.store(true, Ordering::Release);
        input.reservation = (reserved && !finish).then(|| Reservation {
            owner: Arc::downgrade(client),
            agent,
            expires: Instant::now() + Duration::from_secs(5),
        });
        Ok(json!(true))
    }
    fn stop(&self, name: &str, unused: bool) -> Result<bool> {
        let _lifecycle = self.lifecycle.read().unwrap();
        let Ok(shell) = self.shell(name) else {
            return Ok(false);
        };
        let _stopping = shell.stopping.lock().unwrap();
        if !self.shells.lock().unwrap().contains_key(name) {
            return Ok(true);
        }
        // Retirement must exclude a concurrent first write. Explicit kill
        // must be able to interrupt a writer even if its queue is full.
        let _guard = unused.then(|| shell.input.lock().unwrap());
        if unused
            && (shell.info["paired"] != true
                || shell.has_context.load(Ordering::Acquire)
                || foreground(&self.service, &shell)?["atShell"] != true)
        {
            return Ok(false);
        }
        self.service.terminate(shell.id)?;
        self.shells.lock().unwrap().remove(name);
        *self.last_release.lock().unwrap() = Instant::now();
        Ok(true)
    }
}
fn grid(v: &Value) -> Result<(u16, u16)> {
    let cols = u16::try_from(v["cols"].as_u64().unwrap_or(100))?;
    let rows = u16::try_from(v["rows"].as_u64().unwrap_or(30))?;
    ensure!(
        (1..=4096).contains(&cols)
            && (1..=4096).contains(&rows)
            && cols as usize * rows as usize <= 1048576,
        "invalid grid"
    );
    Ok((cols, rows))
}
#[derive(Default)]
struct Feed {
    stop: AtomicBool,
    pause: AtomicBool,
}
struct Client {
    id: Arc<u64>,
    host: Arc<Host>,
    out: Output,
    feed: Arc<Feed>,
    capture: Option<(u64, Vec<u8>)>,
}
impl Drop for Client {
    fn drop(&mut self) {
        self.feed.stop.store(true, Ordering::Release);
    }
}
impl Client {
    fn snapshot(&mut self, name: &str) -> Result<Value> {
        let service = &self.host.service;
        let shell = self.host.shell(name)?;
        let id = shell.id;
        let geometry = shell.geometry.lock().unwrap();
        let snap = service.snapshot(id)?;
        let pty = snap.info.pty.unwrap();
        let stream = service.attach(
            id,
            snap.info.output_tail,
            format!("cascade-{}-{}", self.id, rand::random::<u64>()),
            AttachmentRole::Observer,
            false,
        )?;
        drop(geometry);
        ensure!(
            !stream.replay.truncated,
            "terminal advanced past checkpoint"
        );
        let token = rand::random::<u32>() as u64 + 1;
        let header = json!({"token":token,"revision":REV,"size":snap.checkpoint.len(),"chunkBytes":CHUNK,"cols":pty.cols,"rows":pty.rows,"seq":0,"stateSeq":0});
        self.capture = Some((token, snap.checkpoint));
        self.feed.stop.store(true, Ordering::Release);
        self.feed = Arc::default();
        let (out, name, feed) = (self.out.clone(), name.to_owned(), self.feed.clone());
        let host = self.host.clone();
        thread::spawn(move || {
            let mut seq = 0u64;
            let mut state = 0u64;
            let data = |seq: &mut u64, state: &mut u64, bytes: &[u8]| -> Result<()> {
                for chunk in bytes.chunks(CHUNK) {
                    *seq += 1;
                    *state += 1;
                    send(
                        &out,
                        json!({"ev":"data","id":name,"seq":*seq,"stateSeq":*state,"bytes":BASE64.encode(chunk)}),
                    )?;
                }
                Ok(())
            };
            if data(&mut seq, &mut state, &stream.replay.bytes).is_err() {
                return;
            }
            let mut offset = stream.replay.end_offset;
            while !feed.stop.load(Ordering::Acquire) {
                let event = stream.events.recv_timeout(Duration::from_millis(200));
                while feed.pause.load(Ordering::Acquire) && !feed.stop.load(Ordering::Acquire) {
                    thread::sleep(Duration::from_millis(10));
                }
                if feed.stop.load(Ordering::Acquire) {
                    return;
                }
                let result = match event {
                    Ok(StreamEvent::Output { start, end, bytes }) if start == offset => {
                        offset = end;
                        data(&mut seq, &mut state, &bytes)
                    }
                    Ok(StreamEvent::Resized { cols, rows, .. }) => {
                        state += 1;
                        send(
                            &out,
                            json!({"ev":"resize","id":name,"seq":seq,"stateSeq":state,"cols":cols,"rows":rows}),
                        )
                    }
                    Ok(StreamEvent::Exited(status)) => {
                        let _ = send(
                            &out,
                            json!({"ev":"exit","id":name,"exitCode":status.exit_code}),
                        );
                        return;
                    }
                    Ok(StreamEvent::Output { .. })
                    | Err(crossbeam_channel::RecvTimeoutError::Disconnected) => {
                        if feed.stop.load(Ordering::Acquire) {
                            return;
                        }
                        // Shutdown also disconnects the event stream. Wait for
                        // the stop to finish before deciding this is a lost feed.
                        let stopped = {
                            let _lifecycle = host.lifecycle.read().unwrap();
                            let _stopping = shell.stopping.lock().unwrap();
                            host.shell(&name).is_err()
                        };
                        if stopped {
                            let _ = send(&out, json!({"ev":"exit","id":name}));
                        } else {
                            let _ = out.lock().unwrap().shutdown(std::net::Shutdown::Both);
                        }
                        return;
                    }
                    _ => continue,
                };
                if result.is_err() {
                    return;
                }
            }
        });
        Ok(header)
    }
    fn request(&mut self, r: &Value) -> Result<Value> {
        let host = &self.host;
        let name = r["term"].as_str().unwrap_or("");
        Ok(match r["op"].as_str().unwrap_or("") {
            "hello" => {
                json!({"protocol":2,"pid":std::process::id(),"dataEncoding":"base64","acknowledgedInput":true,"snapshotRevision":REV,"startupCommand":true,"loginArgv":true})
            }
            "list" => {
                let shells = host.shells.lock().unwrap().clone();
                let mut list = vec![];
                for (name, s) in shells {
                    if s.stopping.try_lock().is_err() || host.service.running(s.id).unwrap_or(false)
                    {
                        let mut info = s.info.clone();
                        info["hasContext"] = json!(s.has_context.load(Ordering::Acquire));
                        list.push(info);
                    } else {
                        let _ = host.stop(&name, false);
                    }
                }
                json!(list)
            }
            "create" => host.create(&r["opts"])?,
            "theme" => {
                let theme = serde_json::from_value(r["theme"].clone())?;
                host.service.set_theme(host.shell(name)?.id, theme)?;
                json!(true)
            }
            "resize" => {
                let (cols, rows) = grid(r)?;
                let shell = host.shell(name)?;
                let _geometry = shell.geometry.lock().unwrap();
                host.service.resize(shell.id, cols, rows)?;
                json!(true)
            }
            "write" => host.write(&self.id, name, r)?,
            "foreground" => foreground(&host.service, host.shell(name)?.as_ref())?,
            "activeText" => json!(
                host.service
                    .read_rows(host.shell(name)?.id, None)?
                    .lines
                    .join("\n")
            ),
            // The same rows with the cursor's place, which tells what is written at a prompt from a suggestion shown there.
            "activeScreen" => {
                let rows = host.service.read_rows(host.shell(name)?.id, None)?;
                let cols = rows.process.pty.as_ref().map(|pty| pty.cols);
                json!({ "lines": rows.lines, "cursorX": rows.cursor_x, "cursorY": rows.cursor_y, "cols": cols })
            }
            "snapshotBegin" => self.snapshot(name)?,
            "snapshotRead" => {
                let (token, buf) = self
                    .capture
                    .as_ref()
                    .ok_or_else(|| anyhow!("no checkpoint"))?;
                let at = r["offset"]
                    .as_u64()
                    .ok_or_else(|| anyhow!("missing checkpoint offset"))?
                    as usize;
                ensure!(
                    r["token"] == *token && at < buf.len() && at % CHUNK == 0,
                    "invalid checkpoint request"
                );
                let end = (at + CHUNK).min(buf.len());
                json!({"token":token,"offset":at,"bytes":BASE64.encode(&buf[at..end]),"done":end==buf.len()})
            }
            "snapshotEnd" => {
                ensure!(
                    self.capture.as_ref().is_some_and(|v| r["token"] == v.0),
                    "invalid checkpoint"
                );
                self.capture = None;
                json!(true)
            }
            "flow" => {
                self.feed.pause.store(r["pause"] == true, Ordering::Release);
                json!(true)
            }
            "kill" | "retireUnusedShell" => json!(host.stop(name, r["op"] == "retireUnusedShell")?),
            "killAll" => {
                let _lifecycle = host.lifecycle.write().unwrap();
                let count = host.shells.lock().unwrap().len();
                // OpenCode starts every kill before joining any one child.
                host.service.shutdown();
                host.shells.lock().unwrap().clear();
                json!(count)
            }
            _ => bail!("unsupported OpenCode terminal operation"),
        })
    }
}
fn serve(host: Arc<Host>, stream: UnixStream) -> Result<()> {
    stream.set_write_timeout(Some(FRAME_TIMEOUT))?;
    let mut client = Client {
        id: Arc::new(rand::random()),
        host,
        out: Arc::new(Mutex::new(stream.try_clone()?)),
        feed: Arc::default(),
        capture: None,
    };
    let mut reader = BufReader::new(stream);
    let mut buf = Vec::new();
    loop {
        buf.clear();
        if reader
            .by_ref()
            .take(2 * 1024 * 1024)
            .read_until(b'\n', &mut buf)?
            == 0
        {
            return Ok(());
        }
        ensure!(buf.last() == Some(&b'\n'), "request too large");
        let r: Value = serde_json::from_slice(&buf)?;
        let result = client.request(&r);
        if let Some(id) = r.get("id") {
            let response = match result {
                Ok(value) => json!({"id":id,"ok":value}),
                Err(e) if e.to_string() == "inputBusy" => json!({"id":id,"code":"inputBusy"}),
                Err(e) => json!({"id":id,"err":e.to_string()}),
            };
            send(&client.out, response)?;
        }
    }
}
fn main() -> Result<()> {
    let path = PathBuf::from(
        std::env::var_os("CASCADE_PTYD_SOCK").ok_or_else(|| anyhow!("missing socket"))?,
    );
    let dir = PathBuf::from(
        std::env::args_os()
            .nth(1)
            .ok_or_else(|| anyhow!("missing data directory"))?,
    );
    // Foundation.Process may make us a process-group leader. Detach before
    // starting threads so the shell running a self-relaunch survives the app.
    if unsafe { libc::getpgrp() == libc::getpid() && libc::getsid(0) != libc::getpid() } {
        match unsafe { libc::fork() } {
            -1 => return Err(std::io::Error::last_os_error().into()),
            0 => {}
            _ => return Ok(()),
        }
    }
    if unsafe { libc::getsid(0) != libc::getpid() && libc::setsid() == -1 } {
        return Err(std::io::Error::last_os_error().into());
    }
    let mask = unsafe {
        std::env::remove_var("CASCADE_PTYD_SOCK");
        // A noninteractive launcher (e.g. an agent running the Debug build)
        // can suppress colour in its own logs. Start an independent interactive
        // terminal and let the user's shell startup files choose its colours.
        std::env::remove_var("NO_COLOR");
        libc::umask(0o077)
    };
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(path.with_extension("lock"))?;
    fs2::FileExt::try_lock_exclusive(&lock)?;
    if let Ok(m) = path.symlink_metadata() {
        ensure!(
            m.file_type().is_socket()
                && m.uid() == unsafe { libc::getuid() }
                && UnixStream::connect(&path).is_err(),
            "occupied socket"
        );
        std::fs::remove_file(&path)?;
    }
    let browser = install_browser(&dir, &path);
    let listener = UnixListener::bind(&path)?;
    // Only the daemon files are private. Shells inherit the launcher's umask.
    unsafe {
        libc::umask(mask);
    }
    let (exited, exits) = crossbeam_channel::unbounded();
    let host = Arc::new(Host {
        service: TerminalService::default(),
        shells: Mutex::default(),
        exited,
        lifecycle: RwLock::default(),
        last_release: Mutex::new(Instant::now()),
        dir,
        browser,
    });
    // One sleeping receiver covers attached and detached shells alike.
    let owner = Arc::downgrade(&host);
    thread::spawn(move || {
        for name in exits {
            let Some(host) = owner.upgrade() else { break };
            let _ = host.stop(&name, false);
        }
    });
    const IDLE: Duration = Duration::from_secs(30);
    loop {
        // Only the listener owns the host when all client and feed threads are gone.
        let idle = Arc::strong_count(&host) == 1 && host.shells.lock().unwrap().is_empty();
        let wait = if idle {
            IDLE.saturating_sub(host.last_release.lock().unwrap().elapsed())
        } else {
            IDLE
        };
        let mut fd = libc::pollfd {
            fd: listener.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: the listener stays open and fd describes one poll entry.
        let ready = unsafe { libc::poll(&mut fd, 1, wait.as_millis() as i32) };
        if ready < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err.into());
        }
        if ready == 0 {
            if idle && wait.is_zero() {
                std::fs::remove_file(&path)?;
                break;
            }
            continue;
        }
        let (stream, _) = listener.accept()?;
        let client = host.clone();
        thread::spawn(move || {
            let _ = serve(client.clone(), stream);
            *client.last_release.lock().unwrap() = Instant::now();
        });
    }
    Ok(())
}
fn proc_path(pid: libc::pid_t) -> String {
    let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let n =
        unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32) };
    if n <= 0 {
        return String::new();
    }
    String::from_utf8_lossy(&buf[..n as usize])
        .trim_end_matches('\0')
        .to_string()
}
fn install_browser(dir: &Path, sock: &Path) -> Option<PathBuf> {
    let port = dir.parent()?.join(".server-port");
    let quoted = format!("'{}'", port.to_str()?.replace('\'', "'\\''"));
    let script = r#"#!/bin/sh
# Installed by cascade-ptyd as BROWSER: opens a web URL in Cascade beside the terminal that asked.
case "$1" in
  http://*|https://*)
    port=$(cat PORT_FILE 2>/dev/null)
    if [ -n "$port" ] && [ -n "$CASCADE_RUN_ID" ] &&
      /usr/bin/curl -fs -m 2 -o /dev/null -G -X POST --data-urlencode "url=$1" --data-urlencode "runId=$CASCADE_RUN_ID" \
        "http://127.0.0.1:$port/api/hooks/open-url"; then
      exit 0
    fi;;
esac
exec /usr/bin/open "$@"
"#.replace("PORT_FILE", &quoted);
    let path = sock.with_extension("browser");
    let staged = sock.with_extension("browser.tmp");
    let written = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o700)
        .open(&staged)
        .and_then(|mut file| file.write_all(script.as_bytes()))
        .and_then(|_| std::fs::rename(&staged, &path));
    match written {
        Ok(()) => Some(path),
        Err(e) => {
            eprintln!("install browser helper {}: {e}", path.display());
            let _ = std::fs::remove_file(&staged);
            None
        }
    }
}
