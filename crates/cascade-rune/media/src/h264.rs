//! Synara's simulator helper sends H.264 Annex B, with a configuration record
//! before each keyframe. VideoToolbox takes length-prefixed access units.
use super::{Decoder, Frame};

#[derive(Default)]
pub struct SimulatorDecoder {
    decoder: Decoder,
    params: Vec<Vec<u8>>,
    sample: Vec<u8>,
    ready: bool,
}

fn units(mut data: &[u8]) -> impl Iterator<Item = &[u8]> {
    std::iter::from_fn(move || {
        let start = data.windows(3).position(|w| w == [0, 0, 1])?;
        let body = &data[start + 3..];
        let end = body
            .windows(3)
            .position(|w| w == [0, 0, 1])
            .unwrap_or(body.len());
        data = &body[end..];
        let mut nal = &body[..end];
        while nal.last() == Some(&0) {
            nal = &nal[..nal.len() - 1]
        }
        Some(nal)
    })
}

impl SimulatorDecoder {
    pub fn push(
        &mut self,
        data: &[u8],
        config: bool,
        keyframe: bool,
    ) -> Result<Option<Frame>, &'static str> {
        if data.is_empty() || data.len() > 4 << 20 {
            return Err("Invalid frame length");
        }
        self.sample.clear();
        let mut sets = [None, None];
        let mut picture = false;
        for unit in units(data) {
            let kind = unit.first().ok_or("Empty NAL")? & 0x1f;
            match kind {
                7 | 8 if unit.len() < 65536 => sets[usize::from(kind - 7)] = Some(unit),
                7 | 8 => return Err("Oversized parameter set"),
                _ if config => continue,
                _ => {
                    picture |= matches!(kind, 1..=5);
                    self.sample
                        .extend_from_slice(&(unit.len() as u32).to_be_bytes());
                    self.sample.extend_from_slice(unit);
                }
            }
        }
        if let [Some(sps), Some(pps)] = sets {
            if config || self.params.len() != 2 || self.params[0] != sps || self.params[1] != pps {
                self.params = vec![sps.to_vec(), pps.to_vec()];
                self.ready = false;
            }
        } else if config {
            self.params.clear();
            self.ready = false;
            return Err("Missing parameter sets");
        }
        if config || !self.ready && !keyframe {
            return Ok(None);
        }
        if !picture || self.params.is_empty() {
            return Err("Missing video data");
        }
        let out = self.decoder.sample(&self.params, &self.sample);
        self.ready = out.is_some();
        if !self.ready {
            self.decoder = Decoder::default()
        }
        out.map(Some).ok_or("Failed to decode AVC")
    }
}
