//! A saved copy on disk. It holds a conversation, so only the person's own account reads it.
use std::{
    fs, io,
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

/// Puts `bytes` in the place of what was there, all or nothing: whoever reads meanwhile, or after the app ended here, has the old or the new.
pub fn write(path: &Path, bytes: &[u8]) -> io::Result<()> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let folder = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
    fs::create_dir_all(folder)?;
    let written = path.with_extension(format!("{}-{}.new", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
    let put = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&written).and_then(|mut file| file.write_all(bytes)).and_then(|()| fs::rename(&written, path));
    if put.is_err() {
        let _ = fs::remove_file(&written);
    }
    put
}
