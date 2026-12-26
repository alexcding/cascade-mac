//! An answer that changed a little since the last one is sent as what changed. A conversation an agent is
//! writing is read again every second or two, up to a megabyte each time for a few words more.
//!
//! The reader names the answer it holds by its hash (`HAVE`). A host that still has that one answers with the
//! pieces to copy from it and the text between them (`DELTA`), and with the hash of the whole, which the
//! reader checks. Either end that knows nothing of this sends and reads whole answers as before.
//! Compiled into the iPhone app too (`ios/Transport`).

use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
};

use ring::digest;

/// The hash of what the reader has, or `NONE` when it has nothing and takes deltas from now on.
pub(crate) const HAVE: &str = "x-cascade-have";
pub(crate) const NONE: &str = "none";
/// The hash of the whole answer.
pub(crate) const WHOLE: &str = "x-cascade-whole";
/// The body is a delta against what the reader has.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) const DELTA: &str = "x-cascade-delta";
/// Smaller answers are sent whole.
pub(crate) const MINIMUM: usize = 1024;
/// And larger ones, which are no conversation's.
pub(crate) const MAXIMUM: usize = 8 * 1024 * 1024;

/// The shortest piece looked for in the old text.
const BLOCK: usize = 32;

pub(crate) fn hash(bytes: &[u8]) -> String {
    super::identity::hex(&digest::digest(&digest::SHA256, bytes).as_ref()[..16])
}

/// The answers last sent or read, the latest first, within `limit` bytes in all.
pub(crate) struct Kept<Key> {
    entries: Mutex<VecDeque<(Key, Arc<Vec<u8>>)>>,
    limit: usize,
}

impl<Key: PartialEq> Kept<Key> {
    pub(crate) const fn new(limit: usize) -> Self {
        Self { entries: Mutex::new(VecDeque::new()), limit }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, VecDeque<(Key, Arc<Vec<u8>>)>> {
        self.entries.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(crate) fn get(&self, wanted: impl Fn(&Key) -> bool) -> Option<Arc<Vec<u8>>> {
        self.lock().iter().find(|(key, _)| wanted(key)).map(|(_, bytes)| bytes.clone())
    }

    pub(crate) fn put(&self, key: Key, bytes: Arc<Vec<u8>>) {
        let mut entries = self.lock();
        entries.retain(|(kept, _)| *kept != key);
        entries.push_front((key, bytes));
        let mut total = 0;
        entries.retain(|(_, bytes)| {
            total += bytes.len();
            total <= self.limit
        });
    }

    #[cfg_attr(feature = "host", allow(dead_code))]
    pub(crate) fn drop_where(&self, gone: impl Fn(&Key) -> bool) {
        self.lock().retain(|(key, _)| !gone(key));
    }
}

/// `new` in terms of `old`: for each piece, where in `old` to copy from, how much, and how much new text
/// comes after it, then that text. None when it would save little.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn encode(old: &[u8], new: &[u8]) -> Option<Vec<u8>> {
    if old.len() < BLOCK || new.len() < BLOCK {
        return None;
    }
    // Every block of the old text, by its hash. A place taken twice keeps the later one.
    let bits = (old.len() / BLOCK * 2).next_power_of_two().trailing_zeros().clamp(8, 20);
    let slot = |hash: u32| (hash.wrapping_mul(0x9E37_79B1) >> (32 - bits)) as usize;
    let mut places = vec![u32::MAX; 1 << bits];
    for (at, block) in old.chunks_exact(BLOCK).enumerate() {
        places[slot(rolled(block))] = (at * BLOCK) as u32;
    }
    let same = |a: &[u8], b: &[u8]| a.iter().zip(b).take_while(|(a, b)| a == b).count();
    let mut out = Vec::new();
    let mut piece = |from: usize, length: usize, text: &[u8]| {
        for number in [from, length, text.len()] {
            out.extend((number as u32).to_le_bytes());
        }
        out.extend(text);
        out.len() < new.len() / 2
    };
    // What both begin with is the first piece.
    let mut copied = (0, same(old, new));
    let mut written = copied.1;
    let mut at = written;
    let mut hash = new.get(at..at + BLOCK).map(rolled);
    while let Some(now) = hash {
        let place = places[slot(now)] as usize;
        if place < old.len() && old[place..place + BLOCK] == new[at..at + BLOCK] {
            let back = old[..place].iter().rev().zip(new[written..at].iter().rev()).take_while(|(a, b)| a == b).count();
            let ahead = same(&old[place + BLOCK..], &new[at + BLOCK..]);
            if !piece(copied.0, copied.1, &new[written..at - back]) {
                return None;
            }
            copied = (place - back, back + BLOCK + ahead);
            at += BLOCK + ahead;
            written = at;
            hash = new.get(at..at + BLOCK).map(rolled);
            continue;
        }
        hash = new.get(at + BLOCK).map(|next| roll(now, new[at], *next));
        at += 1;
    }
    piece(copied.0, copied.1, &new[written..]).then_some(out)
}

const FACTOR: u32 = 0x0100_0193;

fn rolled(block: &[u8]) -> u32 {
    block.iter().fold(0u32, |hash, byte| hash.wrapping_mul(FACTOR).wrapping_add(u32::from(*byte) + 1))
}

/// The hash one byte on.
fn roll(hash: u32, leaving: u8, coming: u8) -> u32 {
    const FIRST: u32 = FACTOR.wrapping_pow(BLOCK as u32 - 1);
    hash.wrapping_sub((u32::from(leaving) + 1).wrapping_mul(FIRST)).wrapping_mul(FACTOR).wrapping_add(u32::from(coming) + 1)
}

/// `encode` undone. None for one that does not fit `old`, or makes more than `limit`.
pub(crate) fn apply(old: &[u8], mut delta: &[u8], limit: usize) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    while !delta.is_empty() {
        let number = |at: usize| Some(u32::from_le_bytes(delta.get(at..at + 4)?.try_into().ok()?) as usize);
        let (from, length, text) = (number(0)?, number(4)?, number(8)?);
        out.extend_from_slice(old.get(from..from.checked_add(length)?)?);
        out.extend_from_slice(delta.get(12..12usize.checked_add(text)?)?);
        if out.len() > limit {
            return None;
        }
        delta = &delta[12 + text..];
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn conversation(messages: usize, last: &str) -> Vec<u8> {
        let messages: Vec<String> = (0..messages).map(|at| format!(r#"{{"id":"m{at}","text":"message {at} says {}"}}"#, hash(&at.to_le_bytes()))).collect();
        format!(r#"{{"activities":["{last}"],"messages":[{},"{last}"],"title":"é — 漢字","updated":"{last}"}}"#, messages.join(",")).into_bytes()
    }

    #[test]
    fn a_conversation_that_grew_is_told_by_what_is_new() {
        let old = conversation(4000, "so far");
        let mut new = conversation(4003, "so far and a little more");
        let delta = encode(&old, &new).unwrap();
        assert!(delta.len() < 1000, "{} for {}", delta.len(), new.len());
        assert_eq!(apply(&old, &delta, MAXIMUM).unwrap(), new);
        assert!(apply(&old, &delta, 1000).is_none() && apply(&old[..100], &delta, MAXIMUM).is_none());
        // Its beginning gone, as a long one's is.
        new.drain(1..50_000);
        assert_eq!(apply(&old, &encode(&old, &new).unwrap(), MAXIMUM).unwrap(), new);
        assert!(encode(&old, &conversation(4000, "x").iter().map(|byte| byte ^ 0x55).collect::<Vec<_>>()).is_none(), "nothing in common");
    }

    #[test]
    fn any_two_texts_come_out_as_they_were() {
        let mut seed = 7u32;
        let mut next = move |below: usize| {
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            (seed >> 8) as usize % below
        };
        for _ in 0..300 {
            // Few letters, so that everything repeats.
            let old: Vec<u8> = (0..next(3000)).map(|_| b'a' + next(3) as u8).collect();
            let mut new = old.clone();
            for _ in 0..next(6) {
                let at = next(new.len() + 1);
                let end = (at + next(200)).min(new.len());
                new.splice(at..end, (0..next(100)).map(|at| (at % 251) as u8));
            }
            if let Some(delta) = encode(&old, &new) {
                assert_eq!(apply(&old, &delta, MAXIMUM).unwrap(), new);
            }
        }
        assert!(apply(b"old", &[1, 2, 3], MAXIMUM).is_none());
    }

    #[test]
    fn the_latest_are_kept_within_the_limit() {
        let kept = Kept::new(250);
        for key in 0..4 {
            kept.put(key, Arc::new(vec![0; 100]));
        }
        assert!(kept.get(|key| *key == 3).is_some() && kept.get(|key| *key == 2).is_some() && kept.get(|key| *key == 1).is_none());
        kept.drop_where(|key| *key == 3);
        assert!(kept.get(|key| *key == 3).is_none());
    }
}
