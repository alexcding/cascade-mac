//! The phone's line for moving pictures (`remote/live.rs` on the Mac). Swift is told of each record:
//! JSON as it came, and a simulator's frame as `{"frame": base64}`. `{"refused": status}` says the Mac has
//! no such line, as one too old for it, or nothing to show on it.

use std::time::Duration;

use anyhow::{Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::{SinkExt, StreamExt};
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio_util::{bytes::Bytes, codec::{FramedRead, FramedWrite, LengthDelimitedCodec}};

use super::{client, roads, Mac, Sink};

/// How long the last words may take to go, a lifted finger or a tab let go.
const LEAVING: Duration = Duration::from_secs(1);

fn records() -> LengthDelimitedCodec {
    LengthDelimitedCodec::builder().little_endian().max_frame_length(8 * 1024 * 1024).new_codec()
}

fn told(record: &[u8]) -> Result<Value> {
    if record.first() == Some(&b'{') {
        return Ok(serde_json::from_slice(record)?);
    }
    Ok(json!({ "frame": STANDARD.encode(record) }))
}

pub(super) async fn watch(mac: Mac, task: &str, show: &str, mut words: mpsc::UnboundedReceiver<String>, sink: &Sink) -> Result<()> {
    let moved = roads::until_moved();
    tokio::pin!(moved);
    let path = format!("/api/session-live?task={}&show={show}", utf8_percent_encode(task, NON_ALPHANUMERIC));
    let opening = async {
        let (_, dialled) = roads::dial(&mac).await?;
        client::upgraded(dialled, &path, "cascade-live", &mac.token).await
    };
    let opened = tokio::select! {
        opened = opening => opened?,
        _ = &mut moved => anyhow::bail!("this device changed network"),
    };
    let line = match opened {
        Ok(line) => line,
        Err(status) => {
            sink.send(Ok(json!({ "refused": status.as_u16() })));
            return Ok(());
        }
    };
    let (read, write) = tokio::io::split(line.io);
    let (mut records_in, mut out) = (FramedRead::new(read, records()), FramedWrite::new(write, records()));
    let say = async {
        while let Some(word) = words.recv().await {
            if out.send(Bytes::from(word)).await.is_err() {
                return;
            }
        }
        // The stream was closed here: what was said before that is on its way.
        let _ = tokio::time::timeout(LEAVING, out.close()).await;
    };
    let hear = async {
        while let Some(record) = records_in.next().await {
            sink.send(told(&record.context("the connection broke")?));
        }
        anyhow::bail!("the Mac closed the connection")
    };
    tokio::select! {
        () = say => Ok(()),
        ended = hear => ended,
        _ = &mut moved => Err(anyhow::anyhow!("this device changed network")),
    }
}

#[test]
fn a_record_is_json_or_a_frame() {
    assert_eq!(told(br#"{"view":1}"#).unwrap(), json!({ "view": 1 }));
    assert_eq!(told(&[0x46, 0x53, 1]).unwrap(), json!({ "frame": "RlMB" }));
    assert!(told(b"{broken").is_err());
}
