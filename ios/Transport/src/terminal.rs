//! Each view owns one attachment. Coalesce rendered screens, never input or PTY bytes.
use super::{client, identity, stream::MobileStream, Mac, Sink};
use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::StreamExt;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr},
    num::NonZeroU16,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt},
    sync::mpsc,
    time::{timeout, Instant},
};
use super::compression::{self, Records};
use tokio_util::codec::FramedRead;
const LINE: usize = 1024 * 1024;

#[derive(Deserialize)]
pub(super) struct Target {
    mac: Mac,
    task: String,
    run: String,
}

pub(super) enum Input {
    Key(String),
    Line(String),
}

enum Delivery {
    Paste(u64),
    Settling,
    Return(u64),
}

const DELIVERY_ERROR: &str =
    "Input may have been partially delivered. Check Terminal before retrying.";

struct Display {
    parser: vt100::Parser,
    seq: u64,
    truncated: bool,
}

impl Display {
    fn resize(&mut self, frame: &Value) {
        let dimension = |key: &str, fallback| {
            NonZeroU16::new(frame[key].as_u64().unwrap_or(fallback).clamp(1, 512) as u16).unwrap()
        };
        self.parser
            .set_size(dimension("rows", 24), dimension("cols", 80));
    }

    fn apply(&mut self, frame: &Value, replay: bool) -> Result<()> {
        let seq = frame["seq"]
            .as_u64()
            .context("Missing terminal sequence.")?;
        if !replay {
            if seq <= self.seq {
                return Ok(());
            }
            ensure!(
                seq == self.seq + 1,
                "Terminal output was interrupted. Reconnect to refresh."
            );
        } else {
            self.resize(frame);
            self.truncated = frame["truncated"] == true;
        }
        self.parser.process(
            &STANDARD.decode(
                frame["bytes"]
                    .as_str()
                    .context("Missing terminal output.")?,
            )?,
        );
        self.seq = seq;
        Ok(())
    }

    fn render(&self) -> Value {
        let screen = self.parser.screen();
        let text = screen
            .rows(0, screen.size().1.get())
            .collect::<Vec<_>>()
            .join("\n");
        let grid = text.trim_end_matches('\n');
        let mut result = json!({"text":grid, "truncated":self.truncated});
        // Only undo soft line breaks recorded by the emulator. Explicit newlines stay.
        if (0..screen.size().0.get()).any(|row| screen.row_wrapped(row)) {
            result["reflow"] = Value::String(screen.contents());
        }
        result
    }
}

async fn send(out: &mut (impl AsyncWrite + Unpin), value: Value) -> Result<()> {
    send_record(out, value, false).await
}

async fn send_record(out: &mut (impl AsyncWrite + Unpin), value: Value, packed: bool) -> Result<()> {
    let mut frame = serde_json::to_vec(&value)?;
    frame.push(b'\n');
    let encoded = if packed { compression::terminal(&frame) } else { None };
    timeout(Duration::from_secs(5), async {
        out.write_all(encoded.as_deref().unwrap_or(&frame)).await?;
        out.flush().await
    })
    .await??;
    Ok(())
}

// The last attach replays all output up to its sequence number.
async fn before_replay(
    lines: &mut FramedRead<impl AsyncRead + Unpin, Records>,
    id: u64,
) -> Result<Value> {
    loop {
        let frame: Value =
            serde_json::from_slice(&lines.next().await.context("Terminal disconnected.")??)?;
        ensure!(frame["ev"] != "inputError", DELIVERY_ERROR);
        if frame["id"] == id {
            return Ok(frame);
        }
    }
}

async fn attach(
    stream: impl AsyncRead + AsyncWrite + Unpin,
    packed: bool,
    target: Target,
    mut keys: mpsc::Receiver<Input>,
    publish: impl Fn(Value),
) -> Result<()> {
    let (reader, mut writer) = tokio::io::split(stream);
    let mut lines = FramedRead::new(reader, Records::new(packed, LINE));
    let mut display = Display {
        parser: vt100::Parser::default(),
        seq: 0,
        truncated: false,
    };
    timeout(Duration::from_secs(10), async {
        send(&mut writer, json!({"op":"list","id":1})).await?;
        check_session(&before_replay(&mut lines, 1).await?, &target)?;
        let attach = json!({"op":"attach","id":2,"term":target.run});
        send(&mut writer, attach.clone()).await?;
        let mut replay = before_replay(&mut lines, 2).await?;
        ensure!(replay["ok"]["live"] == true, "Terminal is no longer live.");

        // Older daemons only report grid dimensions in a snapshot header. Never
        // download the Ghostty snapshot itself or resize the Mac from this client.
        if !replay["ok"]["cols"].is_number() || !replay["ok"]["rows"].is_number() {
            send(&mut writer, json!({"op":"hello","id":3})).await?;
            let hello = before_replay(&mut lines, 3).await?;
            if let Some(revision) = hello["ok"]["snapshotRevision"].as_str() {
                send(
                    &mut writer,
                    json!({"op":"hello","snapshotRevision":revision,"id":4}),
                )
                .await?;
                if before_replay(&mut lines, 4).await?["ok"].is_object() {
                    send(
                        &mut writer,
                        json!({"op":"snapshotBegin","id":5,"term":target.run}),
                    )
                    .await?;
                    let header = before_replay(&mut lines, 5).await?;
                    if let Some(token) = header["ok"]["token"].as_u64() {
                        send(
                            &mut writer,
                            json!({"op":"snapshotEnd","token":token,"id":6}),
                        )
                        .await?;
                        before_replay(&mut lines, 6).await?;
                    }
                    replay["ok"]["cols"] = header["ok"]["cols"].clone();
                    replay["ok"]["rows"] = header["ok"]["rows"].clone();
                }
            }
            // Cover all bytes received while asking for dimensions.
            send(&mut writer, attach).await?;
            let mut fresh = before_replay(&mut lines, 2).await?;
            ensure!(fresh["ok"]["live"] == true, "Terminal is no longer live.");
            for key in ["cols", "rows"] {
                if fresh["ok"][key].is_null() {
                    fresh["ok"][key] = replay["ok"][key].take();
                }
            }
            replay = fresh;
        }
        display.apply(&replay["ok"], true)
    })
    .await
    .context("Terminal did not answer.")??;
    let mut dirty = true;
    let mut tick = tokio::time::interval(Duration::from_millis(50));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut request_id = 2u64;
    let mut completed = 0u64;
    let mut delivery = None;
    let mut deadline = Instant::now();
    let ack_timeout = Duration::from_secs(10);
    loop {
        tokio::select! {
            _ = tick.tick(), if dirty => {
                let mut frame = display.render();
                // A later screen can replace this one before Swift reads it.
                frame["completedLines"] = json!(completed);
                publish(frame);
                dirty = false;
            }
            key = keys.recv(), if delivery.is_none() => {
                let Some(key) = key else {return Ok(())};
                request_id += 1;
                let data = match key {
                    Input::Key(data) => data,
                    Input::Line(text) => {
                        delivery = Some(Delivery::Paste(request_id));
                        deadline = Instant::now() + ack_timeout;
                        if display.parser.screen().bracketed_paste() {
                            format!("\x1b[200~{text}\x1b[201~")
                        } else {
                            text
                        }
                    }
                };
                let mut request = json!({"op":"write","id":request_id,"term":target.run,"data":data});
                if delivery.is_some() {
                    request["linePart"] = json!("paste");
                }
                send_record(&mut writer, request, packed).await.context(DELIVERY_ERROR)?;
            }
            _ = tokio::time::sleep_until(deadline), if delivery.is_some() => {
                ensure!(matches!(delivery, Some(Delivery::Settling)), DELIVERY_ERROR);
                request_id += 1;
                send(&mut writer, json!({"op":"write","id":request_id,"term":target.run,"linePart":"return","data":"\r"})).await.context(DELIVERY_ERROR)?;
                delivery = Some(Delivery::Return(request_id));
                deadline = Instant::now() + ack_timeout;
            }
            line = lines.next() => {
                let event: Value = serde_json::from_slice(&line.context(DELIVERY_ERROR)?.context(DELIVERY_ERROR)?)?;
                ensure!(event.get("err").is_none(), DELIVERY_ERROR);
                if event.get("ok").is_some() {
                    match delivery {
                        Some(Delivery::Paste(id)) if event["id"] == id => {
                            delivery = Some(Delivery::Settling);
                            deadline = Instant::now() + Duration::from_millis(150);
                        }
                        Some(Delivery::Return(id)) if event["id"] == id => {
                            delivery = None;
                            completed += 1;
                            dirty = true;
                        }
                        _ => {}
                    }
                    continue;
                }
                if event["id"] != target.run {continue}
                match event["ev"].as_str() {
                    Some("data") => display.apply(&event, false)?,
                    Some("resize") => display.resize(&event),
                    Some("inputError") => bail!(DELIVERY_ERROR),
                    Some("exit") if delivery.is_some() => bail!(DELIVERY_ERROR),
                    Some("exit") => bail!("The terminal ended."),
                    _ => continue,
                }
                dirty = true;
            }
        }
    }
}

async fn open(mac: &Mac) -> Result<client::Upgraded> {
    let stream = client::upgrade(
        &mac.address,
        identity::pinned_client_config(&mac.id)?,
        "/api/terminal",
        "cascade-pty",
        &mac.token,
    )
    .await?
    .map_err(|status| anyhow::anyhow!("Terminal unavailable ({status})."))?;
    Ok(stream)
}

pub(super) async fn connect(
    target: Target,
    keys: mpsc::Receiver<Input>,
    sink: &Sink,
) -> Result<()> {
    let stream = open(&target.mac).await?;
    attach(stream.io, stream.packed, target, keys, |frame| sink.send(Ok(frame))).await
}

/// # Safety
/// Requires a live handle and C string for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn cascade_terminal_write(
    handle: &MobileStream,
    data: *const c_char,
    line: bool,
) -> bool {
    let Ok(data) = CStr::from_ptr(data).to_str() else {
        return false;
    };
    if data.len() > 8192 {
        return false;
    }
    let input = if line {
        if data.is_empty() || data.chars().any(char::is_control) {
            return false;
        }
        Input::Line(data.to_owned())
    } else {
        Input::Key(data.to_owned())
    };
    handle
        .input
        .as_ref()
        .is_some_and(|tx| tx.try_send(input).is_ok())
}

fn check_session(list: &Value, target: &Target) -> Result<()> {
    ensure!(
        list["id"] == 1
            && list["ok"]
                .as_array()
                .is_some_and(|terms| terms.iter().any(|t| t["paired"] == true
                    && t["pairKey"] == target.task
                    && t["id"] == target.run)),
        "This terminal has ended. Refresh the task list."
    );
    Ok(())
}

// A direct terminal keystroke is never a fallback for a refused chat message.
fn launched_agent(state: &Value, run: &str) -> Result<i64> {
    ensure!(
        state["runId"] == run && state["live"] == true,
        "The task changed. Reopen it from the task list."
    );
    state["agentPgid"].as_i64().filter(|id| *id > 0).context(
        "This Mac can’t verify the launched agent. Update Cascade on the Mac or use Terminal.",
    )
}

// Older Macs have only the hook report. Keep the original idle requirement.
fn agent(state: &Value, run: &str) -> Result<i64> {
    let pid = launched_agent(state, run)?;
    ensure!(
        state["asking"] == false && state["needsInput"] == false,
        "Check Terminal for a question or approval before sending."
    );
    ensure!(
        state["busy"] == false && state["idle"] == true,
        "This Mac hasn’t confirmed an idle prompt. Update Cascade on the Mac or use Terminal."
    );
    Ok(pid)
}

#[derive(Deserialize, PartialEq, Debug)]
#[serde(rename_all = "camelCase")]
struct Prompt {
    run_id: String,
    agent_pgid: i64,
    revision: String,
    busy: bool,
    asking: bool,
    ready: bool,
    #[serde(default)]
    screen_working: bool,
    #[serde(default)]
    draft: bool,
}

impl Prompt {
    async fn read(target: &Target, pid: i64, pasted: Option<&str>) -> Result<Self> {
        let mut command =
            json!({"op":"agent-prompt","task":target.task,"args":{"runId":target.run}});
        // Even a one-line paste must be identified in the live composer before Return.
        if let Some(text) = pasted {
            command["args"]["pasted"] = json!(text);
        }
        let reply = super::command_result(&target.mac, &command).await?;
        let prompt: Self = serde_json::from_value(reply)?;
        ensure!(
            prompt.run_id == target.run && prompt.agent_pgid == pid,
            "The task changed. Reopen it from the task list."
        );
        Ok(prompt)
    }

    fn before_paste(&self, text: &str) -> Result<()> {
        // The reserved PTY writer only supports Return, not agent-specific
        // queue keys. Never paste a command that might require another key.
        ensure!(
            !(self.busy || self.screen_working) || !text.trim_start().starts_with('/'),
            "Wait for the agent to finish before sending a slash command."
        );
        ensure!(
            !self.draft,
            "There’s already text in the agent’s prompt. Check Terminal before sending."
        );
        ensure!(
            self.ready,
            "The Mac can’t see an agent input prompt. Open Terminal to check what’s on screen."
        );
        Ok(())
    }

    fn before_return(&self, current: &Self) -> Result<()> {
        ensure!(
            current.ready,
            "The Mac couldn’t verify the pasted message. Check Terminal before sending."
        );
        ensure!(
            self.run_id == current.run_id
                && self.agent_pgid == current.agent_pgid
                && self.revision == current.revision
                && self.busy == current.busy
                && self.asking == current.asking,
            "The agent changed while the message was being typed."
        );
        Ok(())
    }
}

fn foreground(frame: &Value, launched: i64) -> Result<i64> {
    ensure!(
        frame["atShell"] == false && frame["subshell"] == false && frame["pgid"] == launched,
        "The launched agent is no longer in the foreground. Check Terminal."
    );
    Ok(launched)
}

// Match ChatCompletion.endsInMention, including an escaped space inside a path.
fn chat_paste(text: &str) -> String {
    let mut word = text;
    for (offset, ch) in text.char_indices().rev() {
        if ch.is_whitespace() && !text[..offset].ends_with('\\') {
            word = &text[offset + ch.len_utf8()..];
            break;
        }
    }
    let space = if word.starts_with('@') { " " } else { "" };
    format!("\x1b[200~{text}{space}\x1b[201~")
}

async fn ask(
    stream: &mut FramedRead<client::Socket, Records>,
    request: Value,
) -> Result<Value> {
    let packed = stream.decoder().packed;
    send_record(stream.get_mut(), request.clone(), packed).await?;
    let mut answer: Value =
        serde_json::from_slice(&stream.next().await.context("Terminal disconnected.")??)?;
    ensure!(
        answer["id"] == request["id"] && answer.get("ok").is_some(),
        "The Mac refused this request."
    );
    Ok(answer.take())
}

pub(super) async fn message(mac: Mac, task: String, run: String, text: String) -> Result<()> {
    ensure!(
        !text.trim().is_empty()
            && text.len() <= 65536
            && text
                .chars()
                .all(|ch| !ch.is_control() || ch == '\n' || ch == '\t'),
        "Use up to 64 KB of text without terminal control characters."
    );
    let target = Target { mac, task, run };
    let socket = open(&target.mac).await?;
    let mut stream = FramedRead::new(socket.io, Records::new(socket.packed, LINE));
    let listed = ask(&mut stream, json!({"op":"list","id":1})).await?;
    check_session(&listed, &target)?;
    let states = target.mac.get("/api/session-status").await?;
    let state = &states[&target.task];
    let (pid, prompt) = if state["promptCheck"] == true {
        let pid = launched_agent(state, &target.run)?;
        let prompt = Prompt::read(&target, pid, None).await?;
        prompt.before_paste(&text)?;
        (pid, Some(prompt))
    } else {
        (agent(state, &target.run)?, None)
    };
    let current = ask(
        &mut stream,
        json!({"op":"foreground","id":2,"term":target.run}),
    )
    .await?;
    foreground(&current["ok"], pid)?;
    let uncertain = "Input may already be in the terminal. Check it before retrying.";
    // Same bracketed paste and settling times as TranscriptChatModel.typing on Mac.
    let paste = chat_paste(&text);
    ask(
        &mut stream,
        json!({"op":"write","id":3,"term":target.run,"agentPgid":pid,"data":paste}),
    )
    .await
    .context(uncertain)?;
    tokio::time::sleep(Duration::from_millis(if text.contains('\n') {
        600
    } else {
        150
    }))
    .await;
    if let Some(prompt) = prompt {
        let current = Prompt::read(&target, pid, Some(&text))
            .await
            .context(uncertain)?;
        prompt.before_return(&current).context(uncertain)?;
    } else {
        let states = target
            .mac
            .get("/api/session-status")
            .await
            .context(uncertain)?;
        ensure!(
            agent(&states[&target.task], &target.run).context(uncertain)? == pid,
            uncertain
        );
    }
    let current = ask(
        &mut stream,
        json!({"op":"foreground","id":4,"term":target.run}),
    )
    .await
    .context(uncertain)?;
    foreground(&current["ok"], pid).context(uncertain)?;
    ask(
        &mut stream,
        json!({"op":"write","id":5,"term":target.run,"agentPgid":pid,"data":"\r"}),
    )
    .await
    .context(uncertain)?;
    Ok(())
}

#[test]
fn chat_requires_live_idle_agent_and_matching_foreground() {
    let mut state = json!({"runId":"r","live":true,"busy":false,"asking":false,"needsInput":false,"idle":true,"cli":"demo"});
    assert!(agent(&state, "r").is_err());
    state["agentPgid"] = json!(42);
    assert_eq!(agent(&state, "r").unwrap(), 42);
    assert!(agent(&state, "old").is_err());
    for key in ["busy", "asking", "needsInput"] {
        state[key] = json!(true);
        assert!(agent(&state, "r").is_err());
        state[key] = json!(false);
    }
    let mut fg = json!({"process":"demo","atShell":false,"subshell":false,"pgid":42});
    assert_eq!(foreground(&fg, 42).unwrap(), 42);
    assert!(foreground(&fg, 99).is_err());
    fg["atShell"] = json!(true);
    assert!(foreground(&fg, 42).is_err());
}

#[test]
fn live_prompt_allows_the_first_message_but_never_reuses_a_changed_turn() {
    let report = json!({"runId":"r","live":true,"agentPgid":42,"idle":false,"busy":false,
                        "asking":false,"needsInput":false,"promptCheck":true});
    assert!(agent(&report, "r").is_err());
    assert_eq!(launched_agent(&report, "r").unwrap(), 42);
    let mut response =
        json!({"runId":"r","agentPgid":42,"revision":"1","busy":false,"asking":false,"ready":true});
    let initial: Prompt = serde_json::from_value(response.clone()).unwrap();
    initial.before_paste("/compact").unwrap();
    let mut visible = response.clone();
    visible["screenWorking"] = json!(true);
    let visible: Prompt = serde_json::from_value(visible).unwrap();
    assert!(visible.before_paste("/compact").is_err());
    visible.before_paste("follow up").unwrap();
    let mut drafted = response.clone();
    drafted["draft"] = json!(true);
    let drafted: Prompt = serde_json::from_value(drafted).unwrap();
    assert!(drafted.before_paste("follow up").is_err());
    let mut working = response.clone();
    working["busy"] = json!(true);
    let working: Prompt = serde_json::from_value(working).unwrap();
    assert!(working.before_paste(" /compact").is_err());
    working.before_paste("follow up").unwrap();
    response["ready"] = json!(false);
    let typed: Prompt = serde_json::from_value(response.clone()).unwrap();
    assert!(typed.before_paste("hello").is_err());
    assert!(initial.before_return(&typed).is_err());
    response["ready"] = json!(true);
    initial.before_return(&initial).unwrap();
    for (field, value) in [
        ("runId", json!("other")),
        ("agentPgid", json!(43)),
        ("revision", json!("2")),
        ("busy", json!(true)),
        ("asking", json!(true)),
    ] {
        let mut changed = response.clone();
        changed[field] = value;
        assert!(initial
            .before_return(&serde_json::from_value(changed).unwrap())
            .is_err());
    }
}

#[test]
fn file_completion_is_closed_before_return() {
    for text in ["review @src/main.rs", r"review @my\ file.rs", "@文件"] {
        assert_eq!(chat_paste(text), format!("\x1b[200~{text} \x1b[201~"));
    }
    for text in ["test@example.com", "@file ", "@file done", "hello\n"] {
        assert_eq!(chat_paste(text), format!("\x1b[200~{text}\x1b[201~"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio::sync::watch;

    #[test]
    fn replay_covers_duplicates_but_gaps_require_reconnect() {
        let mut display = Display {
            parser: vt100::Parser::default(),
            seq: 0,
            truncated: false,
        };
        display.apply(&json!({"bytes":STANDARD.encode("hello"),"seq":9,"rows":30,"cols":100,"truncated":true}),true).unwrap();
        display
            .apply(&json!({"bytes":STANDARD.encode("hello"),"seq":9}), false)
            .unwrap();
        display
            .apply(&json!({"bytes":STANDARD.encode(" world"),"seq":10}), false)
            .unwrap();
        assert_eq!(
            display.render(),
            json!({"text":"hello world","truncated":true})
        );
        assert_eq!(display.parser.screen().size().1.get(), 100);
        assert!(display.apply(&json!({"bytes":"","seq":12}), false).is_err());
    }

    #[test]
    fn reflow_keeps_hard_breaks_and_restores_soft_wrapped_words() {
        let mut display = Display {
            parser: vt100::Parser::default(),
            seq: 0,
            truncated: false,
        };
        display
            .apply(
                &json!({"bytes":STANDARD.encode("abcdefgh\r\nnext"),"seq":1,"rows":6,"cols":5}),
                true,
            )
            .unwrap();
        let frame = display.render();
        assert_eq!(frame["text"], "abcde\nfgh\nnext");
        assert_eq!(frame["reflow"], "abcdefgh\nnext");
    }

    #[tokio::test]
    async fn old_host_grid_comes_from_the_snapshot_header() {
        let (stream, server) = tokio::io::duplex(2048);
        let (_input, keys) = mpsc::channel(1);
        let (output, mut frames) = watch::channel(None::<Result<Value>>);
        let host = async {
            let (reader, mut writer) = tokio::io::split(server);
            let mut requests = BufReader::new(reader).lines();
            for (op, reply) in [
                ("list", json!([{"pairKey":"s1","id":"pty1","paired":true}])),
                ("attach", json!({"live":true,"seq":1,"bytes":""})),
                ("hello", json!({"snapshotRevision":"v1"})),
                ("hello", json!({"snapshotRevision":"v1"})),
                ("snapshotBegin", json!({"token":42,"cols":5,"rows":10})),
                ("snapshotEnd", Value::Null),
                (
                    "attach",
                    json!({"live":true,"seq":2,"bytes":STANDARD.encode("abcdefgh")}),
                ),
            ] {
                let request: Value =
                    serde_json::from_str(&requests.next_line().await.unwrap().unwrap()).unwrap();
                assert_eq!(request["op"], op);
                send(&mut writer, json!({"id":request["id"],"ok":reply}))
                    .await
                    .unwrap();
            }
            frames.changed().await.unwrap();
            assert_eq!(
                frames.borrow().as_ref().unwrap().as_ref().unwrap()["text"],
                "abcde\nfgh"
            );
        };
        let _ = tokio::join!(
            host,
            attach(stream, false, target(), keys, |frame| {
                output.send_replace(Some(Ok(frame)));
            })
        );
    }

    fn target() -> Target {
        Target {
            mac: Mac {
                id: String::new(),
                address: String::new(),
                token: String::new(),
            },
            task: "s1".into(),
            run: "pty1".into(),
        }
    }

    #[tokio::test]
    async fn stale_run_is_not_attached_or_written_to() {
        let (stream, server) = tokio::io::duplex(2048);
        let (_input, keys) = mpsc::channel(1);
        let (output, _frames) = watch::channel(None::<Result<Value>>);
        let host = async {
            let (reader, mut writer) = tokio::io::split(server);
            let mut requests = BufReader::new(reader).lines();
            assert_eq!(
                serde_json::from_str::<Value>(&requests.next_line().await.unwrap().unwrap())
                    .unwrap()["op"],
                "list"
            );
            send(
                &mut writer,
                json!({"id":1,"ok":[{"pairKey":"s1","id":"pty2","paired":true}]}),
            )
            .await
            .unwrap();
            assert!(requests.next_line().await.unwrap().is_none());
        };
        let (_, result) = tokio::join!(
            host,
            attach(stream, false, target(), keys, |frame| {
                output.send_replace(Some(Ok(frame)));
            })
        );
        assert!(result.unwrap_err().to_string().contains("ended"));
    }

    #[tokio::test]
    async fn an_attachment_replays_output_and_delivers_keys_to_that_run() {
        let (stream, server) = tokio::io::duplex(2048);
        let (input, keys) = mpsc::channel(1);
        let (output, mut frames) = watch::channel(None::<Result<Value>>);
        let host = async {
            let (reader, mut writer) = tokio::io::split(server);
            let mut requests = BufReader::new(reader).lines();
            requests.next_line().await.unwrap().unwrap();
            send(
                &mut writer,
                json!({"id":1,"ok":[{"pairKey":"s1","id":"pty1","paired":true}]}),
            )
            .await
            .unwrap();
            let attach: Value =
                serde_json::from_str(&requests.next_line().await.unwrap().unwrap()).unwrap();
            assert_eq!(attach, json!({"op":"attach","term":"pty1","id":2}));
            send(
                &mut writer,
                json!({"id":2,"ok":{"seq":5,"bytes":STANDARD.encode(b"\x1b[?2004hhi"),"live":true,"cols":80,"rows":24}}),
            )
            .await
            .unwrap();
            frames.changed().await.unwrap();
            assert_eq!(
                frames.borrow().as_ref().unwrap().as_ref().unwrap()["text"],
                "hi"
            );
            input.send(Input::Key("\t".into())).await.unwrap();
            let write: Value =
                serde_json::from_str(&requests.next_line().await.unwrap().unwrap()).unwrap();
            assert_eq!(
                write,
                json!({"op":"write","term":"pty1","id":3,"data":"\t"})
            );
            send(&mut writer, json!({"id":3,"ok":null})).await.unwrap();
            input.send(Input::Line("hello".into())).await.unwrap();
            let paste: Value =
                serde_json::from_str(&requests.next_line().await.unwrap().unwrap()).unwrap();
            assert_eq!(paste["linePart"], "paste");
            assert_eq!(paste["data"], "\x1b[200~hello\x1b[201~");
            assert!(timeout(Duration::from_millis(175), requests.next_line())
                .await
                .is_err());
            let ack = Instant::now();
            send(&mut writer, json!({"id":4,"ok":null})).await.unwrap();
            let enter: Value =
                serde_json::from_str(&requests.next_line().await.unwrap().unwrap()).unwrap();
            assert!(ack.elapsed() >= Duration::from_millis(150));
            assert_eq!(
                enter,
                json!({"op":"write","term":"pty1","id":5,"linePart":"return","data":"\r"})
            );
            send(&mut writer, json!({"id":5,"ok":null})).await.unwrap();
            frames.changed().await.unwrap();
            assert_eq!(
                frames.borrow().as_ref().unwrap().as_ref().unwrap()["completedLines"],
                1
            );
            send(
                &mut writer,
                json!({"ev":"inputError","id":"pty1","message":"write failed"}),
            )
            .await
            .unwrap();
        };
        let (_, result) = tokio::join!(
            host,
            attach(stream, false, target(), keys, |frame| {
                output.send_replace(Some(Ok(frame)));
            })
        );
        assert_eq!(result.unwrap_err().to_string(), DELIVERY_ERROR);
    }
}

#[cfg(test)]
mod prompt_tests;
