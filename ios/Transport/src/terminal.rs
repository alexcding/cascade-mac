//! Each view owns one attachment. Coalesce rendered screens, never input or PTY bytes.
use super::{client, identity, response, runtime, Mac};
use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::StreamExt;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr},
    num::NonZeroU16,
    panic::catch_unwind,
    ptr,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, watch},
    time::{timeout, Instant},
};
use tokio_util::codec::{FramedRead, LinesCodec};

#[derive(Deserialize)]
struct Target {
    mac: Mac,
    task: String,
    run: String,
}

enum Input {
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

pub struct MobileTerminal {
    input: mpsc::Sender<Input>,
    screen: watch::Receiver<Option<Result<Value>>>,
}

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
    let mut frame = serde_json::to_vec(&value)?;
    frame.push(b'\n');
    timeout(Duration::from_secs(5), async {
        out.write_all(&frame).await?;
        out.flush().await
    })
    .await??;
    Ok(())
}

// The last attach replays all output up to its sequence number.
async fn before_replay(
    lines: &mut FramedRead<impl AsyncRead + Unpin, LinesCodec>,
    id: u64,
) -> Result<Value> {
    loop {
        let frame: Value =
            serde_json::from_str(&lines.next().await.context("Terminal disconnected.")??)?;
        ensure!(frame["ev"] != "inputError", DELIVERY_ERROR);
        if frame["id"] == id {
            return Ok(frame);
        }
    }
}

async fn attach(
    stream: impl AsyncRead + AsyncWrite + Unpin,
    target: Target,
    mut keys: mpsc::Receiver<Input>,
    screen: &watch::Sender<Option<Result<Value>>>,
) -> Result<()> {
    let (reader, mut writer) = tokio::io::split(stream);
    let mut lines = FramedRead::new(reader, LinesCodec::new_with_max_length(1024 * 1024));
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
                screen.send_replace(Some(Ok(frame)));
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
                send(&mut writer, request).await.context(DELIVERY_ERROR)?;
            }
            _ = tokio::time::sleep_until(deadline), if delivery.is_some() => {
                ensure!(matches!(delivery, Some(Delivery::Settling)), DELIVERY_ERROR);
                request_id += 1;
                send(&mut writer, json!({"op":"write","id":request_id,"term":target.run,"linePart":"return","data":"\r"})).await.context(DELIVERY_ERROR)?;
                delivery = Some(Delivery::Return(request_id));
                deadline = Instant::now() + ack_timeout;
            }
            line = lines.next() => {
                let event: Value = serde_json::from_str(&line.context(DELIVERY_ERROR)?.context(DELIVERY_ERROR)?)?;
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

async fn connect(
    target: Target,
    keys: mpsc::Receiver<Input>,
    screen: &watch::Sender<Option<Result<Value>>>,
) -> Result<()> {
    let stream = open(&target.mac).await?;
    attach(stream, target, keys, screen).await
}

/// # Safety
/// The request must be a live C string. Use the handle on one thread and close once.
#[no_mangle]
pub unsafe extern "C" fn cascade_terminal_open(request: *const c_char) -> *mut MobileTerminal {
    let Ok(target) = serde_json::from_slice(CStr::from_ptr(request).to_bytes()) else {
        return ptr::null_mut();
    };
    let (input, keys) = mpsc::channel(32);
    let (tx, screen) = watch::channel(None);
    let worker = std::thread::Builder::new().spawn(move || {
        let result = catch_unwind(|| {
            runtime()?.block_on(async {
                tokio::select! {
                    _ = tx.closed() => Ok(()),
                    result = connect(target, keys, &tx) => result
                }
            })
        })
        .unwrap_or_else(|_| Err(anyhow::anyhow!("Terminal stopped.")));
        if let Err(error) = result {
            tx.send_replace(Some(Err(error)));
        }
    });
    if worker.is_err() {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(MobileTerminal { input, screen }))
}

/// # Safety
/// Requires an exclusively held, live handle. Free a non-null result with cascade_mobile_free.
#[no_mangle]
pub unsafe extern "C" fn cascade_terminal_next(handle: &mut MobileTerminal) -> *mut c_char {
    // The final error may arrive just as the worker exits.
    if matches!(handle.screen.has_changed(), Ok(false)) {
        return ptr::null_mut();
    }
    let frame = handle.screen.borrow_and_update();
    match frame.as_ref() {
        Some(Ok(value)) => response(Ok(value.clone())),
        Some(Err(error)) => response(Err(anyhow::anyhow!("{error}"))),
        None => ptr::null_mut(),
    }
}

/// # Safety
/// Requires a live handle and C string for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn cascade_terminal_write(
    handle: &MobileTerminal,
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
    handle.input.try_send(input).is_ok()
}

/// # Safety
/// Pass a live handle once. Dropping the receiver cancels the worker, including a pending connect.
#[no_mangle]
pub unsafe extern "C" fn cascade_terminal_close(handle: *mut MobileTerminal) {
    drop(Box::from_raw(handle));
}

fn check_session(list: &Value, target: &Target) -> Result<()> {
    ensure!(
        list["id"] == 1
            && list["ok"]
                .as_array()
                .is_some_and(|terms| terms.iter().any(|t| t["paired"] == true
                    && t["pairKey"] == target.task
                    && t["id"] == target.run)),
        "This terminal has ended. Refresh the session list."
    );
    Ok(())
}

// A chat message goes only to an idle session agent. A terminal keystroke is a
// separate, explicit action and is never used as a fallback for a refused prompt.
fn agent(state: &Value, run: &str) -> Result<i64> {
    ensure!(
        state["runId"] == run && state["live"] == true,
        "The session changed. Reopen it from the session list."
    );
    ensure!(
        state["idle"] == true
            && state["busy"] == false
            && state["asking"] == false
            && state["needsInput"] == false,
        "The agent isn’t at its prompt. Check Terminal."
    );
    state["agentPgid"].as_i64().filter(|id| *id > 0).context(
        "This Mac can’t verify the launched agent. Update Cascade on the Mac or use Terminal.",
    )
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
    stream: &mut FramedRead<client::Upgraded, LinesCodec>,
    request: Value,
) -> Result<Value> {
    send(stream.get_mut(), request.clone()).await?;
    let mut answer: Value =
        serde_json::from_str(&stream.next().await.context("Terminal disconnected.")??)?;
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
    let mut stream = FramedRead::new(
        open(&target.mac).await?,
        LinesCodec::new_with_max_length(1024 * 1024),
    );
    let listed = ask(&mut stream, json!({"op":"list","id":1})).await?;
    check_session(&listed, &target)?;
    let check =
        async |stream: &mut FramedRead<client::Upgraded, LinesCodec>, id: u64| -> Result<i64> {
            let states = target.mac.get("/api/session-status").await?;
            let launched = agent(&states[&target.task], &target.run)?;
            let current = ask(stream, json!({"op":"foreground","id":id,"term":target.run})).await?;
            foreground(&current["ok"], launched)
        };
    let pid = check(&mut stream, 2).await?;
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
    ensure!(
        check(&mut stream, 4).await.context(uncertain)? == pid,
        uncertain
    );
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
        let _ = tokio::join!(host, attach(stream, target(), keys, &output));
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
        let (output, _frames) = watch::channel(None);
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
        let (_, result) = tokio::join!(host, attach(stream, target(), keys, &output));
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
        let (_, result) = tokio::join!(host, attach(stream, target(), keys, &output));
        assert_eq!(result.unwrap_err().to_string(), DELIVERY_ERROR);
    }
}
