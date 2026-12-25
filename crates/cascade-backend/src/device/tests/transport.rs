//! The viewer queue against Synara's `FrameTransport` (`packages/shared/src/frameTransport.ts`):
//! frames go straight out until the socket holds its budget, and only then are they counted.

use crate::device::{
    backend::DeviceStreamFrame,
    frame::{decode_device_frame, DeviceFrameHeader, LENGTH_PREFIX_BYTES},
    transport::{FrameTransport, DEVICE_FRAME_QUEUE_LIMIT, DEVICE_FRAME_SOCKET_BUDGET_BYTES},
};

const DEVICE: &str = "device-a";

fn frame(sequence: u32, bytes: usize) -> DeviceStreamFrame {
    DeviceStreamFrame { sequence, timestamp_ms: f64::from(sequence), keyframe: false, codec_config: false, data: vec![0u8; bytes].into() }
}
fn config(sequence: u32) -> DeviceStreamFrame {
    DeviceStreamFrame { codec_config: true, ..frame(sequence, 16) }
}
fn keyframe(sequence: u32, bytes: usize) -> DeviceStreamFrame {
    DeviceStreamFrame { keyframe: true, ..frame(sequence, bytes) }
}

/// Everything waiting for the viewer, in the order it is written.
async fn drain(transport: &FrameTransport, viewer: u64) -> Vec<DeviceFrameHeader> {
    let mut headers = Vec::new();
    while let Ok(Some(record)) = tokio::time::timeout(std::time::Duration::from_millis(20), transport.next(viewer)).await {
        headers.push(decode_device_frame(&record[LENGTH_PREFIX_BYTES..]).unwrap().0);
    }
    headers
}
fn sequences(headers: &[DeviceFrameHeader]) -> Vec<u32> {
    headers.iter().map(|header| header.sequence).collect()
}

#[tokio::test]
async fn a_writer_a_moment_late_loses_no_frame_while_the_socket_has_room() {
    let transport = FrameTransport::default();
    let viewer = transport.subscribe(DEVICE);
    transport.publish(DEVICE, &config(1));
    transport.publish(DEVICE, &keyframe(2, 60_000));
    // A second of a moving screen at 60 frames a second, before the writer runs once.
    for sequence in 3..=60 {
        transport.publish(DEVICE, &frame(sequence, 5_000));
    }
    assert_eq!(sequences(&drain(&transport, viewer).await), (1..=60).collect::<Vec<_>>());
    assert_eq!(transport.stats_for(DEVICE)[0].dropped, 0);
}

#[tokio::test]
async fn a_viewer_past_its_budget_drops_its_backlog_and_starts_again_at_a_keyframe() {
    let transport = FrameTransport::default();
    let viewer = transport.subscribe(DEVICE);
    transport.publish(DEVICE, &config(1));
    // One frame over the budget is on its way; what follows waits, up to the limit.
    transport.publish(DEVICE, &keyframe(2, DEVICE_FRAME_SOCKET_BUDGET_BYTES + 1));
    let limit = DEVICE_FRAME_QUEUE_LIMIT as u32;
    for sequence in 3..3 + limit {
        transport.publish(DEVICE, &frame(sequence, 100));
    }
    assert_eq!(transport.stats_for(DEVICE)[0].queued, DEVICE_FRAME_QUEUE_LIMIT);
    transport.publish(DEVICE, &frame(3 + limit, 100));
    let stats = transport.stats_for(DEVICE)[0];
    assert_eq!((stats.dropped, stats.awaiting_keyframe, stats.queued), (u64::from(limit) + 1, true, 1));
    // What was on its way still goes, then the config the viewer asks for a keyframe on.
    let sent = drain(&transport, viewer).await;
    assert_eq!(sequences(&sent), [1, 2, 1]);
    assert!(sent[2].codec_config);
    // Nothing until a keyframe, then everything.
    transport.publish(DEVICE, &frame(20, 100));
    transport.publish(DEVICE, &config(21));
    transport.publish(DEVICE, &keyframe(22, 100));
    transport.publish(DEVICE, &frame(23, 100));
    assert_eq!(sequences(&drain(&transport, viewer).await), [21, 22, 23]);
}

#[tokio::test]
async fn a_resync_leaves_what_is_on_its_way() {
    let transport = FrameTransport::default();
    let viewer = transport.subscribe(DEVICE);
    transport.publish(DEVICE, &config(1));
    transport.publish(DEVICE, &keyframe(2, 100));
    transport.publish(DEVICE, &frame(3, 100));
    transport.reset(DEVICE);
    transport.publish(DEVICE, &frame(4, 100));
    assert_eq!(sequences(&drain(&transport, viewer).await), [1, 2, 3]);
}

#[tokio::test]
async fn a_large_first_picture_reaches_a_viewer_that_joins() {
    let transport = FrameTransport::default();
    transport.publish(DEVICE, &config(1));
    transport.publish(DEVICE, &keyframe(2, DEVICE_FRAME_SOCKET_BUDGET_BYTES));
    let viewer = transport.subscribe(DEVICE);
    assert_eq!(sequences(&drain(&transport, viewer).await), [1, 2]);
}
