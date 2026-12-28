//! The in-process viewer shares the device manager and bounded frame transport
//! with the socket viewers. No per-frame HTTP, base64 or additional encoder.
use super::{frame::decode_device_frame, frames::envelope, manager::DeviceManager, routes};
use std::time::Duration;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

/// Valid until the callback returns. H.264 parameter sets arrive before the
/// first keyframe, and must be applied again after a stream reset.
pub struct SimulatorPacket<'a> {
    pub data: &'a [u8],
    pub config: bool,
    pub keyframe: bool,
    pub points: Option<(f64, f64)>,
}

pub(crate) async fn watch(
    manager: Option<DeviceManager>,
    udid: String,
    cancel: CancellationToken,
    mut receive: impl FnMut(Result<SimulatorPacket<'_>, &'static str>) -> bool + Send + 'static,
) {
    let Some(manager) = manager.filter(|_| routes::udid(&udid).is_ok()) else {
        receive(Err("Simulator video is unavailable."));
        return;
    };
    let subscription = manager.subscribe_frames(&udid).await;
    let id = subscription.id();
    let transport = manager.transport();
    if !transport.has_keyframe(&udid) && manager.is_streaming(&udid).await {
        manager.fresh_frame(&udid).await;
    }
    let mut ready = false;
    let mut failures = 0;
    loop {
        let wait = timeout(Duration::from_secs(12), transport.next(id));
        let record = tokio::select! {
            biased;
            _ = cancel.cancelled() => return,
            result = wait => match result {
                Ok(Some(record)) => record,
                Err(_) if ready && manager.is_streaming(&udid).await => continue,
                _ => {
                    receive(Err("Simulator video stopped."));
                    return;
                }
            },
        };
        let points = manager
            .frame_geometry(&udid)
            .map(|g| (g.point_width, g.point_height));
        // Decode off the async workers, in order. Returning false asks the
        // manager for a new keyframe instead of decoding dependent deltas.
        let Ok((next, accepted, config)) = tokio::task::spawn_blocking(move || {
            let Ok((header, data)) = decode_device_frame(envelope(&record)) else {
                return (receive, false, false);
            };
            let accepted = receive(Ok(SimulatorPacket {
                data,
                config: header.codec_config,
                keyframe: header.keyframe,
                points,
            }));
            (receive, accepted, header.codec_config)
        })
        .await
        else {
            return;
        };
        receive = next;
        if cancel.is_cancelled() {
            return;
        }
        if !accepted {
            ready = false;
            failures += 1;
            if failures >= 3 {
                receive(Err("Could not decode the simulator stream."));
                return;
            }
            manager.fresh_frame(&udid).await;
        } else if !config {
            ready = true;
            failures = 0;
        }
        if transport.skip(id, 8) {
            manager.fresh_frame(&udid).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::device::{
        backend::DeviceBackend,
        manager::DeviceManagerOptions,
        tests::fake::{FakeDeviceBackend, DEVICE_A},
    };

    #[tokio::test]
    async fn embedded_subscriber_shares_capture_and_leaves_without_waiting_for_more_frames() {
        let backend = FakeDeviceBackend::new();
        backend.boot(DEVICE_A).await.unwrap();
        let manager = DeviceManager::new(DeviceManagerOptions::new(backend.clone()));
        let other = manager.subscribe_frames(DEVICE_A).await;
        let (tx, mut frames) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        let viewer = tokio::spawn(watch(
            Some(manager.clone()),
            DEVICE_A.into(),
            cancel.clone(),
            move |packet| {
                let p = packet.unwrap();
                tx.send((p.config, p.keyframe, p.data.to_vec())).is_ok()
            },
        ));
        timeout(Duration::from_secs(3), async {
            while !backend.has_stream(DEVICE_A)
                || manager.transport().subscriber_count(DEVICE_A) != 2
            {
                tokio::task::yield_now().await;
            }
            let params = backend.emit_frame(DEVICE_A, false, true).unwrap();
            let image = backend.emit_frame(DEVICE_A, true, false).unwrap();
            assert_eq!(
                frames.recv().await.unwrap(),
                (true, false, params.data.to_vec())
            );
            assert_eq!(
                frames.recv().await.unwrap(),
                (false, true, image.data.to_vec())
            );
            cancel.cancel();
            viewer.await.unwrap();
            assert_eq!(manager.transport().subscriber_count(DEVICE_A), 1);
            assert!(backend.has_stream(DEVICE_A));
            drop(other);
            while backend.has_stream(DEVICE_A) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
}
