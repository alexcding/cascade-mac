//! Paired HTTP requests and individual JSON records on long-lived streams.
//! Never share a dictionary across messages, or wait for a batch to fill.
use std::io::{self, Read, Write};

use base64::{engine::general_purpose::STANDARD, Engine};
use flate2::{bufread::GzDecoder, write::GzEncoder, Compression};
use tokio_util::{bytes::BytesMut, codec::Decoder};

/// Offered alongside ordinary HTTP/1.1. A peer with no ALPN uses the original wire format.
pub(crate) const PROTOCOL: &[u8] = b"cascade-lz4-v1";
pub(crate) const REQUEST_LIMIT: usize = 1024 * 1024;
pub(crate) const EVENT_LIMIT: usize = 16 * 1024 * 1024;
pub(crate) const MINIMUM: usize = 512;

/// Return plain data unchanged for small messages and when gzip doesn't cover its overhead.
pub(crate) fn gzip(bytes: &[u8]) -> Option<Vec<u8>> {
    if bytes.len() < MINIMUM {
        return None;
    }
    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(bytes).ok()?;
    let compressed = encoder.finish().ok()?;
    (compressed.len() + 32 < bytes.len()).then_some(compressed)
}

/// A single gzip member, with both the wire size and the decoded size bounded.
pub(crate) fn inflate(bytes: &[u8], limit: usize) -> io::Result<Vec<u8>> {
    if bytes.len() > limit {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut decoder = GzDecoder::new(bytes);
    let mut result = Vec::new();
    decoder
        .by_ref()
        .take(limit as u64 + 1)
        .read_to_end(&mut result)?;
    if result.len() > limit || !decoder.into_inner().is_empty() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(result)
}

/// Apple's public framed LZ4 format (compression.h). Each message has its own
/// end marker. No compression state crosses a terminal, a command or an event.
#[cfg(target_vendor = "apple")]
mod apple {
    use std::ffi::c_void;
    const LZ4: u32 = 0x100;

    #[link(name = "compression")]
    extern "C" {
        fn compression_encode_buffer(
            dst: *mut u8,
            capacity: usize,
            src: *const u8,
            size: usize,
            scratch: *mut c_void,
            algorithm: u32,
        ) -> usize;
        fn compression_decode_buffer(
            dst: *mut u8,
            capacity: usize,
            src: *const u8,
            size: usize,
            scratch: *mut c_void,
            algorithm: u32,
        ) -> usize;
    }

    pub(super) fn convert(bytes: &[u8], capacity: usize, encode: bool) -> Option<Vec<u8>> {
        let mut out = Vec::with_capacity(capacity);
        let convert = if encode {
            compression_encode_buffer
        } else {
            compression_decode_buffer
        };
        // SAFETY: disjoint input and output buffers valid for the stated lengths.
        // libcompression manages its scratch space and initializes the returned prefix.
        unsafe {
            let count = convert(
                out.as_mut_ptr(),
                capacity,
                bytes.as_ptr(),
                bytes.len(),
                std::ptr::null_mut(),
                LZ4,
            );
            if count == 0 || count > capacity {
                return None;
            }
            out.set_len(count);
        }
        Some(out)
    }
}

#[cfg(not(target_vendor = "apple"))]
mod apple {
    // Non-Apple development builds never offer the LZ4 protocol.
    pub(super) fn convert(_: &[u8], _: usize, _: bool) -> Option<Vec<u8>> {
        None
    }
}

#[cfg_attr(not(feature = "host"), allow(dead_code))]
fn pack(bytes: &[u8], budget: usize) -> Option<Vec<u8>> {
    if bytes.len() < MINIMUM {
        return None;
    }
    // An incompressible block runs out of space and is sent as ordinary JSON.
    apple::convert(bytes, budget, true)
}

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "invalid or oversized remote record",
    )
}

/// Count only complete Apple LZ4 blocks. Validate the wire and output lengths
/// before allocating. Block data may contain newlines and end-marker bytes.
#[derive(Default)]
struct Frame {
    offset: usize,
    decoded: usize,
}

impl Frame {
    fn read(&mut self, bytes: &[u8], limit: usize) -> io::Result<Option<Vec<u8>>> {
        while let Some(header) = bytes.get(self.offset..) {
            if header.len() < 4 {
                break;
            }
            let word = |i| u32::from_le_bytes(header[i..i + 4].try_into().unwrap()) as usize;
            let (size, raw) = match &header[..4] {
                b"bv4$" => {
                    self.offset += 4;
                    if self.decoded == 0 || self.offset > limit {
                        return Err(invalid());
                    }
                    // decode_buffer returns the capacity on truncation. One extra
                    // byte distinguishes that from an exactly sized result.
                    let out = apple::convert(&bytes[..self.offset], self.decoded + 1, false)
                        .ok_or_else(invalid)?;
                    if out.len() != self.decoded || out.contains(&b'\n') || out.contains(&b'\r') {
                        return Err(invalid());
                    }
                    return Ok(Some(out));
                }
                b"bv41" if header.len() >= 12 => (12 + word(8), word(4)),
                b"bv4-" if header.len() >= 8 => (8 + word(4), word(4)),
                b"bv41" | b"bv4-" => break,
                _ => return Err(invalid()),
            };
            self.offset += size;
            self.decoded += raw;
            if raw == 0 || self.offset + 4 > limit || self.decoded > limit {
                return Err(invalid());
            }
        }
        Ok(None)
    }
}

/// Terminal JSON keeps its newline. A binary LZ4 frame replaces one complete
/// line, including its newline. No timers, flush thresholds or read-ahead.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) struct Records {
    pub packed: bool,
    limit: usize,
    scanned: usize,
    frame: Frame,
}

#[cfg_attr(not(feature = "host"), allow(dead_code))]
impl Records {
    pub(crate) fn new(packed: bool, limit: usize) -> Self {
        Self {
            packed,
            limit,
            scanned: 0,
            frame: Frame::default(),
        }
    }
}

impl Decoder for Records {
    type Item = BytesMut;
    type Error = io::Error;

    fn decode(&mut self, src: &mut BytesMut) -> io::Result<Option<Self::Item>> {
        if self.packed && src.first() == Some(&b'b') {
            let Some(out) = self.frame.read(src, self.limit)? else {
                return Ok(None);
            };
            let _ = src.split_to(self.frame.offset);
            self.frame = Frame::default();
            return Ok(Some(tokio_util::bytes::Bytes::from(out).into()));
        }
        let Some(index) = src[self.scanned..].iter().position(|&b| b == b'\n') else {
            if src.len() > self.limit {
                return Err(invalid());
            }
            self.scanned = src.len();
            return Ok(None);
        };
        let len = self.scanned + index;
        if len > self.limit {
            return Err(invalid());
        }
        self.scanned = 0;
        let mut line = src.split_to(len + 1);
        line.truncate(len);
        Ok(Some(line))
    }
}

#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn terminal(line: &[u8]) -> Option<Vec<u8>> {
    let bytes = line.strip_suffix(b"\n")?;
    pack(bytes, bytes.len())
}

/// SSE data must be UTF-8. Include the prefix and base64 expansion in the budget.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn event(data: &str) -> Option<String> {
    if data.len() > EVENT_LIMIT || data.len() < MINIMUM {
        return None;
    }
    let bytes = pack(data.as_bytes(), (data.len() - 5) / 4 * 3)?;
    let mut out = String::from("lz4:");
    STANDARD.encode_string(bytes, &mut out);
    Some(out)
}

pub(crate) fn unpack_event(data: &str) -> io::Result<Option<Vec<u8>>> {
    if data.len() > EVENT_LIMIT {
        return Err(invalid());
    }
    let Some(body) = data.strip_prefix("lz4:") else {
        return Ok(None);
    };
    let bytes = STANDARD.decode(body).map_err(|_| invalid())?;
    let mut frame = Frame::default();
    let out = frame.read(&bytes, EVENT_LIMIT)?.ok_or_else(invalid)?;
    if frame.offset != bytes.len() {
        return Err(invalid());
    }
    Ok(Some(out))
}

#[cfg(all(test, target_vendor = "apple"))]
mod tests {
    use super::*;

    fn output() -> Vec<u8> {
        let text = (0..180)
            .map(|i| format!("\x1b[32mtest /src/Task{i}.swift ... ok\x1b[0m\r\n"))
            .collect::<String>();
        format!(
            "{{\"ev\":\"data\",\"seq\":10,\"bytes\":\"{}\"}}\n",
            STANDARD.encode(text)
        )
        .into_bytes()
    }

    #[test]
    fn fragmented_lz4_and_plain_terminal_records_keep_their_order() {
        let key = b"{\"op\":\"write\",\"data\":\"\\r\"}\n";
        assert!(terminal(key).is_none());
        let line = output();
        let encoded = terminal(&line).unwrap();
        assert!(encoded.len() < line.len());
        assert!(encoded.starts_with(b"bv41"));
        let mut wire = BytesMut::new();
        let mut reader = Records::new(true, 1 << 20);
        let mut rows = vec![];
        for bytes in [key.as_slice(), &encoded, &encoded, key].concat().chunks(3) {
            wire.extend_from_slice(bytes);
            while let Some(row) = reader.decode(&mut wire).unwrap() {
                rows.push(row.to_vec());
            }
        }
        let (plain, data) = (&key[..key.len() - 1], &line[..line.len() - 1]);
        assert_eq!(rows, [plain, data, data, plain]);
        assert!(wire.is_empty());
    }

    #[test]
    fn compressed_records_are_bounded_and_cannot_inject_a_second_line() {
        let line = output();
        let encoded = terminal(&line).unwrap();
        let mut reader = Records::new(true, line.len() - 2);
        assert!(reader
            .decode(&mut BytesMut::from(encoded.as_slice()))
            .is_err());
        let mut bad = encoded.clone();
        bad[4..8].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Records::new(true, 1 << 20)
            .decode(&mut bad.as_slice().into())
            .is_err());
        let two = terminal(&line.repeat(2)).unwrap();
        assert!(Records::new(true, 1 << 20)
            .decode(&mut two.as_slice().into())
            .is_err());
        let truncated = &encoded[..encoded.len() - 1];
        assert!(Records::new(true, 1 << 20)
            .decode_eof(&mut truncated.into())
            .is_err());
        assert!(unpack_event("lz4:bad").is_err());
        assert!(unpack_event(&format!("lz4:{}", STANDARD.encode(encoded.repeat(2)))).is_err());
        let gzip = gzip(&line).unwrap();
        assert_eq!(inflate(&gzip, line.len()).unwrap(), line);
        assert!(inflate(&gzip, line.len() - 1).is_err());
        assert!(inflate(&gzip.repeat(2), line.len()).is_err());
    }

    #[test]
    fn large_events_preserve_json_and_small_events_bypass_compression() {
        assert!(event(r#"{"type":"tasks"}"#).is_none());
        let data =
            serde_json::json!({"type":"chat-thread","messages":"中文\r\nhello".repeat(32000)})
                .to_string();
        let encoded = event(&data).unwrap();
        assert!(encoded.len() < data.len() && !encoded.contains('\n'));
        assert_eq!(unpack_event(&encoded).unwrap().unwrap(), data.as_bytes());
    }
}
