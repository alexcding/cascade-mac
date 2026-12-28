//! Hands-free Command mode. Capture stays local until a bounded phrase
//! passes the on-device speech classifier. One upload can be in flight.
use super::*;
use std::{
    collections::VecDeque,
    io::Write,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc,
    },
    time::Duration,
};
use uuid::Uuid;

#[derive(Default)]
struct Gate {
    floor: Option<f32>,
    loud: f64,
    quiet: f64,
    overrun: bool,
    rate: u32,
    lead: VecDeque<i16>,
    phrase: Vec<i16>,
}
impl Gate {
    fn push(&mut self, input: &[f32], rate: u32) -> Option<Vec<i16>> {
        if self.rate != rate {
            *self = Self {
                rate,
                ..Default::default()
            }
        }
        let seconds = input.len() as f64 / rate as f64;
        let rms = (input.iter().map(|v| v * v).sum::<f32>() / input.len() as f32).sqrt();
        let floor = self.floor.get_or_insert(rms);
        let adapt = if rms < *floor { 0.5 } else { 10. };
        if self.phrase.is_empty() && !self.overrun || rms < *floor {
            *floor += (rms - *floor) * (seconds / adapt).min(1.) as f32;
        }
        if rms >= 0.004f32.max(*floor * 2.5) {
            self.loud += seconds;
            self.quiet = 0.;
        } else {
            self.quiet += seconds;
            self.loud = 0.;
        }
        if self.overrun {
            if self.quiet >= 0.30 {
                self.overrun = false
            }
            self.loud = 0.;
            return None;
        }
        let samples = input.iter().map(|v| (v.clamp(-1., 1.) * 32767.) as i16);
        if self.phrase.is_empty() {
            self.lead.extend(samples);
            let excess = self.lead.len().saturating_sub(rate as usize * 4 / 10);
            self.lead.drain(..excess);
            if self.loud >= 0.12 {
                self.phrase.extend(self.lead.drain(..))
            }
            return None;
        }
        self.phrase.extend(samples);
        if self.quiet >= 0.30 {
            return Some(std::mem::take(&mut self.phrase));
        }
        if self.phrase.len() >= rate as usize * 12 {
            self.phrase.clear();
            self.overrun = true
        }
        None
    }
}
fn wav(samples: &[i16], rate: u32) -> Vec<u8> {
    let len = (samples.len() * 2) as u32;
    let mut data = Vec::with_capacity(len as usize + 44);
    data.extend(b"RIFF");
    data.extend((len + 36).to_le_bytes());
    data.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    data.extend(rate.to_le_bytes());
    data.extend((rate * 2).to_le_bytes());
    data.extend(b"\x02\0\x10\0data");
    data.extend(len.to_le_bytes());
    for sample in samples {
        data.extend(sample.to_le_bytes())
    }
    data
}
fn classify(samples: &[i16], rate: u32) -> Result<Option<std::path::PathBuf>, &'static str> {
    let folder = Audio::folder().map_err(|_| "Could not prepare the voice folder.")?;
    let mut file = tempfile::Builder::new()
        .suffix(".wav")
        .tempfile_in(folder)
        .map_err(|_| "Could not save this phrase.")?;
    file.write_all(&wav(samples, rate))
        .map_err(|_| "Could not save this phrase.")?;
    if !cascade_media::listen::speech(file.path())? {
        return Ok(None);
    }
    file.into_temp_path()
        .keep()
        .map(Some)
        .map_err(|_| "Could not prepare this phrase.")
}

pub(super) struct Listening {
    id: Uuid,
    _mic: Option<cascade_media::listen::Listener>,
    hold: Arc<AtomicBool>,
    pub(super) page: Page,
}
impl Listening {
    pub(super) fn resume(&mut self, page: &Page) {
        self.page = page.clone();
        self.hold.store(false, Ordering::Release);
    }
    fn start(window: rune::AppHandle<State>, page: Page) -> Result<Self, String> {
        let id = Uuid::new_v4();
        let (input, rx) = mpsc::sync_channel(8);
        let sequence = AtomicU64::new(0);
        let hold = Arc::new(AtomicBool::new(false));
        let busy = hold.clone();
        let mic = cascade_media::listen::Listener::start(move |samples, rate| {
            let n = sequence.fetch_add(1, Ordering::Relaxed);
            if !busy.load(Ordering::Acquire) {
                let _ = input.try_send((n, rate, samples.to_vec()));
            }
        })?;
        let paused = hold.clone();
        std::thread::Builder::new()
            .name("voice-phrases".into())
            .spawn(move || {
                let mut gate = Gate::default();
                let mut next = 0;
                loop {
                    let result = match rx.recv_timeout(Duration::from_secs(3)) {
                        Ok((n, rate, samples)) => {
                            if paused.load(Ordering::Acquire) {
                                continue;
                            }
                            if n != next {
                                gate = Gate::default()
                            }
                            next = n.wrapping_add(1);
                            let Some(phrase) = gate.push(&samples, rate) else {
                                continue;
                            };
                            paused.store(true, Ordering::Release);
                            match classify(&phrase, rate) {
                                Ok(None) => {
                                    paused.store(false, Ordering::Release);
                                    continue;
                                }
                                Ok(Some(path)) => Ok(path),
                                Err(e) => Err(e),
                            }
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) if paused.load(Ordering::Acquire) => {
                            continue;
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            Err("Microphone stopped responding.")
                        }
                        Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    };
                    // A queued result owns the temporary file even if its window closes.
                    let result = result.map(Phrase);
                    let failed = result.is_err();
                    window.update_if(move |s, tx| s.phrase(id, result, tx));
                    if failed {
                        break;
                    }
                }
            })
            .map_err(|e| e.to_string())?;
        Ok(Self {
            id,
            _mic: Some(mic),
            hold,
            page,
        })
    }
}
struct Phrase(std::path::PathBuf);
impl Drop for Phrase {
    fn drop(&mut self) {
        if !self.0.as_os_str().is_empty() {
            let _ = std::fs::remove_file(&self.0);
        }
    }
}

impl State {
    pub(super) fn listen(&mut self, tx: &mut Tx) {
        if self.preview
            || self.api.is_none()
            || !self.focused
            || !self.visible
            || self.voice.until.is_some()
            || self.voice.dictate
            || self.voice.talk
        {
            return;
        }
        let Some(window) = self.menu_handle.clone() else {
            return;
        };
        match Listening::start(window, self.model.page.clone()) {
            Err(error) => self.model.error = error,
            Ok(listener) => {
                self.act(Action::Show(Sheet::Closed), tx);
                if self.model.form.sheet == Sheet::Closed {
                    self.voice.listener = Some(listener);
                    self.sync_menu();
                }
            }
        }
    }
    fn phrase(&mut self, id: Uuid, result: Result<Phrase, &'static str>, tx: &mut Tx) -> bool {
        let Some(listener) = self.voice.listener.as_ref().filter(|l| l.id == id) else {
            return false;
        };
        if !self.visible
            || !self.focused
            || self.model.form.sheet != Sheet::Closed
            || self.model.page != listener.page
        {
            self.cancel_voice();
            self.sync_menu();
            return true;
        }
        match result {
            Err(e) => {
                self.cancel_voice();
                self.sync_menu();
                self.model.error = e.into();
            }
            Ok(mut phrase) => {
                self.voice.file = Some(Audio {
                    path: std::mem::take(&mut phrase.0),
                    recorder: None,
                });
                self.voice_command(Command::Finish, tx);
            }
        }
        true
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn feed(g: &mut Gate, value: f32, count: usize) -> Vec<Vec<i16>> {
        (0..count)
            .filter_map(|_| g.push(&[value; 160], 8000))
            .collect()
    }
    #[test]
    fn stop_blur_modal_and_session_switch_discard_even_an_inflight_phrase() {
        for stop in 0..4 {
            let mut s = State::new();
            let mut tx = Tx::default();
            let (client, rx) = api::test_client();
            s.api = Some(client);
            s.visible = true;
            s.focused = true;
            let id = Uuid::new_v4();
            let hold = Arc::new(AtomicBool::new(true));
            s.voice.listener = Some(Listening {
                id,
                _mic: None,
                hold: hold.clone(),
                page: s.model.page.clone(),
            });
            let folder = tempfile::tempdir().unwrap();
            let path = folder.path().join("test.wav");
            std::fs::write(&path, b"synthetic").unwrap();
            assert!(s.phrase(id, Ok(Phrase(path.clone())), &mut tx));
            let req = rx.try_recv().unwrap();
            assert_eq!(req.path, "/api/voice/intent");
            let Target::Voice(attempt) = req.target else {
                panic!()
            };
            assert!(s.voice_reply(
                attempt,
                Ok(json!({"for_app":true,"actions":[{"action":"say","text":"Ready"}]})),
                &mut tx
            ));
            assert!(!path.exists());
            assert!(!hold.load(Ordering::Acquire));
            assert_eq!(s.voice.note, "Ready");
            std::fs::write(&path, b"synthetic").unwrap();
            assert!(s.phrase(id, Ok(Phrase(path.clone())), &mut tx));
            let Target::Voice(late) = rx.try_recv().unwrap().target else {
                panic!()
            };
            match stop {
                0 => s.act(Action::Voice(Command::Cancel), &mut tx),
                1 => s.pause_voice(),
                2 => s.act(Action::Show(Sheet::Settings), &mut tx),
                _ => s.act(Action::Select(Page::Tickets), &mut tx),
            }
            assert!(!s.voice.listening());
            assert!(!path.exists());
            assert!(!s.voice_reply(
                late,
                Ok(json!({"for_app":true,"actions":[{"action":"say","text":"late"}]})),
                &mut tx
            ));
            assert!(rx.try_iter().any(|req| req.path == "/api/voice/stop"));
        }
    }
    #[test]
    fn silence_clicks_and_overlong_audio_never_upload() {
        let mut g = Gate::default();
        assert!(feed(&mut g, 0., 50).is_empty());
        assert!(feed(&mut g, 0.1, 3).is_empty());
        assert!(feed(&mut g, 0., 25).is_empty());
        assert!(feed(&mut g, 0.2, 950).is_empty());
        assert!(feed(&mut g, 0., 50).is_empty());
        assert!(g.phrase.is_empty());
        assert!(g.lead.len() <= 3200);
    }
    #[test]
    fn short_pause_stays_in_one_phrase_and_wav_has_pcm_length() {
        let mut g = Gate::default();
        feed(&mut g, 0.001, 30);
        feed(&mut g, 0.1, 10);
        assert!(feed(&mut g, 0., 8).is_empty());
        feed(&mut g, 0.08, 12);
        let phrases = feed(&mut g, 0., 30);
        assert_eq!(phrases.len(), 1);
        let data = wav(&phrases[0], 8000);
        assert_eq!(&data[..4], b"RIFF");
        assert_eq!(&data[36..40], b"data");
        assert_eq!(data.len(), 44 + phrases[0].len() * 2);
        assert_eq!(
            u32::from_le_bytes(data[40..44].try_into().unwrap()) as usize,
            data.len() - 44
        );
    }
}
