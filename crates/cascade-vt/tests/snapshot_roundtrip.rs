//! What a snapshot must carry across a Ghostty upgrade: glyph registrations
//! (Cascade's record, and the Glyph Protocol libghostty-vt only runs when asked)
//! and Kitty images, raw and PNG (PNG decodes only with the graphics policy patch).
use cascade_vt::Terminal;

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

const GLYPH: &[u8] = b"r;cp=e0a0;AAAAAAAAAAAAAA==";
const RGBA: [u8; 4] = [0xDE, 0xAD, 0xBE, 0xEF];
// A 1x1 PNG whose one pixel is 12 34 56 AB.
const PNG_PIXEL: [u8; 4] = [0x12, 0x34, 0x56, 0xAB];
const PNG: &[u8] = b"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMQMglbDQACQAFIHAa/GwAAAABJRU5ErkJggg==";

fn terminal_with_glyph_and_images() -> Terminal {
    let mut t = Terminal::new(80, 24).unwrap();
    t.feed(&[b"\x1b_25a1;".as_slice(), GLYPH, b"\x1b\\"].concat());
    t.feed(b"\x1b_Ga=T,f=32,s=1,v=1,i=7,q=2;3q2+7w==\x1b\\");
    t.feed(&[b"\x1b_Ga=T,f=100,i=8,q=2;".as_slice(), PNG, b"\x1b\\"].concat());
    t.feed(b"hello");
    t
}

#[test]
fn snapshot_keeps_glyphs_and_kitty_images() {
    let snap = terminal_with_glyph_and_images().snapshot().unwrap();
    assert_eq!(&snap[..8], b"GHOSTSNP");
    assert_eq!(u16::from_le_bytes([snap[8], snap[9]]), 4, "Cascade snapshot v4");
    assert!(contains(&snap, GLYPH), "glyph registration missing");
    assert!(contains(&snap, &RGBA), "raw Kitty image missing");
    assert!(contains(&snap, &PNG_PIXEL), "PNG Kitty image was not decoded");
}

#[test]
fn restored_terminal_snapshots_identically() {
    let snap = terminal_with_glyph_and_images().snapshot().unwrap();
    let mut restored = Terminal::restore(&snap).expect("restore failed");
    assert_eq!(restored.snapshot().unwrap(), snap);
    assert_eq!(restored.cursor().unwrap(), (5, 0));
    assert!(contains(&restored.formatted().unwrap(), b"hello"));
}

#[test]
fn restored_terminal_still_takes_glyph_registrations() {
    let snap = Terminal::new(80, 24).unwrap().snapshot().unwrap();
    let mut restored = Terminal::restore(&snap).expect("restore failed");
    restored.feed(b"\x1b_25a1;r;cp=e0a1;AAAAAAAAAAAAAA==\x1b\\");
    assert!(contains(&restored.snapshot().unwrap(), b"r;cp=e0a1;AAAAAAAAAAAAAA=="), "glyph protocol off after restore");
}
