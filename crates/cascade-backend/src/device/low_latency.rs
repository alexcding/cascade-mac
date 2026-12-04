//! Cascade's own, for WebKit. The helper's H.264 has an SPS without VUI, so it never says that no
//! frame is reordered. WebKit's decoder then keeps each decoded frame back until the next one
//! arrives (Chromium, where Synara runs, shows it at once), and a still screen sends nothing more:
//! the Simulator tab had no picture, and without a picture Synara's panel places no click.
//!
//! Each SPS is given a VUI that only restricts the bitstream (`max_num_reorder_frames` 0,
//! `max_dec_frame_buffering` the reference frames it keeps), so a decoder hands every frame out as it is decoded. Everything
//! else in the SPS is kept bit for bit; an SPS that already has a VUI, or that cannot be read, is
//! left as it is, and so is every other NAL unit.

/// `payload` (Annex B) with each SPS told no frame is reordered; `None` when nothing changed.
pub fn with_low_latency_sps(payload: &[u8]) -> Option<Vec<u8>> {
    let starts = start_codes(payload);
    let mut changed = false;
    let mut out = Vec::with_capacity(payload.len() + 8);
    for (index, &(prefix, nal)) in starts.iter().enumerate() {
        let end = starts.get(index + 1).map_or(payload.len(), |next| next.0);
        out.extend_from_slice(&payload[prefix..nal]);
        let unit = &payload[nal..end];
        match unit.first() {
            Some(header) if header & 0x1f == 7 => match rewrite_sps(unit) {
                Some(rewritten) => {
                    out.extend_from_slice(&rewritten);
                    changed = true;
                }
                None => out.extend_from_slice(unit),
            },
            _ => out.extend_from_slice(unit),
        }
    }
    changed.then_some(out)
}

/// Each start code as (where its prefix starts, where its NAL unit starts).
fn start_codes(payload: &[u8]) -> Vec<(usize, usize)> {
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= payload.len() {
        if payload[i] == 0 && payload[i + 1] == 0 && payload[i + 2] == 1 {
            starts.push((i, i + 3));
            i += 3;
        } else if i + 4 <= payload.len() && payload[i..i + 4] == [0, 0, 0, 1] {
            starts.push((i, i + 4));
            i += 4;
        } else {
            i += 1;
        }
    }
    starts
}

struct Bits<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Bits<'_> {
    fn bit(&mut self) -> Option<u32> {
        let byte = *self.bytes.get(self.at / 8)?;
        let bit = (byte >> (7 - self.at % 8)) & 1;
        self.at += 1;
        Some(u32::from(bit))
    }
    fn u(&mut self, count: u32) -> Option<u32> {
        (0..count).try_fold(0u32, |value, _| Some((value << 1) | self.bit()?))
    }
    fn ue(&mut self) -> Option<u32> {
        let mut zeros = 0;
        while self.bit()? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        Some(((1u64 << zeros) - 1 + u64::from(self.u(zeros)?)) as u32)
    }
    fn se(&mut self) -> Option<i64> {
        let k = i64::from(self.ue()?);
        Some(if k & 1 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }
}

fn rewrite_sps(unit: &[u8]) -> Option<Vec<u8>> {
    // The RBSP, without emulation prevention bytes.
    let mut rbsp = Vec::with_capacity(unit.len());
    let mut i = 1;
    while i < unit.len() {
        if i + 2 < unit.len() && unit[i] == 0 && unit[i + 1] == 0 && unit[i + 2] == 3 {
            rbsp.extend_from_slice(&[0, 0]);
            i += 3;
            continue;
        }
        rbsp.push(unit[i]);
        i += 1;
    }
    let mut bits = Bits { bytes: &rbsp, at: 0 };
    let profile = bits.u(8)?;
    bits.u(16)?;
    bits.ue()?;
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(&profile) {
        let chroma = bits.ue()?;
        if chroma == 3 {
            bits.u(1)?;
        }
        bits.ue()?;
        bits.ue()?;
        bits.u(1)?;
        if bits.u(1)? == 1 {
            for list in 0..if chroma == 3 { 12 } else { 8 } {
                if bits.u(1)? == 1 {
                    let (mut last, mut next) = (8i64, 8i64);
                    for _ in 0..if list < 6 { 16 } else { 64 } {
                        if next != 0 {
                            next = (last + bits.se()? + 256) % 256;
                        }
                        last = if next == 0 { last } else { next };
                    }
                }
            }
        }
    }
    bits.ue()?;
    match bits.ue()? {
        0 => {
            bits.ue()?;
        }
        1 => {
            bits.u(1)?;
            bits.se()?;
            bits.se()?;
            for _ in 0..bits.ue()? {
                bits.se()?;
            }
        }
        _ => {}
    }
    let reference_frames = bits.ue()?;
    bits.u(1)?;
    bits.ue()?;
    bits.ue()?;
    if bits.u(1)? == 0 {
        bits.u(1)?;
    }
    bits.u(1)?;
    if bits.u(1)? == 1 {
        for _ in 0..4 {
            bits.ue()?;
        }
    }
    let vui_at = bits.at;
    if bits.u(1)? == 1 {
        return None;
    }

    let mut out: Vec<u8> = (0..vui_at).map(|b| (rbsp[b / 8] >> (7 - b % 8)) & 1).collect();
    let mut put = |value: u32, count: u32| {
        for shift in (0..count).rev() {
            out.push(((value >> shift) & 1) as u8);
        }
    };
    let ue = |put: &mut dyn FnMut(u32, u32), value: u32| {
        let x = value + 1;
        let len = 32 - x.leading_zeros();
        put(0, len - 1);
        put(x, len);
    };
    put(1, 1); // vui_parameters_present_flag
    put(0, 8); // aspect ratio, overscan, video signal, chroma loc, timing, NAL HRD, VCL HRD, pic struct
    put(1, 1); // bitstream_restriction_flag
    put(1, 1); // motion_vectors_over_pic_boundaries_flag
    ue(&mut put, 0); // max_bytes_per_pic_denom
    ue(&mut put, 0); // max_bits_per_mb_denom
    ue(&mut put, 16); // log2_max_mv_length_horizontal
    ue(&mut put, 16); // log2_max_mv_length_vertical
    ue(&mut put, 0); // max_num_reorder_frames
    // At least the reference frames the stream keeps, as the standard requires.
    ue(&mut put, reference_frames.max(1)); // max_dec_frame_buffering
    put(1, 1); // rbsp_stop_one_bit
    while out.len() % 8 != 0 {
        out.push(0);
    }

    let mut sps = vec![unit[0]];
    let mut zeros = 0;
    for chunk in out.chunks(8) {
        let byte = chunk.iter().fold(0u8, |value, bit| (value << 1) | bit);
        if zeros >= 2 && byte <= 3 {
            sps.push(3);
            zeros = 0;
        }
        sps.push(byte);
        zeros = if byte == 0 { zeros + 1 } else { 0 };
    }
    Some(sps)
}

#[cfg(test)]
mod tests {
    use super::with_low_latency_sps;

    fn bytes(hex: &str) -> Vec<u8> {
        (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
    }

    /// The helper's real parameter sets, an SPS with no VUI and then the PPS, as it sends them.
    #[test]
    fn an_sps_is_told_no_frame_is_reordered_and_nothing_else_changes() {
        let config = bytes("000000012742002aab405c064c800000000128ce3c80");
        let rewritten = with_low_latency_sps(&config).expect("the SPS gains a VUI");
        assert_eq!(rewritten, bytes("000000012742002aab405c064d00f08846a00000000128ce3c80"));
        assert_eq!(with_low_latency_sps(&rewritten), None, "an SPS that has a VUI is left alone");
        assert_eq!(with_low_latency_sps(&[0, 0, 0, 1, 0x65, 0x88, 0x84, 0]), None, "a slice is not an SPS");
        assert_eq!(with_low_latency_sps(&[0, 0, 1, 0x27, 0x42]), None, "a truncated SPS is left alone");
    }
}
