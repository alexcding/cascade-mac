//! Client of the same OpenCode helper as the shipping Mac app. The checkpoint
//! and the live stream share a socket. Input uses its own acknowledged channel.
use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{
    io::{self, BufRead, BufReader},
    os::unix::{
        fs::{DirBuilderExt, PermissionsExt},
        net::UnixStream,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::Duration,
};

struct Connection {
    pid: u32,
    reader: BufReader<UnixStream>,
    events: Vec<Value>,
}
fn invalid(msg: impl Into<String>) -> io::Error {
    io::Error::other(msg.into())
}

fn helper() -> io::Result<PathBuf> {
    let bin = std::env::current_exe()?;
    if let Some(dir) = bin
        .parent()
        .and_then(Path::parent)
        .filter(|p| p.ends_with("Contents"))
    {
        return Ok(dir.join("Helpers/cascade-ptyd"));
    }
    Ok(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../macos/.build/opencode/cascade-ptyd"))
}
pub(crate) fn socket(dir: &Path) -> PathBuf {
    dir.join("rune-pty").join("service.sock")
}
/// An inspector must never start a helper to discover its footprint.
pub(crate) fn running_service(dir: &Path) -> Option<u32> {
    Connection::open(dir, false).ok().map(|c| c.pid)
}
impl Connection {
    fn open(dir: &Path, create: bool) -> io::Result<Self> {
        let path = socket(dir);
        let connect = || UnixStream::connect(&path);
        let stream = match connect() {
            Ok(s) => s,
            Err(e)
                if create
                    && matches!(
                        e.kind(),
                        io::ErrorKind::ConnectionRefused | io::ErrorKind::NotFound
                    ) =>
            {
                let folder = path.parent().unwrap();
                match std::fs::DirBuilder::new().mode(0o700).create(folder) {
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                    other => other?,
                }
                let metadata = folder.symlink_metadata()?;
                if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
                    return Err(invalid("Expected a private terminal directory"));
                }
                let mut child = Command::new(helper()?)
                    .arg(folder)
                    .env("CASCADE_PTYD_SOCK", &path)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()?;
                thread::spawn(move || {
                    let _ = child.wait();
                });
                let mut result = connect();
                for _ in 0..100 {
                    if result.is_ok() {
                        break;
                    }
                    thread::sleep(Duration::from_millis(25));
                    result = connect();
                }
                result?
            }
            Err(e) => return Err(e),
        };
        Self::handshake(stream, false)
    }
    fn handshake(stream: UnixStream, remote: bool) -> io::Result<Self> {
        stream.set_read_timeout(Some(Duration::from_secs(8)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;
        let mut client = Self {
            pid: 0,
            reader: BufReader::new(stream),
            events: vec![],
        };
        let hello = client.call(json!({"op":"hello"}))?;
        if hello["snapshotRevision"] != "opencode-pty-9-vt"
            || (!remote && hello["loginArgv"] != true)
        {
            return Err(invalid(
                "Incompatible terminal service. Rebuild Cascade Rune with bundle.sh.",
            ));
        }
        client.pid = hello["pid"]
            .as_u64()
            .and_then(|p| u32::try_from(p).ok())
            .filter(|p| *p > 0)
            .ok_or_else(|| invalid("Missing service PID"))?;
        Ok(client)
    }
    fn frame(&mut self) -> io::Result<Value> {
        let mut frame = Vec::new();
        self.reader
            .by_ref()
            .take(4 * 1024 * 1024)
            .read_until(b'\n', &mut frame)?;
        if frame.last() != Some(&b'\n') {
            return Err(invalid("Terminal connection lost"));
        }
        Ok(serde_json::from_slice(&frame)?)
    }
    fn call(&mut self, mut request: Value) -> io::Result<Value> {
        request["id"] = json!(1);
        let mut bytes = serde_json::to_vec(&request)?;
        bytes.push(b'\n');
        self.reader.get_mut().write_all(&bytes)?;
        loop {
            let mut frame = self.frame()?;
            if frame.get("ev").is_some() {
                if self.events.len() >= 256 {
                    return Err(invalid("Terminal backlog exceeded"));
                }
                self.events.push(frame);
                continue;
            }
            if frame.get("ok").is_some() {
                return Ok(frame["ok"].take());
            }
            return Err(invalid(
                frame["err"]
                    .as_str()
                    .or(frame["code"].as_str())
                    .unwrap_or("Invalid terminal response"),
            ));
        }
    }
    fn attach(&mut self, id: &str) -> io::Result<(u16, u16, Vec<u8>)> {
        let header = self.call(json!({"op":"snapshotBegin","term":id}))?;
        let token = &header["token"];
        let size = header["size"]
            .as_u64()
            .filter(|n| *n <= 64 * 1024 * 1024)
            .ok_or_else(|| invalid("Invalid terminal snapshot size"))? as usize;
        let mut buf = vec![];
        while buf.len() < size {
            let part = self.call(json!({"op":"snapshotRead","token":token,"offset":buf.len()}))?;
            let bytes = decode(&part)?;
            if bytes.is_empty() || buf.len() + bytes.len() > size {
                return Err(invalid("Invalid checkpoint length"));
            }
            buf.extend(bytes);
        }
        self.call(json!({"op":"snapshotEnd","token":token}))?;
        self.reader.get_ref().set_read_timeout(None)?;
        let (rows, cols) = geometry(&header)?;
        Ok((rows, cols, buf))
    }
}
fn geometry(v: &Value) -> io::Result<(u16, u16)> {
    let dimension = |key: &str| {
        v[key]
            .as_u64()
            .filter(|n| (1..=2048).contains(n))
            .map(|n| n as u16)
            .ok_or_else(|| invalid("Invalid terminal geometry"))
    };
    Ok((dimension("rows")?, dimension("cols")?))
}
fn decode(v: &Value) -> io::Result<Vec<u8>> {
    STANDARD
        .decode(field(v, "bytes"))
        .map_err(|e| invalid(e.to_string()))
}
// Never infer an empty daemon from a missing socket or a protocol failure.
pub fn unused(task: &cascade_backend::Session) -> bool {
    let Ok(mut service) = Connection::open(&api::data_dir(), false) else {
        return false;
    };
    let Ok(rows) = service.call(json!({"op":"list"})) else {
        return false;
    };
    rows.as_array().is_some_and(|rows| {
        rows.iter().all(|row| {
            let key = field(row, "pairKey");
            row["cwd"]
                .as_str()
                .is_some_and(|path| !Path::new(path).starts_with(&task.worktree))
                && key.strip_prefix("task:").unwrap_or(key) != task.id
        })
    })
}
pub fn existing(dir: &Path) -> Vec<Value> {
    Connection::open(dir, false)
        .and_then(|mut c| c.call(json!({"op":"list"})))
        .ok()
        .map(|v| list(&v).to_vec())
        .unwrap_or_default()
}
fn pair(page: &Page) -> String {
    match page {
        Page::Task(id) => id.clone(),
        Page::Chat(id) => format!("chat:{id}"),
        _ => unreachable!(),
    }
}
pub fn restore(s: &mut State, entries: Vec<Value>) {
    for info in entries {
        let key = field(&info, "pairKey");
        let page = if let Some(id) = key.strip_prefix("task:") {
            Page::Task(id.into())
        } else if let Some(id) = key.strip_prefix("chat:") {
            Page::Chat(id.into())
        } else if info["paired"] == true && !key.is_empty() && !key.contains(':') {
            Page::Task(key.into())
        } else {
            continue;
        };
        let Some(wake) = s.wake.get() else { return };
        s.shells
            .entry(page)
            .or_insert_with(|| start(api::data_dir(), key.into(), None, wake.clone(), None));
    }
}
pub fn spawn(
    page: &Page,
    cmd: CommandBuilder,
    wake: rune::Waker,
    handoff: Option<PathBuf>,
) -> Terminal {
    start(api::data_dir(), pair(page), Some(cmd), wake, handoff)
}
pub(crate) fn start(
    dir: PathBuf,
    key: String,
    cmd: Option<CommandBuilder>,
    wake: rune::Waker,
    handoff: Option<PathBuf>,
) -> Terminal {
    run(wake, move |rx, tx, wake| {
        serve(&dir, key, cmd, handoff, rx, tx, wake)
    })
}

// Each relay accepts one connection. Both must discover the same paired
// terminal independently before sending any operation that names it.
pub fn remote(paths: [PathBuf; 2], key: String, wake: rune::Waker) -> Terminal {
    run(wake, move |rx, tx, wake| {
        let [control, events] = paths;
        let connect = |path| -> io::Result<_> {
            let mut conn = Connection::handshake(UnixStream::connect(path)?, true)?;
            let entries = conn.call(json!({"op":"list"}))?;
            let entry = list(&entries)
                .iter()
                .find(|e| e["paired"] == true && e["pairKey"] == key)
                .ok_or_else(|| invalid("Open this session on the paired Mac first."))?;
            let id = entry["id"]
                .as_str()
                .filter(|id| !id.is_empty())
                .ok_or_else(|| invalid("Open this session on the paired Mac first."))?;
            let pid = entry["pid"]
                .as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .unwrap_or(0);
            Ok((conn, id.to_owned(), pid))
        };
        let (mut client, id, leader) = connect(control)?;
        let (feed, attached, other_leader) = connect(events)?;
        if attached != id || leader != other_leader || client.pid != feed.pid {
            return Err(invalid("Terminal changed. Reconnect to continue."));
        }
        // Agents launched by Rune replace the login shell. The native Mac
        // host launches them in a child process group. Pin the exact group
        // once, and keep ordinary Terminal usable if we cannot identify it.
        let fg = client.call(json!({"op":"foreground","term":id}))?;
        let agent = peer_agent(&fg, leader);
        stream(
            client,
            feed,
            id,
            Attachment::Peer { leader, agent },
            rx,
            tx,
            wake,
        )
    })
}
fn run(
    wake: rune::Waker,
    serve: impl FnOnce(mpsc::Receiver<Input>, &mpsc::SyncSender<Output>, &rune::Waker) -> io::Result<()>
    + Send
    + 'static,
) -> Terminal {
    let (input, rx) = mpsc::channel();
    let (tx, output) = mpsc::sync_channel(64);
    let worker = thread::spawn(move || {
        let result = serve(rx, &tx, &wake);
        if let Err(e) = result {
            let _ = tx.send(Output::Lost(format!("Terminal service. {e}")));
            wake()
        }
    });
    Terminal {
        worker: Some(worker),
        ..Terminal::new(input, output)
    }
}

fn serve(
    dir: &Path,
    key: String,
    cmd: Option<CommandBuilder>,
    handoff: Option<PathBuf>,
    rx: mpsc::Receiver<Input>,
    tx: &mpsc::SyncSender<Output>,
    wake: &rune::Waker,
) -> io::Result<()> {
    let mut client = Connection::open(dir, cmd.is_some())?;
    let entries = client.call(json!({"op":"list"}))?;
    let existing = list(&entries)
        .iter()
        .find(|e| e["pairKey"] == key)
        .or_else(|| {
            list(&entries)
                .iter()
                .find(|e| field(e, "pairKey").strip_prefix("task:") == Some(key.as_str()))
        });
    let info = if let Some(entry) = existing {
        if let Some(cmd) = &cmd
            && cmd.get_cwd().and_then(|v| v.to_str()) != entry["cwd"].as_str()
        {
            return Err(invalid(
                "The recovered terminal belongs to a different checkout",
            ));
        }
        entry.clone()
    } else {
        let mut cmd = cmd.ok_or_else(|| invalid("Terminal ended before reattachment"))?;
        if let Some(path) = handoff {
            cmd.args(["--", &handoff_text(dir, &path)?])
        }
        let argv = cmd.get_argv();
        let mut opts = json!({"cwd":cmd.get_cwd().and_then(|v|v.to_str()),"shell":argv[0].to_str(),"paired":!key.starts_with("chat:"),"pairKey":key,"geometry":{"rows":32,"cols":96}});
        if argv.len() > 2 {
            if argv.len() < 7 || argv[5] != "cascade" {
                return Err(invalid("Unsupported login command"));
            }
            // The service goes by the agent's name coming first, so what a script takes
            // ahead of it is sent apart. A service from before that starts the agent plain.
            let words = |of: &[std::ffi::OsString]| {
                json!(of.iter().map(|a| a.to_string_lossy()).collect::<Vec<_>>())
            };
            let agent = 6 + usize::from(argv[4] != equip::PLAIN);
            if agent > 6 {
                opts["loginScript"] = json!(argv[4].to_str());
                opts["loginLead"] = words(&argv[6..agent]);
            }
            opts["loginArgv"] = words(argv.get(agent..).unwrap_or_default())
        }
        client.call(json!({"op":"create","opts":opts}))?
    };
    let id = field(&info, "id").to_owned();
    let feed = Connection::open(dir, false)?;
    let pid = info["pid"].as_u64().unwrap_or_default() as u32;
    stream(
        client,
        feed,
        id,
        Attachment::Local {
            pid,
            recovered: existing.is_some(),
        },
        rx,
        tx,
        wake,
    )
}

#[derive(Clone, Copy)]
enum Attachment {
    Local {
        pid: u32,
        recovered: bool,
    },
    Peer {
        leader: u32,
        agent: Option<PeerAgent>,
    },
}
fn peer_agent(fg: &Value, leader: u32) -> Option<PeerAgent> {
    let group = u32::try_from(fg["pgid"].as_u64()?).ok()?;
    if group < 2 || leader < 2 {
        return None;
    }
    let login = fg["atShell"].as_bool()?;
    let agent = if login && group == leader {
        Agent::for_cli(field(fg, "loginAgent"))?
    } else if !login && group != leader && fg["subshell"] == false {
        Agent::for_cli(field(fg, "process"))?
    } else {
        return None;
    };
    Some(PeerAgent {
        agent,
        group,
        login,
    })
}
fn verify_peer(
    client: &mut Connection,
    id: &str,
    leader: u32,
    expected: PeerAgent,
) -> io::Result<()> {
    let fg = client.call(json!({"op":"foreground","term":id}))?;
    if peer_agent(&fg, leader) == Some(expected) {
        Ok(())
    } else {
        Err(invalid("The paired agent is no longer in the foreground."))
    }
}

// loginArgv replaces the login shell with the agent via exec. Its process
// group is the PTY leader. linePart reserves the writer across the paste
// and Return and checks that group before every byte of both writes.
fn check_agent(
    client: &mut Connection,
    id: &str,
    agent: Agent,
    pid: u32,
    paste: Option<&str>,
) -> io::Result<()> {
    let fg = client.call(json!({"op":"foreground","term":id}))?;
    let expected = match agent {
        Agent::Shell => {
            fg["loginAgent"].is_null()
                && matches!(
                    fg["process"].as_str(),
                    Some("zsh" | "bash" | "sh" | "fish" | "dash" | "ksh")
                )
        }
        _ => fg["loginAgent"] == agent.cli(),
    };
    if pid < 2 || fg["pgid"] != pid || !expected || fg["atShell"] != true {
        return Err(invalid("The original agent is no longer in the foreground"));
    }
    write_line(client, id, paste, None, "\r")
}
fn write_line(
    client: &mut Connection,
    id: &str,
    paste: Option<&str>,
    group: Option<u32>,
    submit: &str,
) -> io::Result<()> {
    let Some(paste) = paste else { return Ok(()) };
    let request = |text: &str, part: &str| match group {
        Some(pgid) => json!({"op":"write","term":id,"agentPgid":pgid,"data":text}),
        None => json!({"op":"write","term":id,"linePart":part,"data":text}),
    };
    client.call(request(paste, "text"))?;
    // A paste and Return in the same read can leave an unsent draft.
    thread::sleep(Duration::from_millis(if paste.contains('\n') {
        600
    } else {
        150
    }));
    client.call(request(submit, "return"))?;
    Ok(())
}

fn stream(
    mut client: Connection,
    mut feed: Connection,
    id: String,
    attachment: Attachment,
    rx: mpsc::Receiver<Input>,
    tx: &mpsc::SyncSender<Output>,
    wake: &rune::Waker,
) -> io::Result<()> {
    let (rows, cols, bytes) = feed.attach(&id)?;
    let local = matches!(attachment, Attachment::Local { .. });
    let ready = if let Attachment::Local { pid, recovered } = attachment {
        Output::Attached {
            recovered,
            service: client.pid,
            id: id.clone(),
            pid,
            rows,
            cols,
            bytes,
        }
    } else {
        let Attachment::Peer { agent, .. } = attachment else {
            unreachable!()
        };
        if tx.send(Output::RemoteReady(id.clone(), agent)).is_err() {
            return Ok(());
        }
        Output::Remote { rows, cols, bytes }
    };
    if tx.send(ready).is_err() {
        return Ok(());
    }
    wake();
    let socket = feed.reader.get_ref().try_clone()?;
    let notify = wake.clone();
    let sender = tx.clone();
    thread::spawn(move || {
        let mut early = std::mem::take(&mut feed.events).into_iter();
        let mut seq = 0;
        let reason = loop {
            let event = match early.next().map(Ok).unwrap_or_else(|| feed.frame()) {
                Ok(e) => e,
                Err(_) => break "Connection lost. Reattach to restore the terminal.",
            };
            if event["ev"] == "exit" {
                let _ = sender.send(Output::Exit("Process finished".into()));
                notify();
                return;
            }
            seq += 1;
            if event["stateSeq"] != seq {
                break "Terminal stream interrupted. Reattach to recover.";
            }
            if !local && event["ev"] == "resize" {
                let Ok((rows, cols)) = geometry(&event) else {
                    break "Invalid terminal size";
                };
                if sender
                    .send(Output::Remote {
                        rows,
                        cols,
                        bytes: vec![],
                    })
                    .is_err()
                {
                    return;
                }
                notify()
            } else if event["ev"] == "data" {
                let Ok(bytes) = decode(&event) else {
                    break "Invalid terminal output";
                };
                if sender.send(Output::Bytes(bytes)).is_err() {
                    return;
                }
                notify()
            }
        };
        let _ = sender.send(Output::Lost(reason.into()));
        notify()
    });
    let result = (|| -> io::Result<()> {
        for message in rx {
            match message {
                Input::CheckAgent {
                    agent,
                    pid,
                    action,
                    ack,
                } => {
                    let verified = match attachment {
                        Attachment::Local { pid: current, .. } if current == pid => {
                            check_agent(&mut client, &id, agent, pid, None).map(|_| None)
                        }
                        Attachment::Peer {
                            leader,
                            agent: Some(expected),
                        } if expected.group == pid && expected.agent == agent => {
                            verify_peer(&mut client, &id, leader, expected)
                                .map(|_| (!expected.login).then_some(pid))
                        }
                        _ => Err(invalid("Agent changed.")),
                    };
                    let delivered = verified.and_then(|group| match action {
                        AgentInput::Verify => Ok(()),
                        AgentInput::Submit(text, submit) => {
                            write_line(&mut client, &id, Some(&text), group, submit)
                        }
                        AgentInput::Keys(bytes) => client
                            .call(json!({"op":"write","term":id,"checkGroup":pid,
                                      "bytes":STANDARD.encode(bytes)}))
                            .map(|_| ()),
                    });
                    let _ = ack.send(delivered.is_ok());
                    wake();
                }
                Input::Keys(bytes) => {
                    for part in bytes.chunks(64 * 1024) {
                        client
                            .call(json!({"op":"write","term":id,"bytes":STANDARD.encode(part)}))?;
                    }
                }
                Input::Resize(_) if !local => continue,
                Input::Stop if !local => break,
                Input::Resize(dim) => {
                    client
                        .call(json!({"op":"resize","term":id,"rows":dim.rows,"cols":dim.cols}))?;
                }
                Input::Stop => {
                    client.call(json!({"op":"kill","term":id}))?;
                    let _ = tx.send(Output::Exit("Stopped".into()));
                    wake();
                    break;
                }
                Input::Detach => break,
            }
        }
        Ok(())
    })();
    let _ = socket.shutdown(std::net::Shutdown::Both);
    result
}

#[cfg(test)]
mod tests;
