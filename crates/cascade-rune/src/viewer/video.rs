//! One decoder per visible simulator. A new picture replaces one waiting for
//! the next UI update. The decoder still sees dependent slices in order.
use super::*;
use cascade_backend::ffi::{CascadeBackend, VideoToken};
use std::sync::{Arc, Mutex};

pub struct Request {
    id: Attempt,
    device: String,
    cancel: VideoToken,
}
struct Picture {
    frame: cascade_media::Frame,
    points: Option<(f64, f64)>,
}
type Update = Result<Picture, &'static str>;
#[derive(Default)]
struct Mailbox(Mutex<Option<Update>>);
impl Mailbox {
    fn publish(&self, picture: Update) -> bool {
        self.0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .replace(picture)
            .is_none()
    }
    fn take(&self) -> Option<Update> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).take()
    }
}
impl Request {
    pub(super) fn new(v: &mut Viewer, id: Attempt) -> Self {
        let cancel = VideoToken::new();
        v.live = Some((id, cancel.clone().drop_guard()));
        Self {
            id,
            device: v.selected.clone(),
            cancel,
        }
    }
    pub fn start(self, backend: &CascadeBackend, out: rune::AppHandle<State>) {
        let Self { id, device, cancel } = self;
        if cancel.is_cancelled() {
            return;
        }
        let slot = Arc::new(Mailbox::default());
        let mut decoder = cascade_media::SimulatorDecoder::default();
        backend.simulator_video(device, cancel.clone(), move |packet| {
            if cancel.is_cancelled() {
                return true;
            }
            let picture = match packet {
                Ok(p) => match decoder.push(p.data, p.config, p.keyframe) {
                    Ok(Some(frame)) => Ok(Picture {
                        frame,
                        points: p.points,
                    }),
                    Ok(None) => return true,
                    Err(_) => return false,
                },
                Err(reason) => Err(reason),
            };
            if slot.publish(picture) {
                let pending = slot.clone();
                out.update_if(move |s, tx| {
                    pending
                        .take()
                        .is_some_and(|pic| s.present_device(id, pic, tx))
                });
            }
            true
        });
    }
}

impl State {
    fn present_device(&mut self, id: Attempt, picture: Update, tx: &mut Tx) -> bool {
        if !self.watching() {
            return false;
        }
        let Some(v) = self.viewer.as_mut().filter(|v| {
            v.page == self.model.page && v.live.as_ref().is_some_and(|(current, _)| *current == id)
        }) else {
            return false;
        };
        let Ok(Picture { frame, points }) = picture else {
            v.pause_video();
            v.fallback = true;
            v.due = 0.;
            self.poll_viewer(tx);
            return true;
        };
        if let Some((w, h)) = points.filter(|(w, h)| *w > 0. && *h > 0.)
            && let Some(item) = v.items.iter_mut().find(|item| item["udid"] == v.selected)
        {
            let g = &mut item["geometry"];
            if g["pointWidth"] != w || g["pointHeight"] != h {
                *g = json!({"pointWidth":w,"pointHeight":h});
                v.pointer = None;
            }
        }
        v.input = true;
        v.pixels = Some(rune::Pixels::from_rgba(
            frame.width,
            frame.height,
            frame.pixels,
        ));
        tx.instant();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine, engine::general_purpose::STANDARD};

    #[test]
    fn simulator_annex_b_configuration_then_keyframe() {
        // Generated 128x128 solid red AVC baseline frame. Config and slice
        // use the two different start code lengths allowed in Annex B.
        let config = STANDARD
            .decode("AAAAAWdCwAvZAgRsBEAAAAMAQAAADKPFCpIAAAABaMuDyyA=")
            .unwrap();
        let sample=STANDARD.decode("AAABZYiEBLxGKAAKi8cAASjY4AAvrScnJycnJyddddddddddddddddddddddddddddddddddddddddddddddddddddddddeA").unwrap();
        let mut d = cascade_media::SimulatorDecoder::default();
        assert!(d.push(&sample, false, false).unwrap().is_none());
        assert!(d.push(&config, true, false).unwrap().is_none());
        let image = d.push(&sample, false, true).unwrap().unwrap();
        assert_eq!((image.width, image.height), (128, 128));
        assert!(image.pixels[0] > 200 && image.pixels[1] < 40 && image.pixels[2] < 40);
        assert!(d.push(&[1, 2, 3], true, false).is_err());
        assert!(d.push(&sample, false, true).is_err());
    }

    fn picture(width: u32) -> Update {
        Ok(Picture {
            frame: cascade_media::Frame {
                width,
                height: 2,
                pixels: vec![128; 8 * width as usize],
            },
            points: Some((400., 800.)),
        })
    }

    #[test]
    fn coalesces_pictures_and_rejects_late_frames_after_focus_or_device_changes() {
        let mailbox = Mailbox::default();
        assert!(mailbox.publish(picture(1)));
        assert!(!mailbox.publish(picture(2)));
        let mut s = State::new();
        preview::devices(&mut s);
        s.preview = false;
        s.model.connected = true;
        let (client, requests) = api::test_client();
        s.api = Some(client);
        let tx = &mut Tx::default();
        s.viewer.as_mut().unwrap().size = (300, 500);
        s.viewer_control(Control::Select("A".into()), tx);
        let Target::Video(a) = requests.try_recv().unwrap().target else {
            panic!()
        };
        s.poll_viewer(tx);
        assert!(requests.try_recv().is_err());
        assert!(s.present_device(a.id, mailbox.take().unwrap(), tx));
        let v = s.viewer.as_ref().unwrap();
        assert_eq!(v.pixels.as_ref().unwrap().size(), (2, 2));
        assert_eq!(v.items[0]["geometry"]["pointWidth"], 400.);
        s.focused = false;
        s.poll_viewer(tx);
        assert!(a.cancel.is_cancelled());
        s.focused = true;
        s.poll_viewer(tx);
        let Target::Video(b) = requests.try_recv().unwrap().target else {
            panic!()
        };
        assert!(!s.present_device(a.id, picture(3), tx));
        s.viewer_control(Control::Select("B".into()), tx);
        assert!(b.cancel.is_cancelled());
        assert!(!s.present_device(b.id, picture(3), tx));
        assert!(s.viewer.as_ref().unwrap().pixels.is_none());
        let boot = requests.try_recv().unwrap();
        assert_eq!(boot.body["method"], "device.boot");
        s.reply(
            boot.target,
            Ok(json!({"kind":"booted","device":{"udid":"B","state":"booted"}})),
            tx,
        );
        s.viewer.as_mut().unwrap().due = 0.;
        s.poll_viewer(tx);
        let Target::Video(c) = requests.try_recv().unwrap().target else {
            panic!()
        };
        assert!(s.present_device(c.id, Err("stopped"), tx));
        assert!(c.cancel.is_cancelled());
        assert_eq!(
            requests.try_recv().unwrap().body["method"],
            "device.screenshot"
        );
        s.close_viewer();
        assert!(!s.present_device(c.id, picture(1), tx));
    }
}
