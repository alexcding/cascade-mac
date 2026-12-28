//! Bounded AAC packet streams. Only whole phrases leave the input worker.
//! Quiet periods cost a one-second rolling window, even on a long recording.
use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::collections::VecDeque;

const SECOND: usize = 16000 / 1024;
pub(super) const MAX: usize = 20 * 16000 / 1024;
const LIMIT: usize = 3605 * 16000 / 1024;
const INVALID: &str = "Invalid or excessive AAC dictation audio.";
type Packets = Vec<Vec<u8>>;

#[derive(Default)]
struct Gate {
    floor: Option<f32>,
    loud: usize,
    quiet: usize,
    speaking: usize,
}
#[derive(PartialEq, Debug)]
enum Step {
    Began,
    Ended,
    Listening,
}
impl Gate {
    fn step(&mut self, rms: f32) -> Step {
        let floor = self.floor.get_or_insert(rms);
        // A long utterance must not become its own noise floor.
        if self.speaking == 0 || rms < *floor {
            *floor += (rms - *floor)
                * if rms < *floor {
                    0.064 / 0.5
                } else {
                    0.064 / 10.
                };
        }
        if rms >= 0.004_f32.max(2.5 * *floor) {
            self.loud += 1;
            self.quiet = 0;
        } else {
            self.quiet += 1;
            if self.speaking == 0 {
                self.loud = 0;
            }
        }
        if self.speaking == 0 {
            if self.loud >= 2 {
                self.speaking = self.loud;
                return Step::Began;
            }
        } else {
            self.speaking += 1;
            if self.quiet >= 8 || (self.speaking >= 157 && self.quiet >= 4) {
                self.loud = 0;
                self.speaking = 0;
                self.quiet = 0;
                return Step::Ended;
            }
        }
        Step::Listening
    }
}
struct Stream {
    #[cfg(target_os = "macos")]
    decoder: cascade_media::aac::Decoder,
    phrases: Phrases,
}
#[derive(Default)]
struct Phrases {
    lead: VecDeque<Vec<u8>>,
    gate: Gate,
    count: usize,
    room: [f32; 2],
    heard: bool,
    loud: usize,
}
impl Phrases {
    fn flush(&mut self, out: &mut Vec<Packets>, keep: usize) {
        let n = self.lead.len().saturating_sub(keep);
        if n > 0 {
            out.push(self.lead.drain(..n).collect())
        }
        self.heard = false;
        self.loud = 0;
    }
    fn take(&mut self, packet: Vec<u8>, rms: f32, out: &mut Vec<Packets>) {
        if self.count == 0 {
            self.room = [1., 1.]
        }
        self.count += 1;
        let step = self.gate.step(rms);
        if self.count > SECOND {
            if self.count.is_multiple_of(10 * SECOND) {
                self.room = [1., self.room[0]]
            }
            self.room[0] = self.room[0].min(rms);
        }
        let room = (3. * self.room[0].min(self.room[1])).max(0.001);
        if rms
            > if self.count <= 10 * SECOND {
                room.min(0.01)
            } else {
                room
            }
        {
            self.loud += 1
        }
        self.lead.push_back(packet);
        if step == Step::Began && self.lead.len() > 5 * SECOND {
            if self.loud > 4 {
                self.flush(out, SECOND);
            } else {
                self.lead.drain(..self.lead.len() - SECOND);
                self.loud = 0;
            }
        }
        self.heard |= self.gate.speaking > 0;
        if step == Step::Ended || (self.heard || self.loud > 2) && self.lead.len() >= MAX {
            self.flush(out, 0);
        } else if (!self.heard && self.loud == 0) || self.lead.len() >= MAX {
            self.lead.drain(..self.lead.len().saturating_sub(SECOND));
            self.loud = 0;
        }
    }
    fn finish(&mut self, out: &mut Vec<Packets>) {
        if self.heard || self.loud > 0 {
            self.flush(out, 0)
        }
    }
}

pub(in crate::remote::input) struct Decode {
    pub(super) tag: Uuid,
    pub(super) packets: Vec<String>,
    pub(super) finish: bool,
    pub(super) reply: Reply,
}
#[derive(Default)]
pub(in crate::remote::input) struct Streams(HashMap<Uuid, Stream>);
impl Streams {
    pub(in crate::remote::input) fn close(&mut self, tag: Uuid) {
        self.0.remove(&tag);
    }
    pub(in crate::remote::input) fn decode(&mut self, work: Decode, out: rune::AppHandle<State>) {
        let result = self.consume(work.tag, work.packets, work.finish);
        out.update_if(move |s, tx| s.decoded(work.tag, result, work.finish, work.reply, tx))
    }
    pub(super) fn consume(
        &mut self,
        tag: Uuid,
        packets: Vec<String>,
        finish: bool,
    ) -> Result<Vec<Packets>, String> {
        let result = self.append(tag, packets, finish);
        if finish || result.is_err() {
            self.close(tag)
        }
        result
    }
    #[cfg(not(target_os = "macos"))]
    fn append(&mut self, _: Uuid, _: Vec<String>, _: bool) -> Result<Vec<Packets>, String> {
        Err("Paired dictation needs AAC decoding on this computer.".into())
    }
    #[cfg(target_os = "macos")]
    fn append(
        &mut self,
        tag: Uuid,
        packets: Vec<String>,
        finish: bool,
    ) -> Result<Vec<Packets>, String> {
        if packets.len() > 16 || (packets.is_empty() && !finish) {
            return Err(INVALID.into());
        }
        let stream = match self.0.entry(tag) {
            std::collections::hash_map::Entry::Occupied(e) => e.into_mut(),
            std::collections::hash_map::Entry::Vacant(e) => e.insert(Stream {
                decoder: cascade_media::aac::Decoder::new()
                    .ok_or("AAC decoding is unavailable.")?,
                phrases: Phrases::default(),
            }),
        };
        if stream.phrases.count + packets.len() > LIMIT {
            return Err(INVALID.into());
        }
        let mut phrases = vec![];
        for encoded in packets {
            if encoded.len() > 1024 {
                return Err(INVALID.into());
            }
            let packet = STANDARD.decode(encoded).map_err(|_| INVALID)?;
            let rms = stream.decoder.level(&packet).ok_or(INVALID)?;
            stream.phrases.take(packet, rms, &mut phrases);
        }
        if finish {
            stream.phrases.finish(&mut phrases)
        }
        Ok(phrases)
    }
}

pub(in crate::remote::input) struct Mux {
    pub(super) tag: Uuid,
    pub(super) packets: std::sync::Arc<Packets>,
}
impl Mux {
    pub(in crate::remote::input) fn run(self, out: rune::AppHandle<State>) {
        let result = self.write();
        out.update_if(move |s, tx| s.muxed(self.tag, result, tx));
    }
    #[cfg(target_os = "macos")]
    pub(super) fn write(&self) -> Result<tempfile::TempPath, String> {
        let path = voice::Audio::folder()?.join(format!("{}.m4a", Uuid::new_v4()));
        cascade_media::aac::recording(&path, &self.packets)?;
        tempfile::TempPath::try_from_path(path).map_err(|e| e.to_string())
    }
    #[cfg(not(target_os = "macos"))]
    pub(super) fn write(&self) -> Result<tempfile::TempPath, String> {
        Err("AAC recording is unavailable.".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn long_silence_is_bounded_and_longer_speech_is_cut_into_short_pieces() {
        let mut stream = Phrases::default();
        let mut pieces = vec![];
        for _ in 0..5000 {
            stream.take(vec![0], 0., &mut pieces)
        }
        assert!(pieces.is_empty() && stream.lead.len() <= SECOND);
        for _ in 0..900 {
            stream.take(vec![1], 0.2, &mut pieces)
        }
        for _ in 0..60 {
            stream.take(vec![0], 0., &mut pieces)
        }
        stream.finish(&mut pieces);
        assert!(pieces.len() >= 3);
        assert!(pieces.iter().all(|v| v.len() <= MAX));
        assert_eq!(pieces.iter().flatten().filter(|p| p[0] == 1).count(), 900);
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn decoder_validates_raw_aac_and_packages_only_the_original_packets() {
        let quiet = vec![0, 0, 32, 7]; // AAC-LC 16 kHz mono silence.
        let mut streams = Streams::default();
        let tag = Uuid::new_v4();
        let batch = vec![STANDARD.encode(&quiet); 16];
        assert!(
            streams
                .consume(tag, batch.clone(), false)
                .unwrap()
                .is_empty()
        );
        assert!(streams.consume(tag, batch, true).unwrap().is_empty());
        assert!(streams.0.is_empty());
        for invalid in [
            vec!["".into()],
            vec!["!!!".into()],
            vec![STANDARD.encode([0; 769])],
            vec![STANDARD.encode(&quiet); 17],
        ] {
            assert!(streams.consume(tag, invalid, true).is_err());
        }
        let mux = Mux {
            tag,
            packets: Arc::new(vec![quiet; 17]),
        };
        let clip = mux.write().unwrap();
        let bytes = std::fs::read(&clip).unwrap();
        assert!(bytes.windows(4).any(|p| p == b"mp4a"));
        let path = clip.to_path_buf();
        drop(clip);
        assert!(!path.exists());
    }
}
